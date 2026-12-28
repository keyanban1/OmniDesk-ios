package applog

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

// Entry represents a single structured log record from the Go core.
type Entry struct {
	Timestamp string `json:"timestamp"`
	Level     string `json:"level"`    // INFO, WARN, ERROR, DEBUG
	Category  string `json:"category"` // tsnet, router, proxy, server
	Message   string `json:"message"`
}

// Snapshot is returned by GET /_bridge/logs.
type Snapshot struct {
	Enabled   bool    `json:"enabled"`
	Entries   []Entry `json:"entries"`
	Total     int     `json:"total"`
	FileBytes int64   `json:"fileBytes"`
}

const (
	defaultMaxEntries = 2000
	defaultMaxBytes   = 2 * 1024 * 1024 // 2 MB rotating cap
)

var sanitizePatterns = []*regexp.Regexp{
	regexp.MustCompile(`(?i)(PVEAPIToken=[^\s"'&;]+)`),
	regexp.MustCompile(`(?i)(PVEAuthCookie=[^\s"'&;]+)`),
	regexp.MustCompile(`(?i)(tskey-[a-zA-Z0-9_-]+)`),
	regexp.MustCompile(`(?i)(vncticket=)([^&\s"']+)`),
	regexp.MustCompile(`(?i)(token=)([^&\s"']+)`),
	regexp.MustCompile(`(?i)(password=)([^&\s"']+)`),
}

// Sanitize redacts sensitive credentials before storing or exporting logs.
func Sanitize(msg string) string {
	out := msg
	for i, re := range sanitizePatterns {
		if i < 3 {
			out = re.ReplaceAllString(out, "[REDACTED]")
		} else {
			out = re.ReplaceAllString(out, "${1}[REDACTED]")
		}
	}
	return out
}

// Logger captures Go core & tsnet logs in a thread-safe ring buffer and an optional rotating file.
type Logger struct {
	mu         sync.Mutex
	enabled    bool
	entries    []Entry
	maxEntries int
	filePath   string
	file       *os.File
	fileBytes  int64
	maxBytes   int64
	closed     bool
}

// New creates a Logger optionally writing to <logDir>/go_core.log.
func New(logDir string) *Logger {
	l := &Logger{
		enabled:    true,
		entries:    make([]Entry, 0, 256),
		maxEntries: defaultMaxEntries,
		maxBytes:   defaultMaxBytes,
	}
	if strings.TrimSpace(logDir) != "" {
		if err := os.MkdirAll(logDir, 0o700); err == nil {
			l.filePath = filepath.Join(logDir, "go_core.log")
		}
	}
	return l
}

// SetEnabled toggles whether new log entries are collected.
func (l *Logger) SetEnabled(enabled bool) {
	if l == nil {
		return
	}
	l.mu.Lock()
	l.enabled = enabled
	if !enabled && l.file != nil {
		_ = l.file.Close()
		l.file = nil
	}
	l.mu.Unlock()
}

// Close releases the underlying log file descriptor and suppresses file writes until Reopen.
func (l *Logger) Close() error {
	if l == nil {
		return nil
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	l.closed = true
	if l.file != nil {
		err := l.file.Close()
		l.file = nil
		return err
	}
	return nil
}

// Reopen re-enables on-disk logging after Close (e.g. when the bridge server restarts).
func (l *Logger) Reopen() {
	if l == nil {
		return
	}
	l.mu.Lock()
	l.closed = false
	l.mu.Unlock()
}

// IsEnabled reports whether log collection is active.
func (l *Logger) IsEnabled() bool {
	if l == nil {
		return false
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.enabled
}

// Log records a sanitized log entry when logging is enabled.
func (l *Logger) Log(level, category, format string, args ...any) {
	if l == nil {
		return
	}
	l.mu.Lock()
	if !l.enabled {
		l.mu.Unlock()
		return
	}
	l.mu.Unlock()

	raw := format
	if len(args) > 0 {
		raw = fmt.Sprintf(format, args...)
	}
	clean := strings.TrimSpace(Sanitize(raw))
	if clean == "" {
		return
	}

	entry := Entry{
		Timestamp: time.Now().UTC().Format(time.RFC3339Nano),
		Level:     strings.ToUpper(level),
		Category:  category,
		Message:   clean,
	}

	l.mu.Lock()
	defer l.mu.Unlock()
	if !l.enabled {
		return
	}

	if len(l.entries) >= l.maxEntries {
		// Drop oldest 10% to keep append amortized O(1).
		drop := l.maxEntries / 10
		if drop < 1 {
			drop = 1
		}
		l.entries = append(l.entries[:0], l.entries[drop:]...)
	}
	l.entries = append(l.entries, entry)
	l.appendFileLocked(entry)
}

func (l *Logger) Info(category, format string, args ...any)  { l.Log("INFO", category, format, args...) }
func (l *Logger) Warn(category, format string, args ...any)  { l.Log("WARN", category, format, args...) }
func (l *Logger) Error(category, format string, args ...any) { l.Log("ERROR", category, format, args...) }

// TsnetLogf adapts Logger to tailscale.com/tsnet.Server.Logf while filtering overly noisy lines.
func (l *Logger) TsnetLogf(format string, args ...any) {
	msg := fmt.Sprintf(format, args...)
	lvl := "INFO"
	lower := strings.ToLower(msg)
	if strings.Contains(lower, "error") || strings.Contains(lower, "failed") {
		lvl = "ERROR"
	} else if strings.Contains(lower, "warn") || strings.Contains(lower, "timeout") {
		lvl = "WARN"
	}
	l.Log(lvl, "tsnet", "%s", msg)
}

// Snapshot returns up to the latest limit entries (all if limit <= 0) and on-disk file size.
func (l *Logger) Snapshot(limit int) Snapshot {
	if l == nil {
		return Snapshot{}
	}
	l.mu.Lock()
	defer l.mu.Unlock()

	total := len(l.entries)
	start := 0
	if limit > 0 && total > limit {
		start = total - limit
	}
	out := make([]Entry, total-start)
	copy(out, l.entries[start:])

	var fileBytes int64
	if l.filePath != "" {
		if st, err := os.Stat(l.filePath); err == nil {
			fileBytes = st.Size()
		}
	}
	return Snapshot{
		Enabled:   l.enabled,
		Entries:   out,
		Total:     total,
		FileBytes: fileBytes,
	}
}

// Clear empties both in-memory entries and the on-disk log file.
func (l *Logger) Clear() error {
	if l == nil {
		return nil
	}
	l.mu.Lock()
	defer l.mu.Unlock()

	l.entries = l.entries[:0]
	if l.file != nil {
		_ = l.file.Close()
		l.file = nil
	}
	l.fileBytes = 0
	if l.filePath != "" {
		if err := os.Remove(l.filePath); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	return nil
}

func (l *Logger) appendFileLocked(e Entry) {
	if l.filePath == "" || l.closed {
		return
	}
	if l.file == nil {
		f, err := os.OpenFile(l.filePath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err != nil {
			return
		}
		l.file = f
		if st, err := f.Stat(); err == nil {
			l.fileBytes = st.Size()
		} else {
			l.fileBytes = 0
		}
	}
	if l.fileBytes >= l.maxBytes {
		_ = l.file.Close()
		l.file = nil
		_ = os.Truncate(l.filePath, 0)
		f, err := os.OpenFile(l.filePath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err != nil {
			l.fileBytes = 0
			return
		}
		l.file = f
		l.fileBytes = 0
	}
	n, err := fmt.Fprintf(l.file, "%s [%s] [%s] %s\n", e.Timestamp, e.Level, e.Category, e.Message)
	if err != nil {
		_ = l.file.Close()
		l.file = nil
		return
	}
	l.fileBytes += int64(n)
}
