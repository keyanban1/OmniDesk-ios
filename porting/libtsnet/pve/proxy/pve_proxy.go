package proxy

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"me.wsen.scrcpy-tsnet/pve/applog"
	"me.wsen.scrcpy-tsnet/pve/router"
)

// PVEProxy forwards HTTP REST API calls and WebSocket streams (noVNC / termproxy)
// to the active Proxmox VE route with transparent authentication and TLS handling.
type PVEProxy struct {
	router   *router.Router
	logger   *applog.Logger
	upgrader websocket.Upgrader
}

// NewPVEProxy creates a PVEProxy bound to the provided Router.
func NewPVEProxy(r *router.Router, logger *applog.Logger) *PVEProxy {
	return &PVEProxy{
		router: r,
		logger: logger,
		upgrader: websocket.Upgrader{
			ReadBufferSize:  32 * 1024,
			WriteBufferSize: 32 * 1024,
			// Loopback bridge requests are already gated by the bridge auth token.
			CheckOrigin: func(r *http.Request) bool { return true },
			// Preserve subprotocols such as "binary" requested by noVNC.
			Subprotocols: []string{"binary"},
		},
	}
}

// ServeHTTP handles HTTP API forwarding under prefix "/_bridge/pve".
func (p *PVEProxy) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	route, targetURL, transport, cfg, err := p.router.Active()
	if err != nil {
		writeJSONError(w, http.StatusServiceUnavailable, err.Error())
		return
	}

	subPath := strings.TrimPrefix(req.URL.Path, "/_bridge/pve")
	if subPath == "" {
		subPath = "/"
	}

	start := time.Now()
	rp := &httputil.ReverseProxy{
		Transport: transport,
		Director: func(outReq *http.Request) {
			outReq.URL.Scheme = targetURL.Scheme
			outReq.URL.Host = targetURL.Host
			outReq.URL.Path = singleJoiningSlash(targetURL.Path, subPath)
			outReq.URL.RawQuery = req.URL.RawQuery
			outReq.Host = targetURL.Host

			// Strip local bridge headers before forwarding upstream.
			outReq.Header.Del("X-Bridge-Token")
			injectPVEAuth(outReq.Header, cfg.Auth, outReq.Method)
		},
		ModifyResponse: func(resp *http.Response) error {
			latMs := time.Since(start).Milliseconds()
			if latMs < 1 {
				latMs = 1
			}
			p.router.RecordLatency(route, latMs)
			resp.Header.Set("X-PVE-Route", string(route))
			resp.Header.Set("X-PVE-Latency-Ms", strconv.FormatInt(latMs, 10))
			return nil
		},
		ErrorHandler: func(rw http.ResponseWriter, req *http.Request, proxyErr error) {
			if errors.Is(proxyErr, context.Canceled) || errors.Is(req.Context().Err(), context.Canceled) {
				p.logger.Log("DEBUG", "proxy", "HTTP %s %s via %s canceled by client", req.Method, subPath, route)
				return
			}
			p.logger.Error("proxy", "HTTP %s %s via %s failed: %v", req.Method, subPath, route, proxyErr)
			writeJSONError(rw, http.StatusBadGateway, fmt.Sprintf("upstream (%s) error: %v", route, proxyErr))
		},
	}

	rp.ServeHTTP(w, req)
}

// ServeWebSocket upgrades a local WebSocket connection at "/_bridge/ws/pve"
// and tunnels frames bidirectionally to Proxmox VE's vncwebsocket endpoint.
//
// Required query parameter:
//   - targetPath: upstream path such as /api2/json/nodes/pve/qemu/100/vncwebsocket
//
// All other query parameters (port, vncticket, etc.) are forwarded verbatim to upstream,
// except the local bridge "token" parameter which is stripped.
func (p *PVEProxy) ServeWebSocket(w http.ResponseWriter, req *http.Request) {
	route, targetURL, cfg, dialFn, tlsCfg, err := p.router.ActiveDialSnapshot()
	if err != nil {
		writeJSONError(w, http.StatusServiceUnavailable, err.Error())
		return
	}

	q := req.URL.Query()
	targetPath := strings.TrimSpace(q.Get("targetPath"))
	if targetPath == "" || !strings.HasPrefix(targetPath, "/") {
		writeJSONError(w, http.StatusBadRequest, "missing or invalid targetPath query parameter")
		return
	}
	q.Del("targetPath")
	q.Del("token")

	wsScheme := "wss"
	if targetURL.Scheme == "http" {
		wsScheme = "ws"
	}
	upstreamURL := url.URL{
		Scheme:   wsScheme,
		Host:     targetURL.Host,
		Path:     singleJoiningSlash(targetURL.Path, targetPath),
		RawQuery: q.Encode(),
	}

	upstreamHeaders := http.Header{}
	upstreamHeaders.Set("Origin", fmt.Sprintf("%s://%s", targetURL.Scheme, targetURL.Host))
	injectPVEAuth(upstreamHeaders, cfg.Auth, http.MethodGet)

	dialer := &websocket.Dialer{
		NetDialContext:   dialFn,
		TLSClientConfig:  tlsCfg,
		HandshakeTimeout: 15 * time.Second,
		ReadBufferSize:   32 * 1024,
		WriteBufferSize:  32 * 1024,
	}
	if reqSubprotos := websocket.Subprotocols(req); len(reqSubprotos) > 0 {
		dialer.Subprotocols = reqSubprotos
	}

	p.logger.Info("ws", "dialing upstream %s via %s", targetPath, route)
	upstreamConn, resp, err := dialer.DialContext(req.Context(), upstreamURL.String(), upstreamHeaders)
	if err != nil {
		detail := fmt.Sprintf("websocket dial upstream (%s) failed: %v", route, err)
		if resp != nil {
			body, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
			resp.Body.Close()
			detail = fmt.Sprintf("%s (HTTP %d: %s)", detail, resp.StatusCode, strings.TrimSpace(string(body)))
		}
		p.logger.Error("ws", "%s", detail)
		writeJSONError(w, http.StatusBadGateway, detail)
		return
	}
	defer upstreamConn.Close()

	clientUpgrader := p.upgrader
	if negotiated := upstreamConn.Subprotocol(); negotiated != "" {
		clientUpgrader.Subprotocols = []string{negotiated}
	} else {
		clientUpgrader.Subprotocols = nil
	}

	clientConn, err := clientUpgrader.Upgrade(w, req, nil)
	if err != nil {
		return
	}
	defer clientConn.Close()

	// Bidirectional pump with synchronized shutdown, write serialization, and keepalive deadlines.
	var closeOnce sync.Once
	done := make(chan struct{})
	closeBoth := func() {
		closeOnce.Do(func() {
			close(done)
			_ = clientConn.Close()
			_ = upstreamConn.Close()
		})
	}

	var clientWriteMu sync.Mutex
	var upstreamWriteMu sync.Mutex

	const wsIdleReadTimeout = 90 * time.Second
	const wsWriteTimeout = 20 * time.Second
	const wsPingInterval = 25 * time.Second

	_ = clientConn.SetReadDeadline(time.Now().Add(wsIdleReadTimeout))
	clientConn.SetPongHandler(func(string) error {
		_ = clientConn.SetReadDeadline(time.Now().Add(wsIdleReadTimeout))
		return nil
	})
	_ = upstreamConn.SetReadDeadline(time.Now().Add(wsIdleReadTimeout))
	upstreamConn.SetPongHandler(func(string) error {
		_ = upstreamConn.SetReadDeadline(time.Now().Add(wsIdleReadTimeout))
		return nil
	})

	go func() {
		select {
		case <-req.Context().Done():
			closeBoth()
		case <-done:
		}
	}()

	go func() {
		ticker := time.NewTicker(wsPingInterval)
		defer ticker.Stop()
		for {
			select {
			case <-done:
				return
			case <-ticker.C:
				clientWriteMu.Lock()
				_ = clientConn.SetWriteDeadline(time.Now().Add(wsWriteTimeout))
				err1 := clientConn.WriteMessage(websocket.PingMessage, nil)
				clientWriteMu.Unlock()
				if err1 != nil {
					closeBoth()
					return
				}
				upstreamWriteMu.Lock()
				_ = upstreamConn.SetWriteDeadline(time.Now().Add(wsWriteTimeout))
				err2 := upstreamConn.WriteMessage(websocket.PingMessage, nil)
				upstreamWriteMu.Unlock()
				if err2 != nil {
					closeBoth()
					return
				}
			}
		}
	}()

	errCh := make(chan error, 2)
	go func() {
		errCh <- pumpWS(upstreamConn, &upstreamWriteMu, clientConn, wsIdleReadTimeout, wsWriteTimeout)
	}()
	go func() {
		errCh <- pumpWS(clientConn, &clientWriteMu, upstreamConn, wsIdleReadTimeout, wsWriteTimeout)
	}()

	<-errCh
	closeBoth()
	<-errCh
}

func pumpWS(dst *websocket.Conn, dstMu *sync.Mutex, src *websocket.Conn, readTimeout, writeTimeout time.Duration) error {
	for {
		_ = src.SetReadDeadline(time.Now().Add(readTimeout))
		msgType, data, err := src.ReadMessage()
		if err != nil {
			return err
		}
		dstMu.Lock()
		_ = dst.SetWriteDeadline(time.Now().Add(writeTimeout))
		wErr := dst.WriteMessage(msgType, data)
		dstMu.Unlock()
		if wErr != nil {
			return wErr
		}
	}
}

func injectPVEAuth(h http.Header, auth router.AuthConfig, method string) {
	// Respect caller-provided Authorization if explicitly sent (e.g. login probe).
	switch strings.ToLower(strings.TrimSpace(auth.Type)) {
	case "token":
		if auth.TokenID != "" && auth.TokenSecret != "" {
			h.Set("Authorization", fmt.Sprintf("PVEAPIToken=%s=%s", auth.TokenID, auth.TokenSecret))
		}
	case "ticket":
		if auth.Ticket != "" {
			h.Set("Cookie", "PVEAuthCookie="+auth.Ticket)
		}
		if auth.CSRFToken != "" && method != http.MethodGet && method != http.MethodHead {
			h.Set("CSRFPreventionToken", auth.CSRFToken)
		}
	}
}

func singleJoiningSlash(a, b string) string {
	aslash := strings.HasSuffix(a, "/")
	bslash := strings.HasPrefix(b, "/")
	switch {
	case aslash && bslash:
		return a + b[1:]
	case !aslash && !bslash:
		if a == "" {
			return "/" + b
		}
		return a + "/" + b
	}
	return a + b
}

func writeJSONError(w http.ResponseWriter, status int, msg string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"error": msg,
	})
}
