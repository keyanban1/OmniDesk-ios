package server

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestBridgeServerLifecycleAndAuth(t *testing.T) {
	srv, err := New(Config{StateDir: t.TempDir()})
	if err != nil {
		t.Fatalf("new server: %v", err)
	}
	info, err := srv.Start("127.0.0.1:0")
	if err != nil {
		t.Fatalf("start server: %v", err)
	}
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = srv.Stop(ctx)
	}()

	baseURL := fmt.Sprintf("http://127.0.0.1:%d", info.Port)

	// 1. Unauthorized request to /_bridge/health must be rejected.
	resp, err := http.Get(baseURL + "/_bridge/health")
	if err != nil {
		t.Fatalf("get health without token: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 without token, got %d", resp.StatusCode)
	}

	// 2. Authorized request succeeds.
	req, _ := http.NewRequest(http.MethodGet, baseURL+"/_bridge/health", nil)
	req.Header.Set("X-Bridge-Token", info.Token)
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("get health with token: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 with token, got %d", resp.StatusCode)
	}

	// 3. Embedded noVNC and xterm index.html are served.
	for _, asset := range []string{"/_bridge/novnc/index.html", "/_bridge/xterm/index.html"} {
		resp, err = http.Get(baseURL + asset)
		if err != nil {
			t.Fatalf("get %s: %v", asset, err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("expected 200 for %s, got %d", asset, resp.StatusCode)
		}
	}

	// 3b. Logs endpoint returns entries and clear empties them.
	logReq, _ := http.NewRequest(http.MethodGet, baseURL+"/_bridge/logs?limit=50", nil)
	logReq.Header.Set("X-Bridge-Token", info.Token)
	resp, err = http.DefaultClient.Do(logReq)
	if err != nil {
		t.Fatalf("get logs: %v", err)
	}
	var logSnap struct {
		Total int `json:"total"`
	}
	_ = json.NewDecoder(resp.Body).Decode(&logSnap)
	resp.Body.Close()
	if logSnap.Total == 0 {
		t.Fatalf("expected at least 1 startup log entry")
	}

	clrReq, _ := http.NewRequest(http.MethodPost, baseURL+"/_bridge/logs/clear", nil)
	clrReq.Header.Set("X-Bridge-Token", info.Token)
	resp, err = http.DefaultClient.Do(clrReq)
	if err != nil {
		t.Fatalf("clear logs: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on clear logs, got %d", resp.StatusCode)
	}

	// 4. Configure & proxy to a fake PVE TLS server.
	pveSrv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"data":{"release":"8.3"}}`))
	}))
	defer pveSrv.Close()

	cfgBody, _ := json.Marshal(map[string]any{
		"serverId":         "srv-1",
		"lanUrl":           pveSrv.URL,
		"routeMode":        "auto",
		"allowInsecureTls": true,
		"auth": map[string]any{
			"type": "none",
		},
	})
	cfgReq, _ := http.NewRequest(http.MethodPost, baseURL+"/_bridge/target/configure", bytes.NewReader(cfgBody))
	cfgReq.Header.Set("X-Bridge-Token", info.Token)
	resp, err = http.DefaultClient.Do(cfgReq)
	if err != nil {
		t.Fatalf("configure target: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on configure, got %d", resp.StatusCode)
	}

	pveReq, _ := http.NewRequest(http.MethodGet, baseURL+"/_bridge/pve/api2/json/version", nil)
	pveReq.Header.Set("X-Bridge-Token", info.Token)
	resp, err = http.DefaultClient.Do(pveReq)
	if err != nil {
		t.Fatalf("proxy pve: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on proxied PVE call, got %d", resp.StatusCode)
	}
	if !strings.EqualFold(resp.Header.Get("X-PVE-Route"), "lan") {
		t.Fatalf("expected X-PVE-Route=lan, got %q", resp.Header.Get("X-PVE-Route"))
	}
}

func TestBridgeServerRecoverAfterOSClosesListener(t *testing.T) {
	srv, err := New(Config{StateDir: t.TempDir()})
	if err != nil {
		t.Fatalf("new server: %v", err)
	}
	info, err := srv.Start("127.0.0.1:0")
	if err != nil {
		t.Fatalf("start server: %v", err)
	}
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = srv.Stop(ctx)
	}()

	// Simulate iOS background suspension revoking the underlying TCP listener socket.
	srv.mu.Lock()
	if srv.listener != nil {
		_ = srv.listener.Close()
	}
	srv.mu.Unlock()

	recovered := srv.EnsureListening()
	if recovered.Error != "" || recovered.Port <= 0 {
		t.Fatalf("expected EnsureListening to recover listener, got %+v", recovered)
	}
	if recovered.Token != info.Token {
		t.Fatalf("expected token to remain unchanged after recovery")
	}

	req, _ := http.NewRequest(http.MethodGet, fmt.Sprintf("http://127.0.0.1:%d/_bridge/health", recovered.Port), nil)
	req.Header.Set("X-Bridge-Token", recovered.Token)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("health after recovery failed: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 after recovery, got %d", resp.StatusCode)
	}
}
