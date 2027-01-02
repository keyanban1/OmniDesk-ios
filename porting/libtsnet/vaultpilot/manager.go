package vaultpilot

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"me.wsen.scrcpy-tsnet/pve/applog"
	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

type pooledBackendEntry struct {
	backend  Backend
	lastUsed time.Time
}

// Manager serves the /_bridge/vault/* HTTP endpoints for OmniDesk's VaultPilot workspace.
type Manager struct {
	tsDialer tsadapter.Dialer
	logger   *applog.Logger
	mux      *http.ServeMux

	mu             sync.RWMutex
	mounts         map[string]MountSpec
	hlsDirs        map[string]string // sessionID -> local temp HLS directory
	httpTransports map[string]*http.Transport
	idlePool       map[string][]pooledBackendEntry
	cryptMetaCache map[string]cryptCachedMeta

	activeStreams          atomic.Int64
	lastStreamActivityUnix atomic.Int64
}

// NewManager creates a VaultPilot HTTP handler sharing OmniDesk's Tailscale dialer and logger.
func NewManager(tsDialer tsadapter.Dialer, logger *applog.Logger) *Manager {
	m := &Manager{
		tsDialer:       tsDialer,
		logger:         logger,
		mounts:         make(map[string]MountSpec),
		hlsDirs:        make(map[string]string),
		httpTransports: make(map[string]*http.Transport),
		idlePool:       make(map[string][]pooledBackendEntry),
		cryptMetaCache: make(map[string]cryptCachedMeta),
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/mounts/sync", m.handleMountsSync)
	mux.HandleFunc("/test", m.handleTest)
	mux.HandleFunc("/list", m.handleList)
	mux.HandleFunc("/stream", m.handleStream)
	mux.HandleFunc("/stream/", m.handleStream)
	mux.HandleFunc("/stream-status", m.handleStreamStatus)
	mux.HandleFunc("/upload", m.handleUpload)
	mux.HandleFunc("/download-stream", m.handleDownloadStream)
	mux.HandleFunc("/mkdir", m.handleMkdir)
	mux.HandleFunc("/ensure-dir", m.handleEnsureDir)
	mux.HandleFunc("/rename", m.handleRename)
	mux.HandleFunc("/delete", m.handleDelete)
	mux.HandleFunc("/text/read", m.handleTextRead)
	mux.HandleFunc("/text/write", m.handleTextWrite)
	mux.HandleFunc("/rclone/parse", m.handleRcloneParse)
	mux.HandleFunc("/hls/register", m.handleHLSRegister)
	mux.HandleFunc("/hls/unregister", m.handleHLSUnregister)
	mux.HandleFunc("/hls/", m.handleHLSFile)
	m.mux = mux
	return m
}

func (m *Manager) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	m.mux.ServeHTTP(w, r)
}

func (m *Manager) Stop() {
	m.mu.Lock()
	m.mounts = make(map[string]MountSpec)
	m.hlsDirs = make(map[string]string)
	m.cryptMetaCache = make(map[string]cryptCachedMeta)
	oldTr := m.httpTransports
	m.httpTransports = make(map[string]*http.Transport)
	oldPool := m.idlePool
	m.idlePool = make(map[string][]pooledBackendEntry)
	m.mu.Unlock()

	for _, tr := range oldTr {
		tr.CloseIdleConnections()
	}
	for _, list := range oldPool {
		for _, e := range list {
			_ = e.backend.Close()
		}
	}
	ClearCipherCache()
}

func sourcePoolKey(src SourceConfig) string {
	h := sha256.New()
	_, _ = fmt.Fprintf(h, "%s\x00%s\x00%s\x00%s\x00%d\x00%s\x00%s\x00%s\x00%s\x00%s\x00%s\x00%s\x00%s\x00%s\x00%s\x00%v\x00%s\x00%s\x00%v",
		src.Protocol, src.Transport, src.URL, src.Host, src.Port,
		src.Username, src.Password, src.PrivateKey, src.PrivateKeyPass,
		src.Share, src.Domain, src.Bucket, src.Region, src.AccessKey, src.SecretKey,
		src.ForcePathStyle, src.TLSMode, src.BasePath, src.AllowInsecureTLS)
	return hex.EncodeToString(h.Sum(nil))
}

func (m *Manager) sharedHTTPTransport(src SourceConfig) *http.Transport {
	key := fmt.Sprintf("%s|%s|%v", src.Protocol, src.Transport, src.AllowInsecureTLS)
	m.mu.RLock()
	if tr, ok := m.httpTransports[key]; ok {
		m.mu.RUnlock()
		return tr
	}
	m.mu.RUnlock()

	tr := &http.Transport{
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			conn, _, err := dialWithTransport(ctx, m.tsDialer, addr, src.Transport)
			return conn, err
		},
		TLSClientConfig: &tls.Config{
			InsecureSkipVerify: src.AllowInsecureTLS,
			MinVersion:         tls.VersionTLS12,
		},
		MaxIdleConns:          32,
		MaxIdleConnsPerHost:   12,
		IdleConnTimeout:       60 * time.Second,
		ResponseHeaderTimeout: 25 * time.Second,
	}

	m.mu.Lock()
	if existing, ok := m.httpTransports[key]; ok {
		m.mu.Unlock()
		tr.CloseIdleConnections()
		return existing
	}
	m.httpTransports[key] = tr
	m.mu.Unlock()
	return tr
}

// acquireBackend returns a ready Backend and a release callback that pools reusable
// SFTP/SMB connections (up to 4 idle per source with 60s TTL) or closes on error.
func (m *Manager) acquireBackend(spec MountSpec, poolable bool) (Backend, func(healthy bool), error) {
	var base Backend
	var err error
	key := sourcePoolKey(spec.Source)
	fromPool := false

	if poolable && (spec.Source.Protocol == ProtoSFTP || spec.Source.Protocol == ProtoSMB) {
		var expired []Backend
		m.mu.Lock()
		if list := m.idlePool[key]; len(list) > 0 {
			now := time.Now()
			for len(list) > 0 {
				entry := list[len(list)-1]
				list = list[:len(list)-1]
				if now.Sub(entry.lastUsed) <= 60*time.Second {
					base = entry.backend
					fromPool = true
					break
				}
				expired = append(expired, entry.backend)
			}
			m.idlePool[key] = list
		}
		m.mu.Unlock()
		for _, b := range expired {
			_ = b.Close()
		}
	}

	if base == nil {
		switch spec.Source.Protocol {
		case ProtoWebDAV:
			if poolable {
				base, err = newWebDAVBackendWithTransport(spec.Source, m.tsDialer, m.sharedHTTPTransport(spec.Source))
			} else {
				base, err = newWebDAVBackend(spec.Source, m.tsDialer)
			}
		case ProtoSFTP:
			base, err = newSFTPBackend(spec.Source, m.tsDialer)
		case ProtoSMB:
			base, err = newSMBBackend(spec.Source, m.tsDialer)
		case ProtoFTP:
			base, err = newFTPBackend(spec.Source, m.tsDialer)
		case ProtoS3:
			if poolable {
				base, err = newS3BackendWithTransport(spec.Source, m.tsDialer, m.sharedHTTPTransport(spec.Source))
			} else {
				base, err = newS3Backend(spec.Source, m.tsDialer)
			}
		default:
			return nil, func(bool) {}, fmt.Errorf("不支持的存储协议: %s", spec.Source.Protocol)
		}
		if err != nil {
			return nil, func(bool) {}, err
		}
	}

	releaseBase := func(healthy bool) {
		if !healthy || !poolable || (spec.Source.Protocol != ProtoSFTP && spec.Source.Protocol != ProtoSMB) {
			_ = base.Close()
			return
		}
		m.mu.Lock()
		list := m.idlePool[key]
		if len(list) < 4 {
			m.idlePool[key] = append(list, pooledBackendEntry{backend: base, lastUsed: time.Now()})
			m.mu.Unlock()
			return
		}
		m.mu.Unlock()
		_ = base.Close()
	}
	_ = fromPool

	if spec.Crypt != nil {
		cb, cErr := NewCryptBackend(base, *spec.Crypt)
		if cErr != nil {
			releaseBase(false)
			return nil, func(bool) {}, fmt.Errorf("初始化 Rclone Crypt 失败: %w", cErr)
		}
		return cb, releaseBase, nil
	}
	return base, releaseBase, nil
}

func (m *Manager) openBackend(spec MountSpec) (Backend, error) {
	b, _, err := m.acquireBackend(spec, false)
	return b, err
}

func (m *Manager) resolveMount(mountID string, inline *MountSpec) (MountSpec, error) {
	if inline != nil && inline.Source.Protocol != "" {
		return *inline, nil
	}
	m.mu.RLock()
	spec, ok := m.mounts[mountID]
	m.mu.RUnlock()
	if !ok {
		return MountSpec{}, fmt.Errorf("未找到挂载点 %q，请重新同步存储源", mountID)
	}
	return spec, nil
}

// MARK: - HTTP Handlers

func (m *Manager) handleMountsSync(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var payload struct {
		Mounts map[string]MountSpec `json:"mounts"`
	}
	if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	m.mu.Lock()
	m.mounts = make(map[string]MountSpec, len(payload.Mounts))
	for k, v := range payload.Mounts {
		m.mounts[k] = v
	}
	// Clear cached Crypt headers/sizes so password/basePath edits take effect immediately.
	m.cryptMetaCache = make(map[string]cryptCachedMeta)
	count := len(m.mounts)
	m.mu.Unlock()
	writeVaultJSON(w, http.StatusOK, map[string]any{"ok": true, "count": count})
}

func (m *Manager) invalidateCryptMeta(mountID string, paths ...string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, p := range paths {
		clean := cleanVirtualPath(p)
		delete(m.cryptMetaCache, mountID+"\x00"+clean)
		// If a directory was renamed/deleted, also drop any cached children under it.
		prefix := mountID + "\x00" + strings.TrimRight(clean, "/") + "/"
		for k := range m.cryptMetaCache {
			if strings.HasPrefix(k, prefix) {
				delete(m.cryptMetaCache, k)
			}
		}
	}
}

func (m *Manager) handleTest(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var spec MountSpec
	if err := json.NewDecoder(r.Body).Decode(&spec); err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	backend, err := m.openBackend(spec)
	if err != nil {
		writeVaultJSON(w, http.StatusOK, TestResult{Reachable: false, Error: err.Error()})
		return
	}
	defer backend.Close()
	writeVaultJSON(w, http.StatusOK, backend.Test(r.Context()))
}

func (m *Manager) handleList(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var req struct {
		MountID string     `json:"mountId"`
		Mount   *MountSpec `json:"mount,omitempty"`
		Path    string     `json:"path"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	spec, err := m.resolveMount(req.MountID, req.Mount)
	if err != nil {
		writeVaultJSON(w, http.StatusNotFound, map[string]any{"error": err.Error()})
		return
	}
	backend, release, err := m.acquireBackend(spec, true)
	if err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	healthy := true
	defer func() { release(healthy) }()

	cleanPath := cleanVirtualPath(req.Path)
	entries, err := backend.List(r.Context(), cleanPath)
	if err != nil {
		healthy = false
		writeVaultJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	if entries == nil {
		entries = []FileEntry{}
	}
	writeVaultJSON(w, http.StatusOK, ListResponse{Path: cleanPath, Entries: entries})
}

// StreamStatusResponse reports live external-player streaming activity so iOS
// can dynamically renew or release silent background keep-alive.
type StreamStatusResponse struct {
	ActiveStreams  int64 `json:"activeStreams"`
	LastActivityAt int64 `json:"lastActivityAt"`
	IdleSeconds    int64 `json:"idleSeconds"`
}

func (m *Manager) touchStreamActivity() {
	now := time.Now().Unix()
	if m.lastStreamActivityUnix.Load() != now {
		m.lastStreamActivityUnix.Store(now)
	}
}

type streamActivityWriter struct {
	http.ResponseWriter
	onWrite func()
}

func (w *streamActivityWriter) Write(p []byte) (int, error) {
	n, err := w.ResponseWriter.Write(p)
	if n > 0 && w.onWrite != nil {
		w.onWrite()
	}
	return n, err
}

func (w *streamActivityWriter) Unwrap() http.ResponseWriter {
	return w.ResponseWriter
}

func (m *Manager) handleStreamStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "GET required"})
		return
	}
	last := m.lastStreamActivityUnix.Load()
	var idle int64 = -1
	if last > 0 {
		idle = time.Now().Unix() - last
		if idle < 0 {
			idle = 0
		}
	}
	writeVaultJSON(w, http.StatusOK, StreamStatusResponse{
		ActiveStreams:  m.activeStreams.Load(),
		LastActivityAt: last,
		IdleSeconds:    idle,
	})
}

type errorTrackingReadSeeker struct {
	io.ReadSeeker
	hadError bool
}

func (e *errorTrackingReadSeeker) Read(p []byte) (int, error) {
	n, err := e.ReadSeeker.Read(p)
	if err != nil && !errors.Is(err, io.EOF) {
		e.hadError = true
	}
	return n, err
}

func (e *errorTrackingReadSeeker) Seek(offset int64, whence int) (int64, error) {
	pos, err := e.ReadSeeker.Seek(offset, whence)
	if err != nil {
		e.hadError = true
	}
	return pos, err
}

// handleStream serves any file (plain or Rclone Crypt) with full HTTP 206 Partial Content
// Range support so AVPlayer, FFmpeg live remuxer, AsyncImage, and external players can seek instantly!
func (m *Manager) handleStream(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "GET/HEAD required"})
		return
	}
	mountID := strings.TrimSpace(r.URL.Query().Get("mountId"))
	filePath := cleanVirtualPath(r.URL.Query().Get("path"))
	spec, err := m.resolveMount(mountID, nil)
	if err != nil {
		writeVaultJSON(w, http.StatusNotFound, map[string]any{"error": err.Error()})
		return
	}
	backend, release, err := m.acquireBackend(spec, true)
	if err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	healthy := true
	defer func() { release(healthy) }()

	var rs io.ReadSeekCloser
	var entry FileEntry
	if cb, ok := backend.(*CryptBackend); ok {
		cacheKey := mountID + "\x00" + filePath
		var cachedPtr *cryptCachedMeta
		m.mu.RLock()
		if cm, hit := m.cryptMetaCache[cacheKey]; hit && time.Since(cm.cachedAt) < 60*time.Second {
			cp := cm
			cachedPtr = &cp
		}
		m.mu.RUnlock()

		hintEnd := parseBoundedRangeEnd(r.Header.Get("Range"))
		rs, entry, err = cb.OpenReadSeekerCached(r.Context(), filePath, cachedPtr, func(meta cryptCachedMeta) {
			m.mu.Lock()
			if len(m.cryptMetaCache) >= 128 {
				m.cryptMetaCache = make(map[string]cryptCachedMeta)
			}
			m.cryptMetaCache[cacheKey] = meta
			m.mu.Unlock()
		}, hintEnd)
	} else if rsb, ok := backend.(ReadSeekerBackend); ok {
		rs, entry, err = rsb.OpenReadSeeker(r.Context(), filePath)
	} else {
		entry, err = backend.Stat(r.Context(), filePath)
		if err == nil {
			if entry.IsDir {
				err = errors.New("cannot stream directory")
			} else {
				rs = newRangeBackedReadSeeker(r.Context(), backend, filePath, entry.Size)
			}
		}
	}
	if err != nil {
		healthy = false
		if m.logger != nil {
			m.logger.Error("vaultpilot", "stream %s (%s) failed: %v", filePath, mountID, err)
		}
		writeVaultJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	defer rs.Close()

	// Only count stream activity once the file stream opened successfully (not on 400/404/502 errors).
	m.activeStreams.Add(1)
	m.touchStreamActivity()
	defer func() {
		m.activeStreams.Add(-1)
		m.touchStreamActivity()
	}()

	if entry.MimeType != "" {
		w.Header().Set("Content-Type", entry.MimeType)
	}
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Security-Policy", "sandbox; default-src 'none'")
	w.Header().Set("Accept-Ranges", "bytes")
	w.Header().Set("Cache-Control", "no-store")
	modTime := entry.ModTime
	if modTime.IsZero() {
		modTime = time.Now()
	}
	trackedRS := &errorTrackingReadSeeker{ReadSeeker: rs}
	trackedW := &streamActivityWriter{
		ResponseWriter: w,
		onWrite:        m.touchStreamActivity,
	}
	http.ServeContent(trackedW, r, entry.Name, modTime, trackedRS)
	if trackedRS.hadError {
		healthy = false
	}
}

// parseBoundedRangeEnd parses a single bounded HTTP Range header ("bytes=start-end")
// and returns the inclusive end offset, or -1 if open-ended / absent.
func parseBoundedRangeEnd(hdr string) int64 {
	s := strings.TrimSpace(hdr)
	if !strings.HasPrefix(strings.ToLower(s), "bytes=") {
		return -1
	}
	spec := strings.TrimSpace(s[len("bytes="):])
	if strings.Contains(spec, ",") {
		return -1
	}
	dash := strings.IndexByte(spec, '-')
	if dash <= 0 || dash >= len(spec)-1 {
		return -1
	}
	endVal, err := strconv.ParseInt(strings.TrimSpace(spec[dash+1:]), 10, 64)
	if err != nil || endVal < 0 {
		return -1
	}
	return endVal
}

func (m *Manager) handleUpload(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost && r.Method != http.MethodPut {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST/PUT required"})
		return
	}
	mountID := strings.TrimSpace(r.URL.Query().Get("mountId"))
	filePath := cleanVirtualPath(r.URL.Query().Get("path"))
	if filePath == "/" {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": "不允许直接上传覆盖根目录 /"})
		return
	}
	size := r.ContentLength
	if qs := r.URL.Query().Get("size"); qs != "" {
		if parsed, err := strconv.ParseInt(qs, 10, 64); err == nil && parsed >= 0 {
			size = parsed
		}
	}

	spec, err := m.resolveMount(mountID, nil)
	if err != nil {
		writeVaultJSON(w, http.StatusNotFound, map[string]any{"error": err.Error()})
		return
	}
	backend, release, err := m.acquireBackend(spec, true)
	if err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	healthy := true
	defer func() { release(healthy) }()

	if err := backend.Put(r.Context(), filePath, r.Body, size); err != nil {
		healthy = false
		writeVaultJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	m.invalidateCryptMeta(mountID, filePath)
	writeVaultJSON(w, http.StatusOK, map[string]any{"ok": true, "path": filePath})
}

func (m *Manager) handleDownloadStream(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var req struct {
		MountID  string     `json:"mountId"`
		Mount    *MountSpec `json:"mount,omitempty"`
		Path     string     `json:"path"`
		DestPath string     `json:"destPath"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	destPath, destErr := validateAllowedDownloadDestPath(req.DestPath)
	if destErr != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": destErr.Error()})
		return
	}

	w.Header().Set("Content-Type", "application/x-ndjson")
	w.Header().Set("Cache-Control", "no-cache")
	flusher, _ := w.(http.Flusher)
	emit := func(ev DownloadEvent) {
		b, err := json.Marshal(ev)
		if err != nil {
			return
		}
		_, _ = w.Write(append(b, '\n'))
		if flusher != nil {
			flusher.Flush()
		}
	}

	spec, err := m.resolveMount(req.MountID, req.Mount)
	if err != nil {
		emit(DownloadEvent{Type: "error", Error: err.Error()})
		return
	}
	backend, err := m.openBackend(spec)
	if err != nil {
		emit(DownloadEvent{Type: "error", Error: err.Error()})
		return
	}
	defer backend.Close()

	parentDir := filepath.Dir(destPath)
	if err := os.MkdirAll(parentDir, 0o755); err != nil {
		emit(DownloadEvent{Type: "error", Error: fmt.Sprintf("创建下载目录失败: %v", err)})
		return
	}
	realParent, err := verifyDownloadParentAfterMkdir(parentDir)
	if err != nil {
		emit(DownloadEvent{Type: "error", Error: err.Error()})
		return
	}
	finalDest := filepath.Join(realParent, filepath.Base(destPath))
	if fi, lErr := os.Lstat(finalDest); lErr == nil && fi.Mode()&os.ModeSymlink != 0 {
		emit(DownloadEvent{Type: "error", Error: "目标路径为符号链接，已拒绝写入"})
		return
	}

	rc, totalSize, err := backend.OpenRange(r.Context(), cleanVirtualPath(req.Path), 0, -1)
	if err != nil {
		emit(DownloadEvent{Type: "error", Error: err.Error()})
		return
	}
	defer rc.Close()

	f, err := os.CreateTemp(realParent, ".vp-*.part")
	if err != nil {
		emit(DownloadEvent{Type: "error", Error: fmt.Sprintf("创建文件失败: %v", err)})
		return
	}
	partPath := f.Name()
	cleanup := true
	defer func() {
		_ = f.Close()
		if cleanup {
			_ = os.Remove(partPath)
		}
	}()

	buf := make([]byte, 64*1024)
	var received int64
	lastEmit := time.Now()
	var lastBytes int64
	emit(DownloadEvent{Type: "progress", TotalBytes: totalSize})

	for {
		if r.Context().Err() != nil {
			emit(DownloadEvent{Type: "error", Error: "下载已取消"})
			return
		}
		n, rErr := rc.Read(buf)
		if n > 0 {
			if _, wErr := f.Write(buf[:n]); wErr != nil {
				emit(DownloadEvent{Type: "error", Error: fmt.Sprintf("写入文件失败: %v", wErr)})
				return
			}
			received += int64(n)
			now := time.Now()
			if el := now.Sub(lastEmit); el >= 250*time.Millisecond {
				speed := int64(float64(received-lastBytes) / el.Seconds())
				emit(DownloadEvent{
					Type:             "progress",
					ReceivedBytes:    received,
					TotalBytes:       totalSize,
					SpeedBytesPerSec: speed,
				})
				lastEmit = now
				lastBytes = received
			}
		}
		if rErr != nil {
			if errors.Is(rErr, io.EOF) {
				break
			}
			emit(DownloadEvent{Type: "error", Error: fmt.Sprintf("读取中断: %v", rErr)})
			return
		}
	}

	if err := f.Close(); err != nil {
		emit(DownloadEvent{Type: "error", Error: err.Error()})
		return
	}
	if err := os.Rename(partPath, finalDest); err != nil {
		emit(DownloadEvent{Type: "error", Error: err.Error()})
		return
	}
	cleanup = false
	emit(DownloadEvent{Type: "done", Path: finalDest, ReceivedBytes: received, TotalBytes: received})
}

func (m *Manager) handleMkdir(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var req struct {
		MountID string     `json:"mountId"`
		Mount   *MountSpec `json:"mount,omitempty"`
		Path    string     `json:"path"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	spec, err := m.resolveMount(req.MountID, req.Mount)
	if err != nil {
		writeVaultJSON(w, http.StatusNotFound, map[string]any{"error": err.Error()})
		return
	}
	backend, err := m.openBackend(spec)
	if err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	defer backend.Close()
	if err := backend.Mkdir(r.Context(), cleanVirtualPath(req.Path)); err != nil {
		writeVaultJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	writeVaultJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// handleEnsureDir recursively and idempotently creates every missing directory segment
// along `path` across all VaultPilot backends (including Rclone Crypt encrypted dirs).
func (m *Manager) handleEnsureDir(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var req struct {
		MountID string     `json:"mountId"`
		Mount   *MountSpec `json:"mount,omitempty"`
		Path    string     `json:"path"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	target := cleanVirtualPath(req.Path)
	if target == "/" {
		writeVaultJSON(w, http.StatusOK, map[string]any{"ok": true, "path": "/"})
		return
	}

	spec, err := m.resolveMount(req.MountID, req.Mount)
	if err != nil {
		writeVaultJSON(w, http.StatusNotFound, map[string]any{"error": err.Error()})
		return
	}
	backend, release, err := m.acquireBackend(spec, true)
	if err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	healthy := true
	defer func() { release(healthy) }()

	parts := strings.Split(strings.Trim(target, "/"), "/")
	isUnboundSMB := strings.EqualFold(strings.TrimSpace(string(spec.Source.Protocol)), "smb") && strings.TrimSpace(spec.Source.Share) == ""
	cur := ""
	for idx, seg := range parts {
		if seg == "" {
			continue
		}
		cur += "/" + seg
		// When SMB mount has no default share configured, segment 0 is the share name itself.
		if isUnboundSMB && idx == 0 {
			continue
		}
		if st, sErr := backend.Stat(r.Context(), cur); sErr == nil {
			if !st.IsDir {
				writeVaultJSON(w, http.StatusConflict, map[string]any{"error": fmt.Sprintf("路径 %s 已存在同名文件", cur)})
				return
			}
			continue
		}
		if mkErr := backend.Mkdir(r.Context(), cur); mkErr != nil {
			// Re-check Stat in case of concurrent creation or backend returning 405/already-exists.
			if st2, sErr2 := backend.Stat(r.Context(), cur); sErr2 == nil && st2.IsDir {
				continue
			}
			low := strings.ToLower(mkErr.Error())
			if strings.Contains(low, "405") || strings.Contains(low, "already exists") || strings.Contains(low, "file exists") {
				continue
			}
			healthy = false
			writeVaultJSON(w, http.StatusBadGateway, map[string]any{"error": fmt.Sprintf("创建目录 %s 失败: %v", cur, mkErr)})
			return
		}
	}

	writeVaultJSON(w, http.StatusOK, map[string]any{"ok": true, "path": target})
}

func (m *Manager) handleRename(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var req struct {
		MountID string     `json:"mountId"`
		Mount   *MountSpec `json:"mount,omitempty"`
		OldPath string     `json:"oldPath"`
		NewPath string     `json:"newPath"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	spec, err := m.resolveMount(req.MountID, req.Mount)
	if err != nil {
		writeVaultJSON(w, http.StatusNotFound, map[string]any{"error": err.Error()})
		return
	}
	backend, err := m.openBackend(spec)
	if err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	oldClean := cleanVirtualPath(req.OldPath)
	newClean := cleanVirtualPath(req.NewPath)
	if oldClean == "/" || newClean == "/" {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": "不允许重命名根目录 /"})
		return
	}
	defer backend.Close()
	if err := backend.Rename(r.Context(), oldClean, newClean); err != nil {
		writeVaultJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	m.invalidateCryptMeta(req.MountID, oldClean, newClean)
	writeVaultJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (m *Manager) handleDelete(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var req struct {
		MountID string     `json:"mountId"`
		Mount   *MountSpec `json:"mount,omitempty"`
		Path    string     `json:"path"`
		IsDir   bool       `json:"isDir"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	targetClean := cleanVirtualPath(req.Path)
	if targetClean == "/" {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": "出于安全保护，禁止删除根目录 /"})
		return
	}
	spec, err := m.resolveMount(req.MountID, req.Mount)
	if err != nil {
		writeVaultJSON(w, http.StatusNotFound, map[string]any{"error": err.Error()})
		return
	}
	backend, err := m.openBackend(spec)
	if err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	defer backend.Close()
	if err := backend.Delete(r.Context(), targetClean, req.IsDir); err != nil {
		writeVaultJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	m.invalidateCryptMeta(req.MountID, targetClean)
	writeVaultJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (m *Manager) handleTextRead(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var req struct {
		MountID  string     `json:"mountId"`
		Mount    *MountSpec `json:"mount,omitempty"`
		Path     string     `json:"path"`
		MaxBytes int64      `json:"maxBytes,omitempty"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	maxBytes := req.MaxBytes
	if maxBytes <= 0 || maxBytes > 4*1024*1024 {
		maxBytes = 2 * 1024 * 1024
	}
	spec, err := m.resolveMount(req.MountID, req.Mount)
	if err != nil {
		writeVaultJSON(w, http.StatusNotFound, map[string]any{"error": err.Error()})
		return
	}
	backend, err := m.openBackend(spec)
	if err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	defer backend.Close()

	rc, total, err := backend.OpenRange(r.Context(), cleanVirtualPath(req.Path), 0, maxBytes+1)
	if err != nil {
		writeVaultJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	defer rc.Close()

	data, err := io.ReadAll(io.LimitReader(rc, maxBytes+1))
	if err != nil {
		writeVaultJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	truncated := int64(len(data)) > maxBytes
	if truncated {
		data = data[:maxBytes]
	}
	writeVaultJSON(w, http.StatusOK, map[string]any{
		"content":   string(data),
		"truncated": truncated,
		"size":      total,
	})
}

func (m *Manager) handleTextWrite(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var req struct {
		MountID string     `json:"mountId"`
		Mount   *MountSpec `json:"mount,omitempty"`
		Path    string     `json:"path"`
		Content string     `json:"content"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	spec, err := m.resolveMount(req.MountID, req.Mount)
	if err != nil {
		writeVaultJSON(w, http.StatusNotFound, map[string]any{"error": err.Error()})
		return
	}
	backend, err := m.openBackend(spec)
	if err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	defer backend.Close()

	targetClean := cleanVirtualPath(req.Path)
	if targetClean == "/" {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": "不允许直接写入根目录 /"})
		return
	}
	if err := backend.Put(r.Context(), targetClean, strings.NewReader(req.Content), int64(len(req.Content))); err != nil {
		writeVaultJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	m.invalidateCryptMeta(req.MountID, targetClean)
	writeVaultJSON(w, http.StatusOK, map[string]any{"ok": true, "size": len(req.Content)})
}

func (m *Manager) handleRcloneParse(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var req struct {
		Content string `json:"content"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeVaultJSON(w, http.StatusOK, ParseRcloneConf(req.Content))
}

// MARK: - Local Live-Remux HLS Serving (for MKV / TS / FLV -> AVPlayer)

func (m *Manager) handleHLSRegister(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var req struct {
		SessionID string `json:"sessionId"`
		Dir       string `json:"dir"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	sid := strings.TrimSpace(req.SessionID)
	dir := filepath.Clean(strings.TrimSpace(req.Dir))
	if sid == "" || strings.ContainsAny(sid, "/\\.") || dir == "" || !filepath.IsAbs(dir) {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid hls session or dir"})
		return
	}
	safeDir, dirErr := validateAllowedHLSDir(dir)
	if dirErr != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": dirErr.Error()})
		return
	}
	m.mu.Lock()
	if len(m.hlsDirs) >= 32 {
		// Evict one entry when session map grows unexpectedly large.
		for k := range m.hlsDirs {
			if k != sid {
				delete(m.hlsDirs, k)
				break
			}
		}
	}
	m.hlsDirs[sid] = safeDir
	m.mu.Unlock()
	writeVaultJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (m *Manager) handleHLSUnregister(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "POST required"})
		return
	}
	var req struct {
		SessionID string `json:"sessionId"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeVaultJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	m.mu.Lock()
	delete(m.hlsDirs, strings.TrimSpace(req.SessionID))
	m.mu.Unlock()
	writeVaultJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (m *Manager) handleHLSFile(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		writeVaultJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "GET/HEAD required"})
		return
	}
	rel := strings.TrimPrefix(r.URL.Path, "/hls/")
	parts := strings.SplitN(rel, "/", 2)
	if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
		http.NotFound(w, r)
		return
	}
	sid := parts[0]
	rawName := parts[1]
	if strings.ContainsAny(rawName, "/\\\x00") || rawName == "." || rawName == ".." {
		http.NotFound(w, r)
		return
	}
	filename := rawName
	ext := strings.ToLower(filepath.Ext(filename))
	switch ext {
	case ".m3u8", ".m4s", ".mp4", ".ts":
		// Allowed HLS media extensions only.
	default:
		http.NotFound(w, r)
		return
	}

	m.mu.RLock()
	dir, ok := m.hlsDirs[sid]
	m.mu.RUnlock()
	if !ok {
		http.NotFound(w, r)
		return
	}

	fullPath := filepath.Join(dir, filename)
	if fi, lErr := os.Lstat(fullPath); lErr != nil {
		if os.IsNotExist(lErr) {
			http.NotFound(w, r)
		} else {
			writeVaultJSON(w, http.StatusInternalServerError, map[string]any{"error": lErr.Error()})
		}
		return
	} else if fi.Mode()&os.ModeSymlink != 0 || fi.IsDir() {
		http.NotFound(w, r)
		return
	}

	switch ext {
	case ".m3u8":
		f, err := os.Open(fullPath)
		if err != nil {
			if os.IsNotExist(err) {
				http.NotFound(w, r)
			} else {
				writeVaultJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			}
			return
		}
		raw, err := io.ReadAll(io.LimitReader(f, 4<<20))
		_ = f.Close()
		if err != nil {
			writeVaultJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		// BridgeServer.requireAuth requires ?token= on every /_bridge/vault/* request,
		// but AVPlayer resolves bare relative URIs inside index.m3u8 (e.g. seg_00000.ts)
		// without carrying the playlist's query string. Rewrite segment URIs with ?token=.
		tok := strings.TrimSpace(r.URL.Query().Get("token"))
		body := rewriteHLSPlaylistWithToken(string(raw), tok)
		w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		w.Header().Set("Cache-Control", "no-cache, no-store")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, body)
		return
	case ".m4s", ".mp4":
		w.Header().Set("Content-Type", "video/iso.segment")
	case ".ts":
		w.Header().Set("Content-Type", "video/mp2t")
	}
	http.ServeFile(w, r, fullPath)
}

// MARK: - Path Confinement & Scoped Stream/HLS Token Helpers

// VerifyScopedStreamToken verifies a read-only HMAC-SHA256 token scoped strictly
// to a single (mountID, path) pair: "vs1.<hex>".
func VerifyScopedStreamToken(masterToken, suppliedToken, mountID, rawPath string) bool {
	if masterToken == "" || !strings.HasPrefix(suppliedToken, "vs1.") {
		return false
	}
	expected := BuildScopedStreamToken(masterToken, mountID, rawPath)
	return subtle.ConstantTimeCompare([]byte(suppliedToken), []byte(expected)) == 1
}

// BuildScopedStreamToken derives the deterministic path-scoped stream token ("vs1.<hex>").
func BuildScopedStreamToken(masterToken, mountID, rawPath string) string {
	mac := hmac.New(sha256.New, []byte(masterToken))
	mac.Write([]byte("stream\x00"))
	mac.Write([]byte(strings.TrimSpace(mountID)))
	mac.Write([]byte("\x00"))
	mac.Write([]byte(cleanVirtualPath(rawPath)))
	return "vs1." + hex.EncodeToString(mac.Sum(nil))
}

// VerifyScopedHLSToken verifies a read-only HMAC-SHA256 token scoped strictly
// to a single HLS sessionId: "vh1.<hex>".
func VerifyScopedHLSToken(masterToken, suppliedToken, sessionID string) bool {
	if masterToken == "" || sessionID == "" || !strings.HasPrefix(suppliedToken, "vh1.") {
		return false
	}
	expected := BuildScopedHLSToken(masterToken, sessionID)
	return subtle.ConstantTimeCompare([]byte(suppliedToken), []byte(expected)) == 1
}

// BuildScopedHLSToken derives the deterministic session-scoped HLS token ("vh1.<hex>").
func BuildScopedHLSToken(masterToken, sessionID string) string {
	mac := hmac.New(sha256.New, []byte(masterToken))
	mac.Write([]byte("hls\x00"))
	mac.Write([]byte(strings.TrimSpace(sessionID)))
	return "vh1." + hex.EncodeToString(mac.Sum(nil))
}

func isWithinDirectory(candidate, root string) bool {
	cleanCand := filepath.Clean(candidate)
	cleanRoot := filepath.Clean(root)
	rel, err := filepath.Rel(cleanRoot, cleanCand)
	if err != nil {
		return false
	}
	if rel == "." {
		return true
	}
	return rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

func allowedTempRoots() []string {
	rawTmp := filepath.Clean(os.TempDir())
	roots := []string{rawTmp}
	if resolved, err := filepath.EvalSymlinks(rawTmp); err == nil {
		cleanRes := filepath.Clean(resolved)
		if cleanRes != rawTmp {
			roots = append(roots, cleanRes)
		}
	}
	return roots
}

func isAllowedVaultDownloadsDir(cleanDir string) bool {
	slash := filepath.ToSlash(cleanDir)
	return strings.HasSuffix(slash, "/Documents/VaultDownloads") || strings.Contains(slash, "/Documents/VaultDownloads/")
}

func validateAllowedDownloadDestPath(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || strings.ContainsRune(trimmed, '\x00') || !filepath.IsAbs(trimmed) {
		return "", errors.New("目标下载路径无效")
	}
	cleaned := filepath.Clean(trimmed)
	base := filepath.Base(cleaned)
	if base == "" || base == "." || base == ".." {
		return "", errors.New("目标文件名无效")
	}
	parent := filepath.Dir(cleaned)
	for _, root := range allowedTempRoots() {
		if isWithinDirectory(parent, root) {
			return cleaned, nil
		}
	}
	if isAllowedVaultDownloadsDir(parent) {
		return cleaned, nil
	}
	return "", errors.New("目标下载路径不在允许的下载目录或临时目录内")
}

func verifyDownloadParentAfterMkdir(parentDir string) (string, error) {
	realParent, err := filepath.EvalSymlinks(parentDir)
	if err != nil {
		return "", fmt.Errorf("解析下载目录失败: %w", err)
	}
	cleanReal := filepath.Clean(realParent)
	for _, root := range allowedTempRoots() {
		if isWithinDirectory(cleanReal, root) {
			return cleanReal, nil
		}
	}
	if isAllowedVaultDownloadsDir(cleanReal) {
		return cleanReal, nil
	}
	return "", errors.New("下载目录存在越权符号链接，已拒绝写入")
}

func validateAllowedHLSDir(dir string) (string, error) {
	if strings.ContainsRune(dir, '\x00') {
		return "", errors.New("invalid hls dir")
	}
	fi, err := os.Stat(dir)
	if err != nil || !fi.IsDir() {
		return "", errors.New("hls dir does not exist")
	}
	realDir, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return "", errors.New("failed to resolve hls dir")
	}
	cleanReal := filepath.Clean(realDir)
	for _, tmpRoot := range allowedTempRoots() {
		hlsRoot := filepath.Join(tmpRoot, "VaultHLS")
		if isWithinDirectory(cleanReal, hlsRoot) && cleanReal != filepath.Clean(hlsRoot) {
			return cleanReal, nil
		}
	}
	return "", errors.New("hls dir must reside inside VaultHLS temp directory")
}

func rewriteHLSPlaylistWithToken(playlist string, token string) string {
	if token == "" {
		return playlist
	}
	escaped := url.QueryEscape(token)
	appendToken := func(uri string) string {
		if uri == "" || strings.Contains(uri, "token=") {
			return uri
		}
		if strings.Contains(uri, "?") {
			return uri + "&token=" + escaped
		}
		return uri + "?token=" + escaped
	}

	lines := strings.Split(playlist, "\n")
	for i, line := range lines {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			continue
		}
		if strings.HasPrefix(trimmed, "#") {
			// Rewrite URI="..." attributes inside tags like #EXT-X-MAP:URI="init.mp4"
			if idx := strings.Index(line, `URI="`); idx >= 0 {
				start := idx + len(`URI="`)
				if end := strings.IndexByte(line[start:], '"'); end > 0 {
					origURI := line[start : start+end]
					newURI := appendToken(origURI)
					lines[i] = line[:start] + newURI + line[start+end:]
				}
			}
			continue
		}
		lines[i] = appendToken(trimmed)
	}
	return strings.Join(lines, "\n")
}

func writeVaultJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}
