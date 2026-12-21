#!/usr/bin/env bash
# source 用，不是拿來執行的獨立腳本——把 task ssh:connect、task ssh:join、
# task ssh、task remote:sync 這些地方原本各自重複一份、逐字相同的
# 邏輯（掃某個 custom/.../generated/iso/ 底下已經 build 過的 VM、
# gum choose 選一台、從該 VM 自己的 <vm_name>_wireguard_cluster_subnet
# 檔案算出它在 wg-cluster 網段裡的位址——固定是網段的 .1）抽成這一支，
# 大家都用同一份，改一次全部跟著改。
#
# 用法（呼叫端必須已經 set -euo pipefail，而且是在同一個 shell 裡
# source，不能在 subshell/command substitution 裡呼叫，否則底下賦的值
# 回不到呼叫端）：
#   source "$(pwd)/custom/scripts/tasks/select-vm.sh"
#   select_vm_wg_address "custom/generated/iso" "custom/generated/keys" \
#     "要接通哪一台 VM 的隧道？" "task build:debian"
#   echo "選到 $vm_name，位址 $vm_wg_address"
#
# 結果直接放進呼叫端本來就看得到的 vm_name / vm_wg_address 兩個變數
# （函式裡故意不用 local 宣告這兩個，讓賦值穿透出去），不是用 echo
# 印出來、再讓呼叫端解析字串——這個專案裡沒有「parse 某段輸出塞回變數」
# 這種模式，不要在這裡另外發明一個。

select_vm_wg_address() {
  local iso_dir="$1"
  local keys_dir="$2"
  local gum_header="$3"
  local build_hint="$4"

  local vm_names
  vm_names=$(find "$iso_dir" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; 2>/dev/null || true)
  if [ -z "$vm_names" ]; then
    echo "錯誤：${iso_dir}/ 底下沒有任何已經 build 過的 VM，請先跑 ${build_hint}" >&2
    return 1
  fi

  vm_name=$(echo "$vm_names" | gum choose --header "$gum_header")
  if [ -z "$vm_name" ]; then
    echo "錯誤：沒有選擇 VM" >&2
    return 1
  fi

  local cluster_subnet_file="${keys_dir}/wireguard-keys/${vm_name}_wireguard_cluster_subnet"
  if [ ! -f "$cluster_subnet_file" ]; then
    echo "錯誤：找不到 ${cluster_subnet_file}——這台 VM 可能是網段改成表單填寫之前的舊版 build 產的，請重跑一次 ${build_hint}（金鑰都有 creates: 保護，不會換掉既有身分），或自己手動補這個檔案（內容一行，例如 10.106.0.0/24）" >&2
    return 1
  fi

  local cluster_prefix
  cluster_prefix=$(cut -d/ -f1 "$cluster_subnet_file" | cut -d. -f1-3)
  vm_wg_address="${cluster_prefix}.1"
}
