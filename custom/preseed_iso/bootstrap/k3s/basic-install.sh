#!/bin/bash
set -euo pipefail

# 裝 basic 層（kyverno、cnpg、plugin-barman-cloud、cert-manager、reloader、
# external-secrets——/srv/k3s/helmfile/basic.yaml.gotmpl）——跟隔壁的
# k3s-install.sh 同一個範圍定位：操作者手動執行，跟 apply.sh 那條
# bootstrap-services 鏈完全無關。
#
# 不走 ansible-navigator/run_navigator：這一層的本體就是一句
# `helmfile apply`，沒有任何需要 delegation、secret 注入、模板渲染的步驟
# （k3s-install.sh 需要那些所以才包一支 playbook），直接跑 helmfile，用
# 跟 k3s-install.yml 部署 network 層時同一組環境變數（KUBECONFIG 指
# /etc/rancher/k3s/k3s.yaml、HELM_PLUGINS 指 /usr/local/share/helm/plugins
# ——helm-diff 裝在那裡，helmfile apply 硬性要求這個 plugin 存在才能跑）。
# helm/helmfile 本身是 day0 的 software-install.sh 裝好的既有工具，這裡
# 不檢查也不安裝。
#
# 冪等：helm upgrade --install 本身冪等，沒有變動時 helm-diff 判定無事
# 可做——跟 k3s-install.sh 一樣可以隨時重跑，沒有 sentinel 檔案。

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 root 執行這支程式（KUBECONFIG 用 /etc/rancher/k3s/k3s.yaml，root:root 0600）" >&2
  exit 1
fi

# 前提 1：k3s 已經活著——跟 k3s-install.sh 的冪等判斷是同一個 ground
# truth（直接問 k3s API），只是方向相反：那邊是「活著就跳過」，這邊是
# 「沒活著就擋下」。
if ! kubectl get nodes --request-timeout=3s >/dev/null 2>&1; then
  echo "錯誤：k3s 還沒在運行——先跑同資料夾的 k3s-install.sh" >&2
  exit 1
fi

HELMFILE_DIR=/srv/k3s/helmfile

# 前提 2：environments/default.yaml 要先照該檔案開頭的說明手動填好
# （跨邊界的值一律手動接的既有慣例）——這裡只擋「根本還沒填」的情況，
# 填錯值擋不了。
if grep -q "CHANGE_ME" "$HELMFILE_DIR/environments/default.yaml"; then
  echo "錯誤：$HELMFILE_DIR/environments/default.yaml 還有 CHANGE_ME 佔位值，照該檔案開頭的說明填好再跑" >&2
  exit 1
fi

# -e stage|production：debian.yml 建置時依 is_dev 決定、寫死進
# var/k3s.yaml 的字面值——跟 k3s-install.yml 跑 network 層用的 -e 是
# 同一個來源，這裡用 yq（mikefarah，day0 裝的）讀出來，不自己猜。
K3S_HELMFILE_ENVIRONMENT=$(yq '.k3s_helmfile_environment' /srv/ansible/var/k3s.yaml)

echo "==> 部署 basic 層（helmfile -f $HELMFILE_DIR/basic.yaml.gotmpl -e $K3S_HELMFILE_ENVIRONMENT apply）..." >&2
KUBECONFIG=/etc/rancher/k3s/k3s.yaml \
HELM_PLUGINS=/usr/local/share/helm/plugins \
  helmfile -f "$HELMFILE_DIR/basic.yaml.gotmpl" -e "$K3S_HELMFILE_ENVIRONMENT" apply

# eso 的 ClusterSecretStore 要等兩個手動 Secret 才會 Ready
# （openbao-k3s-token、caddy-local-ca，見 basic.yaml.gotmpl 裡 eso hook
# 的說明）——缺的話不是這次部署的錯誤，只是提醒：建好之後重跑這支
# （helmfile 冪等）讓 hook 再 apply 一次即可。
for s in openbao-k3s-token caddy-local-ca; do
  if ! kubectl get secret "$s" -n external-secrets >/dev/null 2>&1; then
    echo "⚠️  external-secrets namespace 還沒有 $s 這個手動 Secret——ClusterSecretStore 會停在 NotReady，照 basic.yaml.gotmpl 裡 eso hook 的說明建好後重跑這支即可" >&2
  fi
done

echo "✅ basic 層完成" >&2
