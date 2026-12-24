#!/bin/bash
set -euo pipefail

# 裝 k3s——跟 apply.sh 那條 bootstrap-services 鏈完全獨立，不是其中一個
# day-1 服務（apply.sh 從頭到尾沒有呼叫過這支，也沒有任何地方引用它），
# 單獨由操作者手動執行。冪等判斷故意不是跟其他服務一樣看
# $K3S_PLAYBOOK 存不存在（那是「裝過一次就自刪、靠檔案消失當標記」），
# 是直接問 kubectl：k3s 這種「要不要重新 reconcile」的服務，拿 k3s API
# 本身是不是已經活著當 ground truth，比一個一次性檔案標記更準。
#
# 原本叫 k3s-install.sh，2026-12-16 改名成 install.sh、跟隔壁的 1.sh
# 一起收進 day0/ 這個子資料夾——這支裝的 k3s 本體 + network 層
# （Cilium/node-local-dns）跟 1.sh 裝的 basic 層都是叢集自己的基礎
# 設施，跟 day1.yaml.gotmpl 開頭那段 day0（基礎設施）/day1（給 app 用
# 的服務）的比喻呼應，見該檔案的完整說明；跟 VM 建置那邊的 day0/day1
# （Two-stage build）是同一個比喻，但完全是另一條獨立的分層，不要混成
# 同一件事。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 root 執行這支程式" >&2
  exit 1
fi

if kubectl get nodes --request-timeout=250ms >/dev/null 2>&1; then
  echo "✅ K3s 已經在運行中，跳過安裝程序。"
  exit 0
fi

if [ ! -f "$K3S_PLAYBOOK" ]; then
  echo "錯誤：找不到 $K3S_PLAYBOOK" >&2
  exit 1
fi

echo "==> 開始安裝 k3s（ansible-navigator run day0/install.yml）..." >&2
# wireguard_cluster_vm_address/wireguard_cluster_peer_subnet/is_basic_host
# 不用在這裡額外傳——run_navigator() 現在對每一支 playbook 都會自動帶，
# 見 config.sh 裡 wg_gateway_ip()/wg_cluster_peer_subnet()/
# is_basic_host_live() 自己的完整說明。
#
# CLUSTER_TOKEN 不是 .env/runtime.env 裡的值——跟 harbor/local-ci-pusher、
# dex/argo-workflow 這些機密同一個模式，day0/install.yml 自己用
# /srv/scripts/openbao/k3s/generate-token.sh 跟 OpenBao 要（第一次
# 呼叫現場生成、寫進 OpenBao 的 KV；之後重跑一律讀回同一個值），不需要
# 在建置階段先決定好、也不需要操作者手動 export，見該檔案開頭的說明。
run_navigator "$K3S_PLAYBOOK"
