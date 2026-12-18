#!/bin/bash
set -euo pipefail

# day2 create-sa 流程的操作者入口——跟 day1/apply.sh 同一個拆法、同一個
# 理由：問表單（互動輸入）跟真正做事（跑 playbook）是兩個職責，入口只
# 負責前者。新 dev/新 project 加入叢集時操作者跑這支；表單問兩個值
# （project-name、dev-name，三段式 namespace {dev}-{project}-web/
# -service/-pulse 的兩個成分），問完由 sa-form 自己把答案 JSON 餵進
# 隔壁 create-sa.sh 的 stdin 並 exec 過去（為什麼不是 command
# substitution 接 stdout，見 sa-form 自己開頭的說明——跟 k3s-form
# 同一個 huh TUI 與 JSON 搶 stdout 的問題）。
#
# 冪等語意（實作在 create-sa.yml，這裡只記結論）：SA（agent-{dev}）已
# 存在就不重建；SA 存在但某個 namespace 不存在（同一個 dev 接第二個
# project 的正常情境）就補建缺的 namespace + 它的 RBAC/憑證配套——
# 所以「同 dev 新 project」跟「全新 dev」跑的都是同一支，不用分流程。

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 root 執行這支程式" >&2
  exit 1
fi

SA_FORM="$SCRIPT_DIR/../sa-form"
if [ ! -x "$SA_FORM" ]; then
  echo "錯誤：找不到 $SA_FORM（應該跟 k3s-form 同一層，day0/、day1/、day2/ 的上一層）" >&2
  exit 1
fi

echo "==> 建立/補齊一個 agent 的 SA + per-dev namespace——先問 project/dev 名稱..." >&2
exec "$SA_FORM" "$SCRIPT_DIR/create-sa.sh"
