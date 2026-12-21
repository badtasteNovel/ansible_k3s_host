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
- 金鑰：`custom/generated/keys/ssh/charlie_ed25519`（正式/stage VM 共用這一把，
  跟靶場那份獨立的 `custom/range/generated/keys/ssh/charlie_ed25519` 不是同一把，
  不要混用）
- port 固定 `52222`
- **持久化 `known_hosts`**（`custom/generated/keys/known-hosts/known_hosts`，
  跟靶場那種每次重開機就換 host key、不留 known_hosts 的拋棄式做法不同）——
  查不到這台 VM 的紀錄代表還沒跑過 `task ssh:connect` 把隧道接通，應該直接失敗，
  不要自己 accept-new 繞過去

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

- 先確認已經跑過 `task ssh:connect` 把這台 VM 的位址記進
  `custom/generated/keys/known-hosts/known_hosts`——腳本會檢查這件事，查不到
  會直接報錯並提示跑 `task ssh:connect`，不要自己改用 `StrictHostKeyChecking=accept-new`
  繞過去。
- 如果使用者最近才多 build 一台新的 VM，記得 `task ssh:connect`（底層的
  `connect.yml`）是用 `ansible.builtin.lineinfile` 逐行更新 `known_hosts`（不是
  整份覆寫），所以多台 VM 的紀錄可以共存——如果發現某台連不上，通常是那台
  自己還沒跑過 `task ssh:connect`，不是被別台蓋掉。
- 不要假設網段是 `10.106.0.0/24`（那只是 production 的*預設值*，表單可以改）——
  腳本自己會從 `<vm_name>_wireguard_cluster_subnet` 現場算，不要在這裡硬編碼
  任何網段。

## 找不到金鑰/VM 時

如果 `custom/generated/keys/ssh/charlie_ed25519` 不存在，代表還沒跑過
`task build:debian`（金鑰是 build 時產生的）；如果 `custom/generated/iso/` 底下沒有
任何子資料夾，代表還沒跑過 `task build:debian`——都不要自己生一把新的金鑰、
改用別的身分，或自己動手建 VM，照腳本印出的錯誤訊息，請使用者先跑對應的
task。

## Additional Resources

- `scripts/connect.sh`——實際連線用的腳本，用法見上面「用法」那一節。
