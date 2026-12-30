#!/bin/bash
set -euo pipefail

# srv/scripts/day2/ 的第一支腳本——跟 jobs/<domain>/（給 cronjob/systemd
# timer 觸發用）是不同範疇：day2/ 放的是裝機後、VM 生命週期中操作者會
# 手動互動執行的維運腳本。這支只需要問一個值（bucket 名稱），用純
# bash 的 read 就夠，不需要像 bootstrap-services/k3s-form 那樣額外編譯
# 一個 Go + huh 的表單二進位檔。
#
# 2026-12-30 起多一個非互動入口：bucket 名稱可以用第一個參數帶進來
# （有參數就不問）——day2/create-sa.yml 每次跑都無條件呼叫這支建
# agent 的 bucket（名稱＝dev 名稱，跟 lg-laravel deploy-day0.yml 的
# 「RustFS bucket（{devName}）」慣例同一個值；agent 側自己的 S3
# CreateBucket 之後撞到就是 409＝已存在，兩邊誰先跑都行）。無條件呼叫
# 之所以安全，靠的是「目錄已存在就跳過建立」的檢查——在這個專案的
# 布局裡 bucket 就是 $STORAGE_ROOT 第一層資料夾（見 CLAUDE.md RustFS
# 段），S3 CreateBucket 跟這裡的 mkdir 殊途同歸到同一個目錄，查目錄
# 就是查 bucket 本身，不用另外拿憑證去問 S3 API。
#
# 同日（使用者定案）再收進 per-bucket 的 IAM 憑證：每個 bucket 配一個
# 專屬的 RustFS IAM user「agent-{bucket}」＋一條只允許這個 bucket 的
# policy，憑證存 OpenBao 的 secret/agent-{bucket}/rustfs（accessKeyId
# ＋ secretAccessKey 兩個欄位——**跨 repo 契約**：lg-laravel 側會用
# 自己的 ExternalSecret 讀這個路徑把它暴露給 agent workload，欄位名稱
# 是它定的，不要改；bucket＝devName 時這個路徑正好落在
# deny-agent-external-secrets 的 allowedPrefix（agent 自己的子樹）
# 裡）。跟共用 app-user 的差別：app-user 是「能力全開＋Deny 已知內部
# bucket」的共用備援（見 rustfs-install.yml），這裡是每桶一把、只及
# 自己的最小權限憑證。IAM/encode 這段**無條件每次都跑**（self-heal，
# 跟 metrics-reader-datausage 同一個理由；policy create/attach 重跑
# 冪等已在真機驗證過，見 CLAUDE.md bucket-exporter 段）——所以既有
# bucket 不再提前 exit 0，而是跳過 mkdir、繼續核對 IAM。
#
# 逆向操作是隔壁的 remove-bucket.sh（刪 bucket 目錄＋IAM user＋policy
# ＋這把 OpenBao 憑證）；agent 整體退場（SA＋OpenBao 子樹）是
# ~/k3s/day2/agent-removal.sh，兩者刻意分開——bucket 是資料，SA 是
# 身份，毀滅性不同級。
#
# 用途：動態新增一個 RustFS bucket，不需要回頭改 var/rustfs.yaml、不需
# 要重跑整個 VM 建置。裝機時 format-extra-disks.sh.j2 預先建好的那份
# bucket 清單（vm_rustfs_bucket_names）是給「VM 建置當下就已知」的
# bucket 用的（目前只有 forgejo-data/forgejo-db-data）；這支是給「VM
# 生命週期中途才冒出來的新需求」用的——例如要給另一個 monorepo 準備一個
# 新 bucket，讓那邊的服務自己對齊這支腳本建出來的 bucket 名稱即可，不需
# 要這個 repo 事先知道那個 monorepo 的存在。
#
# mkdir -p + chown + chmod 這三行，邏輯跟 format-extra-disks.sh.j2 對
# vm_rustfs_bucket_names 清單裡每一項做的事情一模一樣，只是從「裝機時
# 跑一次性迴圈」變成「隨時可以互動觸發一次」。故意不開放指定額外的 ACL
# 寫入者（bucket.owner 那個概念）——目前沒有任何已知的消費者需要這個，
# 等真的有需求再加，不先猜。
#
# 不需要另外接 trigger-rustfs-backup.sh——那支腳本自己的說明已經寫明
# 「bucket 名稱不寫死，直接掃 $STORAGE_ROOT 底下實際存在的子目錄」，
# 這裡新建出來的 bucket，下一次 rclone-backup.timer 觸發時會自動被納入
# 備份，不需要額外設定。

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 root 執行這支程式（task rustfs:append 會自動 sudo）" >&2
  exit 1
fi

STORAGE_ROOT="/var/lib/rustfs" # 跟 trigger-rustfs-backup.sh/vm_rustfs_storage_mount_path 同一個字面值

# 原本（互動入口專用的年代）沒有這個防呆；開放非互動呼叫後值得擋：
# 掛載點不在（format-extra-disks 還沒跑、或 use_nas/磁碟配置異常）時
# mkdir -p 會默默把 bucket 建在根檔案系統上，RustFS 看不到、還吃根碟。
if [ ! -d "$STORAGE_ROOT" ]; then
  echo "錯誤：${STORAGE_ROOT} 不存在——RustFS 的儲存分割區還沒掛好，不在根檔案系統上亂建" >&2
  exit 1
fi

bucket_name="${1:-}"
if [ -z "$bucket_name" ]; then
  echo "你需要一個 bucket 名稱（S3 bucket 命名規則：小寫字母、數字、連字號，3-63 字元，開頭結尾不能是連字號）："
  read -r bucket_name
fi

if [ -z "$bucket_name" ]; then
  echo "錯誤：沒有輸入任何名稱" >&2
  exit 1
fi

# 2026-12-14 實機撞過的真實教訓（見 CLAUDE.md RustFS 章節）：底線名稱
# 會被 RustFS console 直接拒絕——這裡先擋掉不合法的名稱，不要等到建完
# 資料夾才發現 RustFS 自己不認。（2026-12-30 修正：舊正則把 {1,61} 整組
# 包成 optional，會放行 1 字元名稱，跟自己訊息裡宣稱的 3-63 不一致。）
if ! [[ "$bucket_name" =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]]; then
  echo "錯誤：\"${bucket_name}\" 不是合法的 S3 bucket 名稱（只能小寫字母/數字/連字號，3-63 字元，開頭結尾不能是連字號，不能有底線）" >&2
  exit 1
fi

bucket_path="${STORAGE_ROOT}/${bucket_name}"

# 措辭注意：create-sa.yml 的 changed_when 認「已建立」這個字串——既有
# 分支的訊息不要包含它。
if [ -d "$bucket_path" ]; then
  echo "bucket \"${bucket_name}\" 已經存在（${bucket_path}），沿用；繼續核對 IAM 憑證。"
else
  mkdir -p "$bucket_path"
  chown rustfs:rustfs "$bucket_path"
  chmod 0751 "$bucket_path"
  echo "bucket \"${bucket_name}\" 已建立：${bucket_path}"
  echo "下一次 rclone-backup.timer 觸發時會自動把它納入備份，不需要額外設定。"
fi

# ────────────── per-bucket 的 RustFS IAM user + OpenBao 憑證 ──────────────
# 設計與跨 repo 契約見檔案開頭 2026-12-30 那兩段。機制照抄
# rustfs-install.yml 的 app-user / otel-collector-install.yml 的
# metrics-reader（encode.sh 拿 secret、rc admin user add、自訂 policy
# create/attach 無條件重跑 self-heal），只是從 playbook task 搬成 shell
# ——這支本來就以 root 在 VM 上跑，sudo -u openbao 跟 rc 都直接可用。

ENCODE_SH=/srv/scripts/openbao/encode/openbao.sh
DECODE_CLI=/srv/scripts/openbao/decode/openbao-cli.sh
RUSTFS_S3_PORT=9000 # 跟 var/rustfs.yaml 的 rustfs_s3_port 同一個字面值（本機 loopback 綁定）

iam_user="agent-${bucket_name}"
kv_path="agent-${bucket_name}/rustfs"
policy_name="agent-${bucket_name}-bucket"

# root 帳密**唯讀**取回——一定要用 decode-cli、不能用 encode：encode 的
# 語意是「沒有就生成」，rustfs/root 不存在時它會生出一組跟 RustFS 容器
# 實際在用的值完全對不上的新帳密。讀不到＝RustFS 還沒裝好，直接中止。
if ! rustfs_root_json=$(sudo -u openbao "$DECODE_CLI" rustfs/root 2>/dev/null); then
  echo "錯誤：OpenBao 讀不到 rustfs/root——RustFS 還沒安裝完成（bootstrap-services 還沒跑到 rustfs-install？），IAM 憑證這段沒辦法做" >&2
  exit 1
fi
rustfs_root_access=$(jq -r '.access_key' <<<"$rustfs_root_json")
rustfs_root_secret=$(jq -r '.secret_key' <<<"$rustfs_root_json")

# 憑證出生即入 OpenBao（encode 冪等：第二次起回傳既有值，secret 永不
# 落地檔案）；accessKeyId 是固定字面值 agent-{bucket}（跟 app-user/
# metrics-reader「access key 不生成」同一個模式），secretAccessKey 生成。
bucket_cred_json=$(sudo -u openbao "$ENCODE_SH" "$kv_path" accessKeyId="$iam_user" secretAccessKey=generate)
bucket_access_key=$(jq -r '.accessKeyId' <<<"$bucket_cred_json")
bucket_secret_key=$(jq -r '.secretAccessKey' <<<"$bucket_cred_json")

# rc 帳密走 argv——跟 rustfs-install.yml/otel 的既有 rc 呼叫同一個
# /proc 可見性取捨（.env 的 sshpass -e 同級）。alias 名稱取
# rustfs-day2，避免跟同時在跑的 playbook 的 rustfs-local 互踩
# （rc alias 是全域狀態，存 caller 的 ~/.rc/）。
rc alias set rustfs-day2 "http://127.0.0.1:${RUSTFS_S3_PORT}" "$rustfs_root_access" "$rustfs_root_secret" >/dev/null

if rc admin user info rustfs-day2 "$bucket_access_key" >/dev/null 2>&1; then
  echo "RustFS IAM user \"${bucket_access_key}\" 已存在，沿用。"
else
  rc admin user add rustfs-day2 "$bucket_access_key" "$bucket_secret_key" >/dev/null
  echo "RustFS IAM user \"${bucket_access_key}\" 已建立。"
fi

# policy：只允許自己這個 bucket（Allow 清單跟 app-user-buckets 同一組
# action，資源從 * 收斂到這個 bucket；CreateBucket/DeleteBucket 保留——
# lg-laravel 的 deploy-day0.yml 對自己 bucket 的冪等 CreateBucket 換用
# 這組憑證後要拿 409 而不是 403）。create/attach 無條件每次跑。
policy_file=$(mktemp)
trap 'rm -f "$policy_file"' EXIT
cat > "$policy_file" <<POLICY
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "s3:CreateBucket",
        "s3:DeleteBucket",
        "s3:ListBucket",
        "s3:GetBucketLocation",
        "s3:GetObject",
        "s3:PutObject",
        "s3:DeleteObject"
      ],
      "Resource": [
        "arn:aws:s3:::${bucket_name}",
        "arn:aws:s3:::${bucket_name}/*"
      ]
    }
  ]
}
POLICY
rc admin policy create rustfs-day2 "$policy_name" "$policy_file" >/dev/null
rc admin policy attach rustfs-day2 "$policy_name" --user="$bucket_access_key" >/dev/null

echo "IAM 憑證就緒：OpenBao secret/${kv_path}（accessKeyId=${bucket_access_key}，secretAccessKey 不印——lg-laravel 側用自己的 ExternalSecret 讀這個路徑）。"
