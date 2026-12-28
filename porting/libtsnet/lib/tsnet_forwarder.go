package libtsnet_forwarder

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"tailscale.com/ipn"
	"tailscale.com/tsnet"
)

// ForwardCallback defines the forwarding status callback interface
type ForwardCallback struct {
	OnForwardSuccess func(remoteAddr string, remotePort int, localPort int)
	OnForwardClosed  func(remoteAddr string, remotePort int, localPort int)
	OnForwardError   func(remoteAddr string, remotePort int, localPort int, err error)
}

// ConnectCallback defines the connection status callback interface
type ConnectCallback struct {
	OnConnectSuccess func(hostname string, magicDNS string, ipv4 string, ipv6 string)
	OnConnectError   func(hostname string, err error)
}

// ForwardInfo stores forwarding information
type ForwardInfo struct {
	RemoteAddr string
	RemotePort int
	LocalPort  int
	Listener   net.Listener
	Cancel     context.CancelFunc
}

// TSNetForwarder tsnet forwarder
type TSNetForwarder struct {
	server          *tsnet.Server
	authKey         string
	hostname        string
	stateDir        string
	forwards        map[string]*ForwardInfo
	callback        *ForwardCallback
	connectCallback *ConnectCallback
	// connectMu serializes server lifecycle transitions (start/stop/reconnect/config restart).
	// Lock ordering: always acquire connectMu BEFORE mutex; NEVER hold mutex across
	// blocking network calls (server.Start / server.Up / server.Close) so status readers
	// (IsStarted, GetHostname, GetForwards, etc.) never block the UI thread.
	connectMu       sync.Mutex
	mutex           sync.RWMutex
	isStarted       bool
	connectCancel   context.CancelFunc
	connectInFlight atomic.Bool

	// Loopback SOCKS5 proxy state (for iOS 17+ WKWebView ProxyConfiguration)
	socks5Mu       sync.Mutex
	socks5Listener net.Listener
	socks5Port     int
	socks5Cancel   context.CancelFunc

	// Unified node configuration & state (shared across LinkDesk + NodePilot + future workspaces)
	controlURL    string
	acceptRoutes  bool
	prefsApplied  bool
	ephemeral     bool
	lastStatusErr string
	logSink       func(format string, args ...any)
	cancelWatch   context.CancelFunc
}

var globalForwarder *TSNetForwarder
var initOnce sync.Once

// GetInstance gets the global singleton
func GetInstance() *TSNetForwarder {
	initOnce.Do(func() {
		globalForwarder = &TSNetForwarder{
			forwards:     make(map[string]*ForwardInfo),
			stateDir:     "/tmp/tsnet-forwarder", // default state directory
			acceptRoutes: true,
		}
	})
	return globalForwarder
}

// cancelActiveConnect aborts any in-flight tsnet.Server.Up call immediately.
// Safe to call without holding connectMu.
func (f *TSNetForwarder) cancelActiveConnect() {
	f.mutex.Lock()
	cancel := f.connectCancel
	f.connectCancel = nil
	f.mutex.Unlock()
	if cancel != nil {
		cancel()
	}
}

// UpdateTsnetAuthKey sets the tsnet authentication key
func (f *TSNetForwarder) UpdateTsnetAuthKey(authKey string) error {
	f.connectMu.Lock()
	defer f.connectMu.Unlock()

	f.mutex.Lock()
	if f.authKey == authKey {
		f.mutex.Unlock()
		return nil
	}
	f.authKey = authKey
	needRestart := f.isStarted
	f.mutex.Unlock()

	// If the server is already started, need to reinitialize
	if needRestart {
		f.TsnetStopAllForwards()
		f.stopServerLocked()
		return f.startServerLocked()
	}
	return nil
}

// TsnetUpdateHostname sets the tsnet client hostname
func (f *TSNetForwarder) TsnetUpdateHostname(hostname string) error {
	f.connectMu.Lock()
	defer f.connectMu.Unlock()

	f.mutex.Lock()
	if f.hostname == hostname {
		f.mutex.Unlock()
		return nil
	}
	f.hostname = hostname
	needRestart := f.isStarted
	f.mutex.Unlock()

	// If the server is already started, need to reinitialize to use the new hostname
	if needRestart {
		f.TsnetStopAllForwards()
		f.stopServerLocked()
		return f.startServerLocked()
	}
	return nil
}

// TsnetUpdateStateDir sets the tsnet state directory
func (f *TSNetForwarder) TsnetUpdateStateDir(stateDir string) error {
	f.connectMu.Lock()
	defer f.connectMu.Unlock()

	f.mutex.Lock()
	if f.stateDir == stateDir {
		f.mutex.Unlock()
		return nil
	}
	f.stateDir = stateDir
	needRestart := f.isStarted
	f.mutex.Unlock()

	// If the server is already started, need to reinitialize to use the new state directory
	if needRestart {
		f.TsnetStopAllForwards()
		f.stopServerLocked()
		return f.startServerLocked()
	}
	return nil
}

// Configure updates authKey, hostname, and stateDir in a single atomic operation,
// avoiding multiple consecutive tsnet.Server restarts.
func (f *TSNetForwarder) Configure(authKey, hostname, stateDir string) error {
	f.connectMu.Lock()
	defer f.connectMu.Unlock()

	f.mutex.Lock()
	changed := false
	if authKey != "" && f.authKey != authKey {
		f.authKey = authKey
		changed = true
	} else if !f.isStarted && f.authKey != authKey {
		f.authKey = authKey
		changed = true
	}
	if hostname != "" && f.hostname != hostname {
		f.hostname = hostname
		changed = true
	}
	if stateDir != "" && f.stateDir != stateDir {
		f.stateDir = stateDir
		changed = true
	}
	needRestart := changed && f.isStarted
	f.mutex.Unlock()

	if needRestart {
		f.TsnetStopAllForwards()
		f.stopServerLocked()
		return f.startServerLocked()
	}
	return nil
}

// stopAllForwardsLocked cancels and closes all active forward listeners.
// Caller must hold f.mutex.
func (f *TSNetForwarder) stopAllForwardsLocked() int {
	count := len(f.forwards)
	for key, info := range f.forwards {
		info.Cancel()
		if info.Listener != nil {
			_ = info.Listener.Close()
		}
		delete(f.forwards, key)
		log.Printf("Stopped forward: %s", key)
	}
	return count
}

// getHostname gets the hostname to use, if not set, use the local hostname
func (f *TSNetForwarder) getHostname() string {
	if f.hostname != "" {
		return f.hostname
	}

	// Try to get the local hostname
	if hostname, err := os.Hostname(); err == nil && hostname != "" {
		return hostname
	}

	// If failed to get, use default value
	return "scrcpy-tsnet-forwarder"
}

// getStateDir gets the state directory to use
func (f *TSNetForwarder) getStateDir() string {
	if f.stateDir != "" {
		return f.stateDir
	}
	return "/tmp/tsnet-forwarder"
}

// hasSavedTailscaleState returns true only when an actual non-empty tsnet state file
// exists inside stateDir (not merely an empty directory created in advance).
func hasSavedTailscaleState(stateDir string) bool {
	if stateDir == "" {
		return false
	}
	info, err := os.Stat(filepath.Join(stateDir, "tailscaled.state"))
	return err == nil && !info.IsDir() && info.Size() > 0
}

// shouldResetStateOnError returns true ONLY when the error strongly indicates
// local tailscaled.state file corruption. Transient network errors, timeouts,
// DNS failures, and cancellations must NEVER wipe persistent state, otherwise
// tsnet loses its node private key and registers a duplicate machine in Tailscale.
func shouldResetStateOnError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return false
	}
	var netErr net.Error
	if errors.As(err, &netErr) {
		return false
	}
	msg := strings.ToLower(err.Error())
	corruptSignals := []string{
		"invalid character",
		"unexpected end of json",
		"corrupt",
		"tailscaled.state",
		"cannot read state",
		"state file",
		"unmarshal",
	}
	for _, sig := range corruptSignals {
		if strings.Contains(msg, sig) {
			return true
		}
	}
	return false
}

// startServerLocked starts the tsnet server without holding f.mutex during network I/O.
// Caller must hold f.connectMu and must NOT hold f.mutex.
func (f *TSNetForwarder) startServerLocked() error {
	f.mutex.RLock()
	existingSrv := f.server
	alreadyStarted := f.isStarted
	tsnetData := f.getStateDir()
	hostname := f.getHostname()
	authKey := f.authKey
	controlURL := f.controlURL
	acceptRoutes := f.acceptRoutes
	ephemeral := f.ephemeral
	logSink := f.logSink
	f.mutex.RUnlock()

	const upTimeout = 25 * time.Second

	// If a shared tsnet.Server was already started (e.g. via interactive Safari login or StartUnified),
	// reuse it and wait until Running rather than tearing down or starting a duplicate server.
	if alreadyStarted && existingSrv != nil {
		if f.IsRunning() {
			return nil
		}
		waitCtx, cancel := context.WithTimeout(context.Background(), upTimeout)
		f.mutex.Lock()
		f.connectCancel = cancel
		f.mutex.Unlock()
		ok := f.WaitUntilRunning(waitCtx)
		f.mutex.Lock()
		f.connectCancel = nil
		f.mutex.Unlock()
		cancel()
		if ok {
			return nil
		}
		return fmt.Errorf("shared tailscale node is not running yet (complete login in Tailscale settings)")
	}

	// Check whether an existing tailscaled.state file is already persisted
	stateExists := hasSavedTailscaleState(tsnetData)
	if stateExists {
		log.Printf("Found existing Tailscale state file in %s, reusing node identity", tsnetData)
	}

	startAndBringUp := func() (*tsnet.Server, error) {
		srv := &tsnet.Server{
			Dir:        tsnetData,
			Hostname:   hostname,
			AuthKey:    authKey,
			ControlURL: controlURL,
			Ephemeral:  ephemeral,
		}
		if logSink != nil {
			srv.Logf = logSink
		}
		if err := srv.Start(); err != nil {
			_ = srv.Close()
			return nil, fmt.Errorf("failed to start tsnet server: %v", err)
		}

		ctx, cancel := context.WithTimeout(context.Background(), upTimeout)
		f.mutex.Lock()
		f.connectCancel = cancel
		f.mutex.Unlock()

		_, err := srv.Up(ctx)

		f.mutex.Lock()
		f.connectCancel = nil
		f.mutex.Unlock()
		cancel()

		if err != nil {
			_ = srv.Close()
			return nil, fmt.Errorf("failed to bring up tsnet server: %w", err)
		}

		// Enable accepting advertised subnet routes according to unified preference (default true).
		if lc, lcErr := srv.LocalClient(); lcErr != nil {
			log.Printf("Warning: failed to obtain tsnet LocalClient to enable subnet routes: %v", lcErr)
		} else {
			prefCtx, prefCancel := context.WithTimeout(context.Background(), 5*time.Second)
			_, prefErr := lc.EditPrefs(prefCtx, &ipn.MaskedPrefs{
				Prefs: ipn.Prefs{
					RouteAll: acceptRoutes,
				},
				RouteAllSet: true,
			})
			prefCancel()
			if prefErr != nil {
				log.Printf("Warning: failed to apply Tailscale subnet routes (RouteAll=%v): %v", acceptRoutes, prefErr)
			} else {
				log.Printf("Applied Tailscale subnet route acceptance (RouteAll=%v)", acceptRoutes)
			}
		}

		return srv, nil
	}

	srv, err := startAndBringUp()
	if err != nil {
		// Only wipe persistent state if the local state file itself is corrupt.
		// Never wipe on timeouts or transient network/DNS failures, as removing
		// tailscaled.state destroys the node key and registers duplicate machines.
		if stateExists && shouldResetStateOnError(err) {
			log.Printf("Local tsnet state appears corrupt (%v); clearing %s and retrying once", err, tsnetData)
			_ = os.RemoveAll(tsnetData)
			srv, err = startAndBringUp()
			if err != nil {
				return fmt.Errorf("%w (after state reset)", err)
			}
		} else {
			log.Printf("Failed to bring up tsnet server (preserving existing state at %s): %v", tsnetData, err)
			return err
		}
	}

	f.mutex.Lock()
	f.server = srv
	f.isStarted = true
	f.prefsApplied = true
	f.lastStatusErr = ""
	f.mutex.Unlock()

	ip4, ip6 := srv.TailscaleIPs()

	if stateExists {
		log.Printf("TSNet server reused existing state with hostname '%s', state dir '%s' and IPs: %v, %v", hostname, tsnetData, ip4, ip6)
	} else {
		log.Printf("TSNet server started with hostname '%s', state dir '%s' and IPs: %v, %v", hostname, tsnetData, ip4, ip6)
	}

	return nil
}

// stopServerLocked stops the tsnet server without holding f.mutex across srv.Close().
// Caller must hold f.connectMu and must NOT hold f.mutex.
func (f *TSNetForwarder) stopServerLocked() {
	f.mutex.Lock()
	srv := f.server
	f.server = nil
	f.isStarted = false
	f.prefsApplied = false
	cancel := f.connectCancel
	f.connectCancel = nil
	watchCancel := f.cancelWatch
	f.cancelWatch = nil
	f.mutex.Unlock()

	if watchCancel != nil {
		watchCancel()
	}
	if cancel != nil {
		cancel()
	}
	if srv != nil {
		_ = srv.Close()
	}
}

// TsnetStartForward starts port forwarding
func (f *TSNetForwarder) TsnetStartForward(remoteAddr string, remotePort int, localPort int) error {
	// Ensure the server is started without holding f.mutex across network I/O
	if !f.IsStarted() {
		f.connectMu.Lock()
		err := f.startServerLocked()
		f.connectMu.Unlock()
		if err != nil {
			log.Printf("Failed to start server: %v", err)
			f.mutex.RLock()
			cb := f.callback
			f.mutex.RUnlock()
			if cb != nil && cb.OnForwardError != nil {
				cb.OnForwardError(remoteAddr, remotePort, localPort, err)
			}
			return err
		}
	}

	// Generate unique key
	key := fmt.Sprintf("%s:%d->%d", remoteAddr, remotePort, localPort)

	f.mutex.Lock()
	// Check if already exists
	if _, exists := f.forwards[key]; exists {
		f.mutex.Unlock()
		log.Printf("Forward already exists: %s", key)
		return nil
	}

	// Bind explicitly to IPv4 loopback so it matches client connections and
	// Swift's 127.0.0.1 availability probe, and avoids iOS wildcard socket reclamation.
	listener, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", localPort))
	if err != nil {
		cb := f.callback
		f.mutex.Unlock()
		log.Printf("Failed to create listener on port %d: %v", localPort, err)
		if cb != nil && cb.OnForwardError != nil {
			cb.OnForwardError(remoteAddr, remotePort, localPort, err)
		}
		return err
	}

	// Create context for cancellation
	ctx, cancel := context.WithCancel(context.Background())

	// Store forwarding information
	forwardInfo := &ForwardInfo{
		RemoteAddr: remoteAddr,
		RemotePort: remotePort,
		LocalPort:  localPort,
		Listener:   listener,
		Cancel:     cancel,
	}
	f.forwards[key] = forwardInfo
	cb := f.callback
	f.mutex.Unlock()

	// Start forwarding goroutine
	go f.handleForward(ctx, forwardInfo)

	log.Printf("Started forward: %s", key)
	if cb != nil && cb.OnForwardSuccess != nil {
		cb.OnForwardSuccess(remoteAddr, remotePort, localPort)
	}

	return nil
}

// handleForward handles port forwarding
func (f *TSNetForwarder) handleForward(ctx context.Context, info *ForwardInfo) {
	defer func() {
		if info.Listener != nil {
			_ = info.Listener.Close()
		}
		f.mutex.Lock()
		key := fmt.Sprintf("%s:%d->%d", info.RemoteAddr, info.RemotePort, info.LocalPort)
		if current, exists := f.forwards[key]; exists && current == info {
			delete(f.forwards, key)
		}
		cb := f.callback
		f.mutex.Unlock()

		if cb != nil && cb.OnForwardClosed != nil {
			cb.OnForwardClosed(info.RemoteAddr, info.RemotePort, info.LocalPort)
		}
	}()

	for {
		select {
		case <-ctx.Done():
			return
		default:
			// Accept local connection
			localConn, err := info.Listener.Accept()
			if err != nil {
				// Normal shutdown when listener is closed on stop/cleanup
				if ctx.Err() != nil {
					return
				}
				f.mutex.RLock()
				cb := f.callback
				f.mutex.RUnlock()
				if cb != nil && cb.OnForwardError != nil {
					cb.OnForwardError(info.RemoteAddr, info.RemotePort, info.LocalPort, err)
				}
				return
			}

			// Handle connection
			go f.handleConnection(ctx, localConn, info)
		}
	}
}

// handleConnection handles a single connection
func (f *TSNetForwarder) handleConnection(ctx context.Context, localConn net.Conn, info *ForwardInfo) {
	defer localConn.Close()

	// Safely snapshot f.server and callback under RLock to prevent nil-pointer
	// panic when stopServer() runs concurrently.
	f.mutex.RLock()
	srv := f.server
	cb := f.callback
	f.mutex.RUnlock()

	if srv == nil {
		err := fmt.Errorf("tsnet server is not running")
		log.Printf("Failed to connect to remote %s:%d: %v", info.RemoteAddr, info.RemotePort, err)
		if cb != nil && cb.OnForwardError != nil {
			cb.OnForwardError(info.RemoteAddr, info.RemotePort, info.LocalPort, err)
		}
		return
	}

	// If the shared tsnet node is still finishing startup/wake-up, wait briefly before dialing.
	if f.IsStarting() {
		waitCtx, waitCancel := context.WithTimeout(ctx, 8*time.Second)
		_ = f.WaitUntilRunning(waitCtx)
		waitCancel()
	}

	// Connect to remote address through tsnet with an explicit dial timeout
	// so stale/suspended iOS network stacks cannot hang indefinitely.
	remoteAddr := fmt.Sprintf("%s:%d", info.RemoteAddr, info.RemotePort)
	dialCtx, dialCancel := context.WithTimeout(ctx, 15*time.Second)
	remoteConn, err := srv.Dial(dialCtx, "tcp", remoteAddr)
	dialCancel()
	if err != nil {
		log.Printf("Failed to connect to remote %s: %v", remoteAddr, err)
		if cb != nil && cb.OnForwardError != nil {
			cb.OnForwardError(info.RemoteAddr, info.RemotePort, info.LocalPort, err)
		}
		return
	}
	defer remoteConn.Close()

	// Bidirectional data forwarding
	done := make(chan struct{}, 2)

	// Local to remote
	go func() {
		defer func() { done <- struct{}{} }()
		_, _ = io.Copy(remoteConn, localConn)
	}()

	// Remote to local
	go func() {
		defer func() { done <- struct{}{} }()
		_, _ = io.Copy(localConn, remoteConn)
	}()

	// Wait for either direction to complete or context cancellation
	select {
	case <-done:
	case <-ctx.Done():
	}
}

// TsnetStopForward stops port forwarding
func (f *TSNetForwarder) TsnetStopForward(remoteAddr string, remotePort int, localPort int) int {
	f.mutex.Lock()
	defer f.mutex.Unlock()

	// Find and stop matching forwards
	var toRemove []string
	for key, info := range f.forwards {
		if (remoteAddr == "" || info.RemoteAddr == remoteAddr) &&
			(remotePort == 0 || info.RemotePort == remotePort) &&
			(localPort == 0 || info.LocalPort == localPort) {
			toRemove = append(toRemove, key)
		}
	}

	for _, key := range toRemove {
		if info, exists := f.forwards[key]; exists {
			info.Cancel()
			if info.Listener != nil {
				_ = info.Listener.Close()
			}
			delete(f.forwards, key)
			log.Printf("Stopped forward: %s", key)
		}
	}

	return len(toRemove)
}

// TsnetStopAllForwards stops all port forwarding
func (f *TSNetForwarder) TsnetStopAllForwards() int {
	f.mutex.Lock()
	defer f.mutex.Unlock()

	return f.stopAllForwardsLocked()
}

// TsnetRegisterCallback registers callback functions
func (f *TSNetForwarder) TsnetRegisterCallback(callback *ForwardCallback) {
	f.mutex.Lock()
	defer f.mutex.Unlock()

	f.callback = callback
}

// TsnetRegisterConnectCallback registers connection callback functions
func (f *TSNetForwarder) TsnetRegisterConnectCallback(callback *ConnectCallback) {
	f.mutex.Lock()
	defer f.mutex.Unlock()

	f.connectCallback = callback
}

// TsnetConnect connects to Tailscale network and returns connection information via callback
func (f *TSNetForwarder) TsnetConnect() error {
	f.connectMu.Lock()
	defer f.connectMu.Unlock()

	f.mutex.RLock()
	authKey := f.authKey
	wasAlreadyStarted := f.isStarted
	stateDir := f.getStateDir()
	hostname := f.getHostname()
	cb := f.connectCallback
	f.mutex.RUnlock()

	// Allow connecting when an AuthKey is configured, OR a persistent interactive/web login
	// state already exists on disk, OR the shared tsnet.Server is already started.
	if authKey == "" && !wasAlreadyStarted && !hasSavedTailscaleState(stateDir) {
		err := fmt.Errorf("auth key is not set and no saved tailscale login exists")
		if cb != nil && cb.OnConnectError != nil {
			cb.OnConnectError(hostname, err)
		}
		return err
	}

	// Start the server (this will connect to Tailscale without holding f.mutex)
	if err := f.startServerLocked(); err != nil {
		f.mutex.RLock()
		hostname = f.getHostname()
		cb = f.connectCallback
		f.mutex.RUnlock()
		if cb != nil && cb.OnConnectError != nil {
			cb.OnConnectError(hostname, err)
		}
		return err
	}

	// Get connection information
	f.mutex.RLock()
	hostname = f.getHostname()
	srv := f.server
	cb = f.connectCallback
	f.mutex.RUnlock()

	var ipv4Str, ipv6Str string
	if srv != nil {
		ip4, ip6 := srv.TailscaleIPs()
		if ip4.IsValid() {
			ipv4Str = ip4.String()
		}
		if ip6.IsValid() {
			ipv6Str = ip6.String()
		}
	}

	// Generate MagicDNS information (actual format depends on tailnet configuration)
	magicDNS := f.getMagicDNS(hostname)

	// Call success callback (always call regardless of new or reused connection)
	if cb != nil && cb.OnConnectSuccess != nil {
		cb.OnConnectSuccess(hostname, magicDNS, ipv4Str, ipv6Str)
	}

	// Log success with appropriate message
	if wasAlreadyStarted {
		log.Printf("Reused existing Tailscale connection - Hostname: %s, MagicDNS: %s, IPv4: %s, IPv6: %s",
			hostname, magicDNS, ipv4Str, ipv6Str)
	} else {
		log.Printf("Successfully connected to Tailscale network - Hostname: %s, MagicDNS: %s, IPv4: %s, IPv6: %s",
			hostname, magicDNS, ipv4Str, ipv6Str)
	}

	return nil
}

// TsnetConnectAsync connects to Tailscale network asynchronously
func (f *TSNetForwarder) TsnetConnectAsync() {
	if !f.connectInFlight.CompareAndSwap(false, true) {
		log.Printf("Async connection already in progress; skipping duplicate request")
		return
	}
	go func() {
		defer f.connectInFlight.Store(false)
		if err := f.TsnetConnect(); err != nil {
			log.Printf("Async connection failed: %v", err)
		}
	}()
}

// TsnetReconnect closes any existing server/forwards (preserving stateDir) and reconnects.
// Essential on iOS after returning from background where OS suspension may have
// reclaimed underlying WireGuard/DERP/TCP sockets while f.isStarted remained true.
func (f *TSNetForwarder) TsnetReconnect() error {
	// Abort any stuck in-flight connect attempt first so we don't wait 25s on connectMu
	f.cancelActiveConnect()

	f.connectMu.Lock()
	f.TsnetStopAllForwards()
	f.stopServerLocked()
	f.connectMu.Unlock()

	return f.TsnetConnect()
}

// TsnetReconnectAsync reconnects to Tailscale network asynchronously
func (f *TSNetForwarder) TsnetReconnectAsync() {
	if !f.connectInFlight.CompareAndSwap(false, true) {
		log.Printf("Async reconnection already in progress; skipping duplicate request")
		return
	}
	go func() {
		defer f.connectInFlight.Store(false)
		if err := f.TsnetReconnect(); err != nil {
			log.Printf("Async reconnection failed: %v", err)
		}
	}()
}

// getMagicDNS resolves the real MagicDNS FQDN for this node via tsnet LocalClient.
func (f *TSNetForwarder) getMagicDNS(hostname string) string {
	f.mutex.RLock()
	srv := f.server
	f.mutex.RUnlock()

	if srv != nil {
		if lc, err := srv.LocalClient(); err == nil {
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			st, stErr := lc.StatusWithoutPeers(ctx)
			cancel()
			if stErr == nil && st != nil {
				if st.Self != nil {
					if dns := strings.TrimSuffix(strings.TrimSpace(st.Self.DNSName), "."); dns != "" {
						return dns
					}
				}
				if suffix := strings.TrimSuffix(strings.TrimSpace(st.MagicDNSSuffix), "."); suffix != "" && hostname != "" {
					return hostname + "." + suffix
				}
			}
		}
	}
	return hostname
}

// GetForwards gets all current forwarding information
func (f *TSNetForwarder) GetForwards() map[string]*ForwardInfo {
	f.mutex.RLock()
	defer f.mutex.RUnlock()

	result := make(map[string]*ForwardInfo)
	for k, v := range f.forwards {
		result[k] = v
	}
	return result
}

// IsStarted checks if the server is already started
func (f *TSNetForwarder) IsStarted() bool {
	f.mutex.RLock()
	defer f.mutex.RUnlock()
	return f.isStarted
}

// GetTailscaleIPs gets Tailscale IP addresses
func (f *TSNetForwarder) GetTailscaleIPs() []string {
	f.mutex.RLock()
	defer f.mutex.RUnlock()

	if f.server == nil {
		return nil
	}

	ip4, ip6 := f.server.TailscaleIPs()
	var result []string
	if ip4.IsValid() {
		result = append(result, ip4.String())
	}
	if ip6.IsValid() {
		result = append(result, ip6.String())
	}
	return result
}

// GetHostname gets the currently used hostname
func (f *TSNetForwarder) GetHostname() string {
	f.mutex.RLock()
	defer f.mutex.RUnlock()

	return f.getHostname()
}

// GetStateDir gets the currently used state directory
func (f *TSNetForwarder) GetStateDir() string {
	f.mutex.RLock()
	defer f.mutex.RUnlock()

	return f.getStateDir()
}

// Cleanup cleans up resources
func (f *TSNetForwarder) Cleanup() int {
	// Cancel any in-flight connect attempt first so Cleanup returns promptly
	f.cancelActiveConnect()

	f.connectMu.Lock()
	defer f.connectMu.Unlock()

	// Stop loopback SOCKS5 proxy if running
	f.TsnetStopSocks5Proxy()

	// Stop all forwards and close their listeners immediately
	count := f.TsnetStopAllForwards()

	// Stop server
	f.stopServerLocked()

	return count
}
