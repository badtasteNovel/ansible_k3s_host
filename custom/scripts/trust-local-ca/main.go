// trust-local-ca——取代原本分開寫的 trust-local-ca.sh/trust-local-ca.bat
// 兩份邏輯幾乎一樣的腳本：同一份 Go 原始碼，控制節點（debian.yml）用
// GOOS=linux/GOOS=windows 各自交叉編譯成一份靜態執行檔，一起放進
// CA 下載頁（srv/caddy/static/，見 srv/caddy/sites.d/ca-download.caddy.j2），
// 讓操作者自己的機器（不是這台 VM）下載執行，信任這台 VM 的 caddy-proxy
// 本地自簽 CA。
//
// 跟舊版腳本的關鍵差異：舊版是「下載頁的 JS 現場把憑證內容文字替換進
// 腳本本體」（@@CA_PEM@@ 佔位符）——這招對純文字腳本有效，對編譯過的
// 執行檔不安全（PEM 長度不固定，直接改二進位內容會破壞檔案結構，PE/ELF
// 都有依賴精確位移的內部結構）。這支改成「執行時自己發 HTTPS 請求去抓
// /ca.crt」，故意不驗證對方的 TLS 憑證（這個時間點使用者的系統本來就還
// 不信任這張 CA，驗證了也沒意義，蛋生雞）——真正的信任建立靠下面顯示
// 指紋、人工比對這一步，跟舊版的信任模型一致，不是退化。
//
// 只編 linux/windows 兩份（不含 darwin）——這個專案的操作端本來就只有
// WSL2（Linux）跟原生 Windows 兩種，見 CLAUDE.md WireGuard 那段「WSL2
// 和原生 Windows 是兩套獨立身分」的說明，從來沒有 macOS 控制端這個角色。
//
// 用法：trust-local-ca <CA 下載頁的 hostname>（就是瀏覽器網址列上那個
// 名字，不用加 https://、不用加埠號）；沒帶參數會互動問。
package main

import (
	"bufio"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

func main() {
	hostname := ""
	if len(os.Args) >= 2 {
		hostname = strings.TrimSpace(os.Args[1])
	}
	if hostname == "" {
		hostname = prompt("請輸入 CA 下載頁的 hostname（瀏覽器網址列上那個名字，不用加 https://）：")
	}
	if hostname == "" {
		fmt.Fprintln(os.Stderr, "錯誤：沒有輸入 hostname，不會做任何變更")
		os.Exit(1)
	}

	certDER, certPEM, err := fetchCA(hostname)
	if err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：抓取 %s 的 CA 失敗：%v\n", hostname, err)
		os.Exit(1)
	}

	cert, err := x509.ParseCertificate(certDER)
	if err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：%s 回傳的內容不是有效憑證：%v\n", hostname, err)
		os.Exit(1)
	}

	fingerprint := sha256.Sum256(certDER)
	fmt.Println("============================================================")
	fmt.Println(" 即將安裝的憑證")
	fmt.Printf("   Subject : %s\n", cert.Subject)
	fmt.Println()
	fmt.Println(" SHA-256 指紋：")
	fmt.Println()
	fmt.Printf("   %s\n", formatFingerprint(fingerprint[:]))
	fmt.Println()
	fmt.Println(" 這張憑證理論上應該跟那台 VM 自己磁碟上的根憑證一致——不放心的話，")
	fmt.Println(" 自己 SSH 進那台 VM 跑下面這行，逐字比對兩邊的指紋：")
	fmt.Println("   sudo openssl x509 -in /srv/caddy/data/pki/authorities/local/root.crt -noout -fingerprint -sha256")
	fmt.Println(" 不一致請勿繼續 —— 可能是中間人竄改了下載內容。")
	fmt.Println("============================================================")
	fmt.Println()

	if answer := prompt("指紋核對過了嗎？(y/N): "); !isYes(answer) {
		fmt.Println("已中止，未安裝任何東西。")
		os.Exit(1)
	}

	// 短指紋（指紋前 6 bytes，12 個十六進位字元）當這張 CA 在本機的識別
	// 字——不能每台 VM 都叫同一個固定名字，操作者同時信任好幾台 VM 的
	// CA 時，Linux 那條安裝路徑（固定檔名 /usr/local/share/ca-certificates/
	// *.crt）第二台會直接覆寫第一台，update-ca-certificates 跑完第一台
	// 的 CA 就悄悄失去信任——用憑證自己的指紋當後綴，不同 CA 天生不同
	// 指紋、不會互撞；同一台 VM 重跑這支工具又會算出同一段指紋、同一個
	// 檔名，直接覆寫更新自己那份，不會每跑一次就多出一個檔案（這一點比
	// 隨機 UUID 好：隨機值每次都不一樣，永遠不會跟自己撞名，形同每次都
	// 新增一個檔案，從來不會觸發「檔名重複」這個條件，垃圾只會一直累積，
	// 不會被清掉——而用指紋不需要額外寫撞名重試的邏輯，SHA-256 本身就
	// 已經保證不同 CA 不會算出同一段指紋）。
	fpShort := fmt.Sprintf("%x", fingerprint[:6])

	if err := install(certPEM, fpShort); err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：安裝憑證失敗：%v\n", err)
		os.Exit(1)
	}
	fmt.Println("完成。請完整重啟瀏覽器讓憑證生效。")
}

// fetchCA 向 CA 下載頁本身要這張 CA（跟頁面上「下載 ca.crt」用的是同一個
// 端點）。InsecureSkipVerify 是故意的，見檔案開頭的完整說明。
func fetchCA(hostname string) (der []byte, pemBytes []byte, err error) {
	client := &http.Client{
		Timeout: 15 * time.Second,
		Transport: &http.Transport{
			//nolint:gosec // 信任建立靠下面顯示指紋、人工比對，不是靠這裡的 TLS 驗證——見檔案開頭說明
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true},
		},
	}
	url := "https://" + hostname + "/ca.crt"
	resp, err := client.Get(url)
	if err != nil {
		return nil, nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, nil, fmt.Errorf("%s 回應 %s", url, resp.Status)
	}
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, nil, err
	}
	block, _ := pem.Decode(body)
	if block == nil {
		return nil, nil, fmt.Errorf("內容不是有效的 PEM 憑證")
	}
	return block.Bytes, body, nil
}

func formatFingerprint(b []byte) string {
	parts := make([]string, len(b))
	for i, c := range b {
		parts[i] = fmt.Sprintf("%02X", c)
	}
	return strings.Join(parts, ":")
}

func prompt(question string) string {
	fmt.Print(question)
	reader := bufio.NewReader(os.Stdin)
	line, _ := reader.ReadString('\n')
	return strings.TrimSpace(line)
}

func isYes(s string) bool {
	s = strings.ToLower(strings.TrimSpace(s))
	return s == "y" || s == "yes"
}

func install(certPEM []byte, fpShort string) error {
	if runtime.GOOS == "windows" {
		// Windows 的憑證存放區本來就是用憑證自己的 thumbprint 當身份
		// （不是檔名），兩台 VM 的 CA 可以同時存在、互不覆蓋——不需要
		// fpShort，見 installLinux 開頭的完整說明，問題只存在於 Linux
		// 那條固定檔名的安裝路徑。
		return installWindows(certPEM)
	}
	return installLinux(certPEM, fpShort)
}

func writeTempCert(certPEM []byte) (string, error) {
	f, err := os.CreateTemp("", "caddy-local-ca-*.crt")
	if err != nil {
		return "", err
	}
	defer f.Close()
	if _, err := f.Write(certPEM); err != nil {
		return "", err
	}
	return f.Name(), nil
}

// installLinux 跟舊版 trust-local-ca.sh 的 Linux 分支同一套邏輯：系統
// 信任庫（Debian 系/RHEL 系兩種路徑都試）+ Chrome/Chromium 自己的 NSS
// 庫（系統信任庫碰不到，盡力而為、失敗不中止）。檔名/NSS nickname 都帶
// fpShort 後綴——操作者可能連好幾台各自有獨立 CA 的 VM，固定檔名/固定
// nickname 會讓後裝的那台覆寫掉先裝的那台（見呼叫端 main() 的完整說明）。
func installLinux(certPEM []byte, fpShort string) error {
	tmp, err := writeTempCert(certPEM)
	if err != nil {
		return err
	}
	defer os.Remove(tmp)

	destName := fmt.Sprintf("caddy-local-ca-%s.crt", fpShort)
	dest := "/usr/local/share/ca-certificates/" + destName
	updateCmd := "update-ca-certificates"
	if _, err := os.Stat("/usr/local/share/ca-certificates"); err != nil {
		if _, err2 := os.Stat("/etc/pki/ca-trust/source/anchors"); err2 == nil {
			dest = "/etc/pki/ca-trust/source/anchors/" + destName
			updateCmd = "update-ca-trust"
		} else {
			return fmt.Errorf("認不出這個發行版的系統信任庫")
		}
	}

	if err := runVisible("sudo", "cp", tmp, dest); err != nil {
		return err
	}
	if err := runVisible("sudo", updateCmd); err != nil {
		return err
	}

	home, _ := os.UserHomeDir()
	nssdb := filepath.Join(home, ".pki", "nssdb")
	if _, err := os.Stat(nssdb); err == nil {
		if _, lookErr := exec.LookPath("certutil"); lookErr == nil {
			nickname := fmt.Sprintf("Caddy local CA (%s)", fpShort)
			if err := runVisible("certutil", "-d", "sql:"+nssdb, "-A", "-t", "C,,", "-n", nickname, "-i", tmp); err == nil {
				fmt.Println("已裝進 ~/.pki/nssdb（Chrome/Chromium）")
			}
		} else {
			fmt.Println("提醒：Chrome/Chromium 需安裝 libnss3-tools（certutil）後另裝")
		}
	}
	fmt.Println("提醒：Firefox 需 security.enterprise_roots.enabled=true")
	return nil
}

// installWindows 先直接呼叫 certutil；沒有系統管理員權限的話 certutil
// 本身會失敗，這裡才用 PowerShell 的 Start-Process -Verb RunAs 重新用
// 提升權限跑同一條 certutil 指令——跟舊版 trust-local-ca.bat 開頭用
// net session 偵測、Start-Process -Verb RunAs 重新執行整支 .bat 同一個
// 道理，差別是這裡只需要重新提權那一條指令本身，不用重跑前面抓憑證/問
// 指紋這些不需要權限的步驟。
func installWindows(certPEM []byte) error {
	tmp, err := writeTempCert(certPEM)
	if err != nil {
		return err
	}
	defer os.Remove(tmp)

	if err := runVisible("certutil", "-addstore", "-f", "Root", tmp); err != nil {
		fmt.Println("直接安裝失敗（通常是權限不足），改用系統管理員權限重試...")
		return elevateAndRetryCertutil(tmp)
	}
	return nil
}

func elevateAndRetryCertutil(certFile string) error {
	psCmd := fmt.Sprintf(`Start-Process -FilePath certutil -ArgumentList '-addstore -f Root "%s"' -Verb RunAs -Wait`, certFile)
	cmd := exec.Command("powershell", "-NoProfile", "-Command", psCmd)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	return cmd.Run()
}

func runVisible(name string, args ...string) error {
	fmt.Printf("$ %s %s\n", name, strings.Join(args, " "))
	cmd := exec.Command(name, args...)
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	return cmd.Run()
}
