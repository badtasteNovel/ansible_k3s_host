{{- /*
node-local-dns 的完整自訂 Corefile（透過 config.customConfig 整份取代 chart 自動產生的版本，
見 node-local-dns chart templates/configmap.yaml：customConfig 非空時用 tpl 渲染、完全取代
下面 4 個自動產生的區塊，不是疊加）——逐字抄自
/var/projects/lg-laravel/deploy/values/node-local-dns/dns.tpl，前 4 個區塊（cluster.local /
in-addr.arpa / ip6.arpa / 全域 catch-all）的邏輯完全不變，改版時才好對照上游 diff。

這份檔案本身是 Helm chart 的 tpl() 輸入（不是 Helmfile 自己的 Go template 輸入）——它是透過
node-local-dns.yaml 的 {{ readFile "dns.tpl" }} 以函式回傳值的方式整段讀進去的，不是直接寫在
那份 values 檔案的原始文字裡：Helmfile 會把每一份 values 檔案的原始文字整份當 Go template
渲染過一次才當 YAML 解析（連 "#" 開頭的註解都不例外，network.yaml/var/k3s.yaml 自己的開頭
都有同一個教訓的說明），如果把這裡下面這些雙大括號語法直接貼進 node-local-dns.yaml 的原始
文字裡，會被 Helmfile 自己的 template engine 當真的運算式解析掉——但 readFile 回傳的字串是
「函式回傳值」，不是模板原始文字的一部分，Go template 不會對回傳值再做第二次模板解析，所以
透過 readFile 帶進來的這份檔案才能安全保留這些雙大括號語法給 Helm 自己的 tpl() 在之後真正
解析（跟 config.bindIp/config.localDns 這些既有 key 使用同一個機制）。

customDomains 跟參考專案的 schema 不一樣——這是這個專案自己改過的部分，下面單獨說明：

參考專案的 customDomains 是 {name, target} 的清單，每筆用 rewrite 把 name 改寫成 target
（一個 *.svc.cluster.local 名字）、再 forward 給 __PILLAR__CLUSTER__DNS__——因為它那邊這些
自訂網域全部對應到它自己叢集裡的 Traefik Service，rewrite-then-forward 讓 CoreDNS 自己的
kubernetes plugin 幫忙查出 Service IP。

這個專案的 k3s 叢集沒有對應的東西：dex/harbor/forgejo/rustfs/perses 這些 *.internal 網域
全部是 control-panel VM 上 caddy-proxy（podman 服務）在處理，不是這個叢集裡的 in-cluster
Service，這個 helmfile 套件目前也沒有裝任何 ingress/gateway chart（見 CLAUDE.md k3s 那段
的完整說明）。所以 rewrite-to-service 這招在這裡沒有東西可以 rewrite 到——customDomains
改成純 hostname 的清單（不是 {name, target}），每一個都用 CoreDNS 的 hosts plugin 直接
答覆成 dnsTargetIp 這個固定位址（這台 VM 自己的 wg-cluster 位址），不透過 forward/rewrite，
因為目標從頭到尾都是同一個 IP，不是另一個要再查一次的 DNS 名字。

目前的清單＝7 個 *.svc.internal 固定別名（service-aliases.yaml 來的，機器消費者用）
＋ dexHostname（操作者填的 Dex hostname，唯一的非別名項目——argo-workflows pod 拿
OIDC issuer 做 discovery/驗 token 要解析它，issuer 為什麼不能用固定別名見
node-local-dns.yaml.gotmpl 開頭 2026-12-31「部分翻案」那段），值全部由
day0/install.yml 以 --state-values-set 帶進來；之後其他層
（basic/monitor/day1）如果也有 pod 需要用 hostname 連回這台 VM 既有的 podman 服務，
照同一個模式加進 customDomains 即可，不需要碰這份 dns.tpl。
*/ -}}
{{ .Values.config.dnsDomain }}:53 {
    errors
    cache {
            success 9984 30
            denial 9984 5
        {{- if .Values.config.prefetch.enabled}}
            prefetch {{ .Values.config.prefetch.amount }} {{ .Values.config.prefetch.duration }} {{ .Values.config.prefetch.percentage }}
        {{- end }}
    }
    reload
    loop
{{- if .Values.config.bindIp }}
    bind {{ .Values.config.localDns }} {{ .Values.config.dnsServer }}
{{- else }}
    bind 0.0.0.0
{{- end }}
    forward . __PILLAR__CLUSTER__DNS__ {
            {{ .Values.config.commProtocol }}
    }
{{- if .Values.config.noIPv6Lookups }}
    template IN AAAA {
            rcode NOERROR
    }
{{- end }}
    prometheus :9253
    health :{{ .Values.config.healthPort }}
    }
in-addr.arpa:53 {
    errors
{{- if .Values.config.prefetch.enabled}}
    cache 30 {
            prefetch {{ .Values.config.prefetch.amount }} {{ .Values.config.prefetch.duration }} {{ .Values.config.prefetch.percentage }}
    }
{{- else }}
    cache 30
{{- end }}
    reload
    loop
{{- if .Values.config.bindIp }}
    bind {{ .Values.config.localDns }} {{ .Values.config.dnsServer }}
{{- else }}
    bind 0.0.0.0
{{- end }}
    forward . __PILLAR__CLUSTER__DNS__ {
            {{ .Values.config.commProtocol }}
    }
{{- if .Values.config.noIPv6Lookups }}
    template IN AAAA {
            rcode NOERROR
    }
{{- end }}
    prometheus :9253
    }
ip6.arpa:53 {
    errors
{{- if .Values.config.prefetch.enabled}}
    cache 30 {
            prefetch {{ .Values.config.prefetch.amount }} {{ .Values.config.prefetch.duration }} {{ .Values.config.prefetch.percentage }}
    }
{{- else }}
    cache 30
{{- end }}
    reload
    loop
{{- if .Values.config.bindIp }}
    bind {{ .Values.config.localDns }} {{ .Values.config.dnsServer }}
{{- else }}
    bind 0.0.0.0
{{- end }}
    forward . __PILLAR__CLUSTER__DNS__ {
            {{ .Values.config.commProtocol }}
    }
{{- if .Values.config.noIPv6Lookups }}
    template IN AAAA {
            rcode NOERROR
    }
{{- end }}
    prometheus :9253
    }
{{- range $host := .Values.customDomains }}
{{ $host }}:53 {
    errors
    cache 30
    reload
    loop
{{- if $.Values.config.bindIp }}
    bind {{ $.Values.config.localDns }} {{ $.Values.config.dnsServer }}
{{- else }}
    bind 0.0.0.0
{{- end }}
    {{- /* hosts 一定要給明確的空 FILE（/dev/null）：CoreDNS hosts plugin 不帶
    FILE 參數時預設讀 /etc/hosts，而 node-local-dns 是 hostNetwork pod，讀到的
    是「節點自己的」/etc/hosts——install_harbor=false 的 VM 上 dns-apply.sh
    prefer-basic 寫了 harbor.svc.internal → wg-basic 的 .1（給主機端工具用的），
    會被合併進 DNS 答案變成兩筆 A record 且外部那筆固定排第一，叢集內 client
    因此繞過本機 caddy 直連外部 Harbor 的 caddy——對面憑證鏈是「同名但不同鑰」
    的 root 簽的，只信 caddy-local-ca 的 CI pod 直接 TLS 驗證失敗（2026-12-31
    真機 stage VM 撞過：ci-build-push 的 oauth token POST 噴 x509 ECDSA
    verification failure）。/dev/null 讓 inline 條目成為叢集端唯一事實來源，
    主機端/叢集端兩個解析域保持隔離。 */}}
    hosts /dev/null {
            {{ $.Values.dnsTargetIp }} {{ $host }}
            fallthrough
    }
    prometheus :9253
    }
{{- end }}
.:53 {
    errors
{{- if .Values.config.prefetch.enabled}}
    cache 30 {
            prefetch {{ .Values.config.prefetch.amount }} {{ .Values.config.prefetch.duration }} {{ .Values.config.prefetch.percentage }}
    }
{{- else }}
    cache 30
{{- end }}
    reload
    loop
{{- if .Values.config.bindIp }}
    bind {{ .Values.config.localDns }} {{ .Values.config.dnsServer }}
{{- else }}
    bind 0.0.0.0
{{- end }}
    forward . __PILLAR__UPSTREAM__SERVERS__
    prometheus :9253
{{- if .Values.config.noIPv6Lookups }}
    template IN AAAA {
            rcode NOERROR
    }
{{- end }}
    }
