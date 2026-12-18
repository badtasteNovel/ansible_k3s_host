#!/bin/bash
set -euo pipefail

# day2 create-sa 的內部邏輯本體——操作者不要直接跑這支，跑隔壁的
# apply-sa.sh（入口，先用 sa-form 問 project/dev 名稱，答案 JSON 餵進
# 這支的 stdin 再 exec 過來）——跟 day1/apply.sh + day1/day1.sh 的拆法
# 一字不差，連「從 stdin 讀答案 JSON（answers=$(cat)）」這一招也相同。
# 建什麼東西、為什麼（SA、三段式 namespace、RBAC、憑證配套、長效
# token）全在 playbook/day2/create-sa.yml 開頭的說明。
#
# 2026-12-18 從「自己用 read 問一個 dev_name」改成現在這樣：三段式
# namespace 命名（{dev}-{project}-web/-service/-pulse，跟參考專案的
# stage 慣例一致）需要兩個輸入，而且 pulse 這層也要建——單一 read 的
# 版本是命名公式還只有 {dev}-web/-service 兩段式時的產物。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 root 執行這支程式" >&2
  exit 1
fi

answers=$(cat)
PROJECT_NAME=$(jq -r '.project_name // empty' <<<"$answers")
DEV_NAME=$(jq -r '.dev_name // empty' <<<"$answers")
if [ -z "$PROJECT_NAME" ] || [ -z "$DEV_NAME" ]; then
  echo "錯誤：沒有從 stdin 讀到完整的答案（project_name/dev_name）——這支腳本是 day2/apply-sa.sh 的內部呼叫，不要直接執行，請改跑 ~/bootstrap/k3s/day2/apply-sa.sh" >&2
  exit 1
fi

# 表單已經驗過格式/長度，這裡再擋一次「有人繞過 apply-sa.sh 直接餵
# stdin」的路徑——跟 create-sa.yml 自己的 assert 是同一條規則的第二、
# 三道（debian.yml 對 wireguard_cluster_cidr 的同款分層防守）。
segment_re='^[a-z0-9]([a-z0-9-]*[a-z0-9])?$'
if ! [[ "$PROJECT_NAME" =~ $segment_re ]] || ! [[ "$DEV_NAME" =~ $segment_re ]]; then
  echo "錯誤：project/dev 名稱格式不合法（${segment_re}）" >&2
  exit 1
fi
if [ $(( ${#DEV_NAME} + ${#PROJECT_NAME} )) -gt 54 ]; then
  echo "錯誤：dev + project 合計超過 54 字元，{dev}-{project}-service 會超出 k8s namespace 的 63 字元上限" >&2
  exit 1
fi

# 前提：k3s 已經活著——跟 day1/day1.sh 同一個擋法（在 ansible-navigator
# 都還沒啟動之前就給出清楚的錯誤訊息；playbook 自己還會再檢查一次）。
if ! kubectl --kubeconfig=/etc/rancher/k3s/k3s.yaml get nodes --request-timeout=3s >/dev/null 2>&1; then
  echo "錯誤：k3s 還沒在運行——先跑 ~/bootstrap/k3s/day0/install.sh" >&2
  exit 1
fi

if [ ! -f "$K3S_DAY2_CREATE_SA_PLAYBOOK" ]; then
  echo "錯誤：找不到 $K3S_DAY2_CREATE_SA_PLAYBOOK" >&2
  exit 1
fi

echo "==> 建立/補齊 agent-${DEV_NAME} 的 SA/namespace（${DEV_NAME}-${PROJECT_NAME}-web/-service/-pulse）/RBAC/憑證配套（ansible-navigator run create-sa.yml）..." >&2
run_navigator "$K3S_DAY2_CREATE_SA_PLAYBOOK" \
  --extra-vars "dev_name=${DEV_NAME}" \
  --extra-vars "project_name=${PROJECT_NAME}"
