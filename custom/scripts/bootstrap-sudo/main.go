package main

import (
	"fmt"
	"os"
	"os/exec"
	"strings"

	"github.com/charmbracelet/huh"
)

const targetUser = "charlie"

// 救援用的一次性腳本：平常 charlie 完全沒有密碼（只能用 SSH 金鑰登入），這是
// 刻意的設計；但如果 WireGuard 或 SSH 本身掛了，連 ESXi console 都進不去，因為
// console 登入需要密碼，而 charlie 跟 root 都沒有密碼。這支程式讓使用者在還能
// SSH 進去的時候，自己決定要不要開這條退路：互動問一個密碼、把 charlie 加進
// sudo group、設好密碼，然後自己刪除自己——避免留著一支「隨便一個碰到這台機器
// 的人都能直接加密碼、拿 sudo」的程式在機器上。
//
// 設完密碼後，會把 /etc/sudoers.d/charlie 那個 NOPASSWD:ALL 規則刪掉，另外
// 新建一個獨立的 /etc/sudoers.d/k3s，只放行幾個唯讀的 kubectl 子指令
// （get/describe/logs/top）繼續不用密碼，其餘全部改回要密碼。NOPASSWD:ALL
// 原本存在是因為 charlie 一開始沒有密碼，sudo 要密碼的話根本沒東西可以
// 輸入；現在既然已經有密碼了，這麼寬的例外就不該留著——範圍本來就比前面
// 剛加的 sudo group 規則更寬，不會被蓋掉，不刪的話等於白設了這組密碼，
// 認證成功到拿到 root 之間還是沒有第二層關卡。2026-12-15 使用者定案留這
// 幾條例外：k3s 的 kubeconfig 是 root:root 0600（故意不比照舊設計複製一份
// 給 charlie，見 day0/install.yml 自己的說明），day-2 之後每次只是想看一下
// 叢集狀態也要輸入密碼太麻煩，這幾個固定、唯讀的指令留著不用密碼可以接受
// ——不是把整個 kubectl 或 /usr/local/bin/kubectl * 都放行。
func main() {
	if os.Geteuid() != 0 {
		fmt.Fprintln(os.Stderr, "錯誤：請用 sudo 執行這支程式（例如：sudo ~/bootstrap-sudo）")
		os.Exit(1)
	}

	var password string
	var confirm string

	form := huh.NewForm(
		huh.NewGroup(
			huh.NewNote().
				Title("幫 " + targetUser + " 開一條救援退路").
				Description(targetUser + " 平常只能用 SSH 金鑰登入、沒有密碼。這裡幫它設一個密碼、加進 sudo group，\n這樣 WireGuard／SSH 掛掉的時候，還能從 ESXi 的 VM console 直接登入救援。"),
			huh.NewInput().
				Title("設定密碼").
				EchoMode(huh.EchoModePassword).
				Value(&password).
				Validate(func(s string) error {
					if len(s) < 8 {
						return fmt.Errorf("密碼至少要 8 個字元")
					}
					return nil
				}),
			huh.NewInput().
				Title("再輸入一次確認").
				EchoMode(huh.EchoModePassword).
				Value(&confirm),
		),
	)

	if err := form.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "表單已取消或發生錯誤：%v\n", err)
		os.Exit(1)
	}

	if password != confirm {
		fmt.Fprintln(os.Stderr, "錯誤：兩次輸入的密碼不一樣，沒有做任何變更")
		os.Exit(1)
	}

	if err := runCommand("usermod", "-aG", "sudo", targetUser); err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：把 %s 加進 sudo group 失敗：%v\n", targetUser, err)
		os.Exit(1)
	}

	if err := setPassword(targetUser, password); err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：設定密碼失敗：%v\n", err)
		os.Exit(1)
	}

	if err := replaceNopasswdWithKubectlReadonly(targetUser); err != nil {
		fmt.Fprintf(os.Stderr, "警告：處理 sudoers 失敗，sudo 目前可能還是不用密碼，請自己手動處理：%v\n", err)
	}

	fmt.Printf("%s 已經加進 sudo group、也設好密碼了，sudo 現在改成要密碼（kubectl 幾個常用的唯讀\n", targetUser)
	fmt.Println("指令還留著不用密碼）。WireGuard／SSH 都連不上的時候，可以直接從 ESXi 的 VM console 登入救援。")

	selfDelete()
}

func runCommand(name string, args ...string) error {
	cmd := exec.Command(name, args...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("%v: %s", err, strings.TrimSpace(string(out)))
	}
	return nil
}

func setPassword(user, password string) error {
	cmd := exec.Command("chpasswd")
	cmd.Stdin = strings.NewReader(user + ":" + password + "\n")
	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("%v: %s", err, strings.TrimSpace(string(out)))
	}
	return nil
}

// 刪掉 preseed 裝機時寫的 /etc/sudoers.d/<user>（NOPASSWD:ALL）整個檔案
// ——那個檔案存在的唯一理由是 charlie 一開始沒有密碼，現在密碼已經設好
// 了，這個例外就沒有存在的必要。這個檔案是 late_command 自己唯一寫過的
// 東西，裝機之後預期不會有人手動加過其他規則進去，所以直接整檔刪掉，不
// 逐行比對/改寫。
//
// 另外新建一個獨立的 /etc/sudoers.d/k3s，放幾條唯讀的 kubectl 子指令
// 不用密碼——day-2 之後 charlie 的 sudo 全部要密碼，但光是看叢集狀態
// 也要輸入密碼太麻煩，2026-12-15 使用者定案留這幾條例外。kubectl 是
// /usr/local/bin/kubectl（k3s 自己裝的 symlink，見 day0/install.yml
// 「prefer-bundled-bin」的說明）；sudoers 比對的是打出來、經過 PATH
// 解析後的這個絕對路徑本身，不會追蹤它實際指到哪個檔案。寫完用
// visudo -cf 驗證一次——這個目錄下任何一個檔案格式錯了會讓系統上所有
// sudo 呼叫都壞掉，不是只有 charlie 自己受影響。
func removeNopasswdOverride(user string) error {
	path := "/etc/sudoers.d/" + user
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
		return err
	}
	return nil
}

func replaceNopasswdWithKubectlReadonly(user string) error {
	if err := removeNopasswdOverride(user); err != nil {
		return fmt.Errorf("刪除原本的 NOPASSWD:ALL 失敗：%w", err)
	}

	const k3sSudoersPath = "/etc/sudoers.d/k3s"
	content := fmt.Sprintf(
		"%s ALL=(root) NOPASSWD: /usr/local/bin/kubectl get *, /usr/local/bin/kubectl describe *, /usr/local/bin/kubectl logs *, /usr/local/bin/kubectl top *\n",
		user,
	)
	if err := os.WriteFile(k3sSudoersPath, []byte(content), 0o440); err != nil {
		return fmt.Errorf("寫 %s 失敗：%w", k3sSudoersPath, err)
	}
	if err := os.Chmod(k3sSudoersPath, 0o440); err != nil {
		return fmt.Errorf("設定 %s 權限失敗：%w", k3sSudoersPath, err)
	}
	if err := runCommand("visudo", "-cf", k3sSudoersPath); err != nil {
		return fmt.Errorf("%s 沒通過 visudo 檢查：%w", k3sSudoersPath, err)
	}
	return nil
}

// 跑完就自刪——這是一次性救援腳本，不是常駐工具，留著只會變成一個不用密碼
// 就能直接幫任何人加密碼、加 sudo 的後門。在 Linux 上刪除自己正在執行的
// 檔案是安全的：inode 在程序結束前都還在，只是從目錄裡拿掉名字而已。
func selfDelete() {
	exe, err := os.Executable()
	if err != nil {
		fmt.Fprintf(os.Stderr, "警告：找不到自己的執行檔路徑，沒有自動刪除：%v\n", err)
		return
	}
	if err := os.Remove(exe); err != nil {
		fmt.Fprintf(os.Stderr, "警告：自我刪除失敗，手動刪掉 %s 比較安全：%v\n", exe, err)
	}
}
