#!/bin/bash
set -euo pipefail

# day2 agent 退場的操作者入口（2026-12-30，跟 apply-sa.sh 對仗）——刪的
# 範圍刻意只有身份層：SA agent-{dev}＋長效 token Secret＋OpenBao 的
# secret/agent-{dev}/* 子樹（完整的「刪什麼/不刪什麼/為什麼」見
# playbook/day2/delete-sa.yml 開頭）。namespace/RBAC/RustFS bucket 都
# 不動——bucket 要清走 task rustfs:remove。
#
# 跟 apply-sa.sh 的差異：不需要 Go 表單——要問的不是自由輸入，而是
# 「從既有的裡面挑一個」，create-sa.yml 給 SA 上了 managed-by=create-sa
# 的 label 正是為了這裡能用 label selector 列出候選（不會把 default
# namespace 裡其他無關的 SA 列進來），gum choose（day0 既有工具）就夠。
# 互動放 shell 不放 playbook 的理由同 create-sa.sh 的 rotate_token：
# playbook 跑在 EE 容器內，stdin 被 --interactive=false 切斷，問不到人。
#
# 毀滅性確認：選完再要求把 dev 名稱原樣打一遍（跟 remove-bucket.sh
# 同一個手勢）——gum choose 一下滑錯按 enter 就刪錯人，y/N 擋不住這種
# 失手。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 root 執行這支程式" >&2
  exit 1
fi

KUBECTL=(kubectl --kubeconfig=/etc/rancher/k3s/k3s.yaml)

if ! "${KUBECTL[@]}" get nodes --request-timeout=3s >/dev/null 2>&1; then
  echo "錯誤：k3s 還沒在運行——沒有東西可以退場" >&2
  exit 1
fi

# label selector 列候選：印 dev-name label（顯示名＝之後要打的確認字串
# ＝playbook 的 dev_name 參數）。label 時代之前建的 SA 沒有這組 label，
# 列不出來——先對那個 dev 重跑一次 apply-sa.sh（create-sa.yml 的 SA
# task 無條件 state: present，會把 label self-heal 補上）再回來。
mapfile -t dev_names < <("${KUBECTL[@]}" get serviceaccounts -n default \
  -l managed-by=create-sa \
  -o jsonpath='{range .items[*]}{.metadata.labels.dev-name}{"\n"}{end}' | sed '/^$/d' | sort)

if [ "${#dev_names[@]}" -eq 0 ]; then
  echo "找不到任何 create-sa 建立的 SA（label selector managed-by=create-sa 為空）。" >&2
  echo "如果 SA 是在 label 機制之前建的，先對它重跑一次 ~/k3s/day2/apply-sa.sh 補 label。" >&2
  exit 1
fi

echo "==> 要讓哪個 agent（dev）退場？（刪 SA＋token＋OpenBao 子樹；namespace/bucket 不動）" >&2
dev_name=$(gum choose "${dev_names[@]}")

echo "" >&2
echo "即將刪除 agent-${dev_name} 的：SA、長效 token（立刻失效）、OpenBao secret/agent-${dev_name}/* 整棵子樹。" >&2
echo "確認請把 dev 名稱原樣再打一遍（其他輸入＝取消）：" >&2
read -r confirm
if [ "$confirm" != "$dev_name" ]; then
  echo "輸入不一致，已取消，什麼都沒動。" >&2
  exit 0
fi

if [ ! -f "$K3S_DAY2_DELETE_SA_PLAYBOOK" ]; then
  echo "錯誤：找不到 $K3S_DAY2_DELETE_SA_PLAYBOOK" >&2
  exit 1
fi

echo "==> 移除 agent-${dev_name}（ansible-navigator run delete-sa.yml）..." >&2
run_navigator "$K3S_DAY2_DELETE_SA_PLAYBOOK" \
  --extra-vars "dev_name=${dev_name}"
