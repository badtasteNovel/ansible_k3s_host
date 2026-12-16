#!/bin/bash
set -euo pipefail

# 裝 day1 層（CI：argo-workflows + argo-events；CD：argo-cd +
# argocd-image-updater；dapr——/srv/k3s/helmfile/day1.yaml.gotmpl，原獨立
# 的 ci 層 2026-12-16 併入這一層，理由見該檔案開頭的說明：CI 跟 CD 本來
# 就該一起完成，不可能有 CD 沒有 CI）——跟 day0/install.sh、day0/1.sh
# 同一個範圍定位：操作者手動執行，跟 apply.sh 那條 bootstrap-services
# 鏈完全無關。
#
# 原本叫 k3s-day1.sh，2026-12-16 改名成 day1.sh。install.sh（裝 k3s 本體
# + network 層）跟 1.sh（basic 層）同一天收進 day0/ 這個子資料夾——這支
# 故意沒有跟著收進去，留在 bootstrap/k3s/ 底下：network/basic 兩層是
# 叢集自己的基礎設施，這一層（dapr/argo-cd/argo-workflows）才是
# day1.yaml.gotmpl 開頭那段 day0（基礎設施）/day1（給 app 用的服務）
# 比喻裡「day1」這個字真正指的東西，資料夾結構直接呼應這個比喻；跟 VM
# 建置那邊的 day0/day1（Two-stage build）是同一個比喻，但完全是另一條
# 獨立的分層，不要混成同一件事。
#
# 跟 day0/1.sh 一樣走 ansible-navigator/run_navigator（不是直接在這支
# 腳本裡下 helmfile 指令）——這一層本身雖然沒有 basic 層那種要拆兩波
# helmfile invocation 的複雜度，但 pod→這台 VM 自己位址的 ufw 放行
# （8443 給 Harbor digest 查詢/Dex SSO、8444 給 buildctl 連
# ci-daemon，都要先讀 cilium pod CIDR）一樣需要 delegate_to:
# ansible_runner_host，單純的 bash 做不到（或者要重新發明一套
# kubectl+curl 的 shell 邏輯，跟這個專案「k8s 操作要走 kubernetes.core，
# 不要自己手寫」的既有要求相反），所以邏輯放進 day1.yml，
# 這支維持跟 day0/install.sh、day0/1.sh 一樣的薄包裝。
#
# 這一層不處理 Sensor/WorkflowTemplate/ArgoCD Application CR/Forgejo
# webhook 註冊——那些是專案專屬設定（綁一個實際存在的 repo），由
# /var/projects/lg-laravel 自己的 chart/task 提供，接上這裡建好的
# EventBus(default)/EventSource(forgejo-webhook) 固定名稱即可。
#
# 冪等判斷跟 day0/1.sh 一樣：這支沒有對應的「day1 層裝過了」的
# 單一判斷——helmfile 的 helm-diff 本身就是冪等層（沒有變動就不做事），
# 可以隨時重跑，不需要在這支 shell 層再包一層跳過邏輯。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 root 執行這支程式" >&2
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
run_navigator "$K3S_DAY1_PLAYBOOK"
