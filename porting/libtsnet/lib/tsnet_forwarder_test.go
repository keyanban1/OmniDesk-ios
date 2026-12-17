package libtsnet_forwarder

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

// newTestForwarder creates an isolated TSNetForwarder marked as started (with nil tsnet.Server)
// so local listener lifecycle and nil-server safety can be tested offline without Tailscale credentials.
func newTestForwarder() *TSNetForwarder {
	return &TSNetForwarder{
		forwards:  make(map[string]*ForwardInfo),
		stateDir:  "/tmp/tsnet-test",
		isStarted: true,
	}
}

func getFreeLoopbackPort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("failed to allocate free port: %v", err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()
	return port
}

func TestStopForwardReleasesLocalPortImmediately(t *testing.T) {
	f := newTestForwarder()
	port := getFreeLoopbackPort(t)

	if err := f.TsnetStartForward("100.64.0.1", 5555, port); err != nil {
		t.Fatalf("TsnetStartForward failed: %v", err)
	}

	// Verify port is occupied while forward is active
	if ln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", port)); err == nil {
		_ = ln.Close()
		t.Fatalf("expected port %d to be bound while forward is active", port)
	}

	stopped := f.TsnetStopForward("100.64.0.1", 5555, port)
	if stopped != 1 {
		t.Fatalf("expected stopped count 1, got %d", stopped)
	}

	// Port MUST be immediately re-bindable after stop (no zombie listener)
	ln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		t.Fatalf("port %d still occupied after TsnetStopForward: %v", port, err)
	}
	_ = ln.Close()

	// Starting a new forward on the exact same port must also succeed
	if err := f.TsnetStartForward("100.64.0.1", 5555, port); err != nil {
		t.Fatalf("restart TsnetStartForward on same port failed: %v", err)
	}
	if len(f.GetForwards()) != 1 {
		t.Fatalf("expected 1 active forward after restart, got %d", len(f.GetForwards()))
	}

	if cleaned := f.Cleanup(); cleaned != 1 {
		t.Fatalf("expected Cleanup count 1, got %d", cleaned)
	}

	// Port must again be free after Cleanup
	ln2, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		t.Fatalf("port %d still occupied after Cleanup: %v", port, err)
	}
	_ = ln2.Close()
}

func TestStopAllForwardsReleasesAllPorts(t *testing.T) {
	f := newTestForwarder()
	p1 := getFreeLoopbackPort(t)
	p2 := getFreeLoopbackPort(t)

	if err := f.TsnetStartForward("100.64.0.1", 5555, p1); err != nil {
		t.Fatalf("start p1 failed: %v", err)
	}
	if err := f.TsnetStartForward("100.64.0.2", 5900, p2); err != nil {
		t.Fatalf("start p2 failed: %v", err)
	}

	stopped := f.TsnetStopAllForwards()
	if stopped != 2 {
		t.Fatalf("expected 2 stopped forwards, got %d", stopped)
	}
	if len(f.GetForwards()) != 0 {
		t.Fatalf("expected 0 active forwards, got %d", len(f.GetForwards()))
	}

	for _, p := range []int{p1, p2} {
		ln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", p))
		if err != nil {
			t.Fatalf("port %d still bound after TsnetStopAllForwards: %v", p, err)
		}
		_ = ln.Close()
	}
}

func TestHandleConnectionNilServerDoesNotPanic(t *testing.T) {
	f := newTestForwarder()
	var errMu sync.Mutex
	var gotErr error
	done := make(chan struct{}, 1)

	f.TsnetRegisterCallback(&ForwardCallback{
		OnForwardError: func(remoteAddr string, remotePort int, localPort int, err error) {
			errMu.Lock()
			gotErr = err
			errMu.Unlock()
			select {
			case done <- struct{}{}:
			default:
			}
		},
	})

	port := getFreeLoopbackPort(t)
	if err := f.TsnetStartForward("100.64.0.1", 5555, port); err != nil {
		t.Fatalf("TsnetStartForward failed: %v", err)
	}
	defer f.TsnetStopAllForwards()

	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), 2*time.Second)
	if err != nil {
		t.Fatalf("dial local forward failed: %v", err)
	}
	defer conn.Close()

	select {
	case <-done:
		errMu.Lock()
		errVal := gotErr
		errMu.Unlock()
		if errVal == nil {
			t.Fatalf("expected non-nil error callback when server is nil")
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("timed out waiting for OnForwardError callback on nil server")
	}
}

func TestConfigureNoOpWhenUnchanged(t *testing.T) {
	f := newTestForwarder()
	f.authKey = "tskey-test"
	f.hostname = "host-a"
	f.stateDir = "/tmp/state-a"

	// Because nothing changed, Configure must not attempt to restart server
	if err := f.Configure("tskey-test", "host-a", "/tmp/state-a"); err != nil {
		t.Fatalf("Configure unchanged returned error: %v", err)
	}
	if !f.IsStarted() {
		t.Fatalf("expected forwarder to remain started when config unchanged")
	}
}

func TestOAuthNotifyErrorOnMissingCredentials(t *testing.T) {
	c := &OAuthClient{
		config: &OAuthConfig{
			TokenURL: "http://127.0.0.1:1/invalid",
		},
	}
	var gotTokenErr error
	c.RegisterOAuthCallback(&OAuthCallback{
		OnTokenError: func(err error) {
			gotTokenErr = err
		},
	})

	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	_, err := c.GetAccessToken(ctx)
	if err == nil {
		t.Fatalf("expected error with empty credentials")
	}
	if gotTokenErr == nil {
		t.Fatalf("expected OnTokenError callback to be invoked")
	}
}

func TestStatusReadersDoNotBlockDuringConnectLifecycle(t *testing.T) {
	f := &TSNetForwarder{
		forwards: make(map[string]*ForwardInfo),
		hostname: "test-host",
		stateDir: "/tmp/tsnet-test-nonblock",
	}

	// Simulate an in-flight connect holding connectMu (e.g., tsnet.Server.Up waiting on network)
	f.connectMu.Lock()
	defer f.connectMu.Unlock()

	done := make(chan struct{})
	go func() {
		defer close(done)
		if f.IsStarted() {
			t.Errorf("expected IsStarted() == false while connecting")
		}
		if got := f.GetHostname(); got != "test-host" {
			t.Errorf("expected hostname 'test-host', got %q", got)
		}
		if got := f.GetStateDir(); got != "/tmp/tsnet-test-nonblock" {
			t.Errorf("expected stateDir '/tmp/tsnet-test-nonblock', got %q", got)
		}
		if len(f.GetForwards()) != 0 {
			t.Errorf("expected 0 forwards")
		}
		if ips := f.GetTailscaleIPs(); len(ips) != 0 {
			t.Errorf("expected 0 IPs, got %v", ips)
		}
	}()

	select {
	case <-done:
	case <-time.After(1 * time.Second):
		t.Fatalf("status readers blocked while connectMu was held (would freeze UI thread)")
	}
}

func TestHasSavedTailscaleState(t *testing.T) {
	dir := t.TempDir()

	// Empty directory must NOT count as saved state
	if hasSavedTailscaleState(dir) {
		t.Fatalf("expected empty directory to return false")
	}

	// Zero-byte state file must NOT count as saved state
	statePath := filepath.Join(dir, "tailscaled.state")
	if err := os.WriteFile(statePath, nil, 0600); err != nil {
		t.Fatalf("write empty state file: %v", err)
	}
	if hasSavedTailscaleState(dir) {
		t.Fatalf("expected zero-byte tailscaled.state to return false")
	}

	// Non-empty state file must count as saved state
	if err := os.WriteFile(statePath, []byte(`{"_current-profile":"1"}`), 0600); err != nil {
		t.Fatalf("write valid state file: %v", err)
	}
	if !hasSavedTailscaleState(dir) {
		t.Fatalf("expected non-empty tailscaled.state to return true")
	}
}

func TestShouldResetStateOnErrorPreservesStateOnTransientErrors(t *testing.T) {
	transientCases := []struct {
		name string
		err  error
	}{
		{"nil", nil},
		{"canceled", fmt.Errorf("failed to bring up tsnet server: %w", context.Canceled)},
		{"deadline_exceeded", fmt.Errorf("failed to bring up tsnet server: %w", context.DeadlineExceeded)},
		{"net_dns_error", &net.DNSError{Err: "no such host", Name: "controlplane.tailscale.com", IsTemporary: true}},
		{"network_unreachable", errors.New("dial tcp: connect: network is unreachable")},
		{"generic_502", errors.New("controlplane returned HTTP 502 Bad Gateway")},
	}
	for _, tc := range transientCases {
		if shouldResetStateOnError(tc.err) {
			t.Errorf("case %s: expected shouldResetStateOnError=false to preserve node identity, got true", tc.name)
		}
	}

	corruptCases := []struct {
		name string
		err  error
	}{
		{"json_syntax", errors.New("failed to start tsnet server: invalid character '\\x00' looking for beginning of value")},
		{"truncated_json", errors.New("unexpected end of JSON input")},
		{"state_file_corrupt", errors.New("reading tailscaled.state: corrupt data")},
	}
	for _, tc := range corruptCases {
		if !shouldResetStateOnError(tc.err) {
			t.Errorf("case %s: expected shouldResetStateOnError=true for corrupt state, got false", tc.name)
		}
	}
}
