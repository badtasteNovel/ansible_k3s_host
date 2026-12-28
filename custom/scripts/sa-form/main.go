package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"strings"

	"github.com/charmbracelet/huh"
)

// sa-form：day2 的 create-sa 流程（新 dev/新 project 加入叢集）要問的
// 兩個值——project-name 跟 dev-name——的互動表單。跟隔壁的 k3s-form 是
// 同一個家族、同一套交接機制，但問的東西完全不同（那支是通用的「每個
// 服務問一個 hostname + 順手寫 /etc/hosts」，這支固定兩題、不碰 DNS），
// 刻意不硬塞進 k3s-form 的參數模型裡——k3s-form 自己的說明就寫明它
// 「不知道下一支腳本的語意」，把「兩個 namespace 命名成分」偽裝成兩個
// 服務名稱塞給它，只會讓兩支的語意都變髒。
//
// 這兩個值的用途（語意在 create-sa.yml，這支只負責問）：三段式
// namespace 命名 {dev}-{project}-web/-service/-pulse/-ci/-cd——前三層跟
// /var/projects/lg-laravel 的 stage 慣例一字不差（它的 DEV_NAME 來自
// 各開發者自己的 .env.task、project 來自 meta.json 的 "project" 欄位；
// 這裡兩個都是操作者現場輸入，因為 control-panel 不持有任何 agent 專案
// 的 meta——表單本身的 Description 已經把這兩個檔案位置寫清楚，2026-12-18
// 補的，原本只在 Title 裡模糊帶過「對應參考專案 XXX」，沒講清楚那是
// 操作者自己機器上另一個 repo 的檔案，不是這台 VM 上找得到的東西）。
//
// 驗證寫在表單這一層（huh 的 Validate，填錯當場重填，不用跑完表單才被
// create-sa.sh/create-sa.yml 的第二、三道檢查打回）：兩個值各自是
// RFC 1123 label 片段（小寫英數+連字號、頭尾英數），且組合長度要讓最長
// 的 namespace 名稱（{dev}-{project}-service）塞得進 k8s 的 63 字元
// 上限——dev+project 合計 ≤ 54（63 - 8（"-service"）- 1（中間的連字號））。
// 合計長度跨兩個欄位，沒辦法在單一欄位的 Validate 裡完整把關（填第一個
// 欄位時第二個還沒值），所以兩題都填完後在表單外再檢查一次，超長就整個
// 重問。
//
// 答案怎麼交給下一支腳本：跟 k3s-form 一字不差的理由與機制——**不是**
// 印到自己的 stdout 讓呼叫端 command substitution 接（huh 的 TUI 渲染跟
// 答案 JSON 會搶同一個 stdout），而是這支程式自己 exec 呼叫端指定的
// 「下一支腳本」、把答案 JSON 餵進它的 stdin（下一支自己 answers=$(cat)
// 再 jq 拆）。
func main() {
	if os.Geteuid() != 0 {
		fmt.Fprintln(os.Stderr, "錯誤：請用 root 執行這支程式")
		os.Exit(1)
	}

	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "用法：sa-form <下一支要執行的腳本>")
		os.Exit(1)
	}
	nextScript := os.Args[1]

	if _, err := os.Stat(nextScript); err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：找不到 %s：%v\n", nextScript, err)
		os.Exit(1)
	}

	// RFC 1123 label 片段——會成為 namespace 名稱的一段，也是 SA 名稱
	// （agent-{dev}）跟 OpenBao 路徑（secret/agent-{dev}/*）的成分。
	segmentRe := regexp.MustCompile(`^[a-z0-9]([a-z0-9-]*[a-z0-9])?$`)
	validateSegment := func(label string) func(string) error {
		return func(s string) error {
			if !segmentRe.MatchString(s) {
				return errors.New(label + " 格式不合法（小寫英數+連字號、頭尾要是英數）")
			}
			return nil
		}
	}

	var projectName, devName string
	for {
		form := huh.NewForm(
			huh.NewGroup(
				huh.NewInput().
					Title("project 名稱（namespace 的中段）").
					Description("不是這台 VM 上的檔案——去你自己機器上那個要連這個叢集的 agent 專案 repo，查根目錄 meta.json 的 \"project\" 欄位（小寫，JSON 格式）。例：sureway").
					Validate(validateSegment("project 名稱")).
					Value(&projectName),
				huh.NewInput().
					Title("dev 名稱（namespace 的頭段，也是 SA 名稱 agent-{dev} 的成分）").
					Description("同一個 agent 專案 repo 根目錄，查 .env.task 的 DEV_NAME 欄位（這份檔案通常不進版控，每個 dev 自己一份，沒有的話跟其他人要或自己建立）。例：ryan").
					Validate(validateSegment("dev 名稱")).
					Value(&devName),
			),
		)
		if err := form.Run(); err != nil {
			fmt.Fprintf(os.Stderr, "表單已取消或發生錯誤：%v\n", err)
			os.Exit(1)
		}
		// 合計長度的檢查只能在兩題都有值之後做（見檔案開頭的說明）。
		// 54 = 63（k8s namespace 名稱上限）- len("-service") - 1。
		if len(devName)+len(projectName) > 54 {
			fmt.Fprintf(os.Stderr, "錯誤：dev + project 合計 %d 字元，超過 54——{dev}-{project}-service 會超出 k8s namespace 的 63 字元上限，請重填\n", len(devName)+len(projectName))
			continue
		}
		break
	}

	payload, err := json.Marshal(map[string]string{
		"project_name": projectName,
		"dev_name":     devName,
	})
	if err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：組不出答案 JSON：%v\n", err)
		os.Exit(1)
	}

	cmd := exec.Command(nextScript)
	cmd.Stdin = strings.NewReader(string(payload))
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：%s 執行失敗：%v\n", nextScript, err)
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			os.Exit(exitErr.ExitCode())
		}
		os.Exit(1)
	}
}
