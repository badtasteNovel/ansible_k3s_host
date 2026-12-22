#!/bin/bash
set -euo pipefail

# 在 wg-cluster 現有的 .conf 裡現場新增一個 [Peer] 區段，立刻套用到正在
# 跑的 interface（不用重啟隧道、不影響既有連線），然後印出對應的 client
# 端設定給使用者直接複製貼上。
#
# 這是全新寫的機制，沒有實機跑過，用之前自己先核對一次輸出的內容。
#
# 這支是原生 Windows（或任何新 client）加入 wg-cluster 的正式路徑
# （2026-12-21 起）：在 VM 上跑 task wireguard:add 選 wg-cluster（等同直接
# 跑這支），把印出的 client 設定拿回控制台貼進 task ssh:join，就會裝進
# Windows 的 WireGuard/SSH（見 playbook/windows/join.yml）。跟舊的
# playbook/windows/add-peer.yml（已刪除）最大的差別：這支把新 peer 持久化
# 寫進 .conf，VM 重開機後 peer 還在，不用重新註冊——舊設計的 wg set 純
# run-time 註冊每次重開機就斷線。這是唯一的 peer 加入路徑：WSL2 沒有
# 自己的端點（2026-12-22 拆掉 build-time 的 wsl 身分＋connect.yml——
# mirrored networking 會把 Windows 的 WireGuard 介面鏡射進 WSL2，
# Windows 的隧道接上 WSL2 就直接能用）。
#
# 要以 root 身份執行（改 /etc/wireguard/ 底下的檔案、呼叫 wg syncconf）。

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 sudo 執行這支程式（例如：sudo ./add-peer.sh）" >&2
  exit 1
fi

# CONF_PATH 刻意不是 /etc/wireguard/cluster/wg-cluster.conf 這個絕對路徑，
# 是這支腳本自己所在目錄下的同名檔案——late_command 已經把
# /srv/network/cluster/wg-cluster.conf 建成指向 /etc/wireguard/cluster/
# wg-cluster.conf 的 symbolic link（見 preseed.cfg.j2 開頭的說明），讀寫
# 這個路徑等同直接讀寫真正的 .conf，不用在這裡重複硬寫一次 /etc/wireguard
# 的路徑。私鑰直接從這份 .conf 自己的 PrivateKey 行取（見下面
# server_public_key 那段）——不再引用獨立的 wg-cluster.key：那個檔案
# 從來沒有任何地方建過（Stage 2 只推 .conf、私鑰內嵌在 PrivateKey 行），
# basic 側的同款腳本實機撞過 cat: No such file or directory，這裡是
# 同一個 bug 一起修。
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_PATH="$SCRIPT_DIR/wg-cluster.conf"
LISTEN_PORT=51820

# 網段前綴從這份 .conf 自己的 Address 行（VM 自己的位址，固定是網段的
# .1/24）現場推導，不寫死——wg-cluster 的網段現在是 build 表單現場填的
# （10.0.0.0/8 內的任一 /24），這台 VM 用哪個網段，唯一的權威來源就是
# 這份 .conf 本身。（修掉一個既有 bug：原本寫死 SUBNET_PREFIX=10.105.0，
# 那是靶場的慣例網段，production 的 VM 上直接就是錯的。）
SUBNET_PREFIX=$(grep -oP '^Address *= *\K[0-9]+\.[0-9]+\.[0-9]+' "$CONF_PATH" || true)
if [ -z "$SUBNET_PREFIX" ]; then
  echo "錯誤：從 ${CONF_PATH} 的 Address 行解析不出網段前綴（格式應該像 Address = 10.106.0.1/24）" >&2
  exit 1
fi

# Endpoint 可以用第一個參數覆蓋，沒給的話自動偵測「連到公開 DNS 時，這台
# 主機會用哪個來源位址」當猜測值——這是這台主機自己對外看起來的位址，
# 不保證就是其他機器真正連得到的那個（同一個位址在 NAT 後面、對外部來說
# 可能完全不通），只是個合理的起點，印出來的結果務必自己核對一次，不要
# 不看就直接拿去用。
if [ "$#" -ge 1 ]; then
  endpoint_ip="$1"
else
  endpoint_ip=$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'src \K[0-9.]+' || true)
  if [ -z "$endpoint_ip" ]; then
    echo "錯誤：自動偵測 Endpoint IP 失敗，請明確帶參數：add-peer.sh <endpoint-ip>" >&2
    exit 1
  fi
  echo "沒有帶參數，自動偵測到的 Endpoint IP 是 ${endpoint_ip}——務必自己確認這是其他機器真正連得到的位址，不對的話重跑並帶上正確的 IP：add-peer.sh <endpoint-ip>" >&2
fi

# 從現有 .conf 裡所有 AllowedIPs = x.x.x.x/32 這種單一位址，抓出已經用掉
# 的最後一個八位元，取最大值 +1 當新 peer 的位址——.1 保留給 VM 自己
# （wg-cluster.conf 自己的 Address 那一行），所以起始值是 2，跟
# generate_one_peer_slot.yml 的邏輯一致（那支是另一套機制，各自獨立算，
# 兩套要是同時搶同一個 IP 理論上有機會衝突，但那套是 build 時集中生成、
# 這支是裝機後才會被人手動呼叫，實務上不會真的同時發生——如果真的在意，
# 呼叫前自己看一下 wg show 跟這份 .conf 有沒有已經用到想用的位址）。
last_octet=$(grep -oP "AllowedIPs = ${SUBNET_PREFIX}\.\K\d+(?=/32)" "$CONF_PATH" | sort -n | tail -1 || true)
if [ -z "$last_octet" ]; then
  next_octet=2
else
  next_octet=$((last_octet + 1))
fi
if [ "$next_octet" -gt 254 ]; then
  echo "錯誤：${SUBNET_PREFIX}.0/24 這個網段的位址已經用完（254 個 peer），沒辦法再加" >&2
  exit 1
fi
peer_address="${SUBNET_PREFIX}.${next_octet}"

peer_private_key=$(wg genkey)
peer_public_key=$(echo "$peer_private_key" | wg pubkey)
peer_preshared_key=$(wg genpsk)
# 私鑰從 .conf 自己的 PrivateKey 行取——跟上面 SUBNET_PREFIX 從 Address
# 行推導同一個哲學：這份 .conf 就是唯一權威來源。整支腳本已經是 root
# （開頭擋過了），不需要再 sudo。
server_private_key=$(grep -oP '^PrivateKey *= *\K\S+' "$CONF_PATH")
if [ -z "$server_private_key" ]; then
  echo "錯誤：從 ${CONF_PATH} 的 PrivateKey 行解析不出私鑰" >&2
  exit 1
fi
server_public_key=$(printf '%s' "$server_private_key" | wg pubkey)
peer_name="peer-$(date +%Y%m%d%H%M%S)"

# 直接把新的 [Peer] 區段 append 到真正的 .conf 檔案——這份 .conf 本身就是
# 唯一權威的來源，沒有另外維護一份「peer 清單」的中介檔案，重跑這支腳本
# 時上面抓最後一個 octet 的邏輯直接讀這份檔案，永遠跟現狀一致。
{
  echo ""
  echo "[Peer]"
  echo "# ${peer_name}"
  echo "PublicKey = ${peer_public_key}"
  echo "PresharedKey = ${peer_preshared_key}"
  echo "AllowedIPs = ${peer_address}/32"
} >>"$CONF_PATH"

# wg syncconf 把新設定套用到正在跑的 interface，不用 down/up 整條隧道
# （現有連線不會被中斷）——wg-quick strip 把 .conf 轉成 wg setconf 格式
# 吃得懂的樣子（去掉 wg-quick 自己才認得的 Address/PostUp 這類欄位）。
wg syncconf wg-cluster <(wg-quick strip "$CONF_PATH")

echo "已新增 ${peer_name}（${peer_address}），已經即時套用到 wg-cluster，不需要重啟隧道。" >&2
echo "" >&2
echo "=== 把下面這段貼到新 peer 自己的 wg-cluster.conf ===" >&2
# client 端的 AllowedIPs 只填 VM 自己的單一位址（/32），不是整個 /24 子網：
# AllowedIPs 決定的是「peer 會把哪些流量丟進這條隧道」，這個 peer 只需要
# 連到 VM 本身，不需要也不該把整個子網的流量都導過來（這個 mesh 裡目前
# peer 之間互相不通，只有「連到 VM」這一種用途）。
cat <<EOF
[Interface]
PrivateKey = ${peer_private_key}
Address = ${peer_address}/24

[Peer]
PublicKey = ${server_public_key}
PresharedKey = ${peer_preshared_key}
AllowedIPs = ${SUBNET_PREFIX}.1/32
Endpoint = ${endpoint_ip}:${LISTEN_PORT}
PersistentKeepalive = 25
EOF
