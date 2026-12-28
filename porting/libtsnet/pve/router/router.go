package router

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

// RouteKind identifies one of the three connectivity paths.
type RouteKind string

const (
	RouteAuto      RouteKind = "auto"
	RouteLAN       RouteKind = "lan"
	RouteTailscale RouteKind = "tailscale"
	RoutePublic    RouteKind = "public"
	RouteNone      RouteKind = "none"
)

// AuthConfig holds active PVE credentials injected by the local proxy.
type AuthConfig struct {
	Type        string `json:"type"`                  // "token", "ticket", or "none"
	TokenID     string `json:"tokenId,omitempty"`     // e.g. root@pam!mobile
	TokenSecret string `json:"tokenSecret,omitempty"` // UUID secret
	Ticket      string `json:"ticket,omitempty"`      // PVEAuthCookie value
	CSRFToken   string `json:"csrfToken,omitempty"`   // CSRFPreventionToken value
}

// TargetConfig configures the currently selected Proxmox VE server profile.
type TargetConfig struct {
	ServerID            string     `json:"serverId"`
	Name                string     `json:"name"`
	LanURL              string     `json:"lanUrl,omitempty"`
	TailscaleURL        string     `json:"tailscaleUrl,omitempty"`
	PublicURL           string     `json:"publicUrl,omitempty"`
	RouteMode           RouteKind  `json:"routeMode"` // auto | lan | tailscale | public
	AllowInsecureTLS    bool       `json:"allowInsecureTls"`
	ExpectedFingerprint string     `json:"expectedFingerprint,omitempty"` // optional SHA-256 cert pin
	Auth                AuthConfig `json:"auth"`
}

// ProbeResult captures the reachability and latency of a single route.
type ProbeResult struct {
	Route           RouteKind `json:"route"`
	URL             string    `json:"url"`
	Reachable       bool      `json:"reachable"`
	LatencyMs       int64     `json:"latencyMs"`
	CertFingerprint string    `json:"certFingerprint,omitempty"`
	Error           string    `json:"error,omitempty"`
}

// RouteState describes the current active route and latest probe metrics.
type RouteState struct {
	ServerID        string                    `json:"serverId"`
	Mode            RouteKind                 `json:"mode"`
	ActiveRoute     RouteKind                 `json:"activeRoute"`
	ActiveURL       string                    `json:"activeUrl"`
	LatencyMs       int64                     `json:"latencyMs"`
	CertFingerprint string                    `json:"certFingerprint,omitempty"`
	Probes          map[RouteKind]ProbeResult `json:"probes"`
	UpdatedAt       time.Time                 `json:"updatedAt"`
}

// Router manages multi-path routing, concurrent probing, and per-route HTTP transports.
type Router struct {
	mu           sync.RWMutex
	tsDialer     tsadapter.Dialer
	config       TargetConfig
	configGen    uint64
	activeRoute  RouteKind
	activeURL    *url.URL
	activeLatMs  int64
	lastCertFP   string
	probes       map[RouteKind]ProbeResult
	updatedAt    time.Time
	directClient *http.Transport
	tsClient     *http.Transport
}

// NewRouter creates a Router wired to the provided Tailscale dialer.
func NewRouter(tsDialer tsadapter.Dialer) *Router {
	r := &Router{
		tsDialer: tsDialer,
		probes:   make(map[RouteKind]ProbeResult),
	}
	r.rebuildTransportsLocked()
	return r
}

// Configure updates target endpoints, TLS settings, and auth credentials.
func (r *Router) Configure(cfg TargetConfig) error {
	if cfg.RouteMode == "" {
		cfg.RouteMode = RouteAuto
	}
	cfg.LanURL = normalizeURL(cfg.LanURL)
	cfg.TailscaleURL = normalizeURL(cfg.TailscaleURL)
	cfg.PublicURL = normalizeURL(cfg.PublicURL)

	if cfg.LanURL == "" && cfg.TailscaleURL == "" && cfg.PublicURL == "" {
		return errors.New("at least one endpoint URL (lan, tailscale, or public) is required")
	}

	r.mu.Lock()
	defer r.mu.Unlock()

	r.configGen++
	r.config = cfg
	r.probes = make(map[RouteKind]ProbeResult)
	r.lastCertFP = ""
	r.activeLatMs = 0
	r.rebuildTransportsLocked()

	// Pick an immediate default active route before probing completes.
	r.selectFallbackLocked()
	return nil
}

// UpdateAuth updates only the active PVE credentials (e.g., after ticket login/refresh).
func (r *Router) UpdateAuth(auth AuthConfig) {
	r.mu.Lock()
	r.config.Auth = auth
	r.mu.Unlock()
}

// SetMode changes the route mode ("auto", "lan", "tailscale", "public") and activates it if available.
func (r *Router) SetMode(mode RouteKind) (RouteState, error) {
	r.mu.Lock()
	r.config.RouteMode = mode
	if mode != RouteAuto {
		raw := r.urlForRouteLocked(mode)
		if raw == "" {
			r.mu.Unlock()
			return r.State(), fmt.Errorf("endpoint for route %q is not configured", mode)
		}
		if parsed, err := url.Parse(raw); err == nil {
			r.activeRoute = mode
			r.activeURL = parsed
			if p, ok := r.probes[mode]; ok {
				r.activeLatMs = p.LatencyMs
			}
			r.updatedAt = time.Now().UTC()
		}
	}
	r.mu.Unlock()
	return r.State(), nil
}

// tsStartupWaiter is optionally implemented by tsmanager.Manager so Probe() can
// wait briefly when tsnet is actively booting on cold launch instead of failing
// the Tailscale route immediately with "tailscale not connected".
type tsStartupWaiter interface {
	IsStarting() bool
	WaitUntilRunning(ctx context.Context) bool
}

const (
	tsStartupWaitTimeout = 10 * time.Second
	tsProbeTimeout       = 6000 * time.Millisecond
)

// Probe concurrently tests configured endpoints and selects the best route according to
// priority (LAN > Tailscale > Public) when in auto mode, or probes the locked route.
func (r *Router) Probe(ctx context.Context) RouteState {
	r.mu.RLock()
	cfg := r.config
	gen := r.configGen
	r.mu.RUnlock()

	type candidate struct {
		kind    RouteKind
		rawURL  string
		timeout time.Duration
	}

	// When TailscaleURL is omitted, fall back to LanURL over tsnet so advertised
	// Tailscale subnet routes (e.g. 192.168.x.0/24) work automatically when off-LAN.
	tsProbeURL := cfg.TailscaleURL
	if tsProbeURL == "" {
		tsProbeURL = cfg.LanURL
	}

	candidates := []candidate{
		{RouteLAN, cfg.LanURL, 1500 * time.Millisecond},
		{RouteTailscale, tsProbeURL, tsProbeTimeout},
		{RoutePublic, cfg.PublicURL, 3500 * time.Millisecond},
	}

	results := make(map[RouteKind]ProbeResult, 3)
	var resMu sync.Mutex
	var wg sync.WaitGroup

	for _, c := range candidates {
		if c.rawURL == "" {
			continue
		}
		if cfg.RouteMode != RouteAuto && cfg.RouteMode != c.kind {
			continue
		}
		wg.Add(1)
		go func(cand candidate) {
			defer wg.Done()
			var pr ProbeResult
			if cand.kind == RouteTailscale {
				pr = r.probeTailscaleSteady(ctx, cand.rawURL, cand.timeout)
			} else {
				pr = r.probeSingle(ctx, cand.kind, cand.rawURL, cand.timeout)
			}
			resMu.Lock()
			results[cand.kind] = pr
			resMu.Unlock()
		}(c)
	}
	wg.Wait()

	priority := []RouteKind{RouteLAN, RouteTailscale, RoutePublic}
	if cfg.RouteMode != RouteAuto {
		priority = []RouteKind{cfg.RouteMode}
	}

	pickReachable := func() RouteKind {
		for _, kind := range priority {
			if pr, ok := results[kind]; ok && pr.Reachable {
				return kind
			}
		}
		return RouteNone
	}

	chosen := pickReachable()

	// Phase 2: If no route was reachable yet and the Tailscale probe failed only because
	// tsnet was not yet Running at the start of Phase 1 (e.g. cold app launch off-LAN),
	// either probe immediately if tsnet finished booting during Phase 1, or wait up to
	// tsStartupWaitTimeout for tsnet to reach Running and then probe Tailscale.
	tsNotConnected := results[RouteTailscale].Error == "tailscale not connected"
	if chosen == RouteNone && tsNotConnected && tsProbeURL != "" && (cfg.RouteMode == RouteAuto || cfg.RouteMode == RouteTailscale) && r.tsDialer != nil {
		tsReady := false
		if r.tsDialer.IsRunning() {
			tsReady = true
		} else if waiter, ok := r.tsDialer.(tsStartupWaiter); ok && waiter.IsStarting() {
			waitCtx, cancel := context.WithTimeout(ctx, tsStartupWaitTimeout)
			tsReady = waiter.WaitUntilRunning(waitCtx)
			cancel()
		}
		if tsReady && ctx.Err() == nil {
			pr := r.probeTailscaleSteady(ctx, tsProbeURL, tsProbeTimeout)
			// Allow one short retry if the first dial failed quickly while DERP/netstack was warming up.
			if !pr.Reachable && pr.LatencyMs < 1500 && ctx.Err() == nil {
				select {
				case <-time.After(600 * time.Millisecond):
					pr = r.probeTailscaleSteady(ctx, tsProbeURL, tsProbeTimeout)
				case <-ctx.Done():
				}
			}
			results[RouteTailscale] = pr
			chosen = pickReachable()
		}
	}

	r.mu.Lock()
	defer r.mu.Unlock()

	// Discard stale probe results if Configure() switched servers while probing.
	if r.configGen != gen {
		return r.stateLocked()
	}

	for k, v := range results {
		r.probes[k] = v
	}
	r.updatedAt = time.Now().UTC()

	if chosen != RouteNone {
		pr := results[chosen]
		if parsed, err := url.Parse(pr.URL); err == nil {
			r.activeRoute = chosen
			r.activeURL = parsed
			r.activeLatMs = pr.LatencyMs
			if pr.CertFingerprint != "" {
				r.lastCertFP = pr.CertFingerprint
			}
		}
	} else {
		r.activeLatMs = 0
		r.selectFallbackLocked()
	}

	return r.stateLocked()
}

// probeTailscaleSteady probes Tailscale and, if the first cold request took >300ms
// (typically due to initial DERP TLS connect, WireGuard handshake, or SYN retransmit),
// immediately sends one warm follow-up request on the established tunnel to measure
// steady-state RTT instead of reporting the cold handshake spike.
func (r *Router) probeTailscaleSteady(ctx context.Context, rawURL string, timeout time.Duration) ProbeResult {
	pr := r.probeSingle(ctx, RouteTailscale, rawURL, timeout)
	if pr.Reachable && pr.LatencyMs > 300 && ctx.Err() == nil {
		warm := r.probeSingle(ctx, RouteTailscale, rawURL, 3000*time.Millisecond)
		if warm.Reachable && warm.LatencyMs > 0 && warm.LatencyMs < pr.LatencyMs {
			pr.LatencyMs = warm.LatencyMs
			if pr.CertFingerprint == "" && warm.CertFingerprint != "" {
				pr.CertFingerprint = warm.CertFingerprint
			}
		}
	}
	return pr
}

// RecordLatency updates the live latency of the currently active route from real
// proxied API traffic so the UI reflects steady-state RTT rather than a stale cold probe.
func (r *Router) RecordLatency(route RouteKind, latencyMs int64) {
	if latencyMs <= 0 {
		return
	}
	r.mu.Lock()
	if r.activeRoute == route {
		r.activeLatMs = latencyMs
	}
	if pr, ok := r.probes[route]; ok && pr.Reachable {
		pr.LatencyMs = latencyMs
		r.probes[route] = pr
	}
	r.updatedAt = time.Now().UTC()
	r.mu.Unlock()
}

func (r *Router) probeSingle(parentCtx context.Context, kind RouteKind, rawURL string, timeout time.Duration) ProbeResult {
	res := ProbeResult{
		Route: kind,
		URL:   rawURL,
	}

	if kind == RouteTailscale && (r.tsDialer == nil || !r.tsDialer.IsRunning()) {
		res.Error = "tailscale not connected"
		return res
	}

	ctx, cancel := context.WithTimeout(parentCtx, timeout)
	defer cancel()

	probeURL := strings.TrimRight(rawURL, "/") + "/api2/json/access/domains"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, probeURL, nil)
	if err != nil {
		res.Error = err.Error()
		return res
	}

	transport := r.TransportFor(kind)
	client := &http.Client{
		Transport: transport,
		Timeout:   timeout,
	}

	start := time.Now()
	resp, err := client.Do(req)
	res.LatencyMs = time.Since(start).Milliseconds()
	if res.LatencyMs < 1 && err == nil {
		res.LatencyMs = 1
	}
	if err != nil {
		res.Error = err.Error()
		return res
	}
	defer func() {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64*1024))
		_ = resp.Body.Close()
	}()

	if resp.TLS != nil && len(resp.TLS.PeerCertificates) > 0 {
		res.CertFingerprint = certFingerprintSHA256(resp.TLS.PeerCertificates[0])
	}

	// Any valid HTTP response from Proxmox (200 OK or 401 Unauthorized) confirms reachability.
	if resp.StatusCode >= 200 && resp.StatusCode < 500 {
		res.Reachable = true
	} else {
		res.Error = fmt.Sprintf("HTTP %d", resp.StatusCode)
	}
	return res
}

// Active returns the currently selected route, target URL, HTTP transport, and config snapshot.
func (r *Router) Active() (RouteKind, *url.URL, *http.Transport, TargetConfig, error) {
	r.mu.RLock()
	defer r.mu.RUnlock()

	if r.activeURL == nil {
		return RouteNone, nil, nil, r.config, errors.New("no active target route configured")
	}
	tr := r.directClient
	if r.activeRoute == RouteTailscale {
		tr = r.tsClient
	}
	uCopy := *r.activeURL
	return r.activeRoute, &uCopy, tr, r.config, nil
}

// ActiveDialSnapshot atomically returns route, target URL, config, dialer, and TLS config
// under a single lock acquisition so concurrent route/server changes cannot mix state.
func (r *Router) ActiveDialSnapshot() (RouteKind, *url.URL, TargetConfig, func(ctx context.Context, network, addr string) (net.Conn, error), *tls.Config, error) {
	r.mu.RLock()
	defer r.mu.RUnlock()

	if r.activeURL == nil {
		return RouteNone, nil, r.config, nil, nil, errors.New("no active target route configured")
	}
	uCopy := *r.activeURL
	var dialFn func(ctx context.Context, network, addr string) (net.Conn, error)
	if r.activeRoute == RouteTailscale && r.tsDialer != nil {
		dialFn = r.tsDialer.DialContext
	} else {
		d := &net.Dialer{
			Timeout:   10 * time.Second,
			KeepAlive: 30 * time.Second,
		}
		dialFn = d.DialContext
	}
	expectedFP := strings.ToLower(strings.ReplaceAll(r.config.ExpectedFingerprint, ":", ""))
	tlsCfg := r.buildTLSConfig(r.config.AllowInsecureTLS, expectedFP)
	return r.activeRoute, &uCopy, r.config, dialFn, tlsCfg, nil
}

// DialContextForActive returns a dial function matching the active route (direct or tsnet).
func (r *Router) DialContextForActive() func(ctx context.Context, network, addr string) (net.Conn, error) {
	r.mu.RLock()
	route := r.activeRoute
	r.mu.RUnlock()

	if route == RouteTailscale && r.tsDialer != nil {
		return r.tsDialer.DialContext
	}
	d := &net.Dialer{
		Timeout:   10 * time.Second,
		KeepAlive: 30 * time.Second,
	}
	return d.DialContext
}

// TLSConfig builds a TLS configuration honoring the current AllowInsecureTLS and pinning policy.
func (r *Router) TLSConfig() *tls.Config {
	r.mu.RLock()
	allowInsecure := r.config.AllowInsecureTLS
	expectedFP := strings.ToLower(strings.ReplaceAll(r.config.ExpectedFingerprint, ":", ""))
	r.mu.RUnlock()

	return r.buildTLSConfig(allowInsecure, expectedFP)
}

// TransportFor returns the transport for a given route.
func (r *Router) TransportFor(kind RouteKind) *http.Transport {
	r.mu.RLock()
	defer r.mu.RUnlock()
	if kind == RouteTailscale {
		return r.tsClient
	}
	return r.directClient
}

// State returns a snapshot of the current routing state.
func (r *Router) State() RouteState {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.stateLocked()
}

func (r *Router) stateLocked() RouteState {
	probesCopy := make(map[RouteKind]ProbeResult, len(r.probes))
	for k, v := range r.probes {
		probesCopy[k] = v
	}
	activeURLStr := ""
	if r.activeURL != nil {
		activeURLStr = r.activeURL.String()
	}
	return RouteState{
		ServerID:        r.config.ServerID,
		Mode:            r.config.RouteMode,
		ActiveRoute:     r.activeRoute,
		ActiveURL:       activeURLStr,
		LatencyMs:       r.activeLatMs,
		CertFingerprint: r.lastCertFP,
		Probes:          probesCopy,
		UpdatedAt:       r.updatedAt,
	}
}

func (r *Router) selectFallbackLocked() {
	order := []RouteKind{RouteLAN, RouteTailscale, RoutePublic}
	if r.config.RouteMode != RouteAuto && r.config.RouteMode != "" {
		order = []RouteKind{r.config.RouteMode}
	}
	for _, kind := range order {
		raw := r.urlForRouteLocked(kind)
		if raw == "" {
			continue
		}
		if parsed, err := url.Parse(raw); err == nil {
			r.activeRoute = kind
			r.activeURL = parsed
			return
		}
	}
	r.activeRoute = RouteNone
	r.activeURL = nil
}

func (r *Router) urlForRouteLocked(kind RouteKind) string {
	switch kind {
	case RouteLAN:
		return r.config.LanURL
	case RouteTailscale:
		if r.config.TailscaleURL != "" {
			return r.config.TailscaleURL
		}
		// Allow dialing LAN subnet IPs through tsnet subnet routers.
		return r.config.LanURL
	case RoutePublic:
		return r.config.PublicURL
	default:
		return ""
	}
}

func (r *Router) rebuildTransportsLocked() {
	if r.directClient != nil {
		r.directClient.CloseIdleConnections()
	}
	if r.tsClient != nil {
		r.tsClient.CloseIdleConnections()
	}

	expectedFP := strings.ToLower(strings.ReplaceAll(r.config.ExpectedFingerprint, ":", ""))
	tlsCfg := r.buildTLSConfig(r.config.AllowInsecureTLS, expectedFP)

	directDialer := &net.Dialer{
		Timeout:   10 * time.Second,
		KeepAlive: 30 * time.Second,
	}
	r.directClient = &http.Transport{
		DialContext:           directDialer.DialContext,
		TLSClientConfig:       tlsCfg.Clone(),
		MaxIdleConns:          32,
		MaxIdleConnsPerHost:   16,
		IdleConnTimeout:       60 * time.Second,
		TLSHandshakeTimeout:   8 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
	}

	tsDialFn := directDialer.DialContext
	if r.tsDialer != nil {
		tsDialFn = r.tsDialer.DialContext
	}
	r.tsClient = &http.Transport{
		DialContext:           tsDialFn,
		TLSClientConfig:       tlsCfg.Clone(),
		MaxIdleConns:          32,
		MaxIdleConnsPerHost:   16,
		IdleConnTimeout:       60 * time.Second,
		TLSHandshakeTimeout:   10 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
	}
}

func (r *Router) buildTLSConfig(allowInsecure bool, expectedFP string) *tls.Config {
	cfg := &tls.Config{
		MinVersion: tls.VersionTLS12,
	}
	if allowInsecure || expectedFP != "" {
		cfg.InsecureSkipVerify = true
		cfg.VerifyPeerCertificate = func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
			if len(rawCerts) == 0 {
				return errors.New("server presented no TLS certificate")
			}
			cert, err := x509.ParseCertificate(rawCerts[0])
			if err != nil {
				return err
			}
			fp := certFingerprintSHA256(cert)
			if expectedFP != "" {
				normalized := strings.ToLower(strings.ReplaceAll(fp, ":", ""))
				if normalized != expectedFP {
					return fmt.Errorf("TLS certificate fingerprint mismatch: got %s", fp)
				}
			}
			r.mu.Lock()
			r.lastCertFP = fp
			r.mu.Unlock()
			return nil
		}
	}
	return cfg
}

func certFingerprintSHA256(cert *x509.Certificate) string {
	sum := sha256.Sum256(cert.Raw)
	rawHex := strings.ToUpper(hex.EncodeToString(sum[:]))
	parts := make([]string, 0, len(rawHex)/2)
	for i := 0; i < len(rawHex); i += 2 {
		parts = append(parts, rawHex[i:i+2])
	}
	return strings.Join(parts, ":")
}

func normalizeURL(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if !strings.Contains(s, "://") {
		s = "https://" + s
	}
	u, err := url.Parse(s)
	if err != nil {
		return s
	}
	return strings.TrimRight(u.String(), "/")
}
