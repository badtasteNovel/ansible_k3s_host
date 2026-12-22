#!/bin/bash
set -euo pipefail

# 給 agent（不是互動式人類終端機）用的正式/stage VM 連線腳本——跟
# custom/scripts/tasks/go-task/ssh.yaml 的 ssh:default 用的是同一組連線
# 參數（charlie 身分、$HOME/.ssh/<vm_name>_ed25519——VM 上 task ssh:add
# 產生、控制台 task ssh:join 存的那把、port 52222、host key 信任走
# ~/.ssh/known_hosts 的 @cert-authority 行，task create-ca 寫的）。跟
# range-connect 的 connect.sh 不一樣的地方：task ssh:default 本來是用
# gum choose 讓人類現場選要連哪一台 VM——agent 沒有互動 TTY，不能照搬，
# 改成：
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

identity="$HOME/.ssh/${vm_name}_ed25519"
if [ ! -f "$identity" ]; then
  echo "錯誤：找不到 $identity——這把金鑰是 VM 上跑 task ssh:add 產生、再貼回控制台 task ssh:join 存的，請先完成那兩步" >&2
  exit 1
fi

# host key 信任走 ~/.ssh/known_hosts 的 @cert-authority 行（task
# create-ca 寫的）；StrictHostKeyChecking=yes + BatchMode：CA 對不上就
# 直接失敗，agent 的非互動呼叫不該默默 TOFU。隧道本身：Windows 的
# WireGuard client 接上後 mirrored networking 會把介面鏡射進 WSL2，
# 這裡直接連 WireGuard 位址即可（WSL2 沒有自己的 WireGuard 端點）。
exec ssh \
  -o StrictHostKeyChecking=yes \
  -o ConnectTimeout=10 \
  -o BatchMode=yes \
  -p 52222 \
  -i "$identity" \
  charlie@"$vm_wg_address" "$@"
