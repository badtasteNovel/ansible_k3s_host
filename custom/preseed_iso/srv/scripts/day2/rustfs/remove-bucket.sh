#!/bin/bash
set -euo pipefail

# append-bucket.sh 的逆向操作（2026-12-30，跟 per-bucket IAM 同一批
# 使用者定案）：把 append-bucket 建立的三樣東西全部拆掉——
#   ① RustFS IAM user「agent-{bucket}」＋ policy「agent-{bucket}-bucket」
#   ② OpenBao 的 secret/agent-{bucket}/rustfs 憑證（只刪這一把，不碰
#      agent-{bucket}/ 子樹的其他 key——那是身份層的東西，歸
#      ~/k3s/day2/agent-removal.sh 管；兩邊都冪等，重疊無害）
#   ③ bucket 目錄本身（$STORAGE_ROOT 第一層資料夾）——**連同裡面所有
#      資料**，這是整個流程裡唯一不可逆的一步，所以確認方式是要求
#      把 bucket 名稱原樣打一遍，不是 y/N
# 順序刻意是「先撤憑證、再刪資料」——反過來的話，刪資料的當下仍有
# 有效憑證能往裡面寫。
#
# 跟 agent-removal 的分工：bucket 是資料、SA 是身份，毀滅性不同級，
# 刻意兩支分開（agent 退場不一定要清資料；清資料也不一定是 agent 退場，
# 例如純粹收掉一個 monorepo 的 bucket）。
#
# 這支只有互動入口（task rustfs:remove 會 sudo 進來）——毀滅性操作
# 不開非互動參數模式，不給任何腳本無人值守地呼叫。

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 root 執行這支程式（task rustfs:remove 會自動 sudo）" >&2
  exit 1
fi

STORAGE_ROOT="/var/lib/rustfs"  # 跟 append-bucket.sh/trigger-rustfs-backup.sh 同一個字面值
RUSTFS_S3_PORT=9000             # 跟 var/rustfs.yaml 的 rustfs_s3_port 同一個字面值
DECODE_CLI=/srv/scripts/openbao/decode/openbao-cli.sh
OPENBAO_DELETE=/srv/scripts/openbao/delete/openbao.sh

if [ ! -d "$STORAGE_ROOT" ]; then
  echo "錯誤：${STORAGE_ROOT} 不存在——RustFS 的儲存分割區還沒掛好" >&2
  exit 1
fi

echo "要移除哪個 bucket？目前存在的（${STORAGE_ROOT} 第一層）："
find "$STORAGE_ROOT" -mindepth 1 -maxdepth 1 -type d -printf '  %f\n' | sort
read -r bucket_name

if [ -z "$bucket_name" ]; then
  echo "錯誤：沒有輸入任何名稱" >&2
  exit 1
fi
if ! [[ "$bucket_name" =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]]; then
  echo "錯誤：\"${bucket_name}\" 不是合法的 S3 bucket 名稱" >&2
  exit 1
fi

bucket_path="${STORAGE_ROOT}/${bucket_name}"
iam_user="agent-${bucket_name}"
policy_name="agent-${bucket_name}-bucket"
kv_path="agent-${bucket_name}/rustfs"

echo ""
echo "即將移除："
echo "  - RustFS IAM user「${iam_user}」＋ policy「${policy_name}」（存在才刪）"
echo "  - OpenBao 的 secret/${kv_path}（存在才刪）"
if [ -d "$bucket_path" ]; then
  echo "  - ${bucket_path} 連同裡面所有資料（⚠️ 不可逆；已跑過的備份不會跟著消失）"
else
  echo "  - bucket 目錄不存在（${bucket_path}），只清 IAM/OpenBao 殘留"
fi
echo ""
echo "確認請把 bucket 名稱原樣再打一遍（其他輸入＝取消）："
read -r confirm
if [ "$confirm" != "$bucket_name" ]; then
  echo "輸入不一致，已取消，什麼都沒動。"
  exit 0
fi

# ① 撤 IAM——rustfs/root 讀不到（RustFS 沒裝過）就跳過這段而不是中止：
# 這支是清理工具，殘缺狀態（例如 append-bucket 中途失敗過）也要能收尾。
# rc 的 detach/rm 對不存在的對象會報錯，逐一 || true＋訊息，不讓一個
# 缺席擋住後面的步驟。
if rustfs_root_json=$(sudo -u openbao "$DECODE_CLI" rustfs/root 2>/dev/null); then
  rustfs_root_access=$(jq -r '.access_key' <<<"$rustfs_root_json")
  rustfs_root_secret=$(jq -r '.secret_key' <<<"$rustfs_root_json")
  rc alias set rustfs-day2 "http://127.0.0.1:${RUSTFS_S3_PORT}" "$rustfs_root_access" "$rustfs_root_secret" >/dev/null
  rc admin policy detach rustfs-day2 "$policy_name" --user="$iam_user" >/dev/null 2>&1 \
    && echo "已解除 policy 附加：${policy_name} ⇸ ${iam_user}" \
    || echo "（policy 附加不存在，跳過）"
  rc admin policy rm rustfs-day2 "$policy_name" >/dev/null 2>&1 \
    && echo "已刪除 policy：${policy_name}" \
    || echo "（policy 不存在，跳過）"
  rc admin user rm rustfs-day2 "$iam_user" >/dev/null 2>&1 \
    && echo "已刪除 IAM user：${iam_user}" \
    || echo "（IAM user 不存在，跳過）"
else
  echo "（OpenBao 讀不到 rustfs/root——RustFS 沒裝過或沒起來，跳過 IAM 清理）"
fi

# ② 刪 OpenBao 憑證（delete/openbao.sh 自己冪等：不存在就安靜結束）
sudo -u openbao "$OPENBAO_DELETE" "$kv_path"

# ③ 刪資料目錄
if [ -d "$bucket_path" ]; then
  rm -rf "$bucket_path"
  echo "已刪除 bucket 目錄：${bucket_path}"
fi

echo "bucket「${bucket_name}」已移除。"
