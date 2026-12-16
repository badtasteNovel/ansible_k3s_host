# 整個 /srv/scripts/openbao/ 家族（decode 兩支、encode/openbao.sh、
# show-ci-token.sh、k3s/rotate-token.sh、k3s/eso/generate-token.sh）共用
# 的連線常數——避免每支各自寫一份「init.json 放哪」「OpenBao API 聽哪個
# 埠」，之後這兩個值真的要改，只要改這裡一個地方。這份檔案本身不是拿來
# 執行的（沒有 shebang），純粹給底下各子資料夾的腳本 source。
#
# 2026-12-15 使用者糾正：原本放在 decode/ 底下，但真正的消費者橫跨
# encode/、k3s/、k3s/eso/、openbao/ 自己的 show-ci-token.sh——放在
# decode/ 裡讓人誤以為這是 decode 專用的檔案，其實是整個 openbao/ 家族
# 共用，搬到這一層（跟 decode/、encode/、k3s/ 平級）才符合它真正的
# 適用範圍。
#
# root_token 包成函式、不是在這裡直接算成變數——init.json 的內容要等
# OpenBao 真的 init 過一次才存在，寫成函式讓呼叫端自己決定什麼時候真的
# 要去讀這個檔案，不是一 source 這份檔案就立刻觸發一次讀檔。
#
# unseal 檢查則刻意相反——是一 source 這份檔案就立刻執行，不包成函式讓
# 呼叫端自己決定要不要做。OpenBao 每次 container 重啟（重開機、podman
# 自己 restart、crash）都會回到 sealed 狀態，sealed 時任何 KV API 呼叫
# 一律 503——這個專案本來就用 shares=1/threshold=1 單一金鑰、
# unseal_key 明文存在跟 root_token 同一份 root-only init.json 裡（見
# openbao-install.yml 自己的說明），sealed 狀態在這個信任模型下不提供
# 額外保護，只會讓維運的人每次都先吃一次 503 才想起來要手動 unseal。
# 固定先確認、需要的話自動 unseal 一次，不留給每個呼叫端各自記得處理。

OPENBAO_INIT_JSON="/srv/openbao/secrets/init.json"
BAO_ADDR="http://127.0.0.1:8200"

openbao_root_token() {
  jq -r '.root_token' "$OPENBAO_INIT_JSON"
}

# 開機後 linger 的 rootless 服務要一兩分鐘才全部拉起來——操作者一開機就
# 跑安裝腳本會在這個窗口撞到 connection refused（curl (7)；real bug：
# day0/install.yml 在 VM 開機約一分鐘內執行，openbao container 還沒
# 啟動，下面的 seal-status 探測直接失敗、unseal 判斷落空，接著真正的
# KV 呼叫再吃一次 (7)）。先等 API 願意回話（sealed 狀態下 seal-status
# 也會正常回 200，所以這一步只過濾「服務還沒起來」，不跟下面的
# unseal/active 判斷重疊）；120 秒還不通就放手讓後面的呼叫自己爆，
# 那已經不是開機時序問題，是服務真的壞了。
for _ in $(seq 1 120); do
  curl -fsS "${BAO_ADDR}/v1/sys/seal-status" >/dev/null 2>&1 && break
  sleep 1
done

if [ "$(curl -fsS "${BAO_ADDR}/v1/sys/seal-status" | jq -r '.sealed')" = "true" ]; then
  curl -fsS --request POST \
    --data "{\"key\":\"$(jq -r '.unseal_key' "$OPENBAO_INIT_JSON")\"}" \
    "${BAO_ADDR}/v1/sys/unseal" >/dev/null
  # unseal 成功 ≠ 可以立刻用：storage 是 raft，剛 unseal 完有一小段
  # leader election 窗口，節點還不是 active，這期間打 KV API 會回 500
  # （real bug：day0/install.yml 踩到——unseal POST 回來立刻打 KV，
  # 吃到一個無脈絡的 curl (22) 500）。/v1/sys/health 只有在
  # initialized + unsealed + active 三者齊備才回 200，等到它為止。
  for _ in $(seq 1 30); do
    curl -fsS "${BAO_ADDR}/v1/sys/health" >/dev/null 2>&1 && break
    sleep 1
  done
fi
