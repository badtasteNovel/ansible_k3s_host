#!/bin/bash
set -euo pipefail

# day1 層的操作者入口——跟 day0/install.sh、day0/1.sh 不一樣，day1 這一層
# 現在有三個服務（Perses、argo-workflows 的 Web UI、ArgoCD 的 Web UI）
# 要透過 caddy-proxy 的 catch-all→k3s 內建 Traefik 這條路對外曝露，需要
# 操作者決定真正的 hostname，所以多了這一層問表單的入口；真正跑
# helmfile apply/建 k8s 資源的邏輯留在隔壁 day1.sh（「內部呼叫」，不是
# 操作者直接跑的對象，見該腳本開頭的說明）。
#
# 這支本身只做三件事：root 檢查、呼叫 k3s-form 問表單（表單問完会自己
# 把答案 JSON 餵進 day1.sh 的 stdin 並 exec 過去，見 k3s-form 自己的
# 說明——這支不用自己接表單的輸出、不用自己 jq 解析，單純把「要問哪些
# 服務」跟「問完要接著跑哪支腳本」兩個參數交給 k3s-form），僅此而已。
#
# k3s-form 要問的服務名稱是 perses、argo-workflow、argocd——前兩個是
# day1.yaml.gotmpl 裡原本就有新增 Ingress 的 release（Perses 2026-12-16
# 從獨立的 monitor 層併進 day1、argo-workflows 的 Web UI 原本只有猜測的
# placeholder hostname，這次一起變成真正由操作者決定的值）；argocd 是
# 同一天使用者決定之後要看 ArgoCD UI 才加的第三個，見
# day1.yaml.gotmpl/day1.yml 裡對應 release/task 自己的說明。以後這一層
# 如果還有其他服務需要曝露，在這裡的呼叫多加一個服務名稱即可，不需要改
# k3s-form 本身。

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 root 執行這支程式" >&2
  exit 1
fi

K3S_FORM="$SCRIPT_DIR/../k3s-form"
if [ ! -x "$K3S_FORM" ]; then
  echo "錯誤：找不到 $K3S_FORM（應該跟 day0/、day1/ 同一層）" >&2
  exit 1
fi

echo "==> 開始部署 k3s day1 層——先問 Perses/argo-workflows/ArgoCD 要用的 hostname..." >&2
exec "$K3S_FORM" "$SCRIPT_DIR/day1.sh" perses argo-workflow argocd
