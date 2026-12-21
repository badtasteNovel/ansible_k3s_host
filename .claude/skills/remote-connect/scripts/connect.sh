#!/bin/bash
set -euo pipefail

# 給 agent（不是互動式人類終端機）用的正式/stage VM 連線腳本——跟
# custom/scripts/tasks/go-task/ssh.yaml 的 ssh:default 用的是同一組連線
# 參數（charlie 身分、custom/generated/keys/ssh/charlie_ed25519、port
# 52222、持久化 known_hosts）。跟 range-connect 的 connect.sh 不一樣的
# 地方：task ssh:default 本來是用 gum choose 讓人類現場選要連哪一台
# VM——agent 沒有互動 TTY，不能照搬，改成：
#   - 可能同時有好幾台正式/stage VM 在測（見 CLAUDE.md），只有一台時
#     自動選定；有兩台以上又沒指定 --vm 時，直接列出清單中止，不猜。
#   - 用 --vm <vm_name> 明確指定要連哪一台。
#
# 用法：connect.sh [--vm <vm_name>] <遠端指令...>
# ——帶遠端指令就非互動執行一次就回傳（agent 的 Bash 工具本來就是一次性
# 呼叫，不是長駐的互動 shell，所以這是預期的主要用法）；完全不帶遠端
# 指令的話會嘗試開一個真正的互動 session，只有人類自己在終端機裡用
# `! ` 前綴跑這支腳本時才有意義，agent 自己呼叫時不要省略指令。

vm_name=""
if [ "${1:-}" = "--vm" ]; then
  vm_name="${2:-}"
  if [ -z "$vm_name" ]; then
    echo "錯誤：--vm 後面要帶 VM 名稱" >&2
    exit 1
  fi
  shift 2
fi

iso_dir="custom/generated/iso"
keys_dir="custom/generated/keys"
known_hosts="${keys_dir}/known-hosts/known_hosts"
identity="${keys_dir}/ssh/charlie_ed25519"

if [ ! -f "$known_hosts" ] || [ ! -f "$identity" ]; then
  echo "錯誤：找不到 $known_hosts 或 $identity——金鑰是 task build:debian 產生的，known_hosts 是 task ssh:connect 接通隧道時寫的，請先跑過這兩個" >&2
  exit 1
fi

vm_names=$(find "$iso_dir" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; 2>/dev/null || true)
if [ -z "$vm_names" ]; then
  echo "錯誤：${iso_dir}/ 底下沒有任何已經 build 過的 VM，請先跑 task build:debian" >&2
  exit 1
fi

if [ -z "$vm_name" ]; then
  # 沒指定 --vm：剛好只有一台就直接用，兩台以上一定要使用者/呼叫端
  # 自己講清楚是哪一台——不要猜（猜錯會連到不該連的那台 VM 上下指令）。
  vm_count=$(echo "$vm_names" | wc -l)
  if [ "$vm_count" -eq 1 ]; then
    vm_name="$vm_names"
  else
    echo "錯誤：${iso_dir}/ 底下有不只一台 VM，要帶 --vm <vm_name> 指定連哪一台。現有的 VM：" >&2
    echo "$vm_names" >&2
    exit 1
  fi
elif ! grep -qxF "$vm_name" <<<"$vm_names"; then
  echo "錯誤：${iso_dir}/${vm_name} 不存在。現有的 VM：" >&2
  echo "$vm_names" >&2
  exit 1
fi

cluster_subnet_file="${keys_dir}/wireguard-keys/${vm_name}_wireguard_cluster_subnet"
if [ ! -f "$cluster_subnet_file" ]; then
  echo "錯誤：找不到 ${cluster_subnet_file}，請重跑一次 task build:debian（金鑰都有 creates: 保護，不會換掉既有身分）" >&2
  exit 1
fi
cluster_prefix=$(cut -d/ -f1 "$cluster_subnet_file" | cut -d. -f1-3)
vm_wg_address="${cluster_prefix}.1"

if ! grep -q "^\[${vm_wg_address}\]:52222 " "$known_hosts"; then
  echo "錯誤：$known_hosts 裡沒有 [${vm_wg_address}]:52222 這一行，這台 VM（${vm_name}）可能還沒跑過 task ssh:connect 接通隧道——請先跑 task ssh:connect" >&2
  exit 1
fi

exec ssh \
  -o UserKnownHostsFile="$known_hosts" \
  -o StrictHostKeyChecking=yes \
  -o ConnectTimeout=10 \
  -o BatchMode=yes \
  -p 52222 \
  -i "$identity" \
  charlie@"$vm_wg_address" "$@"
