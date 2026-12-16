#!/bin/bash
set -euo pipefail

# 裝 basic 層（kyverno、cnpg、plugin-barman-cloud、cert-manager、reloader、
# external-secrets——/srv/k3s/helmfile/basic.yaml.gotmpl）——跟隔壁的
# install.sh 同一個範圍定位：操作者手動執行，跟 apply.sh 那條
# bootstrap-services 鏈完全無關。2026-12-16 跟 install.sh 一起收進
# day0/ 這個子資料夾——network（install.sh 裝的 k3s 本體 + Cilium）跟
# basic 這兩層是叢集自己的基礎設施，跟 day1.yaml.gotmpl 開頭那段
# day0（基礎設施）/day1（給 app 用的服務）的比喻呼應，見該檔案的完整
# 說明；跟 VM 建置那邊的 day0/day1（Two-stage build）是同一個比喻，但
# 完全是另一條獨立的分層，不要混成同一件事。
#
# 2026-12-15 改走 ansible-navigator/run_navigator（跟隔壁 install.sh
# 同一套）——原本以為這一層只是一句 `helmfile apply`、不需要 delegation，
# 直接在這支腳本裡下指令就好；後來發現這一層真正要做的事更多：要分兩波
# helmfile invocation（helmfile 的 diff 預覽階段不等 needs 的依賴圖，
# plugin-barman-cloud 的 chart 會在 cert-manager 的 CRD 還沒進 cluster
# 時就搶先 render、直接炸掉，見 day0/1.yml 裡的完整分析），
# 還要在兩波之間向 OpenBao 要一把 ESO 專用的 token、讀 VM 上 caddy 的本地
# CA、建兩個 Kubernetes Secret——這些全部需要 delegate_to:
# ansible_runner_host + kubernetes.core 模組，單純的 bash 做不到（或者
# 要重新發明一套 kubectl+curl 的 shell 邏輯，跟這個專案「k8s 操作要走
# kubernetes.core，不要自己手寫」的既有要求相反），所以整層邏輯搬進
# day0/1.yml，這支縮回跟 install.sh 一樣的薄包裝。
#
# 冪等判斷跟 install.sh 不一樣：那支是「k3s 活著就跳過整個安裝」，
# 這支沒有對應的「basic 層裝過了」的單一判斷——helmfile 的 helm-diff
# 本身就是冪等層（沒有變動就不做事），所以可以隨時重跑，不需要在這支
# shell 層再包一層跳過邏輯。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 root 執行這支程式" >&2
  exit 1
fi

# 前提：k3s 已經活著——跟 install.sh 的冪等判斷是同一個 ground
# truth（直接問 k3s API），只是方向相反：那邊是「活著就跳過」，這邊是
# 「沒活著就擋下」。day0/1.yml 自己也會再檢查一次（真正的
# delegate_to 連線上去問，比這裡在宿主機上問更準），這裡先擋一次單純是
# 想在連 ansible-navigator 都還沒啟動之前就給出清楚的錯誤訊息，不用等
# EE container 開起來才發現。
if ! kubectl --kubeconfig=/etc/rancher/k3s/k3s.yaml get nodes --request-timeout=3s >/dev/null 2>&1; then
  echo "錯誤：k3s 還沒在運行——先跑同資料夾的 install.sh" >&2
  exit 1
fi

if [ ! -f "$K3S_BASIC_PLAYBOOK" ]; then
  echo "錯誤：找不到 $K3S_BASIC_PLAYBOOK" >&2
  exit 1
fi

echo "==> 開始部署 k3s basic 層（ansible-navigator run day0/1.yml）..." >&2
# wireguard_cluster_vm_address 不用在這裡額外傳——run_navigator() 對每一
# 支 playbook 都會自動帶，見 config.sh 裡 wg_gateway_ip() 自己的完整
# 說明；過去 day0/1.yml 的 wave: rest 會用這個值組
# --state-values-set 餵給 helmfile（ClusterSecretStore 直接打裸 IP），
# 2026-12-15 起改成餵 openbao_service_alias（從 service-aliases.yaml
# 讀出來的固定別名，見 day0/1.yml 自己的說明），
# wireguard_cluster_vm_address 本身目前在這支 playbook 的 helmfile
# invocation 裡沒有消費者了，但 run_navigator() 依然無條件帶給所有
# playbook（其他 task 可能用到），這裡不用特別處理。
run_navigator "$K3S_BASIC_PLAYBOOK"
