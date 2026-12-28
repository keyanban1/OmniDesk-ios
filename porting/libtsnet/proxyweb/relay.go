package proxyweb

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"me.wsen.scrcpy-tsnet/pve/applog"
	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

const (
	socks5Version      = 0x05
	socks5AuthNone     = 0x00
	socks5AuthUserPass = 0x02
	socks5AuthNoAccept = 0xFF
	socks5CmdConnect   = 0x01
	socks5AtypIPv4     = 0x01
	socks5AtypDomain   = 0x03
	socks5AtypIPv6     = 0x04
	socks5RepSucceeded = 0x00
	socks5RepFailure   = 0x01
	socks5RepUnreach   = 0x04
	socks5RepRefused   = 0x05
	socks5RepCmdNoSupp = 0x07
	socks5RepAtypNoSup = 0x08
)

// ProxyMode defines how the ProxyWeb local relay forwards traffic.
type ProxyMode string

const (
	ModeBuiltin ProxyMode = "builtin" // No external proxy: dial target directly or via Tailscale
	ModeSOCKS5  ProxyMode = "socks5"
	ModeHTTP    ProxyMode = "http"
	ModeHTTPS   ProxyMode = "https"
)

// TransportMode defines which network path is used to reach the upstream proxy (or target in builtin mode).
type TransportMode string

const (
	TransportAuto      TransportMode = "auto"
	TransportTailscale TransportMode = "tailscale"
	TransportDirect    TransportMode = "direct"
)

// RelayConfig configures the upstream proxy and transport selection.
type RelayConfig struct {
	Mode             ProxyMode     `json:"mode"`
	Transport        TransportMode `json:"transport"`
	Host             string        `json:"host,omitempty"`
	Port             int           `json:"port,omitempty"`
	Username         string        `json:"username,omitempty"`
	Password         string        `json:"password,omitempty"`
	AllowInsecureTLS bool          `json:"allowInsecureTls,omitempty"`
}

// RelayState describes the live status of the loopback SOCKS5 relay.
type RelayState struct {
	Listening    bool          `json:"listening"`
	LocalPort    int           `json:"localPort"`
	Mode         ProxyMode     `json:"mode"`
	Transport    TransportMode `json:"transport"`
	UpstreamAddr string        `json:"upstreamAddr,omitempty"`
	LastError    string        `json:"lastError,omitempty"`
}

// TestResult reports reachability and latency to an upstream proxy configuration.
type SiteTestResult struct {
	Site       string `json:"site"`
	Reachable  bool   `json:"reachable"`
	StatusCode int    `json:"statusCode,omitempty"`
	LatencyMs  int64  `json:"latencyMs"`
	Error      string `json:"error,omitempty"`
}

type TestResult struct {
	Reachable bool             `json:"reachable"`
	LatencyMs int64            `json:"latencyMs"`
	UsedRoute string           `json:"usedRoute,omitempty"` // "direct" | "tailscale" | "auto"
	Message   string           `json:"message,omitempty"`
	Error     string           `json:"error,omitempty"`
	Sites     []SiteTestResult `json:"sites,omitempty"`
}

// Relay hosts a passwordless loopback SOCKS5 listener for WKWebView / WKDownload
// and chains connections to the configured upstream proxy or Tailscale network.
type Relay struct {
	mu           sync.RWMutex
	tsDialer           tsadapter.Dialer
	logger             *applog.Logger
	directDialer       func(ctx context.Context, network, address string) (net.Conn, error)
	siteProbeTLSConfig *tls.Config // optional test-only TLS override for probeSite

	cfg          RelayConfig
	listener     net.Listener
	localPort    int
	cancel       context.CancelFunc
	lastError    string
	serveRunning atomic.Bool
	connSem      chan struct{}
}

// NewRelay creates a Relay backed by the shared Tailscale dialer.
func NewRelay(tsDialer tsadapter.Dialer, logger *applog.Logger) *Relay {
	d := &net.Dialer{
		Timeout:   12 * time.Second,
		KeepAlive: 30 * time.Second,
	}
	return &Relay{
		tsDialer: tsDialer,
		logger:   logger,
		directDialer: func(ctx context.Context, network, address string) (net.Conn, error) {
			return d.DialContext(ctx, network, address)
		},
		cfg: RelayConfig{
			Mode:      ModeBuiltin,
			Transport: TransportAuto,
		},
		connSem: make(chan struct{}, 256),
	}
}

// EnsureListening ensures the loopback SOCKS5 listener is active (re-binding if iOS
// reclaimed the socket during background suspension).
func (r *Relay) EnsureListening() (RelayState, error) {
	r.mu.Lock()
	ln := r.listener
	port := r.localPort
	r.mu.Unlock()

	if ln != nil && port > 0 && r.serveRunning.Load() && isPortAlive(port) {
		return r.State(), nil
	}

	r.mu.Lock()
	defer r.mu.Unlock()

	if r.listener != nil && r.localPort > 0 && r.serveRunning.Load() && isPortAlive(r.localPort) {
		return r.stateLocked(), nil
	}

	oldPort := r.localPort
	r.stopListenerLocked()

	newLn, newPort, err := bindLoopback(oldPort)
	if err != nil {
		r.lastError = err.Error()
		return r.stateLocked(), err
	}

	ctx, cancel := context.WithCancel(context.Background())
	r.listener = newLn
	r.localPort = newPort
	r.cancel = cancel
	r.lastError = ""
	r.serveRunning.Store(true)

	if r.logger != nil {
		r.logger.Info("proxyweb", "SOCKS5 relay listening on 127.0.0.1:%d (mode=%s transport=%s)",
			newPort, r.cfg.Mode, r.cfg.Transport)
	}
	go r.serveLoop(ctx, newLn)
	return r.stateLocked(), nil
}

// Configure validates and applies a new RelayConfig, ensuring the local relay is listening.
func (r *Relay) Configure(cfg RelayConfig) (RelayState, error) {
	normalized, err := normalizeConfig(cfg)
	if err != nil {
		r.mu.Lock()
		r.lastError = err.Error()
		st := r.stateLocked()
		r.mu.Unlock()
		return st, err
	}

	r.mu.Lock()
	r.cfg = normalized
	r.lastError = ""
	r.mu.Unlock()

	return r.EnsureListening()
}

// State returns a snapshot of the current relay state.
func (r *Relay) State() RelayState {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.stateLocked()
}

// Stop shuts down the loopback SOCKS5 listener.
func (r *Relay) Stop() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.stopListenerLocked()
}

func (r *Relay) stopListenerLocked() {
	if r.cancel != nil {
		r.cancel()
		r.cancel = nil
	}
	if r.listener != nil {
		_ = r.listener.Close()
		r.listener = nil
	}
	r.localPort = 0
}

func (r *Relay) stateLocked() RelayState {
	upstream := ""
	if r.cfg.Mode != ModeBuiltin && r.cfg.Host != "" && r.cfg.Port > 0 {
		upstream = net.JoinHostPort(r.cfg.Host, strconv.Itoa(r.cfg.Port))
	}
	return RelayState{
		Listening:    r.listener != nil && r.localPort > 0,
		LocalPort:    r.localPort,
		Mode:         r.cfg.Mode,
		Transport:    r.cfg.Transport,
		UpstreamAddr: upstream,
		LastError:    r.lastError,
	}
}

// TestUpstream verifies the configured proxy handshake and independently probes Baidu and Google through it.
// Reachable means the proxy endpoint accepted its protocol handshake; Sites contains end-to-end website results.
func (r *Relay) TestUpstream(ctx context.Context, cfg RelayConfig) TestResult {
	normalized, err := normalizeConfig(cfg)
	if err != nil {
		return TestResult{Reachable: false, Error: err.Error()}
	}

	usedRoute := string(normalized.Transport)
	if normalized.Mode == ModeBuiltin {
		if normalized.Transport == TransportTailscale && (r.tsDialer == nil || !r.tsDialer.IsRunning()) {
			return TestResult{Reachable: false, UsedRoute: "tailscale", Error: "内置 Tailscale 节点尚未在线，请先在 Tailscale 设置中启动并登录"}
		}
		if normalized.Transport == TransportAuto && r.tsDialer != nil && r.tsDialer.IsRunning() {
			usedRoute = "auto"
		} else if normalized.Transport == TransportAuto {
			usedRoute = "direct"
		}
	} else {
		upstreamAddr := net.JoinHostPort(normalized.Host, strconv.Itoa(normalized.Port))
		probeCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
		defer cancel()
		start := time.Now()
		conn, route, dialErr := r.dialTransport(probeCtx, upstreamAddr, normalized.Transport)
		usedRoute = route
		if dialErr != nil {
			return TestResult{Reachable: false, UsedRoute: route, LatencyMs: time.Since(start).Milliseconds(), Error: dialErr.Error()}
		}
		_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
		switch normalized.Mode {
		case ModeSOCKS5:
			dialErr = negotiateSOCKS5Auth(conn, normalized.Username, normalized.Password)
		case ModeHTTPS:
			tlsConn := tls.Client(conn, &tls.Config{ServerName: normalized.Host, InsecureSkipVerify: normalized.AllowInsecureTLS})
			dialErr = tlsConn.HandshakeContext(probeCtx)
			if dialErr == nil {
				conn = tlsConn
			}
		case ModeHTTP:
			// A successful TCP connection is only a transport-level check. Site probes below verify CONNECT.
		}
		_ = conn.Close()
		if dialErr != nil {
			return TestResult{Reachable: false, UsedRoute: route, LatencyMs: time.Since(start).Milliseconds(), Error: fmt.Sprintf("代理握手失败: %v", dialErr)}
		}
	}

	probeCfg := normalized
	if probeCfg.Mode != ModeBuiltin && probeCfg.Transport == TransportAuto {
		switch usedRoute {
		case "tailscale":
			probeCfg.Transport = TransportTailscale
		case "direct":
			probeCfg.Transport = TransportDirect
		}
	}

	start := time.Now()
	sites := r.testSites(ctx, probeCfg)
	wallMs := time.Since(start).Milliseconds()

	// Use fastest reachable site latency so a single blocked/timed-out site doesn't inflate latency to ~8000ms.
	anySiteOK := false
	bestSiteMs := int64(0)
	firstErr := ""
	for _, s := range sites {
		if s.Reachable {
			anySiteOK = true
			if s.LatencyMs > 0 && (bestSiteMs == 0 || s.LatencyMs < bestSiteMs) {
				bestSiteMs = s.LatencyMs
			}
		} else if firstErr == "" && s.Error != "" {
			firstErr = s.Error
		}
	}
	latency := bestSiteMs
	if latency <= 0 {
		latency = wallMs
	}
	if latency < 1 {
		latency = 1
	}

	// For HTTP proxies, raw TCP connect alone does not verify proxy auth/CONNECT; require at least one site probe to pass.
	if normalized.Mode == ModeHTTP && !anySiteOK {
		errMsg := fmt.Sprintf("HTTP 代理握手/隧道验证失败（百度%s，Google%s）", siteState(sites, "www.baidu.com"), siteState(sites, "www.google.com"))
		if firstErr != "" {
			errMsg += "：" + firstErr
		}
		return TestResult{
			Reachable: false,
			LatencyMs: latency,
			UsedRoute: usedRoute,
			Sites:     sites,
			Error:     errMsg,
		}
	}

	return TestResult{
		Reachable: true,
		LatencyMs: latency,
		UsedRoute: usedRoute,
		Sites:     sites,
		Message:   fmt.Sprintf("代理握手成功；百度%s，Google%s", siteState(sites, "www.baidu.com"), siteState(sites, "www.google.com")),
	}
}

func siteState(sites []SiteTestResult, hostname string) string {
	for _, result := range sites {
		if result.Site == hostname {
			if result.Reachable {
				return "可访问"
			}
			return "不可访问"
		}
	}
	return "未测试"
}

func (r *Relay) testSites(ctx context.Context, cfg RelayConfig) []SiteTestResult {
	hosts := []string{"www.baidu.com", "www.google.com"}
	results := make([]SiteTestResult, len(hosts))
	var wg sync.WaitGroup
	for i, host := range hosts {
		wg.Add(1)
		go func(index int, site string) {
			defer wg.Done()
			results[index] = r.probeSite(ctx, cfg, site)
		}(i, host)
	}
	wg.Wait()
	return results
}

func (r *Relay) probeSite(parent context.Context, cfg RelayConfig, host string) SiteTestResult {
	result := SiteTestResult{Site: host}
	start := time.Now()
	ctx, cancel := context.WithTimeout(parent, 8*time.Second)
	defer cancel()

	// Tunnel to host:443 through the configured upstream proxy (SOCKS5 / HTTP / HTTPS)
	// via cfg.Transport (Direct / Tailscale / Auto), or directly in ModeBuiltin.
	conn, err := r.dialTargetViaConfig(ctx, cfg, host, 443)
	if err != nil {
		result.Error = err.Error()
		result.LatencyMs = time.Since(start).Milliseconds()
		return result
	}
	defer conn.Close()
	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}

	var tlsCfg *tls.Config
	if r.siteProbeTLSConfig != nil {
		tlsCfg = r.siteProbeTLSConfig.Clone()
		tlsCfg.ServerName = host
	} else {
		tlsCfg = &tls.Config{ServerName: host, MinVersion: tls.VersionTLS12}
	}

	tlsSite := tls.Client(conn, tlsCfg)
	if err = tlsSite.HandshakeContext(ctx); err != nil {
		result.Error = fmt.Sprintf("TLS 握手失败: %v", err)
		result.LatencyMs = time.Since(start).Milliseconds()
		return result
	}
	request := fmt.Sprintf("GET / HTTP/1.1\r\nHost: %s\r\nUser-Agent: OmniDesk-ProxyWeb-Test\r\nConnection: close\r\n\r\n", host)
	if _, err = io.WriteString(tlsSite, request); err != nil {
		result.Error = fmt.Sprintf("发送网页请求失败: %v", err)
		result.LatencyMs = time.Since(start).Milliseconds()
		return result
	}
	response, err := http.ReadResponse(bufio.NewReader(tlsSite), &http.Request{Method: http.MethodGet})
	if err != nil {
		result.Error = fmt.Sprintf("读取网页响应失败: %v", err)
		result.LatencyMs = time.Since(start).Milliseconds()
		return result
	}
	result.StatusCode = response.StatusCode
	_ = response.Body.Close()
	result.Reachable = response.StatusCode >= 100 && response.StatusCode <= 599
	result.LatencyMs = time.Since(start).Milliseconds()
	if !result.Reachable {
		result.Error = fmt.Sprintf("HTTP 状态码 %d", response.StatusCode)
	}
	return result
}

func (r *Relay) serveLoop(ctx context.Context, ln net.Listener) {
	defer func() {
		r.mu.Lock()
		if r.listener == ln {
			r.serveRunning.Store(false)
			_ = ln.Close()
			r.listener = nil
		}
		r.mu.Unlock()
	}()

	var tempDelay time.Duration
	for {
		conn, err := ln.Accept()
		if err != nil {
			select {
			case <-ctx.Done():
				return
			default:
				if errors.Is(err, net.ErrClosed) {
					return
				}
				// Backoff and retry transient Accept errors (e.g. EMFILE / brief socket pressure)
				if tempDelay == 0 {
					tempDelay = 10 * time.Millisecond
				} else {
					tempDelay *= 2
					if tempDelay > 500*time.Millisecond {
						tempDelay = 500 * time.Millisecond
					}
				}
				log.Printf("[ProxyWeb] Accept error (retrying in %v): %v", tempDelay, err)
				select {
				case <-time.After(tempDelay):
					continue
				case <-ctx.Done():
					return
				}
			}
		}
		tempDelay = 0
		if r.connSem != nil {
			select {
			case r.connSem <- struct{}{}:
				go func(c net.Conn) {
					defer func() { <-r.connSem }()
					r.handleClientConn(ctx, c)
				}(conn)
			default:
				_ = conn.Close()
			}
		} else {
			go r.handleClientConn(ctx, conn)
		}
	}
}

func isLoopbackTarget(host string) bool {
	h := strings.ToLower(strings.TrimSpace(host))
	if h == "localhost" {
		return true
	}
	if ip := net.ParseIP(h); ip != nil && ip.IsLoopback() {
		return true
	}
	return false
}

func closeWriteConn(c net.Conn) {
	if cw, ok := c.(interface{ CloseWrite() error }); ok {
		_ = cw.CloseWrite()
	}
}

func (r *Relay) handleClientConn(ctx context.Context, clientConn net.Conn) {
	defer clientConn.Close()
	_ = clientConn.SetDeadline(time.Now().Add(15 * time.Second))

	// 1. Local SOCKS5 greeting (passwordless loopback for WKWebView ProxyConfiguration)
	var hdr [2]byte
	if _, err := io.ReadFull(clientConn, hdr[:]); err != nil {
		return
	}
	if hdr[0] != socks5Version {
		return
	}
	nMethods := int(hdr[1])
	if nMethods <= 0 {
		_, _ = clientConn.Write([]byte{socks5Version, socks5AuthNoAccept})
		return
	}
	methods := make([]byte, nMethods)
	if _, err := io.ReadFull(clientConn, methods); err != nil {
		return
	}
	supportsNoAuth := false
	for _, m := range methods {
		if m == socks5AuthNone {
			supportsNoAuth = true
			break
		}
	}
	if !supportsNoAuth {
		_, _ = clientConn.Write([]byte{socks5Version, socks5AuthNoAccept})
		return
	}
	if _, err := clientConn.Write([]byte{socks5Version, socks5AuthNone}); err != nil {
		return
	}

	// 2. Parse CONNECT target host:port
	var req [4]byte
	if _, err := io.ReadFull(clientConn, req[:]); err != nil {
		return
	}
	if req[0] != socks5Version {
		return
	}
	if req[1] != socks5CmdConnect {
		_ = writeSOCKS5Reply(clientConn, socks5RepCmdNoSupp)
		return
	}

	targetHost, err := readSOCKS5Address(clientConn, req[3])
	if err != nil {
		_ = writeSOCKS5Reply(clientConn, socks5RepAtypNoSup)
		return
	}
	var portBuf [2]byte
	if _, err := io.ReadFull(clientConn, portBuf[:]); err != nil {
		return
	}
	targetPort := int(binary.BigEndian.Uint16(portBuf[:]))

	r.mu.RLock()
	cfg := r.cfg
	selfPort := r.localPort
	r.mu.RUnlock()

	// Prevent recursive self-dialing / loopback relay amplification DoS.
	if selfPort > 0 && targetPort == selfPort && isLoopbackTarget(targetHost) {
		_ = writeSOCKS5Reply(clientConn, socks5RepUnreach)
		return
	}

	dialCtx, dialCancel := context.WithTimeout(ctx, 18*time.Second)
	remoteConn, err := r.dialTargetViaConfig(dialCtx, cfg, targetHost, targetPort)
	dialCancel()
	if err != nil {
		if r.logger != nil {
			r.logger.Warn("proxyweb", "connect %s:%d via mode=%s transport=%s failed: %v",
				targetHost, targetPort, cfg.Mode, cfg.Transport, err)
		}
		_ = writeSOCKS5Reply(clientConn, socks5RepUnreach)
		return
	}
	defer remoteConn.Close()

	// Clear handshake deadline for full-duplex streaming (HTTP/HTTPS/WebSocket/uploads/downloads)
	_ = clientConn.SetDeadline(time.Time{})

	if err := writeSOCKS5Reply(clientConn, socks5RepSucceeded); err != nil {
		return
	}

	// Full-duplex relay with proper TCP half-close propagation and bounded drain.
	done := make(chan struct{}, 2)
	go func() {
		_, _ = io.Copy(remoteConn, clientConn)
		closeWriteConn(remoteConn)
		done <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(clientConn, remoteConn)
		closeWriteConn(clientConn)
		done <- struct{}{}
	}()

	select {
	case <-done:
		// Wait briefly for the reverse half-closed direction to finish flushing.
		drainTimer := time.NewTimer(5 * time.Second)
		select {
		case <-done:
		case <-drainTimer.C:
		case <-ctx.Done():
		}
		drainTimer.Stop()
	case <-ctx.Done():
	}
}

func (r *Relay) dialTargetViaConfig(ctx context.Context, cfg RelayConfig, targetHost string, targetPort int) (net.Conn, error) {
	if cfg.Mode == ModeBuiltin {
		targetAddr := net.JoinHostPort(targetHost, strconv.Itoa(targetPort))
		conn, _, err := r.dialTransport(ctx, targetAddr, cfg.Transport)
		return conn, err
	}

	upstreamAddr := net.JoinHostPort(cfg.Host, strconv.Itoa(cfg.Port))
	rawConn, _, err := r.dialTransport(ctx, upstreamAddr, cfg.Transport)
	if err != nil {
		return nil, err
	}

	switch cfg.Mode {
	case ModeSOCKS5:
		_ = rawConn.SetDeadline(time.Now().Add(15 * time.Second))
		if err := negotiateSOCKS5Auth(rawConn, cfg.Username, cfg.Password); err != nil {
			_ = rawConn.Close()
			return nil, err
		}
		if err := sendSOCKS5Connect(rawConn, targetHost, targetPort); err != nil {
			_ = rawConn.Close()
			return nil, err
		}
		_ = rawConn.SetDeadline(time.Time{})
		return rawConn, nil

	case ModeHTTP:
		return openHTTPConnectTunnel(ctx, rawConn, cfg, targetHost, targetPort)

	case ModeHTTPS:
		tlsConn := tls.Client(rawConn, &tls.Config{
			ServerName:         cfg.Host,
			InsecureSkipVerify: cfg.AllowInsecureTLS,
		})
		if err := tlsConn.HandshakeContext(ctx); err != nil {
			_ = rawConn.Close()
			return nil, fmt.Errorf("upstream proxy TLS handshake: %w", err)
		}
		return openHTTPConnectTunnel(ctx, tlsConn, cfg, targetHost, targetPort)

	default:
		_ = rawConn.Close()
		return nil, fmt.Errorf("unsupported proxy mode: %s", cfg.Mode)
	}
}

func (r *Relay) dialTransport(ctx context.Context, address string, mode TransportMode) (net.Conn, string, error) {
	host, _, splitErr := net.SplitHostPort(address)
	if splitErr != nil {
		host = address
	}

	switch mode {
	case TransportTailscale:
		if r.tsDialer == nil {
			return nil, "tailscale", errors.New("tailscale dialer unavailable")
		}
		if err := r.waitTailscaleIfBooting(ctx, 8*time.Second); err != nil {
			return nil, "tailscale", err
		}
		conn, err := r.tsDialer.DialContext(ctx, "tcp", address)
		return conn, "tailscale", err

	case TransportDirect:
		conn, err := r.directDialer(ctx, "tcp", address)
		return conn, "direct", err

	case TransportAuto, "":
		// 1. Tailscale CGNAT IPs (100.64.0.0/10) and MagicDNS (*.ts.net) always route via tsnet first.
		if isTailscaleTarget(host) {
			if r.tsDialer != nil {
				if err := r.waitTailscaleIfBooting(ctx, 6*time.Second); err == nil {
					conn, err := r.tsDialer.DialContext(ctx, "tcp", address)
					if err == nil {
						return conn, "tailscale", nil
					}
					return nil, "tailscale", err
				}
			}
			return nil, "tailscale", errors.New("目标为 Tailscale 地址，但内置 Tailscale 节点尚未连接")
		}

		// 2. Private LAN IPs (RFC1918): try fast direct first, then fall back to Tailscale subnet router if online.
		if isPrivateLANIP(host) && r.tsDialer != nil && r.tsDialer.IsRunning() {
			fastCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
			conn, directErr := r.directDialer(fastCtx, "tcp", address)
			cancel()
			if directErr == nil {
				return conn, "direct", nil
			}
			tsConn, tsErr := r.tsDialer.DialContext(ctx, "tcp", address)
			if tsErr == nil {
				return tsConn, "tailscale", nil
			}
			return nil, "direct/tailscale", fmt.Errorf("direct: %v; tailscale: %w", directErr, tsErr)
		}

		// 3. Public IP / domain: direct first, optional fallback to tsnet if direct fails while tsnet is online.
		conn, directErr := r.directDialer(ctx, "tcp", address)
		if directErr == nil {
			return conn, "direct", nil
		}
		if r.tsDialer != nil && r.tsDialer.IsRunning() {
			tsConn, tsErr := r.tsDialer.DialContext(ctx, "tcp", address)
			if tsErr == nil {
				return tsConn, "tailscale", nil
			}
		}
		return nil, "direct", directErr

	default:
		return nil, string(mode), fmt.Errorf("unknown transport mode: %s", mode)
	}
}

type startupWaiter interface {
	IsStarting() bool
	WaitUntilRunning(ctx context.Context) bool
}

func (r *Relay) waitTailscaleIfBooting(ctx context.Context, maxWait time.Duration) error {
	if r.tsDialer == nil {
		return errors.New("tailscale dialer unavailable")
	}
	if r.tsDialer.IsRunning() {
		return nil
	}
	if waiter, ok := r.tsDialer.(startupWaiter); ok && waiter.IsStarting() {
		wCtx, cancel := context.WithTimeout(ctx, maxWait)
		defer cancel()
		if waiter.WaitUntilRunning(wCtx) {
			return nil
		}
	}
	if r.tsDialer.IsRunning() {
		return nil
	}
	return errors.New("tailscale node is not connected")
}

// MARK: - SOCKS5 Client Helpers (RFC 1928 & RFC 1929)

func negotiateSOCKS5Auth(conn net.Conn, username, password string) error {
	methods := []byte{socks5AuthNone}
	if username != "" || password != "" {
		methods = []byte{socks5AuthUserPass, socks5AuthNone}
	}
	greeting := make([]byte, 2+len(methods))
	greeting[0] = socks5Version
	greeting[1] = byte(len(methods))
	copy(greeting[2:], methods)
	if _, err := conn.Write(greeting); err != nil {
		return err
	}

	var choice [2]byte
	if _, err := io.ReadFull(conn, choice[:]); err != nil {
		return err
	}
	if choice[0] != socks5Version {
		return fmt.Errorf("invalid socks5 version %d", choice[0])
	}

	switch choice[1] {
	case socks5AuthNone:
		return nil
	case socks5AuthUserPass:
		if len(username) > 255 || len(password) > 255 {
			return errors.New("socks5 username/password exceeds 255 bytes")
		}
		authReq := make([]byte, 0, 3+len(username)+len(password))
		authReq = append(authReq, 0x01, byte(len(username)))
		authReq = append(authReq, username...)
		authReq = append(authReq, byte(len(password)))
		authReq = append(authReq, password...)
		if _, err := conn.Write(authReq); err != nil {
			return err
		}
		var authResp [2]byte
		if _, err := io.ReadFull(conn, authResp[:]); err != nil {
			return err
		}
		if authResp[1] != 0x00 {
			return errors.New("socks5 authentication rejected")
		}
		return nil
	case socks5AuthNoAccept:
		return errors.New("socks5 proxy rejected authentication methods")
	default:
		return fmt.Errorf("unsupported socks5 auth method 0x%02x", choice[1])
	}
}

func sendSOCKS5Connect(conn net.Conn, targetHost string, targetPort int) error {
	var req []byte
	req = append(req, socks5Version, socks5CmdConnect, 0x00)

	if ip, err := netip.ParseAddr(targetHost); err == nil {
		if ip.Is4() {
			b := ip.As4()
			req = append(req, socks5AtypIPv4)
			req = append(req, b[:]...)
		} else {
			b := ip.As16()
			req = append(req, socks5AtypIPv6)
			req = append(req, b[:]...)
		}
	} else {
		if len(targetHost) == 0 || len(targetHost) > 255 {
			return fmt.Errorf("invalid target host %q", targetHost)
		}
		req = append(req, socks5AtypDomain, byte(len(targetHost)))
		req = append(req, targetHost...)
	}

	var portBuf [2]byte
	binary.BigEndian.PutUint16(portBuf[:], uint16(targetPort))
	req = append(req, portBuf[:]...)

	if _, err := conn.Write(req); err != nil {
		return err
	}

	var hdr [4]byte
	if _, err := io.ReadFull(conn, hdr[:]); err != nil {
		return err
	}
	if hdr[0] != socks5Version {
		return fmt.Errorf("invalid socks5 connect reply version %d", hdr[0])
	}
	if hdr[1] != socks5RepSucceeded {
		return fmt.Errorf("socks5 upstream connect rejected (code=%d)", hdr[1])
	}

	// Drain bound address & port
	if _, err := readSOCKS5Address(conn, hdr[3]); err != nil {
		return err
	}
	var discardPort [2]byte
	_, err := io.ReadFull(conn, discardPort[:])
	return err
}

func readSOCKS5Address(r io.Reader, atyp byte) (string, error) {
	switch atyp {
	case socks5AtypIPv4:
		var addr [4]byte
		if _, err := io.ReadFull(r, addr[:]); err != nil {
			return "", err
		}
		return net.IP(addr[:]).String(), nil
	case socks5AtypDomain:
		var lenBuf [1]byte
		if _, err := io.ReadFull(r, lenBuf[:]); err != nil {
			return "", err
		}
		domainLen := int(lenBuf[0])
		if domainLen == 0 {
			return "", errors.New("empty domain length")
		}
		domainBuf := make([]byte, domainLen)
		if _, err := io.ReadFull(r, domainBuf); err != nil {
			return "", err
		}
		return string(domainBuf), nil
	case socks5AtypIPv6:
		var addr [16]byte
		if _, err := io.ReadFull(r, addr[:]); err != nil {
			return "", err
		}
		return net.IP(addr[:]).String(), nil
	default:
		return "", fmt.Errorf("unsupported atyp 0x%02x", atyp)
	}
}

func writeSOCKS5Reply(w io.Writer, rep byte) error {
	reply := [10]byte{socks5Version, rep, 0x00, socks5AtypIPv4, 0, 0, 0, 0, 0, 0}
	_, err := w.Write(reply[:])
	return err
}

// MARK: - HTTP/HTTPS CONNECT Tunnel Helper

func openHTTPConnectTunnel(ctx context.Context, conn net.Conn, cfg RelayConfig, targetHost string, targetPort int) (net.Conn, error) {
	_ = conn.SetDeadline(time.Now().Add(15 * time.Second))
	target := net.JoinHostPort(targetHost, strconv.Itoa(targetPort))

	var sb strings.Builder
	sb.WriteString("CONNECT ")
	sb.WriteString(target)
	sb.WriteString(" HTTP/1.1\r\nHost: ")
	sb.WriteString(target)
	sb.WriteString("\r\nProxy-Connection: Keep-Alive\r\n")
	if cfg.Username != "" || cfg.Password != "" {
		cred := base64.StdEncoding.EncodeToString([]byte(cfg.Username + ":" + cfg.Password))
		sb.WriteString("Proxy-Authorization: Basic ")
		sb.WriteString(cred)
		sb.WriteString("\r\n")
	}
	sb.WriteString("\r\n")

	if _, err := io.WriteString(conn, sb.String()); err != nil {
		_ = conn.Close()
		return nil, err
	}

	br := bufio.NewReader(conn)
	resp, err := http.ReadResponse(br, &http.Request{Method: http.MethodConnect})
	if err != nil {
		_ = conn.Close()
		return nil, fmt.Errorf("HTTP CONNECT response: %w", err)
	}
	_ = resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		_ = conn.Close()
		return nil, fmt.Errorf("HTTP proxy CONNECT rejected: %s", resp.Status)
	}

	_ = conn.SetDeadline(time.Time{})
	if br.Buffered() > 0 {
		return &bufferedConn{Conn: conn, reader: br}, nil
	}
	return conn, nil
}

type bufferedConn struct {
	net.Conn
	reader *bufio.Reader
}

func (b *bufferedConn) Read(p []byte) (int, error) {
	return b.reader.Read(p)
}

// MARK: - Helpers & Validation

func normalizeConfig(cfg RelayConfig) (RelayConfig, error) {
	mode := ProxyMode(strings.ToLower(strings.TrimSpace(string(cfg.Mode))))
	if mode == "" {
		mode = ModeBuiltin
	}
	switch mode {
	case ModeBuiltin, ModeSOCKS5, ModeHTTP, ModeHTTPS:
	default:
		return cfg, fmt.Errorf("unsupported proxy mode %q", cfg.Mode)
	}

	transport := TransportMode(strings.ToLower(strings.TrimSpace(string(cfg.Transport))))
	if transport == "" {
		transport = TransportAuto
	}
	switch transport {
	case TransportAuto, TransportTailscale, TransportDirect:
	default:
		return cfg, fmt.Errorf("unsupported transport mode %q", cfg.Transport)
	}

	host := strings.TrimSpace(cfg.Host)
	port := cfg.Port
	if mode != ModeBuiltin {
		if host == "" {
			return cfg, errors.New("代理服务器地址不能为空")
		}
		if port <= 0 || port > 65535 {
			return cfg, errors.New("代理端口必须在 1–65535 之间")
		}
	}

	return RelayConfig{
		Mode:             mode,
		Transport:        transport,
		Host:             host,
		Port:             port,
		Username:         cfg.Username,
		Password:         cfg.Password,
		AllowInsecureTLS: cfg.AllowInsecureTLS,
	}, nil
}

func isTailscaleTarget(host string) bool {
	lower := strings.ToLower(strings.TrimSpace(host))
	if strings.HasSuffix(lower, ".ts.net") || strings.HasSuffix(lower, ".ts.net.") {
		return true
	}
	addr, err := netip.ParseAddr(lower)
	if err != nil {
		return false
	}
	tsCGNAT := netip.MustParsePrefix("100.64.0.0/10")
	return tsCGNAT.Contains(addr)
}

func isPrivateLANIP(host string) bool {
	addr, err := netip.ParseAddr(strings.TrimSpace(host))
	if err != nil {
		return false
	}
	return addr.IsPrivate()
}

func bindLoopback(preferredPort int) (net.Listener, int, error) {
	if preferredPort > 0 {
		if ln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", preferredPort)); err == nil {
			if tcpAddr, ok := ln.Addr().(*net.TCPAddr); ok {
				return ln, tcpAddr.Port, nil
			}
			_ = ln.Close()
		}
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, 0, err
	}
	tcpAddr, ok := ln.Addr().(*net.TCPAddr)
	if !ok {
		_ = ln.Close()
		return nil, 0, errors.New("unexpected loopback address")
	}
	return ln, tcpAddr.Port, nil
}

func isPortAlive(port int) bool {
	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), 150*time.Millisecond)
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}
