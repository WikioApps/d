FROM golang:1.23-alpine AS builder

WORKDIR /build

COPY <<'EOF' /build/main.go
package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"strings"
	"sync/atomic"
	"time"
)

type Config struct {
	Port          string
	User          string
	Pass          string
	MaxConcurrent int64
}

func loadConfig() Config {
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	user := os.Getenv("PROXY_USER")
	if user == "" {
		user = "admin"
	}
	pass := os.Getenv("PROXY_PASS")
	if pass == "" {
		pass = "change_this_password"
	}
	return Config{
		Port:          port,
		User:          user,
		Pass:          pass,
		MaxConcurrent: 50,
	}
}

func checkAuth(r *http.Request, expectedUser, expectedPass string) bool {
	auth := r.Header.Get("Proxy-Authorization")
	if !strings.HasPrefix(auth, "Basic ") {
		return false
	}
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(strings.TrimPrefix(auth, "Basic ")))
	if err != nil {
		return false
	}
	parts := strings.SplitN(string(raw), ":", 2)
	if len(parts) != 2 {
		return false
	}
	return parts[0] == expectedUser && parts[1] == expectedPass
}

func handleConnect(w http.ResponseWriter, r *http.Request) {
	destConn, err := net.DialTimeout("tcp", r.Host, 15*time.Second)
	if err != nil {
		http.Error(w, "Bad Gateway: "+err.Error(), http.StatusBadGateway)
		return
	}
	defer destConn.Close()

	w.WriteHeader(http.StatusOK)

	hijacker, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "Hijacking not supported", http.StatusInternalServerError)
		return
	}
	clientConn, _, err := hijacker.Hijack()
	if err != nil {
		return
	}
	defer clientConn.Close()

	done := make(chan struct{}, 2)
	go func() {
		_, _ = io.Copy(destConn, clientConn)
		done <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(clientConn, destConn)
		done <- struct{}{}
	}()
	<-done
}

func handleHTTP(w http.ResponseWriter, r *http.Request, tr *http.Transport) {
	if !r.URL.IsAbs() {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(map[string]string{
			"status": "ok",
			"format": "ip:port:user:pass",
			"note":   "Use this server as an HTTP/HTTPS proxy with Proxy-Authorization Basic auth.",
		})
		return
	}

	outReq, err := http.NewRequestWithContext(r.Context(), r.Method, r.URL.String(), r.Body)
	if err != nil {
		http.Error(w, "Bad Request", http.StatusBadRequest)
		return
	}
	for k, vals := range r.Header {
		if strings.EqualFold(k, "Proxy-Authorization") || strings.EqualFold(k, "Proxy-Connection") {
			continue
		}
		for _, v := range vals {
			outReq.Header.Add(k, v)
		}
	}

	resp, err := tr.RoundTrip(outReq)
	if err != nil {
		http.Error(w, "Upstream error: "+err.Error(), http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()

	for k, vals := range resp.Header {
		for _, v := range vals {
			w.Header().Add(k, v)
		}
	}
	w.WriteHeader(resp.StatusCode)
	_, _ = io.Copy(w, resp.Body)
}

func main() {
	cfg := loadConfig()
	var active atomic.Int64

	tr := &http.Transport{
		MaxIdleConns:        200,
		MaxIdleConnsPerHost: 50,
		IdleConnTimeout:     60 * time.Second,
		DialContext: (&net.Dialer{
			Timeout:   15 * time.Second,
			KeepAlive: 30 * time.Second,
		}).DialContext,
	}

	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.IsAbs() || r.Method == http.MethodConnect {
			if !checkAuth(r, cfg.User, cfg.Pass) {
				w.Header().Set("Proxy-Authenticate", `Basic realm="Proxy"`)
				http.Error(w, "Proxy Authentication Required", http.StatusProxyAuthRequired)
				return
			}
			cur := active.Add(1)
			defer active.Add(-1)
			if cur > cfg.MaxConcurrent {
				http.Error(w, "Too Many Connections", http.StatusTooManyRequests)
				return
			}
		}

		if r.Method == http.MethodConnect {
			handleConnect(w, r)
			return
		}
		handleHTTP(w, r, tr)
	})

	srv := &http.Server{
		Addr:              "0.0.0.0:" + cfg.Port,
		Handler:           handler,
		ReadHeaderTimeout: 10 * time.Second,
	}

	log.Printf("Auth proxy listening on 0.0.0.0:%s as UID %d (user=%s)", cfg.Port, os.Getuid(), cfg.User)
	if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatalf("server error: %v", err)
	}
}
EOF

CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /tmp/proxy main.go

FROM alpine:3.20

ENV PORT=8080 \
    PROXY_USER=admin \
    PROXY_PASS=change_this_password

WORKDIR /app
COPY --from=builder /tmp/proxy /app/proxy
RUN chown -R 1000:1000 /app && chmod 755 /app/proxy

USER 1000

EXPOSE 8080
CMD ["/app/proxy"]
