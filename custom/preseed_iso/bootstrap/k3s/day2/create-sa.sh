#!/bin/bash
set -euo pipefail

# day2：新 dev（agent）加入叢集時，操作者跑這支發給他一整套 k8s 身份
# （SA、per-dev namespace、RoleBinding、憑證配套 ConfigMap/ExternalSecret
# ——完整清單跟設計理由見 playbook/day2/create-sa.yml 開頭的說明）。
# 每個新 dev 跑一次；對同一個 dev_name 重跑是冪等的。
#
# 放在新的 day2/ 子資料夾——day0/（network+basic，裝 k3s 本體的基礎
# 設施）、day1/（CI/CD/monitor 等真正的工作負載層）都是「建叢集」的
# 一次性階段，這支是叢集活著之後、隨著新 dev 加入而反覆發生的維運動作，
# 跟 /srv/scripts/day2/（rustfs append-bucket 那類）同一個 day2 語意；
# 但放這裡不放 /srv/scripts/day2/，因為它跟 day0/、day1/ 一樣要走
# run_navigator 跑 playbook（kubernetes.core + delegate_to），不是一支
# 純 bash 就能做完的事。
#
# 問 dev_name 用純 bash read——跟 /srv/scripts/day2/rustfs/
# append-bucket.sh 同一個先例：只需要一個值，不用動 Go/huh 表單
# （k3s-form 是給「一次問多個 hostname + 寫 /etc/hosts」的場景用的，
# 這裡用不上它的任何一個特性）。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 root 執行這支程式" >&2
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

# dev_name 會變成 namespace（{dev}-web/{dev}-service）跟 SA 名稱
# （agent-{dev}）的一部分——RFC 1123 label：小寫英數+連字號、頭尾英數；
# 長度上限 40 是給 -service 尾綴留空間（namespace 名稱上限 63）。
# playbook 自己還會 assert 一次同一條規則（擋直接 ansible-playbook 的
# 呼叫路徑），這裡先擋是讓操作者在 ansible-navigator 都還沒啟動前就
# 拿到清楚的錯誤訊息。
read -r -p "dev 名稱（小寫英數+連字號，例：alice）： " DEV_NAME
if ! [[ "$DEV_NAME" =~ ^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$ ]]; then
  echo "錯誤：dev 名稱格式不合法（^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$）" >&2
  exit 1
fi

echo "==> 建立 agent-${DEV_NAME} 的 SA/namespace/RBAC/憑證配套（ansible-navigator run create-sa.yml）..." >&2
run_navigator "$K3S_DAY2_CREATE_SA_PLAYBOOK" \
  --extra-vars "dev_name=${DEV_NAME}"
