#!/bin/bash
set -euo pipefail

# srv/scripts/day2/ 的第一支腳本——跟 jobs/<domain>/（給 cronjob/systemd
# timer 觸發用）是不同範疇：day2/ 放的是裝機後、VM 生命週期中操作者會
# 手動互動執行的維運腳本。這支只需要問一個值（bucket 名稱），用純
# bash 的 read 就夠，不需要像 bootstrap-sudo/bootstrap-services/
# k3s-form 那樣額外編譯一個 Go + huh 的表單二進位檔。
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

echo "你需要一個 bucket 名稱（S3 bucket 命名規則：小寫字母、數字、連字號，3-63 字元，開頭結尾不能是連字號）："
read -r bucket_name

if [ -z "$bucket_name" ]; then
  echo "錯誤：沒有輸入任何名稱" >&2
  exit 1
fi

# 2026-12-14 實機撞過的真實教訓（見 CLAUDE.md RustFS 章節）：底線名稱
# 會被 RustFS console 直接拒絕——這裡先擋掉不合法的名稱，不要等到建完
# 資料夾才發現 RustFS 自己不認。
if ! [[ "$bucket_name" =~ ^[a-z0-9]([a-z0-9-]{1,61}[a-z0-9])?$ ]]; then
  echo "錯誤：\"${bucket_name}\" 不是合法的 S3 bucket 名稱（只能小寫字母/數字/連字號，3-63 字元，開頭結尾不能是連字號，不能有底線）" >&2
  exit 1
fi

bucket_path="${STORAGE_ROOT}/${bucket_name}"

if [ -d "$bucket_path" ]; then
  echo "bucket \"${bucket_name}\" 已經存在（${bucket_path}），不需要重複建立。"
  exit 0
fi

mkdir -p "$bucket_path"
chown rustfs:rustfs "$bucket_path"
chmod 0751 "$bucket_path"

echo "bucket \"${bucket_name}\" 已建立：${bucket_path}"
echo "下一次 rclone-backup.timer 觸發時會自動把它納入備份，不需要額外設定。"
