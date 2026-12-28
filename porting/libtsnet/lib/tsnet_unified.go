package libtsnet_forwarder

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"os"
	"sort"
	"strings"
	"time"

	"tailscale.com/ipn"
	"tailscale.com/tsnet"
)

// UnifiedStartConfig holds parameters to start the shared embedded tsnet node
// across LinkDesk, NodePilot, and future workspaces.
type UnifiedStartConfig struct {
	Hostname     string `json:"hostname"`
	AuthKey      string `json:"authKey,omitempty"`
	ControlURL   string `json:"controlUrl,omitempty"` // Optional custom Headscale URL
	StateDir     string `json:"stateDir,omitempty"`   // Optional persistent state dir override
	Ephemeral    bool   `json:"ephemeral,omitempty"`
	AcceptRoutes *bool  `json:"acceptRoutes,omitempty"` // Defaults to true
}

// UnifiedPeerInfo describes a peer device visible in the shared Tailnet.
type UnifiedPeerInfo struct {
	ID       string   `json:"id"`
	HostName string   `json:"hostName"`
	DNSName  string   `json:"dnsName"`
	IPs      []string `json:"ips"`
	OS       string   `json:"os"`
	Online   bool     `json:"online"`
	Active   bool     `json:"active"`
	Relay    string   `json:"relay,omitempty"`
	CurAddr  string   `json:"curAddr,omitempty"`
}

// UnifiedStatus represents the live status of the shared embedded Tailscale node.
type UnifiedStatus struct {
	Started      bool              `json:"started"`
	BackendState string            `json:"backendState"` // Stopped, Starting, NeedsLogin, Running, NeedsMachineAuth, NoState
	AuthURL      string            `json:"authUrl,omitempty"`
	SelfHostname string            `json:"selfHostname,omitempty"`
	SelfDNSName  string            `json:"selfDnsName,omitempty"`
	SelfIPs      []string          `json:"selfIps,omitempty"`
	HomeDERP     string            `json:"homeDerp,omitempty"`
	TailnetName  string            `json:"tailnetName,omitempty"`
	ControlURL   string            `json:"controlUrl,omitempty"`
	AcceptRoutes bool              `json:"acceptRoutes"`
	SubnetRoutes []string          `json:"subnetRoutes,omitempty"`
	Peers        []UnifiedPeerInfo `json:"peers,omitempty"`
	LastError    string            `json:"lastError,omitempty"`
}

// SetLogSink installs an optional logger sink (e.g. PVE rotating file logger) for tsnet logs.
func (f *TSNetForwarder) SetLogSink(fn func(format string, args ...any)) {
	f.mutex.Lock()
	f.logSink = fn
	f.mutex.Unlock()
}

// UpdateControlURL sets a custom Headscale / Tailscale control server URL.
func (f *TSNetForwarder) UpdateControlURL(controlURL string) error {
	trimmed := strings.TrimSpace(controlURL)
	f.connectMu.Lock()
	defer f.connectMu.Unlock()

	f.mutex.Lock()
	if f.controlURL == trimmed {
		f.mutex.Unlock()
		return nil
	}
	f.controlURL = trimmed
	needRestart := f.isStarted
	f.mutex.Unlock()

	if needRestart {
		f.TsnetStopAllForwards()
		f.stopServerLocked()
		return f.startServerLocked()
	}
	return nil
}

// GetControlURL returns the currently configured custom ControlURL (empty for official Tailscale).
func (f *TSNetForwarder) GetControlURL() string {
	f.mutex.RLock()
	defer f.mutex.RUnlock()
	return f.controlURL
}

// HasSavedState reports whether persistent tailscaled.state exists in the active stateDir.
func (f *TSNetForwarder) HasSavedState() bool {
	f.mutex.RLock()
	dir := f.getStateDir()
	f.mutex.RUnlock()
	return hasSavedTailscaleState(dir)
}

// StartUnified starts the single shared tsnet.Server asynchronously so interactive Safari
// login can surface AuthURL immediately without blocking the UI thread.
func (f *TSNetForwarder) StartUnified(cfg UnifiedStartConfig) error {
	f.connectMu.Lock()
	defer f.connectMu.Unlock()

	wantAcceptRoutes := true
	if cfg.AcceptRoutes != nil {
		wantAcceptRoutes = *cfg.AcceptRoutes
	}

	hostname := strings.TrimSpace(cfg.Hostname)
	authKey := strings.TrimSpace(cfg.AuthKey)
	controlURL := strings.TrimSpace(cfg.ControlURL)
	stateDir := strings.TrimSpace(cfg.StateDir)

	f.mutex.Lock()
	if hostname == "" {
		hostname = f.getHostname()
		if hostname == "" || hostname == "scrcpy-tsnet-forwarder" {
			hostname = "omnidesk-ios"
		}
	}
	if stateDir != "" {
		f.stateDir = stateDir
	}
	dir := f.getStateDir()

	// Already started: reuse if controlURL and authKey didn't change meaningfully.
	if f.isStarted && f.server != nil {
		if f.controlURL == controlURL && (authKey == "" || f.authKey == authKey) && f.hostname == hostname {
			changedRoutes := f.acceptRoutes != wantAcceptRoutes
			f.acceptRoutes = wantAcceptRoutes
			if changedRoutes {
				f.prefsApplied = false
			}
			srv := f.server
			f.mutex.Unlock()
			if changedRoutes {
				go f.applyUnifiedRoutePrefs(context.Background(), srv, wantAcceptRoutes)
			}
			return nil
		}
		f.mutex.Unlock()
		f.TsnetStopSocks5Proxy()
		f.TsnetStopAllForwards()
		f.stopServerLocked()
		f.mutex.Lock()
	}

	f.hostname = hostname
	if authKey != "" {
		f.authKey = authKey
	}
	f.controlURL = controlURL
	f.acceptRoutes = wantAcceptRoutes
	f.ephemeral = cfg.Ephemeral
	f.prefsApplied = false
	f.lastStatusErr = ""
	logSink := f.logSink
	f.mutex.Unlock()

	if err := os.MkdirAll(dir, 0o700); err != nil {
		f.setUnifiedLastError(fmt.Sprintf("create state dir: %v", err))
		return err
	}

	srv := &tsnet.Server{
		Dir:        dir,
		Hostname:   hostname,
		AuthKey:    authKey,
		ControlURL: controlURL,
		Ephemeral:  cfg.Ephemeral,
	}
	if logSink != nil {
		srv.Logf = logSink
	}

	log.Printf("[UnifiedTSNet] Starting shared tsnet node hostname=%s controlUrl=%q hasAuthKey=%v dir=%s",
		hostname, controlURL, authKey != "", dir)
	if err := srv.Start(); err != nil {
		f.setUnifiedLastError(err.Error())
		_ = srv.Close()
		return fmt.Errorf("tsnet start: %w", err)
	}

	watchCtx, watchCancel := context.WithCancel(context.Background())

	f.mutex.Lock()
	f.server = srv
	f.isStarted = true
	f.cancelWatch = watchCancel
	f.mutex.Unlock()

	// Kick initial LocalClient status so interactive login produces AuthURL promptly,
	// apply subnet route prefs, and fire LinkDesk's ConnectCallback once Running.
	go f.watchUnifiedStartup(watchCtx, srv, hostname, wantAcceptRoutes)

	return nil
}

func (f *TSNetForwarder) watchUnifiedStartup(ctx context.Context, srv *tsnet.Server, hostname string, acceptRoutes bool) {
	f.applyUnifiedRoutePrefs(ctx, srv, acceptRoutes)

	lc, err := srv.LocalClient()
	if err != nil {
		f.setUnifiedLastError(err.Error())
		return
	}

	// Trigger immediate status query so AuthURL is populated quickly when login is required.
	pollCtx, pollCancel := context.WithTimeout(ctx, 15*time.Second)
	st, err := lc.Status(pollCtx)
	pollCancel()
	if err != nil && !errors.Is(err, context.Canceled) {
		f.setUnifiedLastError(err.Error())
	} else if st != nil && st.BackendState == "Running" {
		f.notifyUnifiedRunning(srv, hostname)
		return
	}

	// Continue watching until node reaches Running (e.g. after user completes Safari login) or stops.
	// Use adaptive polling (1s initially, backing off to 5s while waiting on NeedsLogin/NeedsMachineAuth)
	// to minimize iOS battery drain when idle on a login prompt.
	interval := 1 * time.Second
	timer := time.NewTimer(interval)
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
			qCtx, qCancel := context.WithTimeout(ctx, 3*time.Second)
			cur, qErr := lc.StatusWithoutPeers(qCtx)
			qCancel()
			if qErr == nil && cur != nil {
				if cur.BackendState == "Running" {
					f.applyUnifiedRoutePrefs(ctx, srv, acceptRoutes)
					f.notifyUnifiedRunning(srv, hostname)
					return
				}
				if cur.BackendState == "NeedsLogin" || cur.BackendState == "NeedsMachineAuth" {
					interval = 5 * time.Second
				} else {
					interval = 1 * time.Second
				}
			}
			timer.Reset(interval)
		}
	}
}

func (f *TSNetForwarder) notifyUnifiedRunning(srv *tsnet.Server, hostname string) {
	var ipv4Str, ipv6Str string
	ip4, ip6 := srv.TailscaleIPs()
	if ip4.IsValid() {
		ipv4Str = ip4.String()
	}
	if ip6.IsValid() {
		ipv6Str = ip6.String()
	}
	magicDNS := f.getMagicDNS(hostname)

	f.mutex.RLock()
	cb := f.connectCallback
	f.mutex.RUnlock()
	if cb != nil && cb.OnConnectSuccess != nil {
		cb.OnConnectSuccess(hostname, magicDNS, ipv4Str, ipv6Str)
	}
}

func (f *TSNetForwarder) applyUnifiedRoutePrefs(ctx context.Context, s *tsnet.Server, acceptRoutes bool) {
	lc, err := s.LocalClient()
	if err != nil {
		return
	}
	editCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	_, err = lc.EditPrefs(editCtx, &ipn.MaskedPrefs{
		Prefs: ipn.Prefs{
			RouteAll: acceptRoutes,
		},
		RouteAllSet: true,
	})
	if err != nil {
		log.Printf("[UnifiedTSNet] EditPrefs(RouteAll=%v) failed: %v", acceptRoutes, err)
		return
	}
	f.mutex.Lock()
	f.prefsApplied = true
	f.mutex.Unlock()
	log.Printf("[UnifiedTSNet] Applied EditPrefs(RouteAll=%v)", acceptRoutes)
}

// StopUnified shuts down forwards, SOCKS5 proxy, and the shared tsnet.Server while keeping stateDir intact.
func (f *TSNetForwarder) StopUnified() error {
	f.Cleanup()
	return nil
}

// LogoutUnified logs out the shared Tailscale node and removes persisted state files.
func (f *TSNetForwarder) LogoutUnified(ctx context.Context) error {
	f.mutex.RLock()
	srv := f.server
	dir := f.getStateDir()
	f.mutex.RUnlock()

	if srv != nil {
		if lc, err := srv.LocalClient(); err == nil {
			logoutCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
			_ = lc.Logout(logoutCtx)
			cancel()
		}
	}

	f.Cleanup()

	f.mutex.Lock()
	f.authKey = ""
	f.lastStatusErr = ""
	f.mutex.Unlock()

	if dir != "" {
		_ = os.RemoveAll(dir)
	}
	return nil
}

// HasActiveTunnels reports whether any LinkDesk port-forwards or SOCKS5 proxy are live.
func (f *TSNetForwarder) HasActiveTunnels() bool {
	f.mutex.RLock()
	hasForwards := len(f.forwards) > 0
	f.mutex.RUnlock()
	if hasForwards {
		return true
	}
	f.socks5Mu.Lock()
	hasSocks := f.socks5Listener != nil
	f.socks5Mu.Unlock()
	return hasSocks
}

// EnsureOnline wakes or restarts the shared node (e.g. when returning from iOS background).
func (f *TSNetForwarder) EnsureOnline(ctx context.Context) UnifiedStatus {
	return f.EnsureOnlineWithOptions(ctx, false)
}

// EnsureOnlineWithOptions wakes the shared node and, when forceReconnectIfIdle is true
// (e.g. returning from iOS background suspension where sockets may have been reclaimed),
// cleanly rebinds the tsnet.Server if there are no active LinkDesk tunnels.
func (f *TSNetForwarder) EnsureOnlineWithOptions(ctx context.Context, forceReconnectIfIdle bool) UnifiedStatus {
	f.mutex.RLock()
	srv := f.server
	hostname := f.hostname
	authKey := f.authKey
	controlURL := f.controlURL
	acceptRoutes := f.acceptRoutes
	ephemeral := f.ephemeral
	dir := f.getStateDir()
	f.mutex.RUnlock()

	canStart := authKey != "" || hasSavedTailscaleState(dir)
	if srv == nil {
		if canStart {
			accept := acceptRoutes
			_ = f.StartUnified(UnifiedStartConfig{
				Hostname:     hostname,
				AuthKey:      authKey,
				ControlURL:   controlURL,
				StateDir:     dir,
				Ephemeral:    ephemeral,
				AcceptRoutes: &accept,
			})
		}
		return f.UnifiedStatus(ctx)
	}

	// Check current backend state with a short timeout.
	_, state := f.quickBackendState(ctx)
	if state == "NeedsLogin" || state == "NeedsMachineAuth" {
		return f.UnifiedStatus(ctx)
	}

	// Never interrupt a node that is already booting (Starting/NoState) unless
	// the caller explicitly requested a background-wake rebind while idle.
	if !forceReconnectIfIdle && (state == "Running" || state == "Starting" || state == "NoState") {
		return f.UnifiedStatus(ctx)
	}

	shouldReconnect := state == "Stopped" || (forceReconnectIfIdle && !f.HasActiveTunnels())
	if shouldReconnect && canStart {
		log.Printf("[UnifiedTSNet] Foreground wake rebinding shared tsnet node (prevState=%s forceIdle=%v)", state, forceReconnectIfIdle)
		f.connectMu.Lock()
		f.stopServerLocked()
		f.connectMu.Unlock()

		accept := acceptRoutes
		_ = f.StartUnified(UnifiedStartConfig{
			Hostname:     hostname,
			AuthKey:      authKey,
			ControlURL:   controlURL,
			StateDir:     dir,
			Ephemeral:    ephemeral,
			AcceptRoutes: &accept,
		})
	}
	return f.UnifiedStatus(ctx)
}

// UnifiedStatus queries complete backend state, AuthURL, Self info, and Tailnet peers.
func (f *TSNetForwarder) UnifiedStatus(ctx context.Context) UnifiedStatus {
	f.mutex.RLock()
	srv := f.server
	started := f.isStarted
	acceptRoutes := f.acceptRoutes
	prefsApplied := f.prefsApplied
	lastErr := f.lastStatusErr
	controlURL := f.controlURL
	f.mutex.RUnlock()

	if !started || srv == nil {
		return UnifiedStatus{
			Started:      false,
			BackendState: "Stopped",
			ControlURL:   controlURL,
			AcceptRoutes: acceptRoutes,
			LastError:    lastErr,
		}
	}

	lc, err := srv.LocalClient()
	if err != nil {
		return UnifiedStatus{
			Started:      true,
			BackendState: "Starting",
			ControlURL:   controlURL,
			AcceptRoutes: acceptRoutes,
			LastError:    err.Error(),
		}
	}

	qCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()

	st, err := lc.Status(qCtx)
	if err != nil {
		return UnifiedStatus{
			Started:      true,
			BackendState: "Starting",
			ControlURL:   controlURL,
			AcceptRoutes: acceptRoutes,
			LastError:    err.Error(),
		}
	}

	if st.BackendState == "Running" && !prefsApplied {
		go f.applyUnifiedRoutePrefs(context.Background(), srv, acceptRoutes)
	}

	actualAcceptRoutes := acceptRoutes
	if prefs, pErr := lc.GetPrefs(qCtx); pErr == nil && prefs != nil {
		actualAcceptRoutes = prefs.RouteAll
	}

	res := UnifiedStatus{
		Started:      true,
		BackendState: st.BackendState,
		AuthURL:      st.AuthURL,
		ControlURL:   controlURL,
		AcceptRoutes: actualAcceptRoutes,
		LastError:    lastErr,
	}

	if st.CurrentTailnet != nil {
		res.TailnetName = st.CurrentTailnet.Name
	}

	if st.Self != nil {
		res.SelfHostname = st.Self.HostName
		res.SelfDNSName = strings.TrimSuffix(st.Self.DNSName, ".")
		res.HomeDERP = st.Self.Relay
		for _, ip := range st.Self.TailscaleIPs {
			res.SelfIPs = append(res.SelfIPs, ip.String())
		}
	}

	if len(st.Peer) > 0 {
		peers := make([]UnifiedPeerInfo, 0, len(st.Peer))
		routeSet := make(map[string]struct{})
		for _, p := range st.Peer {
			if p == nil {
				continue
			}
			if p.PrimaryRoutes != nil {
				for _, pfx := range p.PrimaryRoutes.AsSlice() {
					routeSet[pfx.String()] = struct{}{}
				}
			}
			ips := make([]string, 0, len(p.TailscaleIPs))
			for _, ip := range p.TailscaleIPs {
				ips = append(ips, ip.String())
			}
			peers = append(peers, UnifiedPeerInfo{
				ID:       string(p.ID),
				HostName: p.HostName,
				DNSName:  strings.TrimSuffix(p.DNSName, "."),
				IPs:      ips,
				OS:       p.OS,
				Online:   p.Online,
				Active:   p.Active,
				Relay:    p.Relay,
				CurAddr:  p.CurAddr,
			})
		}
		sort.Slice(peers, func(i, j int) bool {
			if peers[i].Online != peers[j].Online {
				return peers[i].Online
			}
			return strings.ToLower(peers[i].HostName) < strings.ToLower(peers[j].HostName)
		})
		res.Peers = peers
		if len(routeSet) > 0 {
			routes := make([]string, 0, len(routeSet))
			for r := range routeSet {
				routes = append(routes, r)
			}
			sort.Strings(routes)
			res.SubnetRoutes = routes
		}
	}

	return res
}

// IsRunning returns true if the shared tsnet node is currently in Running state.
func (f *TSNetForwarder) IsRunning() bool {
	started, state := f.quickBackendState(context.Background())
	return started && state == "Running"
}

// IsStarting returns true when the shared node has been started and is still booting up.
func (f *TSNetForwarder) IsStarting() bool {
	started, state := f.quickBackendState(context.Background())
	if !started {
		return false
	}
	return state == "Starting" || state == "NoState" || state == ""
}

// WaitUntilRunning blocks until the shared node reaches Running, enters a terminal
// non-running state, or ctx expires.
func (f *TSNetForwarder) WaitUntilRunning(ctx context.Context) bool {
	ticker := time.NewTicker(250 * time.Millisecond)
	defer ticker.Stop()

	for {
		started, state := f.quickBackendState(ctx)
		if !started {
			return false
		}
		switch state {
		case "Running":
			f.mutex.RLock()
			srv := f.server
			accept := f.acceptRoutes
			applied := f.prefsApplied
			f.mutex.RUnlock()
			if srv != nil && !applied {
				f.applyUnifiedRoutePrefs(ctx, srv, accept)
			}
			return true
		case "Stopped", "NeedsLogin", "NeedsMachineAuth":
			return false
		}

		select {
		case <-ctx.Done():
			return false
		case <-ticker.C:
		}
	}
}

func (f *TSNetForwarder) quickBackendState(ctx context.Context) (bool, string) {
	f.mutex.RLock()
	srv := f.server
	started := f.isStarted
	f.mutex.RUnlock()

	if !started || srv == nil {
		return false, "Stopped"
	}
	lc, err := srv.LocalClient()
	if err != nil {
		return true, "Starting"
	}
	qCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	st, err := lc.StatusWithoutPeers(qCtx)
	if err != nil {
		return true, "Starting"
	}
	return true, st.BackendState
}

// DialContext dials a target over the shared Tailscale userspace network stack.
func (f *TSNetForwarder) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	f.mutex.RLock()
	srv := f.server
	f.mutex.RUnlock()

	if srv == nil {
		return nil, errors.New("tailscale tsnet is not started")
	}
	return srv.Dial(ctx, network, address)
}

func (f *TSNetForwarder) setUnifiedLastError(msg string) {
	f.mutex.Lock()
	f.lastStatusErr = msg
	f.mutex.Unlock()
}
