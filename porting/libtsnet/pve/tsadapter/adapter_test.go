package tsadapter

import (
	"context"
	"testing"

	forwarder "me.wsen.scrcpy-tsnet/lib"
)

func TestSharedControllerReflectsSingleForwarderInstance(t *testing.T) {
	dir := t.TempDir()
	fwd := forwarder.GetInstance()
	ctrl := NewSharedControllerWithForwarder(fwd, dir, nil)

	if err := fwd.UpdateControlURL("https://hs.local.test"); err != nil {
		t.Fatalf("UpdateControlURL: %v", err)
	}
	defer func() {
		_ = fwd.UpdateControlURL("")
	}()

	st := ctrl.Status(context.Background())
	if st.ControlURL != "https://hs.local.test" {
		t.Fatalf("SharedController must reflect singleton TSNetForwarder ControlURL, got %q", st.ControlURL)
	}
	if ctrl.IsRunning() {
		t.Fatalf("expected stopped forwarder not to report IsRunning=true")
	}
	if ctrl.IsStarting() {
		t.Fatalf("expected stopped forwarder not to report IsStarting=true")
	}
}
