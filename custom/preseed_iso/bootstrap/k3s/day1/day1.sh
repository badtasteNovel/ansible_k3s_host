#!/bin/bash
set -euo pipefail

# 裝 day1 層（CI：argo-workflows + argo-events；CD：argo-cd +
# argocd-image-updater；dapr；monitor（kube-prometheus-stack +
# perses-operator，2026-12-16 從獨立的 monitor.yaml 併進來，理由見
# day1.yaml.gotmpl 開頭的說明——跟 workflow/ci 併進 day1 同一批決定：
# 這幾層都是「叢集裝好之後，給真正要監控/CI/CD 的工作負載用」的東西，
# network/basic 才是裝 k3s 本體那種基礎設施）——/srv/k3s/helmfile/
# day1.yaml.gotmpl）——跟 day0/install.sh、day0/1.sh 同一個範圍定位：
# 操作者手動執行，跟 apply.sh 那條 bootstrap-services 鏈完全無關（雖然
# 這支本身也叫 day1，但活在 bootstrap/k3s/day1/ 底下，跟
# bootstrap/services/apply.sh 那條鏈是兩回事，不要混成同一件事）。
#
# 2026-12-16 這支從 bootstrap/k3s/ 平放的 day1.sh 搬進這個 day1/
# 子資料夾，變成「內部邏輯本體」——操作者不再直接跑這支，改跑隔壁的
# apply.sh（入口，先問 k3s-form 表單要 Perses/argo-workflows 的
# hostname，再把答案當 JSON 塞進這支的 stdin 呼叫過來）。改這樣的理由：
# Perses（kube-prometheus-stack 監控的對象是 k3s 自己這層,見
# day1.yaml.gotmpl 開頭的說明，不是 VM 主機資源——那是 podman 那套
# Prometheus/Perses 的範圍）、argo-workflows 的 Web UI 現在都要透過
# caddy-proxy 的 catch-all→k3s 內建 Traefik 這條路對外曝露，兩者都需要
# 操作者決定真正的 hostname；這個表單問答的職責跟「helmfile apply + 建
# k8s 資源」這個職責分開，前者是互動輸入、後者是純粹的部署邏輯，混在
# 同一支 bash 腳本裡會讓這支腳本既要管表單又要管部署，拆開比較乾淨——
# 跟 bootstrap-services（問表單）/apply.sh（真正做事）這兩支分工同一個
# 道理，見那兩支程式自己的說明。
#
# 這支改成從 stdin 讀 k3s-form 組好的答案 JSON（`answers=$(cat)`），跟
# apply.sh 開頭讀 bootstrap-services 答案 JSON 同一招，不是自己另外發明
# 一套——perses_hostname/argo_workflow_hostname/argocd_hostname 這三個
# key 由 k3s-form 問的那三個服務名稱（perses、argo-workflow、argocd）
# 自動決定（服務名稱裡的連字號換底線+_hostname 尾綴，見 k3s-form 自己
# 的說明），不是這支腳本自己另外定義的字串。
#
# 跟 day0/1.sh 一樣走 ansible-navigator/run_navigator（不是直接在這支
# 腳本裡下 helmfile 指令）——這一層本身雖然沒有 basic 層那種要拆兩波
# helmfile invocation 的複雜度，但 pod→這台 VM 自己位址的 ufw 放行
# （8443 給 Harbor digest 查詢/Dex SSO、8444 給 buildctl 連
# ci-daemon，都要先讀 cilium pod CIDR）一樣需要 delegate_to:
# ansible_runner_host，單純的 bash 做不到（或者要重新發明一套
# kubectl+curl 的 shell 邏輯，跟這個專案「k8s 操作要走 kubernetes.core，
# 不要自己手寫」的既有要求相反），所以邏輯放進 day1.yml，
# 這支維持跟 day0/install.sh、day0/1.sh 一樣的薄包裝（多的只有把表單
# 答案轉成 --extra-vars 這一步）。
#
# 這一層不處理 Sensor/WorkflowTemplate/ArgoCD Application CR/Forgejo
# webhook 註冊——那些是專案專屬設定（綁一個實際存在的 repo），由
# /var/projects/lg-laravel 自己的 chart/task 提供，接上這裡建好的
# EventBus(default)/EventSource(forgejo-webhook) 固定名稱即可。
#
# 冪等判斷跟 day0/1.sh 一樣：這支沒有對應的「day1 層裝過了」的
# 單一判斷——helmfile 的 helm-diff 本身就是冪等層（沒有變動就不做事），
# 可以隨時重跑，不需要在這支 shell 層再包一層跳過邏輯——但每次重跑
# hostname 表單都會重新問一次（k3s-form 的設計，見該程式自己的說明），
# 不是記住上次填的值，所以這支一定要透過 apply.sh 呼叫，不能自己單獨
# 重跑（下面會檢查 stdin 有沒有真的餵到 JSON）。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 root 執行這支程式" >&2
  exit 1
fi

answers=$(cat)
PERSES_HOSTNAME=$(jq -r '.perses_hostname // empty' <<<"$answers")
ARGO_WORKFLOW_HOSTNAME=$(jq -r '.argo_workflow_hostname // empty' <<<"$answers")
ARGOCD_HOSTNAME=$(jq -r '.argocd_hostname // empty' <<<"$answers")
if [ -z "$PERSES_HOSTNAME" ] || [ -z "$ARGO_WORKFLOW_HOSTNAME" ] || [ -z "$ARGOCD_HOSTNAME" ]; then
  echo "錯誤：沒有從 stdin 讀到完整的 hostname 答案——這支腳本是 day1/apply.sh 的內部呼叫，不要直接執行，請改跑 ~/bootstrap/k3s/day1/apply.sh" >&2
  exit 1
fi

# 前提：k3s 已經活著——跟 day0/install.sh 的冪等判斷是同一個 ground
# truth（直接問 k3s API），這裡先擋一次單純是想在連 ansible-navigator
# 都還沒啟動之前就給出清楚的錯誤訊息，day1.yml 自己也會再
# 檢查一次（真正的 delegate_to 連線上去問，比這裡在宿主機上問更準）。
if ! kubectl --kubeconfig=/etc/rancher/k3s/k3s.yaml get nodes --request-timeout=3s >/dev/null 2>&1; then
  echo "錯誤：k3s 還沒在運行——先跑 day0/install.sh" >&2
  exit 1
fi

if [ ! -f "$K3S_DAY1_PLAYBOOK" ]; then
  echo "錯誤：找不到 $K3S_DAY1_PLAYBOOK" >&2
  exit 1
fi

echo "==> 開始部署 k3s day1 層（ansible-navigator run day1.yml）..." >&2
# wireguard_cluster_vm_address 不用在這裡額外傳——run_navigator() 對每一
# 支 playbook 都會自動帶，見 config.sh 裡 wg_gateway_ip() 自己的完整
# 說明；day1.yml 的 helmfile apply 會用這個值組 ufw 規則。
# perses_hostname/argo_workflow_hostname/argocd_hostname 額外帶三個
# --extra-vars——這三個是這支腳本自己問出來的值，不是 run_navigator()
# 統一帶給所有 playbook 的那幾個固定值，放在這裡而不是改
# run_navigator() 本身。
run_navigator "$K3S_DAY1_PLAYBOOK" \
  --extra-vars "perses_hostname=${PERSES_HOSTNAME}" \
  --extra-vars "argo_workflow_hostname=${ARGO_WORKFLOW_HOSTNAME}" \
  --extra-vars "argocd_hostname=${ARGOCD_HOSTNAME}"
