package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"strconv"
	"time"

	"github.com/minio/minio-go/v7/pkg/signer"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

// 補 RustFS 沒有透過 OTLP 送出的指標（bucket 數、各 bucket 物件數）——RustFS 的 OTLP
// metrics 只有 rustfs_capacity_current_bytes（全叢集已用容量），細項資料只能透過 admin
// API 查，見官方文件說明。
//
// **2026-12-16 這支檔案偏離了「逐位元組照抄 lg-laravel」的既有慣例（使用者確認同
// 意）**：原本用 madmin-go（MinIO 官方 admin SDK）呼叫 DataUsageInfo，假設 RustFS 在
// /minio/admin/v3 這個路徑上會維持 MinIO wire-compatible 的 camelCase 回傳格式
// （RustFS 自己的 /rustfs/admin/v3 路徑回的是 snake_case，當初判斷 madmin-go 解不
// 動，所以選了前者）——這個假設是錯的：在 range VM 上用自己簽的 AWS SigV4 請求直接
// 打過這兩條路徑，回傳的 JSON **逐字一樣**，都是 snake_case（buckets_count/
// buckets_usage/objects_count 這些欄位），不是只有原生路徑才這樣。madmin-go 的
// DataUsageInfo struct 預期的是 camelCase/PascalCase，Go 的 encoding/json 在找不到
// 完全對應欄位時會退而求其次做不分大小寫比對，但底線命名跟駝峰命名中間差了底線這個
// 字元，這個 fallback 救不了，所以 BucketsCount 這個欄位永遠停在 Go 的零值
// （0）——不會報錯，其他沒被用到的欄位看起來一切正常，只有這個數字一直是 0，merge
// 進 Prometheus 之後完全看不出跟「連線失敗」的差異（這一輪同時還真的修好了另一個
// 疊加的問題——metrics-reader 這個 RustFS admin 使用者原本掛的 readonly policy
// 權限不夠，見 otel-collector-install.yml 開頭的完整說明——兩個問題疊在一起，先修好
// 權限才發現底下還有這一層命名格式的問題）。
//
// 改成直接打 RustFS 原生的 /rustfs/admin/v3/datausageinfo，不透過 madmin-go 的
// AdminClient（它的 URL 組裝邏輯寫死 /minio/admin/v3 這個 base path，RelPath 只是
// 接在後面，換不掉前綴，沒辦法用來打原生路徑），改用 minio-go/v7/pkg/signer 的
// SignV4（同一個專案既有的依賴——madmin-go 本來就是靠它簽名，這裡只是直接借來用，
// 不需要另外拉一個新的第三方套件）自己簽一個 GET 請求，解析成跟實機抓到的真實回應
// 逐欄位對上的 snake_case struct，不是整份 DataUsageInfo 的完整欄位都接——這支
// exporter 只需要 buckets_count/buckets_usage[*].objects_count 這兩組數字，其他欄位
// 用不到就不定義，json.Unmarshal 對沒定義的欄位本來就會直接忽略，不會因為少定義而
// 解析失敗。
var (
	bucketTotal = prometheus.NewGauge(prometheus.GaugeOpts{
		Name: "rustfs_bucket_total",
		Help: "目前 RustFS 上的 bucket 數量",
	})
	bucketObjectsTotal = prometheus.NewGaugeVec(prometheus.GaugeOpts{
		Name: "rustfs_bucket_objects_total",
		Help: "RustFS 各 bucket 的物件數量",
	}, []string{"bucket"})
)

// 只接這支 exporter 真的要用的兩組數字，其餘欄位（total_capacity/scanner_cycle/
// object_size_histogram 等等）故意不定義——json.Unmarshal 看到 struct 沒宣告的
// JSON 欄位會直接跳過，不需要照抄整份官方回應的完整 schema。
type dataUsageInfoResponse struct {
	BucketsCount int64 `json:"buckets_count"`
	BucketsUsage map[string]struct {
		ObjectsCount int64 `json:"objects_count"`
	} `json:"buckets_usage"`
}

func main() {
	endpoint := getenv("RUSTFS_ENDPOINT", "rustfs-svc.rustfs.svc.cluster.local:9000")
	accessKey := os.Getenv("RUSTFS_ACCESS_KEY")
	secretKey := os.Getenv("RUSTFS_SECRET_KEY")
	region := getenv("RUSTFS_REGION", "us-east-1") // 跟 rc admin info cluster 實機回報的 Region 一致，RustFS 預設值

	pollSeconds, err := strconv.Atoi(getenv("POLL_INTERVAL_SECONDS", "60"))
	if err != nil {
		slog.Error("invalid POLL_INTERVAL_SECONDS", "err", err)
		os.Exit(1)
	}

	client := &rustfsAdminClient{
		endpoint:  endpoint,
		accessKey: accessKey,
		secretKey: secretKey,
		region:    region,
		httpClient: &http.Client{
			Timeout: 30 * time.Second,
		},
	}

	go pollLoop(client, time.Duration(pollSeconds)*time.Second)

	http.Handle("/metrics", promhttp.Handler())
	http.HandleFunc("/health", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	})

	slog.Info("rustfs-bucket-exporter listening", "addr", ":9100")
	if err := http.ListenAndServe(":9100", nil); err != nil {
		slog.Error("http server failed", "err", err)
		os.Exit(1)
	}
}

type rustfsAdminClient struct {
	endpoint   string
	accessKey  string
	secretKey  string
	region     string
	httpClient *http.Client
}

// dataUsageInfo 直接打 RustFS 原生的 /rustfs/admin/v3/datausageinfo，手動簽
// AWS SigV4（跟 madmin-go 內部簽名同一套邏輯，見本檔案開頭的完整說明）。這裡不經過
// madmin-go 的 AdminClient，所以 capacity=true 這個查詢參數（原本 madmin-go 內建的
// DataUsageInfo() 方法會帶）繼續保留，照抄官方行為，不是這支 exporter 自己發明的。
func (c *rustfsAdminClient) dataUsageInfo(ctx context.Context) (dataUsageInfoResponse, error) {
	url := fmt.Sprintf("http://%s/rustfs/admin/v3/datausageinfo?capacity=true", c.endpoint)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return dataUsageInfoResponse{}, err
	}

	// RustFS 的原生 admin API 要求簽章請求一定要帶
	// X-Amz-Content-Sha256（空 body 時是固定值 SHA256("")）——實機測過，
	// 沒帶這個標頭 RustFS 直接 400 "missing header: x-amz-content-sha256"
	// 拒絕；signer.SignV4 本身不會自動補這個欄位，要呼叫端自己先設好再
	// 簽章。
	req.Header.Set("X-Amz-Content-Sha256", fmt.Sprintf("%x", sha256.Sum256(nil)))
	signedReq := signer.SignV4(*req, c.accessKey, c.secretKey, "", c.region)

	resp, err := c.httpClient.Do(signedReq)
	if err != nil {
		return dataUsageInfoResponse{}, err
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return dataUsageInfoResponse{}, err
	}

	if resp.StatusCode != http.StatusOK {
		return dataUsageInfoResponse{}, fmt.Errorf("rustfs admin api 回傳非 200（status=%d）：%s", resp.StatusCode, string(body))
	}

	var out dataUsageInfoResponse
	if err := json.Unmarshal(body, &out); err != nil {
		return dataUsageInfoResponse{}, err
	}
	return out, nil
}

func pollLoop(client *rustfsAdminClient, interval time.Duration) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	doRefresh := func() {
		if err := refresh(client); err != nil {
			slog.Error("refresh rustfs data usage info failed", "err", err)
		}
	}

	doRefresh()
	for range ticker.C {
		doRefresh()
	}
}

func refresh(client *rustfsAdminClient) error {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	info, err := client.dataUsageInfo(ctx)
	if err != nil {
		return err
	}

	bucketTotal.Set(float64(info.BucketsCount))
	bucketObjectsTotal.Reset()
	for bucket, usage := range info.BucketsUsage {
		bucketObjectsTotal.WithLabelValues(bucket).Set(float64(usage.ObjectsCount))
	}
	return nil
}

func init() {
	prometheus.MustRegister(bucketTotal, bucketObjectsTotal)
}

func getenv(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}
