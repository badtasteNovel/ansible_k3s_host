#!/bin/bash
set -euo pipefail

# openbao/ 家族的「刪除」成員（2026-12-30，agent 退場流程的產物）——
# encode/ 是「沒有就生成」、decode/ 是「純讀取」，這支是「永久刪除一個
# KV 路徑，底下有子樹就整棵遞迴刪掉」。KV v2 的 DELETE
# /v1/secret/metadata/<path> 是連 metadata 帶所有版本一次刪乾淨（不是
# soft-delete 最新版本的那個 DELETE /v1/secret/data/<path>）——這支的
# 消費者（playbook/day2/delete-sa.yml 刪 agent-{dev}/*、
# day2/rustfs/remove-bucket.sh 刪 agent-{bucket}/rustfs）要的就是
# 「這個身份退場，憑證不留痕」，不是可復原的版本操作。
#
# 遞迴的理由：agent 拿 agent-writer policy 可以往 secret/agent-{dev}/*
# 底下寫任意深度的自訂路徑（身份模板只限制前綴），退場時事前不可能
# 列舉出它寫過什麼，只能 LIST 著走。
#
# 呼叫身份跟 encode/decode 一致（openbao 或 root；init.json 是
# openbao:openbao 0600，ansible-runner 既有的 %podman-svc sudoers 授權
# 涵蓋 sudo -u openbao，playbook 要用這支不需要新增任何授權）。
#
# 用法：openbao.sh <category>/<key-or-subtree>
# 例如：sudo -u openbao /srv/scripts/openbao/delete/openbao.sh agent-ryan
#       sudo -u openbao /srv/scripts/openbao/delete/openbao.sh agent-ryan/rustfs
# 路徑不存在不是錯誤（刪除的冪等語意：目標不在＝目標已達成），什麼都
# 不印、exit 0。

caller_user=$(id -un)
if [ "$caller_user" != "openbao" ] && [ "$caller_user" != "root" ]; then
  echo "錯誤：請用 sudo -u openbao 執行這支程式" >&2
  exit 1
fi

if [ "$#" -ne 1 ]; then
  echo "用法：openbao.sh <category>/<key-or-subtree>" >&2
  exit 1
fi

kv_path="$1"

# 擋掉空值/斜線開頭結尾/..——這支拿的是 root token，路徑打錯就是刪錯
# 整棵樹；格式跟 encode/decode 的 <category>/<key> 同一個形狀，另外
# 允許不帶 /<key> 的「整個 category 子樹」。
if ! [[ "$kv_path" =~ ^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$ ]]; then
  echo "錯誤：\"${kv_path}\" 不是合法的 KV 路徑（segment 用 / 分隔，只允許英數、底線、連字號、點）" >&2
  exit 1
fi

# source 放在身份/參數檢查之後——config.sh 一 source 就會打 API（自動
# unseal），理由同 encode/openbao.sh 裡的說明。
source "$(dirname "${BASH_SOURCE[0]}")/../config.sh"
ROOT_TOKEN=$(openbao_root_token)

# 遞迴刪除：先 LIST 這一層的子鍵（有 trailing / 的是資料夾，往下鑽；
# 沒有的是 leaf，直接刪 metadata），最後處理自己這一層——「路徑本身
# 就是 leaf」（例如 agent-ryan/rustfs）跟「純資料夾層」（LIST 得到
# 東西、自己沒有值）都被這個順序涵蓋。注意 KV v2 的 DELETE 對不存在
# 的路徑回 204、不是 404（刪除本身天生冪等），所以「有沒有真的刪到」
# 要靠 DELETE 前的 GET metadata 判斷，不能看 DELETE 的結果——不先查
# 的話純資料夾層也會誤報「已刪除」。LIST 404（不是資料夾）用 if 的
# 失敗分支吞掉即可。
delete_subtree() {
  local path="$1"
  local listing key
  if listing=$(curl -fsS -H "X-Vault-Token: ${ROOT_TOKEN}" \
    "${BAO_ADDR}/v1/secret/metadata/${path}?list=true" 2>/dev/null); then
    while IFS= read -r key; do
      [ -z "$key" ] && continue
      if [[ "$key" == */ ]]; then
        delete_subtree "${path}/${key%/}"
      else
        delete_leaf "${path}/${key}"
      fi
    done < <(jq -r '.data.keys[]?' <<<"$listing")
  fi
  delete_leaf "$path"
}

delete_leaf() {
  local path="$1"
  if curl -fsS -H "X-Vault-Token: ${ROOT_TOKEN}" \
    "${BAO_ADDR}/v1/secret/metadata/${path}" >/dev/null 2>&1; then
    curl -fsS -X DELETE -H "X-Vault-Token: ${ROOT_TOKEN}" \
      "${BAO_ADDR}/v1/secret/metadata/${path}" >/dev/null
    echo "已刪除：secret/${path}"
  fi
}

delete_subtree "$kv_path"
