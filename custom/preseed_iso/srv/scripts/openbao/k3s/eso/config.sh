# ESO（external-secrets，basic 層的一個 release）跟 OpenBao 之間的
# 認證常數——獨立一個子資料夾，不跟 ../config.sh（k3s 自己的 cluster
# join token）混在一起，因為是完全不同性質的兩回事：那邊存的是 k3s
# 協定裡 server/agent 互信用的一串密碼，這裡存的是真正的 Vault/OpenBao
# auth token（由 auth/token/create 核發、掛著一個 ACL policy 的 token
# 物件），讓 ESO 的 ClusterSecretStore 能夠對 OpenBao 的 API 認證自己。
#
# 跟 K3S_CLUSTER_TOKEN_KV 的待遇不一樣：那個常數被 ../generate-token.sh/
# ../rotate-token.sh/../show-token.sh 三支腳本 source，這裡的常數被
# generate-token.sh（這個子資料夾自己的那支）source。
#
# 這份檔案本身不是拿來執行的（沒有 shebang），純粹給同目錄的腳本 source。

# 持久化「目前發給 ESO 用的 OpenBao token 值」的 KV 路徑——純粹借 KV
# 當持久化層，讓 generate-token.sh 重跑時能先讀回上次發的值，不是每次
# 都核發一把新的（核發新的代表舊的變成孤兒 token，OpenBao 沒有自動
# 撤銷機制，累積下去是垃圾）。
K3S_ESO_TOKEN_KV="k3s/eso-token"

# 掛在這把 token 上的 ACL policy 名稱——範圍是整個 secret/ 樹唯讀（見
# generate-token.sh 裡實際的 policy HCL），因為 ESO 的角色是「之後任何
# ExternalSecret/ClusterExternalSecret 都可能要讀的通用橋接」，沒辦法
# 像 show-ci-token.sh 的 k3s-ci-reader 那樣先鎖定一條固定路徑——那個
# policy 服務的是另一個完全不同的消費者（k3s 端 CI 讀 Harbor 憑證），
# 範圍故意窄，跟這裡的設計目標不同，不能共用。
K3S_ESO_READER_POLICY="k3s-eso-reader"
