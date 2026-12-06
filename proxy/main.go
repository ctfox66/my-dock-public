// health-proxy —— 平台健康检查前置代理
//
// 背景：Xray 的 XHTTP 入站对不匹配 path 或缺少 padding 参数的请求一律返回 404/400，
// 永远不会对裸 GET / 返回 200，导致平台健康探测判定"不在线"。
//
// 本代理占据平台注入的 $PORT：
//   - /ws 开头的请求（XHTTP 隧道流量）原样转发给 127.0.0.1:8081 的 xray
//   - 其余任何路径（含 /、/healthz、随机探测路径）一律返回 200 OK
//
// 仅依赖 Go 标准库。监听端同时接受 HTTP/1.1 与 h2c（明文 HTTP/2），
// 上游固定用 HTTP/1.1，XHTTP 的 packet-up / stream-up 在 h1 下工作正常。
package main

import (
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"strings"
	"time"
)

const (
	// xray 固定监听回环上的这个端口
	upstreamURL = "http://127.0.0.1:8081"
	// XHTTP 隧道路径前缀，必须与 xray.json 的 xhttpSettings.path 一致
	tunnelPath = "/ws"
)

// isTunnelPath 严格匹配 /ws 与 /ws/...，避免 /ws-not-tunnel 这类路径被误转到 xray
// 而得到 404，让健康探测保持在 200。
func isTunnelPath(p string) bool {
	return p == tunnelPath || strings.HasPrefix(p, tunnelPath+"/")
}

func main() {
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}

	target, err := url.Parse(upstreamURL)
	if err != nil {
		log.Fatalf("invalid upstream %q: %v", upstreamURL, err)
	}

	proxy := httputil.NewSingleHostReverseProxy(target)
	// 用 Rewrite 而不是 Director：Director 模式下 ReverseProxy 会强制追加
	// X-Forwarded-For，而 xray 未配 trustedXForwardedFor 时会刷警告。
	// 这里同时剥掉客户端可能伪造的转发头。
	// Rewrite 与 Director 互斥，必须把默认的 Director 置空。
	proxy.Director = nil
	proxy.Rewrite = func(pr *httputil.ProxyRequest) {
		pr.SetURL(target)
		pr.Out.Host = target.Host
		for _, h := range []string{"X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Proto", "Forwarded"} {
			pr.Out.Header.Del(h)
		}
	}
	proxy.Transport = &http.Transport{
		DialContext: (&net.Dialer{
			Timeout:   10 * time.Second,
			KeepAlive: 30 * time.Second,
		}).DialContext,
		MaxIdleConns:        512,
		MaxIdleConnsPerHost: 512,
		IdleConnTimeout:     90 * time.Second,
		// XHTTP 下行的响应体本身就是数据流，禁用压缩避免多一层缓冲
		DisableCompression: true,
		// 明文上游，显式不尝试 h2
		ForceAttemptHTTP2: false,
	}
	// 每个 chunk 立刻下发，否则 XHTTP 长连接下行会被攒批
	proxy.FlushInterval = -1
	proxy.ErrorLog = log.New(os.Stderr, "proxy: ", log.LstdFlags)

	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if isTunnelPath(r.URL.Path) {
			proxy.ServeHTTP(w, r)
			return
		}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(http.StatusOK)
		if r.Method != http.MethodHead {
			_, _ = w.Write([]byte("ok\n"))
		}
	})

	// 同时接受 HTTP/1.1 与 h2c：平台边缘可能以明文 HTTP/2 回源
	protocols := new(http.Protocols)
	protocols.SetHTTP1(true)
	protocols.SetUnencryptedHTTP2(true)

	srv := &http.Server{
		Addr:    "0.0.0.0:" + port,
		Handler: mux,
		// 不能设置 ReadTimeout / WriteTimeout，否则会切断 XHTTP 长连接
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       120 * time.Second,
		Protocols:         protocols,
	}

	log.Printf("health-proxy listening on 0.0.0.0:%s (tunnel %s[/...] -> %s)", port, tunnelPath, upstreamURL)
	if err := srv.ListenAndServe(); err != nil {
		log.Fatalf("health-proxy failed: %v", err)
	}
}
