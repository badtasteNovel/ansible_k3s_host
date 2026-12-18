#!/bin/bash
set -euo pipefail

# 手動把 OpenBao 從 sealed 狀態解開——操作者專用的單一入口。
#
# 什麼時候會用到：OpenBao container 每次重啟（重開機、podman 自己
# restart、crash）都會回到 sealed 狀態，sealed 期間任何 KV API 呼叫一律
# 回 503。這個專案用 shares=1/threshold=1 單一金鑰、unseal_key 明文存在
# 跟 root_token 同一份 root-only 的 init.json 裡（見 openbao-install.yml
# 自己的說明），sealed 在這個信任模型下不提供額外保護，發現 sealed 就是
# 直接解開，不需要任何人工判斷。
#
# 存在的理由：unseal 的流程本身早就有了，寫在同層的 config.sh 裡——而且
# 刻意不包成函式，source 當下就立刻執行（見該檔案自己的說明），所以每一支
# 有 source config.sh 的腳本（encode/、decode/、show-ci-token.sh、k3s 那
# 幾支）本來就會順手把 sealed 的 OpenBao 解開。缺的只是「我現在就只想
# unseal、不想順便 encode/decode 任何東西」這個情境：以前只能隨便挑一支
# decode 腳本讀一個用不到的值、靠副作用把它解開，或是自己手動 curl
# sys/unseal 再自己去 init.json 挖 unseal_key——這支就是把那件事正名。
#
# 刻意不自己重寫一份 unseal 流程（讀 unseal_key、POST sys/unseal、等 raft
# leader election 選完）——那整套連同它踩過的兩個真 bug（開機窗口的
# connection refused、剛 unseal 完 KV 回 500）的修法都在 config.sh 裡，
# 這裡只負責 source 它、然後把結果印給人看。代價：unseal 在 source 當下
# 就做完了，這支因此分不出「本來就是 unsealed」和「這次才被解開」，只能
# 報最終狀態——操作者要的答案是「現在到底能不能用」，不是過程，這個取捨
# 可以接受，不值得為了印一行更漂亮的訊息去複製一份 unseal 邏輯。
#
# 用法：sudo -u openbao /srv/scripts/openbao/unseal.sh
# （root 也放行，理由見下面呼叫身份檢查那段）

# 呼叫身份跟 encode/openbao.sh、decode/openbao-cli.sh 一致（openbao 或
# root）——理由相同：/srv/openbao/secrets/init.json 是 openbao:openbao
# 0600，openbao 身份本來就讀得到，不需要額外的 sudoers 窄授權。檢查放在
# source config.sh 之前：config.sh 一被 source 就會去讀 init.json，身份
# 不對的話會先爆一個「jq 讀不到檔案」之類的無脈絡錯誤，不如先在這裡講
# 清楚要用什麼身份跑。
caller_user=$(id -un)
if [ "$caller_user" != "openbao" ] && [ "$caller_user" != "root" ]; then
  echo "錯誤：請用 sudo -u openbao 執行這支程式（例如：sudo -u openbao /srv/scripts/openbao/unseal.sh）" >&2
  exit 1
fi

# 真正的 unseal 就發生在這一行（source 的副作用），下面全部只是回報。
source "$(dirname "${BASH_SOURCE[0]}")/config.sh"

seal_status=$(curl -fsS "${BAO_ADDR}/v1/sys/seal-status")

if [ "$(echo "$seal_status" | jq -r '.sealed')" != "false" ]; then
  echo "錯誤：OpenBao 仍然是 sealed，自動 unseal 沒有成功。seal-status 原始回應：" >&2
  echo "$seal_status" >&2
  exit 1
fi

# /v1/sys/health 要 initialized + unsealed + active 三者齊備才回 200
# （見 config.sh 等 leader election 那段）——unsealed 但還沒 active 的話
# KV 呼叫仍然會吃 500，所以這裡把它當成「真的可以用了」的判準分開報，
# 不跟 sealed=false 混為一談。
if curl -fsS "${BAO_ADDR}/v1/sys/health" >/dev/null 2>&1; then
  health_note="active（可以開始呼叫 KV API）"
else
  health_note="unsealed 但還不是 active——raft leader election 可能還沒選完，等幾秒再重跑這支確認"
fi

echo "OpenBao 狀態：unsealed，${health_note}"
echo "版本：$(echo "$seal_status" | jq -r '.version')（金鑰門檻 t/n = $(echo "$seal_status" | jq -r '.t')/$(echo "$seal_status" | jq -r '.n')）"
