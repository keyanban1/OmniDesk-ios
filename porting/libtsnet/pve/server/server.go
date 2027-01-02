package server

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"me.wsen.scrcpy-tsnet/dockerpilot"
	"me.wsen.scrcpy-tsnet/pve/applog"
	"me.wsen.scrcpy-tsnet/pve/proxy"
	"me.wsen.scrcpy-tsnet/pve/router"
	"me.wsen.scrcpy-tsnet/pve/tsadapter"
	"me.wsen.scrcpy-tsnet/pve/webassets"
	"me.wsen.scrcpy-tsnet/proxyweb"
	"me.wsen.scrcpy-tsnet/shellpilot"
	"me.wsen.scrcpy-tsnet/vaultpilot"
)

// Config holds initialization options for the local bridge server.
type Config struct {
	StateDir       string `json:"stateDir"`
	LogDir         string `json:"logDir,omitempty"`
	BindAddr       string `json:"bindAddr,omitempty"`       // default "127.0.0.1:0"
	Token          string `json:"token,omitempty"`          // optional fixed token for local debugging
	LoggingEnabled *bool  `json:"loggingEnabled,omitempty"` // defaults to true
}

// StartInfo is returned to the host app after starting the bridge server.
type StartInfo struct {
	Port  int    `json:"port"`
	Token string `json:"token"`
	Error string `json:"error,omitempty"`
}

// BridgeServer hosts the local loopback HTTP/WebSocket API used by Flutter.
type BridgeServer struct {
	mu       sync.Mutex
	token    string
	port     int
	bindAddr string
	stopped  bool
	listener net.Listener
	httpSrv  *http.Server
	logger   *applog.Logger
	tsMgr    tsadapter.Controller
	router   *router.Router
	pveProxy    *proxy.PVEProxy
	proxyWeb    *proxyweb.Relay
	dockerPilot *dockerpilot.Manager
	shellPilot  *shellpilot.Manager
	vaultPilot  *vaultpilot.Manager
}

// New creates a BridgeServer with default tsnet manager and rotating file logger.
func New(cfg Config) (*BridgeServer, error) {
	logDir := cfg.LogDir
	if logDir == "" && cfg.StateDir != "" {
		logDir = cfg.StateDir
	}
	logger := applog.New(logDir)
	if cfg.LoggingEnabled != nil {
		logger.SetEnabled(*cfg.LoggingEnabled)
	}
	tsMgr := tsadapter.NewSharedController(cfg.StateDir, logger)
	srv, err := NewWithDialer(tsMgr, tsMgr, logger)
	if err != nil {
		return nil, err
	}
	if strings.TrimSpace(cfg.Token) != "" {
		srv.token = strings.TrimSpace(cfg.Token)
	}
	return srv, nil
}

// NewWithDialer creates a BridgeServer with an injectable Tailscale dialer (for tests).
func NewWithDialer(tsMgr tsadapter.Controller, dialer tsadapter.Dialer, logger *applog.Logger) (*BridgeServer, error) {
	tok, err := generateToken()
	if err != nil {
		return nil, err
	}
	r := router.NewRouter(dialer)
	p := proxy.NewPVEProxy(r, logger)
	pw := proxyweb.NewRelay(dialer, logger)
	dp := dockerpilot.NewManager(dialer, logger)
	sp := shellpilot.NewManager(dialer, logger)
	vp := vaultpilot.NewManager(dialer, logger)

	return &BridgeServer{
		token:       tok,
		logger:      logger,
		tsMgr:       tsMgr,
		router:      r,
		pveProxy:    p,
		proxyWeb:    pw,
		dockerPilot: dp,
		shellPilot:  sp,
		vaultPilot:  vp,
	}, nil
}

// Start begins listening on loopback (127.0.0.1:0 by default) and returns StartInfo.
func (s *BridgeServer) Start(bindAddr string) (StartInfo, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.listener != nil && !s.stopped {
		return StartInfo{Port: s.port, Token: s.token}, nil
	}

	if strings.TrimSpace(bindAddr) == "" {
		bindAddr = "127.0.0.1:0"
	}
	s.bindAddr = bindAddr
	s.stopped = false
	s.logger.Reopen()

	ln, port, err := s.bindListenerLocked(0)
	if err != nil {
		return StartInfo{Error: err.Error()}, err
	}

	httpSrv := s.newHTTPServer()
	s.listener = ln
	s.port = port
	s.httpSrv = httpSrv

	go s.serveLoop(ln, httpSrv)

	s.logger.Info("server", "bridge server listening on 127.0.0.1:%d", s.port)
	return StartInfo{
		Port:  s.port,
		Token: s.token,
	}, nil
}

// EnsureListening checks whether the loopback HTTP listener is actively accepting
// connections (iOS background suspension frequently revokes listening TCP sockets).
// If the listener was closed by the OS, it transparently rebinds (preferring the
// existing port) while preserving Tailscale, Router, and log state.
func (s *BridgeServer) EnsureListening() StartInfo {
	s.mu.Lock()
	port := s.port
	stopped := s.stopped
	token := s.token
	s.mu.Unlock()

	if stopped {
		return StartInfo{Error: "bridge server is stopped"}
	}

	if port > 0 && loopbackPortAlive(port) {
		return StartInfo{Port: port, Token: token}
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if s.stopped {
		return StartInfo{Error: "bridge server is stopped"}
	}
	if s.port > 0 && loopbackPortAlive(s.port) {
		return StartInfo{Port: s.port, Token: s.token}
	}

	oldPort := s.port
	if s.listener != nil {
		_ = s.listener.Close()
		s.listener = nil
	}
	if s.httpSrv != nil {
		_ = s.httpSrv.Close()
		s.httpSrv = nil
	}

	ln, newPort, err := s.bindListenerLocked(oldPort)
	if err != nil {
		s.logger.Error("server", "failed to recover loopback listener: %v", err)
		return StartInfo{Error: err.Error()}
	}

	httpSrv := s.newHTTPServer()
	s.listener = ln
	s.port = newPort
	s.httpSrv = httpSrv
	go s.serveLoop(ln, httpSrv)

	s.logger.Info("server", "recovered bridge listener on 127.0.0.1:%d (prev=%d)", newPort, oldPort)
	return StartInfo{
		Port:  s.port,
		Token: s.token,
	}
}

func (s *BridgeServer) newHTTPServer() *http.Server {
	return &http.Server{
		Handler:           s.buildMux(),
		ReadHeaderTimeout: 15 * time.Second,
	}
}

func (s *BridgeServer) bindListenerLocked(preferredPort int) (net.Listener, int, error) {
	if preferredPort > 0 {
		if ln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", preferredPort)); err == nil {
			if tcpAddr, ok := ln.Addr().(*net.TCPAddr); ok {
				return ln, tcpAddr.Port, nil
			}
			_ = ln.Close()
		}
	}
	addr := s.bindAddr
	if strings.TrimSpace(addr) == "" {
		addr = "127.0.0.1:0"
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return nil, 0, err
	}
	tcpAddr, ok := ln.Addr().(*net.TCPAddr)
	if !ok {
		_ = ln.Close()
		return nil, 0, errors.New("unexpected listener address")
	}
	return ln, tcpAddr.Port, nil
}

func (s *BridgeServer) serveLoop(ln net.Listener, httpSrv *http.Server) {
	for {
		err := httpSrv.Serve(ln)
		if err == nil || errors.Is(err, http.ErrServerClosed) {
			return
		}

		s.mu.Lock()
		if s.stopped || s.listener != ln {
			s.mu.Unlock()
			return
		}
		oldPort := s.port
		_ = ln.Close()
		s.listener = nil
		s.httpSrv = nil
		s.mu.Unlock()

		s.logger.Warn("server", "bridge listener exited (%v); attempting loopback rebind", err)

		var newLn net.Listener
		var newPort int
		var bindErr error
		backoff := 150 * time.Millisecond
		for attempt := 0; attempt < 6; attempt++ {
			s.mu.Lock()
			if s.stopped || s.listener != nil {
				// Stopped or already recovered by EnsureListening().
				s.mu.Unlock()
				return
			}
			newLn, newPort, bindErr = s.bindListenerLocked(oldPort)
			if bindErr == nil {
				newSrv := s.newHTTPServer()
				s.listener = newLn
				s.port = newPort
				s.httpSrv = newSrv
				s.mu.Unlock()

				s.logger.Info("server", "auto-rebound bridge listener on 127.0.0.1:%d", newPort)
				ln = newLn
				httpSrv = newSrv
				break
			}
			s.mu.Unlock()
			time.Sleep(backoff)
			if backoff < time.Second {
				backoff *= 2
			}
		}
		if bindErr != nil {
			s.logger.Error("server", "auto-rebind failed after retries: %v", bindErr)
			return
		}
	}
}

func loopbackPortAlive(port int) bool {
	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), 150*time.Millisecond)
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

// Stop gracefully closes the HTTP server and embedded Tailscale node.
func (s *BridgeServer) Stop(ctx context.Context) error {
	s.mu.Lock()
	s.stopped = true
	srv := s.httpSrv
	ln := s.listener
	s.httpSrv = nil
	s.listener = nil
	s.mu.Unlock()

	var firstErr error
	if srv != nil {
		if err := srv.Shutdown(ctx); err != nil && !errors.Is(err, http.ErrServerClosed) {
			firstErr = err
		}
	} else if ln != nil {
		_ = ln.Close()
	}
	if s.logger != nil {
		_ = s.logger.Close()
	}

	if s.proxyWeb != nil {
		s.proxyWeb.Stop()
	}
	if s.dockerPilot != nil {
		s.dockerPilot.Stop()
	}
	if s.shellPilot != nil {
		s.shellPilot.Stop()
	}
	if s.vaultPilot != nil {
		s.vaultPilot.Stop()
	}

	if s.tsMgr != nil {
		if err := s.tsMgr.Stop(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// Token returns the bridge's bearer token.
func (s *BridgeServer) Token() string {
	return s.token
}

// Port returns the bound loopback port.
func (s *BridgeServer) Port() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.port
}

func (s *BridgeServer) buildMux() http.Handler {
	mux := http.NewServeMux()

	// Embedded offline noVNC & xterm.js static frontend assets.
	mux.Handle("/_bridge/novnc/", http.StripPrefix("/_bridge/novnc/", webassets.NoVNCHandler()))
	mux.Handle("/_bridge/xterm/", http.StripPrefix("/_bridge/xterm/", webassets.XtermHandler()))

	// Authenticated control, logs, and proxy endpoints.
	mux.Handle("/_bridge/health", s.requireAuth(http.HandlerFunc(s.handleHealth)))
	mux.Handle("/_bridge/logs", s.requireAuth(http.HandlerFunc(s.handleLogs)))
	mux.Handle("/_bridge/logs/clear", s.requireAuth(http.HandlerFunc(s.handleLogsClear)))
	mux.Handle("/_bridge/logs/config", s.requireAuth(http.HandlerFunc(s.handleLogsConfig)))
	mux.Handle("/_bridge/ts/start", s.requireAuth(http.HandlerFunc(s.handleTSStart)))
	mux.Handle("/_bridge/ts/stop", s.requireAuth(http.HandlerFunc(s.handleTSStop)))
	mux.Handle("/_bridge/ts/logout", s.requireAuth(http.HandlerFunc(s.handleTSLogout)))
	mux.Handle("/_bridge/ts/status", s.requireAuth(http.HandlerFunc(s.handleTSStatus)))
	mux.Handle("/_bridge/ts/wake", s.requireAuth(http.HandlerFunc(s.handleTSWake)))

	mux.Handle("/_bridge/target/configure", s.requireAuth(http.HandlerFunc(s.handleTargetConfigure)))
	mux.Handle("/_bridge/target/auth", s.requireAuth(http.HandlerFunc(s.handleTargetAuth)))
	mux.Handle("/_bridge/route/probe", s.requireAuth(http.HandlerFunc(s.handleRouteProbe)))
	mux.Handle("/_bridge/route/mode", s.requireAuth(http.HandlerFunc(s.handleRouteMode)))
	mux.Handle("/_bridge/route/state", s.requireAuth(http.HandlerFunc(s.handleRouteState)))

	mux.Handle("/_bridge/ws/pve", s.requireAuth(http.HandlerFunc(s.pveProxy.ServeWebSocket)))
	mux.Handle("/_bridge/pve/", s.requireAuth(s.pveProxy))

	mux.Handle("/_bridge/proxyweb/configure", s.requireAuth(http.HandlerFunc(s.handleProxyWebConfigure)))
	mux.Handle("/_bridge/proxyweb/state", s.requireAuth(http.HandlerFunc(s.handleProxyWebState)))
	mux.Handle("/_bridge/proxyweb/test", s.requireAuth(http.HandlerFunc(s.handleProxyWebTest)))
	mux.Handle("/_bridge/proxyweb/media/probe", s.requireAuth(http.HandlerFunc(s.handleProxyWebMediaProbe)))
	mux.Handle("/_bridge/proxyweb/media/download-stream", s.requireAuth(http.HandlerFunc(s.handleProxyWebMediaDownloadStream)))

	mux.Handle("/_bridge/docker/", s.requireAuth(http.StripPrefix("/_bridge/docker", s.dockerPilot)))
	mux.Handle("/_bridge/shell/", s.requireAuth(http.StripPrefix("/_bridge/shell", s.shellPilot)))
	mux.Handle("/_bridge/vault/", s.requireVaultAuth(http.StripPrefix("/_bridge/vault", s.vaultPilot)))

	return withLoopbackCORS(mux)
}

func withLoopbackCORS(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		origin := r.Header.Get("Origin")
		if origin != "" {
			if parsed, err := url.Parse(origin); err == nil && parsed.Scheme == "http" {
				host := strings.ToLower(parsed.Hostname())
				if host == "localhost" || host == "127.0.0.1" {
					w.Header().Set("Access-Control-Allow-Origin", origin)
					w.Header().Set("Vary", "Origin")
					w.Header().Set("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS")
					w.Header().Set("Access-Control-Allow-Headers", "Content-Type, X-Bridge-Token, Authorization")
					if r.Method == http.MethodOptions {
						w.WriteHeader(http.StatusNoContent)
						return
					}
				}
			}
		}
		next.ServeHTTP(w, r)
	})
}

func (s *BridgeServer) requireAuth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		supplied := r.Header.Get("X-Bridge-Token")
		if supplied == "" {
			supplied = r.URL.Query().Get("token")
		}
		if subtle.ConstantTimeCompare([]byte(supplied), []byte(s.token)) != 1 {
			writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "unauthorized bridge token"})
			return
		}
		next.ServeHTTP(w, r)
	})
}

// requireVaultAuth enforces strict header-only master token authentication on all
// VaultPilot control/mutation endpoints, while allowing path-scoped read-only HMAC
// tokens (?token=vs1.<hmac> / ?token=vh1.<hmac>) exclusively on /stream and /hls.
func (s *BridgeServer) requireVaultAuth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hdr := r.Header.Get("X-Bridge-Token")
		if hdr != "" && subtle.ConstantTimeCompare([]byte(hdr), []byte(s.token)) == 1 {
			next.ServeHTTP(w, r)
			return
		}

		subPath := strings.TrimPrefix(r.URL.Path, "/_bridge/vault")
		qTok := r.URL.Query().Get("token")
		if qTok != "" && (r.Method == http.MethodGet || r.Method == http.MethodHead) {
			if subPath == "/stream" || strings.HasPrefix(subPath, "/stream/") {
				mountID := r.URL.Query().Get("mountId")
				filePath := r.URL.Query().Get("path")
				if vaultpilot.VerifyScopedStreamToken(s.token, qTok, mountID, filePath) ||
					subtle.ConstantTimeCompare([]byte(qTok), []byte(s.token)) == 1 {
					next.ServeHTTP(w, r)
					return
				}
			} else if strings.HasPrefix(subPath, "/hls/") {
				rel := strings.TrimPrefix(subPath, "/hls/")
				parts := strings.SplitN(rel, "/", 2)
				if len(parts) == 2 && parts[0] != "" {
					if vaultpilot.VerifyScopedHLSToken(s.token, qTok, parts[0]) ||
						subtle.ConstantTimeCompare([]byte(qTok), []byte(s.token)) == 1 {
						next.ServeHTTP(w, r)
						return
					}
				}
			}
		}

		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "unauthorized bridge token"})
	})
}

func (s *BridgeServer) handleHealth(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"version": "1.0.0",
		"route":   s.router.State().ActiveRoute,
	})
}

func (s *BridgeServer) handleLogs(w http.ResponseWriter, r *http.Request) {
	limit := 500
	if raw := r.URL.Query().Get("limit"); raw != "" {
		if v, err := strconv.Atoi(raw); err == nil && v >= 0 {
			limit = v
		}
	}
	writeJSON(w, http.StatusOK, s.logger.Snapshot(limit))
}

func (s *BridgeServer) handleLogsClear(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	if err := s.logger.Clear(); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *BridgeServer) handleLogsConfig(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var payload struct {
		Enabled bool `json:"enabled"`
	}
	if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	s.logger.SetEnabled(payload.Enabled)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "enabled": s.logger.IsEnabled()})
}

func (s *BridgeServer) handleTSStart(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var cfg tsadapter.StartConfig
	if err := json.NewDecoder(r.Body).Decode(&cfg); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	if err := s.tsMgr.Start(cfg); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, s.tsMgr.Status(r.Context()))
}

func (s *BridgeServer) handleTSStop(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	if err := s.tsMgr.Stop(); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, s.tsMgr.Status(r.Context()))
}

func (s *BridgeServer) handleTSLogout(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	if err := s.tsMgr.Logout(r.Context()); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, s.tsMgr.Status(r.Context()))
}

func (s *BridgeServer) handleTSStatus(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.tsMgr.Status(r.Context()))
}

func (s *BridgeServer) handleTSWake(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var payload struct {
		ForceReconnectIfIdle bool `json:"forceReconnectIfIdle"`
	}
	if r.Body != nil {
		_ = json.NewDecoder(r.Body).Decode(&payload)
	}
	writeJSON(w, http.StatusOK, s.tsMgr.EnsureOnlineWithOptions(r.Context(), payload.ForceReconnectIfIdle))
}

func (s *BridgeServer) handleTargetConfigure(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var cfg router.TargetConfig
	if err := json.NewDecoder(r.Body).Decode(&cfg); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	if err := s.router.Configure(cfg); err != nil {
		s.logger.Error("router", "configure failed: %v", err)
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	st := s.router.State()
	s.logger.Info("router", "configured target=%s mode=%s active=%s", cfg.ServerID, cfg.RouteMode, st.ActiveRoute)
	writeJSON(w, http.StatusOK, st)
}

func (s *BridgeServer) handleTargetAuth(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var auth router.AuthConfig
	if err := json.NewDecoder(r.Body).Decode(&auth); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	s.router.UpdateAuth(auth)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *BridgeServer) handleRouteProbe(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	state := s.router.Probe(r.Context())
	s.logger.Info("router", "probe complete active=%s latency=%dms mode=%s", state.ActiveRoute, state.LatencyMs, state.Mode)
	for kind, pr := range state.Probes {
		if pr.Reachable {
			s.logger.Info("router", "  route=%s reachable latency=%dms", kind, pr.LatencyMs)
		} else {
			s.logger.Warn("router", "  route=%s unreachable err=%s", kind, pr.Error)
		}
	}
	writeJSON(w, http.StatusOK, state)
}

func (s *BridgeServer) handleRouteMode(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var payload struct {
		Mode router.RouteKind `json:"mode"`
	}
	if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	state, err := s.router.SetMode(payload.Mode)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error(), "state": state})
		return
	}
	writeJSON(w, http.StatusOK, state)
}

func (s *BridgeServer) handleRouteState(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.router.State())
}

func (s *BridgeServer) handleProxyWebConfigure(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var cfg proxyweb.RelayConfig
	if err := json.NewDecoder(r.Body).Decode(&cfg); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	state, err := s.proxyWeb.Configure(cfg)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error(), "state": state})
		return
	}
	writeJSON(w, http.StatusOK, state)
}

func (s *BridgeServer) handleProxyWebState(w http.ResponseWriter, r *http.Request) {
	state, err := s.proxyWeb.EnsureListening()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error(), "state": state})
		return
	}
	writeJSON(w, http.StatusOK, state)
}

func (s *BridgeServer) handleProxyWebTest(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var cfg proxyweb.RelayConfig
	if err := json.NewDecoder(r.Body).Decode(&cfg); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, s.proxyWeb.TestUpstream(r.Context(), cfg))
}

func (s *BridgeServer) handleProxyWebMediaProbe(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var req proxyweb.MediaProbeRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, s.proxyWeb.ProbeMedia(r.Context(), req))
}

func (s *BridgeServer) handleProxyWebMediaDownloadStream(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var req proxyweb.MediaDownloadRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}

	w.Header().Set("Content-Type", "application/x-ndjson")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	flusher, _ := w.(http.Flusher)

	var mu sync.Mutex
	emit := func(ev proxyweb.MediaDownloadEvent) {
		mu.Lock()
		defer mu.Unlock()
		b, err := json.Marshal(ev)
		if err != nil {
			return
		}
		_, _ = w.Write(append(b, '\n'))
		if flusher != nil {
			flusher.Flush()
		}
	}

	s.proxyWeb.DownloadMediaStream(r.Context(), req, emit)
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func generateToken() (string, error) {
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}
