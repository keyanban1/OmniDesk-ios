package applog

import (
	"strings"
	"testing"
)

func TestSanitizeAndClear(t *testing.T) {
	dir := t.TempDir()
	logger := New(dir)
	defer logger.Close()

	logger.Info("proxy", "Auth PVEAPIToken=root@pam!ios=super-secret-uuid and tskey-auth-12345")
	logger.Error("ws", "connect /ws?vncticket=PVEVNC:abc&token=bridge999")

	snap := logger.Snapshot(100)
	if snap.Total != 2 {
		t.Fatalf("expected 2 entries, got %d", snap.Total)
	}
	if snap.FileBytes == 0 {
		t.Fatalf("expected log file written to disk")
	}

	if strings.Contains(snap.Entries[0].Message, "super-secret-uuid") ||
		strings.Contains(snap.Entries[0].Message, "tskey-auth-12345") {
		t.Fatalf("sensitive token leaked: %s", snap.Entries[0].Message)
	}
	if strings.Contains(snap.Entries[1].Message, "PVEVNC:abc") ||
		strings.Contains(snap.Entries[1].Message, "bridge999") {
		t.Fatalf("sensitive query param leaked: %s", snap.Entries[1].Message)
	}

	if err := logger.Clear(); err != nil {
		t.Fatalf("clear: %v", err)
	}
	after := logger.Snapshot(100)
	if after.Total != 0 || after.FileBytes != 0 {
		t.Fatalf("expected empty logs after clear, got total=%d bytes=%d", after.Total, after.FileBytes)
	}

	// Disabling logger stops collecting new entries.
	logger.SetEnabled(false)
	logger.Info("proxy", "should not be recorded")
	disabledSnap := logger.Snapshot(100)
	if disabledSnap.Enabled || disabledSnap.Total != 0 || disabledSnap.FileBytes != 0 {
		t.Fatalf("expected no entries when disabled, got %+v", disabledSnap)
	}

	// Re-enabling resumes collection.
	logger.SetEnabled(true)
	logger.Info("proxy", "recorded again")
	enabledSnap := logger.Snapshot(100)
	if !enabledSnap.Enabled || enabledSnap.Total != 1 {
		t.Fatalf("expected 1 entry after re-enabling, got %+v", enabledSnap)
	}
}
