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
# stage 慣例一致；2026-12-28 再加 -ci/-cd 兩層，見 create-sa.yml 開頭）
# 需要兩個輸入，而且 pulse 這層也要建——單一 read 的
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
  echo "錯誤：沒有從 stdin 讀到完整的答案（project_name/dev_name）——這支腳本是 day2/apply-sa.sh 的內部呼叫，不要直接執行，請改跑 ~/k3s/day2/apply-sa.sh" >&2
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

# token 輪換（2026-12-30 使用者定案）：同名 SA 已存在（＝這個 dev 之前
# 發過長效 token）才問要不要輪換，答「輪換」＝playbook 把 SA 跟 token
# Secret 都刪掉重建（舊 token 立刻失效）——原本的輪換路徑是操作者自己
# 手打 kubectl delete secret 再重跑，是整個 day2 流程裡唯一掉出腳本外
# 的手動步驟，收進流程本身。
#
# 偵測跟詢問落在這支 shell、不在兩端的任一邊，都是淘汰過別的選項的：
# ① 不在 sa-form——表單只收答案、不碰叢集（kubeconfig 是 root 專屬，
# 使用者否決過一版表單 exec kubectl 的設計）；② 不在 create-sa.yml——
# 它跑在 EE 容器內，ansible-navigator.yml 的 --interactive=false 刻意
# 切斷了容器 stdin（修過真 bug，見該檔案的說明），vars_prompt/pause
# 在那裡拿不到操作者輸入；repo 裡會互動的 playbook 全是非 EE 直跑的
# 那幾支。這支本來就是 root、上面就在用同一份 kubeconfig 做前提檢查，
# 偵測是同款再一行。真正的刪除/重建仍全在 playbook 用 kubernetes.core
# 做，這裡只產生 rotate_token 這個答案。
#
# read 走 /dev/tty：這支的 stdin 是 sa-form 餵答案 JSON 的 pipe（上面
# 已讀完），不是終端機。沒有 TTY（例如被背景呼叫）會直接失敗——跟
# task ssh:join 那幾支「no TTY → fails, expected」同一個立場。
ROTATE_TOKEN=false
if kubectl --kubeconfig=/etc/rancher/k3s/k3s.yaml get serviceaccount "agent-${DEV_NAME}" -n default --request-timeout=3s >/dev/null 2>&1; then
  printf 'agent-%s 的 SA 已存在（長效 token 之前發過）。要輪換嗎？\n  沿用（預設）：重跑只會重印出同一把 token（遺失重印的正常路徑）。\n  輪換：SA 與 token Secret 刪掉重建，舊 token 立刻失效，agent 那台要拿新 kubeconfig 重跑 join.sh。\n輪換？ [y/N] ' > /dev/tty
  read -r rotate_answer < /dev/tty
  case "$rotate_answer" in
    [Yy]|[Yy][Ee][Ss]) ROTATE_TOKEN=true ;;
  esac
fi

if [ ! -f "$K3S_DAY2_CREATE_SA_PLAYBOOK" ]; then
  echo "錯誤：找不到 $K3S_DAY2_CREATE_SA_PLAYBOOK" >&2
  exit 1
fi

ROTATE_MSG=""
if [ "$ROTATE_TOKEN" = "true" ]; then
  ROTATE_MSG="＋輪換 token（舊的會立刻失效）"
fi
echo "==> 建立/補齊 agent-${DEV_NAME} 的 SA/namespace（${DEV_NAME}-${PROJECT_NAME}-web/-service/-pulse/-ci/-cd）/RBAC/憑證配套${ROTATE_MSG}（ansible-navigator run create-sa.yml）..." >&2
# --senv ANSIBLE_CALLBACK_RESULT_FORMAT=yaml：create-sa.yml 最後用 debug
# 印整份多行 kubeconfig 給操作者抄走，而 ansible-core 內建的 default
# stdout callback 預設把多行字串當 JSON dump、換行印成字面上的 "\n"——
# 跟 task ssh:add 印私鑰時踩到的是同一個 bug（修法與完整考證見
# home/scripts/ssh.yaml 的 ANSIBLE_CALLBACK_RESULT_FORMAT 註解）。差別
# 是那邊是 VM 上直接跑 ansible-playbook、env: 就能生效，這支走
# run_navigator → EE 容器，env var 要靠 navigator 自己的 --senv 才會
# 傳進容器裡的 ansible-playbook。跟 ssh.yaml 同一個取捨：只 scope 在
# 這支會印多行輸出的呼叫上，不動 ansible-navigator.yml 全域設定。
# 代價也相同：YAML block scalar 讓 kubeconfig 每一行帶同一個固定縮排
# ——YAML 的縮排是相對的，整份文件統一縮排仍是合法 kubeconfig，agent
# 側 join.sh 原樣收下即可用（要去縮排也是在它那端做，比照 ssh:join）。
run_navigator "$K3S_DAY2_CREATE_SA_PLAYBOOK" \
  --senv ANSIBLE_CALLBACK_RESULT_FORMAT=yaml \
  --extra-vars "dev_name=${DEV_NAME}" \
  --extra-vars "project_name=${PROJECT_NAME}" \
  --extra-vars "rotate_token=${ROTATE_TOKEN}"
