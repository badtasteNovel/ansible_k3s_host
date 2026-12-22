---
name: remote-connect
description: 當使用者要求連到正式/stage 的 debian-vm（走 WireGuard 的那台真實/ESXi VM，不是本機靶場 range VM）、或要求在那台 VM 上執行指令時使用這個 skill，例如「幫我連到正式環境的 VM」、「連一下 debian-vm 查看 xxx」、「在 production VM 上跑 systemctl status xxx」。這台 VM 是用 `task build:debian` 建出來、上傳到 ESXi hypervisor、手動 Register/Power On 的，連線位址走 WireGuard、由每台 VM 自己的網段檔推導（不是固定 IP），而且可能同時存在不只一台（多台正式/stage VM 平行測試），呼叫這個 skill 時如果有多台、需要用 --vm 指定是哪一台，不要用猜的。
---

# 連到正式/stage VM（debian-vm）

## 背景

**跟本機靶場 range VM 是完全不同的東西**（靶場連線走 127.0.0.1:52222 QEMU
hostfwd，看 `range-connect` skill）。這裡講的是 `task build:debian` 真的建出來、
scp 上傳到 ESXi hypervisor、手動 Register/Power On 的那台（或那幾台）VM——
見 `custom/scripts/tasks/go-task/build-vm.yaml`、`playbook/control-panel/debian/
debian.yml` 自己的說明。

連線走 WireGuard，不是 LAN DHCP IP：VM 的 sshd 只監聽 WireGuard 位址
（`preseed.cfg.j2` 的 `ssh.socket` 覆寫）。這個位址**不是全專案固定的常數**——
wg-cluster 的網段是每次 `task build:debian` 表單現場填的（`10.0.0.0/8` 內任一
`/24`），VM 自己的位址固定是那個網段的 `.1`，落地在
`custom/generated/keys/wireguard-keys/<vm_name>_wireguard_cluster_subnet`
這個每 VM 各自一份的檔案裡，要從這裡現場算出來，不要用記憶體裡的舊位址
或猜一個 `10.106.0.1` 之類的值。

**可能同時有不只一台**：使用者可能為了加速測試，一次 build 好幾台正式/stage
VM（`custom/generated/iso/` 底下每個 VM 一個子資料夾）。`task ssh:default`
給人類用時是 `gum choose` 現場選——agent 沒有互動 TTY，不能照搬，這個 skill
的腳本改成：只有一台就自動選定；兩台以上又沒指定 `--vm` 就直接列出清單中止，
不要自己猜一台連下去。

連線參數（跟 `task ssh:default` 完全一致，不是另一套）：
- 身分：`charlie`
- 金鑰：`$HOME/.ssh/<vm_name>_ed25519`（每台 VM 一把——VM 上 `task ssh:add`
  現場產生、操作者貼回控制台 `task ssh:join` 存的，不是 build 時生的）
- port 固定 `52222`
- host key 信任：`~/.ssh/known_hosts` 的 `@cert-authority` 行（`task create-ca`
  寫的——每台 VM 的 host key 在 build 時都被那把 CA 簽過，自動信任）；腳本用
  `StrictHostKeyChecking=yes`，CA 對不上就直接失敗，不要自己改 accept-new 繞過去

## 用法

```bash
.claude/skills/remote-connect/scripts/connect.sh [--vm <vm_name>] <遠端指令>
```

一定要帶遠端指令，不要省略——agent 的 Bash 工具是一次性呼叫，不是長駐的
互動 shell，省略指令會嘗試開一個真正的互動 session，在這個情境下只會卡住
等輸入。

只有一台 VM 時可以省略 `--vm`：

```bash
.claude/skills/remote-connect/scripts/connect.sh "systemctl status rclone-backup.service"
```

有不只一台時，先不帶 `--vm` 跑一次就會列出現有的 VM 名稱（來自
`custom/generated/iso/` 底下的子資料夾名稱），再用 `--vm` 指定：

```bash
.claude/skills/remote-connect/scripts/connect.sh --vm debian-vm-6f3cc2d6 "sudo journalctl -u openbao -n 50 --no-pager"
```

多個指令可以用 `&&`/`;` 串在同一個字串裡，一樣當成一個遠端指令傳遞。

## 連不上時

- 先確認 WireGuard 隧道是通的——唯一的端點在**原生 Windows**（VM 上
  `task wireguard:add` 產生、控制台 `task wireguard:join` 裝的那條；WSL2 經由
  mirrored networking 直接共用 Windows 的介面，自己沒有端點、也沒有
  `task ssh:connect` 這種東西了，2026-12-22 已刪）。Windows 的 WireGuard
  tunnel 沒 Activate、或沒有 handshake，WSL2 這邊就一定連不到。
- host key 被拒絕的話，確認跑過 `task create-ca`（`~/.ssh/known_hosts` 裡要有
  `@cert-authority *` 那行），不要自己改用 `StrictHostKeyChecking=accept-new`
  繞過去。
- 不要假設網段是 `10.106.0.0/24`（那只是 production 的*預設值*，表單可以改）——
  腳本自己會從 `<vm_name>_wireguard_cluster_subnet` 現場算，不要在這裡硬編碼
  任何網段。

## 找不到金鑰/VM 時

如果 `$HOME/.ssh/<vm_name>_ed25519` 不存在，代表還沒完成「VM 上 `task ssh:add`
產生金鑰 → 貼回控制台 `task ssh:join` 存檔」那兩步；如果 `custom/generated/iso/`
底下沒有任何子資料夾，代表還沒跑過 `task build:debian`——都不要自己生一把新的
金鑰、改用別的身分，或自己動手建 VM，照腳本印出的錯誤訊息，請使用者先跑對應的
task。

## Additional Resources

- `scripts/connect.sh`——實際連線用的腳本，用法見上面「用法」那一節。
