package proxy

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/gorilla/websocket"
	"me.wsen.scrcpy-tsnet/pve/router"
)

func TestHTTPProxyAuthInjection(t *testing.T) {
	var gotAuth, gotCookie, gotCSRF string
	upstream := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		gotCookie = r.Header.Get("Cookie")
		gotCSRF = r.Header.Get("CSRFPreventionToken")
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"data":{"version":"8.3"}}`))
	}))
	defer upstream.Close()

	r := router.NewRouter(nil)
	if err := r.Configure(router.TargetConfig{
		ServerID:         "pve-1",
		LanURL:           upstream.URL,
		RouteMode:        router.RouteLAN,
		AllowInsecureTLS: true,
		Auth: router.AuthConfig{
			Type:        "token",
			TokenID:     "root@pam!ios",
			TokenSecret: "secret-uuid",
		},
	}); err != nil {
		t.Fatalf("configure: %v", err)
	}

	p := NewPVEProxy(r, nil)
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/_bridge/pve/api2/json/version", nil)
	p.ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if gotAuth != "PVEAPIToken=root@pam!ios=secret-uuid" {
		t.Fatalf("unexpected Authorization header: %q", gotAuth)
	}

	// Switch to ticket auth and send POST to check Cookie + CSRF header.
	r.UpdateAuth(router.AuthConfig{
		Type:      "ticket",
		Ticket:    "PVE:root@pam:ABC",
		CSRFToken: "CSRF-123",
	})
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "/_bridge/pve/api2/json/nodes/pve/qemu/100/status/start", nil)
	p.ServeHTTP(rec, req)

	if gotCookie != "PVEAuthCookie=PVE:root@pam:ABC" {
		t.Fatalf("unexpected Cookie header: %q", gotCookie)
	}
	if gotCSRF != "CSRF-123" {
		t.Fatalf("unexpected CSRFPreventionToken header: %q", gotCSRF)
	}
}

func TestWebSocketProxyTunnel(t *testing.T) {
	upgrader := websocket.Upgrader{CheckOrigin: func(r *http.Request) bool { return true }}
	var gotAuth, gotPort, gotTicket, gotRawQuery string

	upstream := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		gotPort = r.URL.Query().Get("port")
		gotTicket = r.URL.Query().Get("vncticket")
		gotRawQuery = r.URL.RawQuery
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer conn.Close()
		mt, msg, err := conn.ReadMessage()
		if err != nil {
			return
		}
		_ = conn.WriteMessage(mt, append([]byte("echo:"), msg...))
	}))
	defer upstream.Close()

	r := router.NewRouter(nil)
	if err := r.Configure(router.TargetConfig{
		ServerID:         "pve-ws",
		LanURL:           upstream.URL,
		RouteMode:        router.RouteLAN,
		AllowInsecureTLS: true,
		Auth: router.AuthConfig{
			Type:        "token",
			TokenID:     "root@pam!ws",
			TokenSecret: "ws-secret",
		},
	}); err != nil {
		t.Fatalf("configure: %v", err)
	}

	p := NewPVEProxy(r, nil)
	bridgeSrv := httptest.NewServer(http.HandlerFunc(p.ServeWebSocket))
	defer bridgeSrv.Close()

	// Ensure base64 '+' in vncticket (encoded as %2B) survives intact to upstream as %2B.
	wsURL := "ws" + strings.TrimPrefix(bridgeSrv.URL, "http") +
		"/_bridge/ws/pve?targetPath=/api2/json/nodes/pve/lxc/101/vncwebsocket&port=5900&vncticket=PVEVNC%3A6759%3Aab%2Bcd%2Fef%3D%3D"

	clientConn, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatalf("dial proxy ws: %v", err)
	}
	defer clientConn.Close()

	if err := clientConn.WriteMessage(websocket.TextMessage, []byte("hello")); err != nil {
		t.Fatalf("write ws: %v", err)
	}
	_, reply, err := clientConn.ReadMessage()
	if err != nil {
		t.Fatalf("read ws: %v", err)
	}
	if string(reply) != "echo:hello" {
		t.Fatalf("expected echo:hello, got %q", string(reply))
	}
	if gotAuth != "PVEAPIToken=root@pam!ws=ws-secret" {
		t.Fatalf("expected auth header on upstream ws, got %q", gotAuth)
	}
	if gotPort != "5900" {
		t.Fatalf("expected port=5900 forwarded, got %q", gotPort)
	}
	if gotTicket != "PVEVNC:6759:ab+cd/ef==" {
		t.Fatalf("expected exact vncticket with '+', got %q (raw=%q)", gotTicket, gotRawQuery)
	}
	if !strings.Contains(gotRawQuery, "%2B") {
		t.Fatalf("expected %%2B in upstream raw query, got %q", gotRawQuery)
	}
}
