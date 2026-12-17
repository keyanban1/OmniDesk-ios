package router

import (
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"
)

type mockTSDialer struct {
	mu       sync.RWMutex
	running  bool
	starting bool
	dialFn   func(ctx context.Context, network, addr string) (net.Conn, error)
}

func (m *mockTSDialer) IsRunning() bool {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.running
}

func (m *mockTSDialer) IsStarting() bool {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.starting && !m.running
}

func (m *mockTSDialer) WaitUntilRunning(ctx context.Context) bool {
	ticker := time.NewTicker(20 * time.Millisecond)
	defer ticker.Stop()
	for {
		m.mu.RLock()
		run, start := m.running, m.starting
		m.mu.RUnlock()
		if run {
			return true
		}
		if !start {
			return false
		}
		select {
		case <-ctx.Done():
			return false
		case <-ticker.C:
		}
	}
}

func (m *mockTSDialer) setRunning(v bool) {
	m.mu.Lock()
	m.running = v
	if v {
		m.starting = false
	}
	m.mu.Unlock()
}

func (m *mockTSDialer) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	if m.dialFn != nil {
		return m.dialFn(ctx, network, addr)
	}
	var d net.Dialer
	return d.DialContext(ctx, network, addr)
}

func newFakePVEServer(t *testing.T) *httptest.Server {
	t.Helper()
	return httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"data":[{"realm":"pam","type":"pam"}]}`))
	}))
}

func TestProbePriorityAndFailover(t *testing.T) {
	lanSrv := newFakePVEServer(t)
	defer lanSrv.Close()
	tsSrv := newFakePVEServer(t)
	defer tsSrv.Close()
	pubSrv := newFakePVEServer(t)
	defer pubSrv.Close()

	dialer := &mockTSDialer{running: true}
	r := NewRouter(dialer)

	if err := r.Configure(TargetConfig{
		ServerID:         "pve-1",
		LanURL:           lanSrv.URL,
		TailscaleURL:     tsSrv.URL,
		PublicURL:        pubSrv.URL,
		RouteMode:        RouteAuto,
		AllowInsecureTLS: true,
	}); err != nil {
		t.Fatalf("configure: %v", err)
	}

	st := r.Probe(context.Background())
	if st.ActiveRoute != RouteLAN {
		t.Fatalf("expected LAN priority, got %s", st.ActiveRoute)
	}
	if st.CertFingerprint == "" {
		t.Fatalf("expected non-empty SHA-256 cert fingerprint")
	}

	// Shut down LAN -> should fail over to Tailscale.
	lanSrv.Close()
	st = r.Probe(context.Background())
	if st.ActiveRoute != RouteTailscale {
		t.Fatalf("expected Tailscale failover, got %s", st.ActiveRoute)
	}

	// Mark Tailscale offline -> should fail over to Public.
	dialer.running = false
	st = r.Probe(context.Background())
	if st.ActiveRoute != RoutePublic {
		t.Fatalf("expected Public failover, got %s", st.ActiveRoute)
	}
}

func TestManualRouteLockingAndFingerprintPinning(t *testing.T) {
	pubSrv := newFakePVEServer(t)
	defer pubSrv.Close()

	r := NewRouter(&mockTSDialer{running: false})
	if err := r.Configure(TargetConfig{
		ServerID:         "pve-pin",
		PublicURL:        pubSrv.URL,
		RouteMode:        RoutePublic,
		AllowInsecureTLS: true,
	}); err != nil {
		t.Fatalf("configure: %v", err)
	}

	st := r.Probe(context.Background())
	if !st.Probes[RoutePublic].Reachable {
		t.Fatalf("expected public endpoint reachable: %+v", st.Probes[RoutePublic])
	}
	fp := st.CertFingerprint

	// Configure with wrong fingerprint -> probe should fail TLS verification.
	if err := r.Configure(TargetConfig{
		ServerID:            "pve-pin",
		PublicURL:           pubSrv.URL,
		RouteMode:           RoutePublic,
		AllowInsecureTLS:    true,
		ExpectedFingerprint: "00:11:22:33",
	}); err != nil {
		t.Fatalf("configure mismatch pin: %v", err)
	}
	st = r.Probe(context.Background())
	if st.Probes[RoutePublic].Reachable {
		t.Fatalf("expected fingerprint mismatch to fail TLS verification")
	}

	// Configure with exact fingerprint -> should succeed.
	if err := r.Configure(TargetConfig{
		ServerID:            "pve-pin",
		PublicURL:           pubSrv.URL,
		RouteMode:           RoutePublic,
		AllowInsecureTLS:    false,
		ExpectedFingerprint: fp,
	}); err != nil {
		t.Fatalf("configure exact pin: %v", err)
	}
	st = r.Probe(context.Background())
	if !st.Probes[RoutePublic].Reachable {
		t.Fatalf("expected exact fingerprint pin to succeed: %+v", st.Probes[RoutePublic])
	}

	// Locking an unconfigured route should return an error.
	if _, err := r.SetMode(RouteLAN); err == nil {
		t.Fatalf("expected error when locking unconfigured LAN route")
	}
}

func TestLanUrlFallbackOverTailscaleSubnetRouter(t *testing.T) {
	remoteLanSrv := newFakePVEServer(t)
	defer remoteLanSrv.Close()

	// Simulate an unreachable direct LAN address (127.0.0.1:1), while tsDialer
	// routes it to the real server (simulating a Tailscale subnet router).
	tsDialer := &mockTSDialer{
		running: true,
		dialFn: func(ctx context.Context, network, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, network, remoteLanSrv.Listener.Addr().String())
		},
	}

	r := NewRouter(tsDialer)
	if err := r.Configure(TargetConfig{
		ServerID:         "pve-subnet",
		LanURL:           "https://127.0.0.1:1", // unreachable directly
		TailscaleURL:     "",                    // intentionally omitted
		RouteMode:        RouteAuto,
		AllowInsecureTLS: true,
	}); err != nil {
		t.Fatalf("configure: %v", err)
	}

	st := r.Probe(context.Background())
	if st.ActiveRoute != RouteTailscale {
		t.Fatalf("expected LanURL to fall back over Tailscale subnet router, got %s (probes=%+v)", st.ActiveRoute, st.Probes)
	}
}

func TestProbeWaitsForTailscaleStartupInAutoMode(t *testing.T) {
	remoteLanSrv := newFakePVEServer(t)
	defer remoteLanSrv.Close()

	// Simulate cold app launch off-LAN: tsnet is actively Starting and becomes Running after 250ms.
	tsDialer := &mockTSDialer{
		running:  false,
		starting: true,
		dialFn: func(ctx context.Context, network, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, network, remoteLanSrv.Listener.Addr().String())
		},
	}

	go func() {
		time.Sleep(250 * time.Millisecond)
		tsDialer.setRunning(true)
	}()

	r := NewRouter(tsDialer)
	if err := r.Configure(TargetConfig{
		ServerID:         "pve-cold-start",
		LanURL:           "https://127.0.0.1:1", // unreachable directly
		RouteMode:        RouteAuto,
		AllowInsecureTLS: true,
	}); err != nil {
		t.Fatalf("configure: %v", err)
	}

	st := r.Probe(context.Background())
	if st.ActiveRoute != RouteTailscale {
		t.Fatalf("expected Probe to wait for tsnet startup and pick tailscale, got %s (probes=%+v)", st.ActiveRoute, st.Probes)
	}
	if !st.Probes[RouteTailscale].Reachable {
		t.Fatalf("expected tailscale probe to be reachable after startup: %+v", st.Probes[RouteTailscale])
	}
}

func TestProbeDoesNotWaitForTailscaleWhenLanSucceeds(t *testing.T) {
	lanSrv := newFakePVEServer(t)
	defer lanSrv.Close()

	// tsnet is stuck in Starting forever, but LAN is reachable.
	tsDialer := &mockTSDialer{
		running:  false,
		starting: true,
	}

	r := NewRouter(tsDialer)
	if err := r.Configure(TargetConfig{
		ServerID:         "pve-lan-fast",
		LanURL:           lanSrv.URL,
		RouteMode:        RouteAuto,
		AllowInsecureTLS: true,
	}); err != nil {
		t.Fatalf("configure: %v", err)
	}

	start := time.Now()
	st := r.Probe(context.Background())
	elapsed := time.Since(start)
	if st.ActiveRoute != RouteLAN {
		t.Fatalf("expected LAN route immediately, got %s", st.ActiveRoute)
	}
	if elapsed > 2*time.Second {
		t.Fatalf("expected fast LAN probe without waiting for tsnet startup, took %v", elapsed)
	}
}

func TestProbeCatchesTailscaleReadyDuringPhase1(t *testing.T) {
	remoteLanSrv := newFakePVEServer(t)
	defer remoteLanSrv.Close()

	// tsnet starts as not-running, then becomes Running almost immediately while
	// Phase 1 LAN probe is still timing out (simulating an unreachable LAN host).
	tsDialer := &mockTSDialer{
		running:  false,
		starting: true,
		dialFn: func(ctx context.Context, network, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, network, remoteLanSrv.Listener.Addr().String())
		},
	}

	// Pick a non-routable TEST-NET address (192.0.2.1) so LAN probe waits rather than fast-refusing.
	go func() {
		time.Sleep(50 * time.Millisecond)
		tsDialer.setRunning(true)
	}()

	r := NewRouter(tsDialer)
	if err := r.Configure(TargetConfig{
		ServerID:         "pve-phase1-race",
		LanURL:           "https://192.0.2.1:8006",
		RouteMode:        RouteAuto,
		AllowInsecureTLS: true,
	}); err != nil {
		t.Fatalf("configure: %v", err)
	}

	st := r.Probe(context.Background())
	if st.ActiveRoute != RouteTailscale {
		t.Fatalf("expected Probe to re-probe Tailscale after it became Running during Phase 1, got %s (probes=%+v)", st.ActiveRoute, st.Probes)
	}
}

func TestTailscaleSteadyRTTWarmupAndLiveLatencyUpdate(t *testing.T) {
	var calls int
	var mu sync.Mutex
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		calls++
		c := calls
		mu.Unlock()
		// First cold request simulates 380ms DERP/WireGuard handshake; second warm request is fast.
		if c == 1 {
			time.Sleep(380 * time.Millisecond)
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"data":[]}`))
	}))
	defer srv.Close()

	r := NewRouter(&mockTSDialer{running: true})
	if err := r.Configure(TargetConfig{
		ServerID:         "pve-steady",
		TailscaleURL:     srv.URL,
		RouteMode:        RouteTailscale,
		AllowInsecureTLS: true,
	}); err != nil {
		t.Fatalf("configure: %v", err)
	}

	st := r.Probe(context.Background())
	if st.ActiveRoute != RouteTailscale {
		t.Fatalf("expected tailscale active, got %s", st.ActiveRoute)
	}
	if st.LatencyMs >= 300 {
		t.Fatalf("expected warm follow-up RTT < 300ms after 380ms cold spike, got %dms", st.LatencyMs)
	}

	r.RecordLatency(RouteTailscale, 42)
	if got := r.State().LatencyMs; got != 42 {
		t.Fatalf("expected live latency 42ms after RecordLatency, got %dms", got)
	}
}
