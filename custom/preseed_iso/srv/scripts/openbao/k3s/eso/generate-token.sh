#!/bin/bash
set -euo pipefail

# 核發/讀回一把給 ESO ClusterSecretStore 用的 OpenBao token——
# k3s-basic-install.yml 的 rest wave 在跑 eso release 之前呼叫這支，把
# 輸出的 token 寫進 external-secrets namespace 底下的 openbao-k3s-token
# Secret（見該 playbook 自己的說明）。
#
# 跟上一層的 generate-token.sh（k3s cluster join token，存一個普通
# 字串）是完全不同性質的東西，也跟 ../../show-ci-token.sh（k3s 端 CI
# 讀 Harbor 憑證，範圍窄）是不同消費者——這兩個都不能直接借用，完整
# 理由見 config.sh 開頭的說明、K3S_ESO_READER_POLICY 自己的說明。
#
# 冪等模式跟 ../generate-token.sh（encode.sh 那套）一致：KV 裡已經有值
# 就直接讀回來用，不重新核發；只有第一次呼叫（KV 還沒有值）才會真的去
# 建 policy、跟 OpenBao 要一把新 token。不像 show-ci-token.sh 那樣每次
# 呼叫都核發全新的——那支是「人工一次性操作」的語意，這支的 token 會
# 長期活在 k8s 的 Secret 裡被 ESO 重複使用，每次重跑這個腳本都核發新的
# 只會留下一堆沒人用、也沒人撤銷的孤兒 token。
#
# 沒有驗證既有 token 是否仍然有效（沒有呼叫 auth/token/lookup）——只看
# KV 裡存不存在這筆紀錄，跟 ../generate-token.sh 的冪等判斷基準完全一樣
# 單純。token 萬一真的過期/被手動 revoke，這支不會自動發現、ESO 會開始
# 連不上 OpenBao——目前沒有對應的 rotate 腳本，真的遇到再比照
# ../rotate-token.sh 的模式補一支。
#
# TTL 寫死 8760h（1 年）——跟 show-ci-token.sh 同一個 Unverified
# caveat：沒有實機驗證過這個版本的 OpenBao sys/mounts/token 預設
# max_lease_ttl 上限是多少，如果系統預設上限比這個值短，OpenBao 會把
# TTL 悄悄砍到系統上限，不會報錯。
#
# 用法：sudo -u openbao /srv/scripts/openbao/k3s/eso/generate-token.sh
# （呼叫身份跟其他 openbao 腳本一致，openbao 或 root 都放行）
#
# 輸出格式跟其他 generate/show 腳本一致：單行 JSON（{"token":"..."}）。

caller_user=$(id -un)
if [ "$caller_user" != "openbao" ] && [ "$caller_user" != "root" ]; then
  echo "錯誤：請用 sudo -u openbao 執行這支程式" >&2
  exit 1
fi

script_dir="$(dirname "${BASH_SOURCE[0]}")"
source "${script_dir}/config.sh"
# 連線常數（BAO_ADDR/root_token 怎麼讀、sealed 自動 unseal）統一用
# openbao/config.sh 那份——這裡在 k3s/eso/ 底下，往上兩層（k3s/ →
# openbao/）就是它，不用再繞進 decode/ 子資料夾（2026-12-15 那份檔案從
# decode/ 搬到 openbao/ 自己這一層，見該檔案開頭的說明）。
source "${script_dir}/../../config.sh"

root_token=$(openbao_root_token)

# ────────────────────────── 先查 KV 裡有沒有既有值 ──────────────────────────
#
# 不用先判斷 HTTP 狀態碼：OpenBao KV v2 的 404 回應本身也是合法 JSON
# （{"errors":[]}），不帶 -f 讓 curl 對任何狀態碼都正常印出 body、exit 0
# ——直接用 jq 的 `// empty` 吃掉「.data 是 null」這種情況，路徑不存在
# 時自然得到空字串，不需要額外的暫存檔或狀態碼判斷。
existing_token=$(curl -s -H "X-Vault-Token: ${root_token}" \
  "${BAO_ADDR}/v1/secret/data/${K3S_ESO_TOKEN_KV}" | jq -r '.data.data.token // empty')

if [ -n "$existing_token" ]; then
  echo "${K3S_ESO_TOKEN_KV} 已存在，沿用既有 token" >&2
  jq -cn --arg t "$existing_token" '{token: $t}'
  exit 0
fi

# ────────────────────────── 不存在才核發新的 ──────────────────────────
#
# policy 冪等建立——唯讀整個 secret/ 樹（secret/data/* + secret/metadata/*）
# ——完整理由見 config.sh 裡 K3S_ESO_READER_POLICY 自己的說明：ESO 是
# 通用橋接，沒辦法像 k3s-ci-reader 那樣先鎖定一條固定路徑。
echo "${K3S_ESO_TOKEN_KV} 不存在，核發新的 ${K3S_ESO_READER_POLICY} token..." >&2

policy_check_status=$(curl -s -o /dev/null -w '%{http_code}' \
  -H "X-Vault-Token: ${root_token}" \
  "${BAO_ADDR}/v1/sys/policies/acl/${K3S_ESO_READER_POLICY}")

if [ "$policy_check_status" != "200" ]; then
  policy_hcl=$(cat <<'POLICY_HCL'
path "secret/data/*" {
  capabilities = ["read", "list"]
}
path "secret/metadata/*" {
  capabilities = ["read", "list"]
}
POLICY_HCL
)
  curl -fsS -H "X-Vault-Token: ${root_token}" -X PUT \
    -d "$(jq -n --arg p "$policy_hcl" '{policy: $p}')" \
    "${BAO_ADDR}/v1/sys/policies/acl/${K3S_ESO_READER_POLICY}" >/dev/null
else
  echo "${K3S_ESO_READER_POLICY} policy 已存在，沿用" >&2
fi

# no_default_policy=true：不帶 OpenBao 預設的 default policy（開放一些
# 跟這裡用途無關的自助操作），只給這一個 policy，範圍盡量窄。
token_response=$(curl -fsS -H "X-Vault-Token: ${root_token}" -X POST \
  -d "$(jq -n --arg policy "$K3S_ESO_READER_POLICY" \
    '{policies: [$policy], no_default_policy: true, ttl: "8760h", display_name: $policy}')" \
  "${BAO_ADDR}/v1/auth/token/create")

new_token=$(echo "$token_response" | jq -r '.auth.client_token')

if [ -z "$new_token" ] || [ "$new_token" = "null" ]; then
  echo "錯誤：核發 token 失敗，OpenBao 原始回應：" >&2
  echo "$token_response" >&2
  exit 1
fi

# 持久化進 KV——下次重跑這支才有既有值可以直接讀回（見上面那一段）。
curl -fsS -H "X-Vault-Token: ${root_token}" -X POST \
  -d "$(jq -n --arg t "$new_token" '{data: {token: $t}}')" \
  "${BAO_ADDR}/v1/secret/data/${K3S_ESO_TOKEN_KV}" >/dev/null

jq -cn --arg t "$new_token" '{token: $t}'
