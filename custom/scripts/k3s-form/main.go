package main

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/charmbracelet/huh"
)

// k3s-form：k3s 各層需要操作者填 hostname 時共用的互動表單，通用機制——
// 呼叫端帶「問完表單之後要接著執行哪支腳本」+「想問的服務名稱」（例如
// k3s-form day1.sh perses argo-workflow），每個服務問一題「<service> 的
// hostname」，預設值是「<service>.<tld>」（tld 只問一次，當作算預設值的
// 中間變數，不送進輸出的 JSON——下游只看得到已經算好的完整 hostname 字面
// 值，跟 bootstrap-services 問 harbor/forgejo hostname 同一套道理，見該
// 程式自己的說明）。每次執行都重新問一次,不記住上次答案——跟
// bootstrap-services 不一樣：那支是一次性表單（問完就自我刪除），這裡
// 呼叫端（day1/apply.sh 之類）是可以重跑的 k3s 層包裝腳本,沒有「上一輪
// 答案」這個概念可以沿用,使用者明確要求每次都問。
//
// 問完每一題，立刻呼叫 dns-apply.sh 把這個 hostname 寫進 VM 自己的
// /etc/hosts（不傳 prefer-basic——跟 forgejo_hostname 同一類，k3s 內部
// 服務一律走 wg-cluster），讓操作者在 VM 上就能直接用這個名字連線測試，
// 不用等到真的建完 Ingress 才手動補一筆——跟 bootstrap-services 問完
// hostname 馬上呼叫同一支腳本的理由一致，見該程式自己的說明。
//
// 答案怎麼交給下一支腳本：**不是**印到自己的 stdout 讓呼叫端用
// command substitution 接——huh 的互動表單本身也是畫面輸出，TUI 渲染
// 跟最終答案 JSON 搶同一個 stdout 會互相污染（command substitution 會
// 把 stdout 整個接成管線，不是真正的終端機，huh/bubbletea 在這種情況下
// 不保證還能正常互動渲染）。改成跟 bootstrap-services 呼叫 apply.sh
// 完全同一招：這支程式自己直接 exec 呼叫端指定的「下一支腳本」，把答案
// JSON 餵進它的 stdin（下一支腳本自己 `answers=$(cat)` 再用 jq 拆，見
// apply.sh 開頭讀 JSON 的寫法），這支程式的 stdout/stderr 全程原封不動
// 留給終端機,表單才能正常顯示。這支程式因此仍然不知道「下一支腳本」是
// 哪一層、要怎麼用這份 JSON 的語意——它只負責問、轉交，不負責解讀。
func main() {
	if os.Geteuid() != 0 {
		fmt.Fprintln(os.Stderr, "錯誤：請用 root 執行這支程式")
		os.Exit(1)
	}

	if len(os.Args) < 3 {
		fmt.Fprintln(os.Stderr, "用法：k3s-form <下一支要執行的腳本> <service1> [service2] ...")
		os.Exit(1)
	}
	nextScript := os.Args[1]
	services := os.Args[2:]

	if _, err := os.Stat(nextScript); err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：找不到 %s：%v\n", nextScript, err)
		os.Exit(1)
	}

	exe, err := os.Executable()
	if err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：找不到自己的執行檔路徑：%v\n", err)
		os.Exit(1)
	}
	// dns-apply.sh 跟這支程式不是平級——bootstrap-services 放在
	// ~/bootstrap/ 底下、dns-apply.sh 是它的鄰居；這支放在
	// ~/bootstrap/k3s/ 底下，要往上一層才找得到 dns-apply.sh，見
	// debian.yml 編譯/放置這支程式的 task 自己的說明。
	dnsApplyScript := filepath.Join(filepath.Dir(exe), "..", "dns-apply.sh")
	if _, err := os.Stat(dnsApplyScript); err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：找不到 %s（應該在這支程式所在資料夾的上一層）：%v\n", dnsApplyScript, err)
		os.Exit(1)
	}

	// 內部網域 TLD——每個服務 hostname 的預設值都是「服務名稱 + 這個
	// TLD」拼出來的，只問這一次，不是每個服務各自問一次。只影響預設值
	// 本身，使用者在每個服務自己的 hostname 表單裡還是可以整個改掉（不
	// 受限於這個 TLD）。
	tld := "internal"
	tldForm := huh.NewForm(
		huh.NewGroup(
			huh.NewInput().
				Title("內部網域 TLD（服務 hostname 的最後一段，例如 internal、local）").
				Description("只用來算下面每一題的預設值，不會單獨送出。已經帶入預設值，直接 Enter 接受就好，或自己改。").
				Value(&tld),
		),
	)
	if err := tldForm.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "表單已取消或發生錯誤：%v\n", err)
		os.Exit(1)
	}
	if strings.TrimSpace(tld) == "" {
		fmt.Fprintln(os.Stderr, "錯誤：沒有填 TLD，不會做任何變更")
		os.Exit(1)
	}

	result := map[string]string{}
	for _, service := range services {
		hostname := service + "." + tld
		hostnameForm := huh.NewForm(
			huh.NewGroup(
				huh.NewInput().
					Title(fmt.Sprintf("%s 要用的 hostname（給 k3s 內建 Traefik 的 Ingress 當 Host 用）", service)).
					Description("已經帶入預設值，直接 Enter 接受就好，或自己改。").
					Value(&hostname),
			),
		)
		if err := hostnameForm.Run(); err != nil {
			fmt.Fprintf(os.Stderr, "表單已取消或發生錯誤：%v\n", err)
			os.Exit(1)
		}
		if strings.TrimSpace(hostname) == "" {
			fmt.Fprintf(os.Stderr, "錯誤：沒有填 %s 的 hostname，不會做任何變更\n", service)
			os.Exit(1)
		}

		// 跟 forgejo_hostname 同一個理由、同一支腳本：這個名字不是真的
		// DNS record，VM 自己也要能解析它，操作者才能在 VM 上直接用這個
		// 名字連線測試。不傳 prefer-basic——這些都是這個 k3s cluster 自己
		// 的服務，一律走 wg-cluster，不是 Harbor 那種可能要接 wg-basic
		// 的情境。
		dnsApplyCmd := exec.Command(dnsApplyScript, hostname)
		dnsApplyCmd.Stdout = os.Stderr
		dnsApplyCmd.Stderr = os.Stderr
		if err := dnsApplyCmd.Run(); err != nil {
			fmt.Fprintf(os.Stderr, "錯誤：%s 執行失敗，不會做任何變更：%v\n", dnsApplyScript, err)
			os.Exit(1)
		}

		key := strings.ReplaceAll(service, "-", "_") + "_hostname"
		result[key] = hostname
	}

	payload, err := json.Marshal(result)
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
		if exitErr, ok := err.(*exec.ExitError); ok {
			os.Exit(exitErr.ExitCode())
		}
		os.Exit(1)
	}
}
