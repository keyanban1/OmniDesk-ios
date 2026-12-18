package libtsnet_forwarder

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

func TestUnifiedStateDetectionAndControlURL(t *testing.T) {
	dir := t.TempDir()
	fwd := &TSNetForwarder{
		forwards:     make(map[string]*ForwardInfo),
		stateDir:     dir,
		acceptRoutes: true,
	}

	if fwd.HasSavedState() {
		t.Fatalf("expected empty temp dir not to report saved state")
	}

	if err := fwd.UpdateControlURL("  https://headscale.example.com  "); err != nil {
		t.Fatalf("UpdateControlURL failed: %v", err)
	}
	if got := fwd.GetControlURL(); got != "https://headscale.example.com" {
		t.Fatalf("expected trimmed controlURL, got %q", got)
	}

	st := fwd.UnifiedStatus(context.Background())
	if st.Started || st.BackendState != "Stopped" {
		t.Fatalf("expected Stopped status, got started=%v state=%q", st.Started, st.BackendState)
	}
	if st.ControlURL != "https://headscale.example.com" {
		t.Fatalf("expected ControlURL in status, got %q", st.ControlURL)
	}
	if !st.AcceptRoutes {
		t.Fatalf("expected AcceptRoutes default true")
	}

	// Simulate a saved interactive Safari login state file on disk.
	statePath := filepath.Join(dir, "tailscaled.state")
	if err := os.WriteFile(statePath, []byte(`{"_machinekey":"privkey:test"}`), 0o600); err != nil {
		t.Fatalf("write fake state file: %v", err)
	}
	if !fwd.HasSavedState() {
		t.Fatalf("expected HasSavedState()=true once non-empty tailscaled.state exists")
	}

	// HasActiveTunnels is false on a fresh forwarder and true when a forward exists.
	if fwd.HasActiveTunnels() {
		t.Fatalf("expected HasActiveTunnels()=false initially")
	}
	fwd.forwards["100.64.0.1:8006->18006"] = &ForwardInfo{Cancel: func() {}}
	if !fwd.HasActiveTunnels() {
		t.Fatalf("expected HasActiveTunnels()=true when forward is registered")
	}
	delete(fwd.forwards, "100.64.0.1:8006->18006")

	// DialContext must return a clear error while stopped.
	if _, err := fwd.DialContext(context.Background(), "tcp", "100.64.0.1:8006"); err == nil {
		t.Fatalf("expected DialContext error when server is stopped")
	}

	// LogoutUnified must wipe stateDir cleanly.
	if err := fwd.LogoutUnified(context.Background()); err != nil {
		t.Fatalf("LogoutUnified failed: %v", err)
	}
	if fwd.HasSavedState() {
		t.Fatalf("expected LogoutUnified to clear persisted state")
	}
}
