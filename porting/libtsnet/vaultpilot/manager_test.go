package vaultpilot

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type simpleDAV struct {
	mu    sync.Mutex
	files map[string][]byte
	dirs  map[string]bool
}

func (d *simpleDAV) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	d.mu.Lock()
	defer d.mu.Unlock()
	p := cleanVirtualPath(r.URL.Path)
	switch r.Method {
	case "PROPFIND":
		depth := r.Header.Get("Depth")
		var xmlBuf strings.Builder
		xmlBuf.WriteString(`<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">`)
		writeEntry := func(ep string, isDir bool, sz int) {
			href := ep
			if isDir && !strings.HasSuffix(href, "/") {
				href += "/"
			}
			rt := ""
			if isDir {
				rt = "<D:collection/>"
			}
			fmt.Fprintf(&xmlBuf, `<D:response><D:href>%s</D:href><D:propstat><D:status>HTTP/1.1 200 OK</D:status><D:prop><D:resourcetype>%s</D:resourcetype><D:getcontentlength>%d</D:getcontentlength></D:prop></D:propstat></D:response>`, href, rt, sz)
		}
		if data, ok := d.files[p]; ok {
			writeEntry(p, false, len(data))
		} else if d.dirs[p] {
			writeEntry(p, true, 0)
			if depth == "1" {
				prefix := p
				if !strings.HasSuffix(prefix, "/") {
					prefix += "/"
				}
				for dp := range d.dirs {
					if dp == p || !strings.HasPrefix(dp, prefix) {
						continue
					}
					if !strings.Contains(strings.TrimPrefix(dp, prefix), "/") {
						writeEntry(dp, true, 0)
					}
				}
				for fp, data := range d.files {
					if !strings.HasPrefix(fp, prefix) {
						continue
					}
					if !strings.Contains(strings.TrimPrefix(fp, prefix), "/") {
						writeEntry(fp, false, len(data))
					}
				}
			}
		} else {
			http.NotFound(w, r)
			return
		}
		xmlBuf.WriteString(`</D:multistatus>`)
		w.Header().Set("Content-Type", "application/xml")
		w.WriteHeader(http.StatusMultiStatus)
		_, _ = io.WriteString(w, xmlBuf.String())
	case "MKCOL":
		if d.dirs[p] {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		d.dirs[p] = true
		w.WriteHeader(http.StatusCreated)
	case http.MethodPut:
		raw, _ := io.ReadAll(r.Body)
		d.files[p] = raw
		w.WriteHeader(http.StatusCreated)
	case http.MethodGet, http.MethodHead:
		data, ok := d.files[p]
		if !ok {
			http.NotFound(w, r)
			return
		}
		http.ServeContent(w, r, filepath.Base(p), time.Time{}, bytes.NewReader(data))
	case http.MethodDelete:
		delete(d.files, p)
		delete(d.dirs, p)
		w.WriteHeader(http.StatusNoContent)
	default:
		w.WriteHeader(http.StatusMethodNotAllowed)
	}
}

func TestWebDAVPlusRcloneCryptEndToEndRangeStream(t *testing.T) {
	dav := &simpleDAV{
		files: make(map[string][]byte),
		dirs:  map[string]bool{"/": true, "/vault": true},
	}
	davSrv := httptest.NewServer(dav)
	defer davSrv.Close()

	mgr := NewManager(nil, nil)
	mgrSrv := httptest.NewServer(mgr)
	defer mgrSrv.Close()

	mount := MountSpec{
		Source: SourceConfig{
			ID:        "dav1",
			Name:      "Mock DAV",
			Protocol:  ProtoWebDAV,
			Transport: TransportDirect,
			URL:       davSrv.URL,
		},
		Crypt: &CryptConfig{
			ID:                 "crypt1",
			Name:               "Secret Movies",
			SourceID:           "dav1",
			BasePath:           "/vault",
			Password:           "my-video-secret",
			Salt:               "my-video-salt",
			FilenameEncryption: "standard",
		},
	}

	// 1. Sync mount to Go Manager
	syncPayload, _ := json.Marshal(map[string]any{"mounts": map[string]MountSpec{"crypt1": mount}})
	resp, err := http.Post(mgrSrv.URL+"/mounts/sync", "application/json", bytes.NewReader(syncPayload))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("mounts/sync failed: %v status=%v", err, resp)
	}
	_ = resp.Body.Close()

	// 2. Upload a 150 KB fake MP4 into the Rclone Crypt mount (transparently encrypted!)
	videoPayload := make([]byte, 150*1024)
	for i := range videoPayload {
		videoPayload[i] = byte((i*13 + 7) & 0xFF)
	}
	upURL := fmt.Sprintf("%s/upload?mountId=crypt1&path=%s&size=%d", mgrSrv.URL, url.QueryEscape("/demo.mp4"), len(videoPayload))
	upResp, err := http.Post(upURL, "application/octet-stream", bytes.NewReader(videoPayload))
	if err != nil || upResp.StatusCode != 200 {
		t.Fatalf("crypt upload failed: err=%v status=%v", err, upResp)
	}
	_ = upResp.Body.Close()

	// Verify underlying WebDAV file name is encrypted (NOT "demo.mp4") and starts with RCLONE magic.
	dav.mu.Lock()
	if _, existsPlain := dav.files["/vault/demo.mp4"]; existsPlain {
		dav.mu.Unlock()
		t.Fatalf("expected encrypted filename on WebDAV, found plaintext /vault/demo.mp4")
	}
	if len(dav.files) != 1 {
		dav.mu.Unlock()
		t.Fatalf("expected 1 encrypted file on WebDAV, got %d", len(dav.files))
	}
	for k, v := range dav.files {
		if !strings.HasPrefix(k, "/vault/") || !bytes.HasPrefix(v, []byte(rcloneFileMagic)) {
			dav.mu.Unlock()
			t.Fatalf("unexpected raw webdav file %q", k)
		}
	}
	dav.mu.Unlock()

	// 3. List root of Crypt mount -> must decrypt filename back to "demo.mp4" with exact 150KB size!
	listBody, _ := json.Marshal(map[string]any{"mountId": "crypt1", "path": "/"})
	listResp, err := http.Post(mgrSrv.URL+"/list", "application/json", bytes.NewReader(listBody))
	if err != nil || listResp.StatusCode != 200 {
		t.Fatalf("list failed: %v", err)
	}
	var listRes ListResponse
	_ = json.NewDecoder(listResp.Body).Decode(&listRes)
	_ = listResp.Body.Close()
	if len(listRes.Entries) != 1 || listRes.Entries[0].Name != "demo.mp4" || listRes.Entries[0].Size != int64(len(videoPayload)) {
		t.Fatalf("unexpected decrypted list entries: %+v", listRes.Entries)
	}

	// 3.5 Check stream-status before streaming -> idleSeconds should be -1 (no activity yet)
	stBeforeResp, err := http.Get(mgrSrv.URL + "/stream-status")
	if err != nil || stBeforeResp.StatusCode != 200 {
		t.Fatalf("stream-status before stream failed: %v", err)
	}
	var stBefore StreamStatusResponse
	_ = json.NewDecoder(stBeforeResp.Body).Decode(&stBefore)
	_ = stBeforeResp.Body.Close()
	if stBefore.LastActivityAt != 0 || stBefore.IdleSeconds != -1 || stBefore.ActiveStreams != 0 {
		t.Fatalf("expected clean stream-status before streaming, got %+v", stBefore)
	}

	// 4. Stream with HTTP 206 Range request straddling 64KB block boundary (simulating AVPlayer scrub!)
	streamURL := fmt.Sprintf("%s/stream?mountId=crypt1&path=%s", mgrSrv.URL, url.QueryEscape("/demo.mp4"))
	rangeReq, _ := http.NewRequest(http.MethodGet, streamURL, nil)
	rangeReq.Header.Set("Range", "bytes=65000-70000")
	rangeResp, err := http.DefaultClient.Do(rangeReq)
	if err != nil {
		t.Fatalf("range stream failed: %v", err)
	}
	chunk, _ := io.ReadAll(rangeResp.Body)
	_ = rangeResp.Body.Close()

	if rangeResp.StatusCode != http.StatusPartialContent {
		t.Fatalf("expected HTTP 206 Partial Content, got %d", rangeResp.StatusCode)
	}
	wantChunk := videoPayload[65000:70001]
	if !bytes.Equal(chunk, wantChunk) {
		t.Fatalf("decrypted HTTP 206 range chunk mismatch (got %d bytes, want %d)", len(chunk), len(wantChunk))
	}

	// 4.5 Verify stream-status recorded recent activity and released active stream count
	stAfterResp, err := http.Get(mgrSrv.URL + "/stream-status")
	if err != nil || stAfterResp.StatusCode != 200 {
		t.Fatalf("stream-status after stream failed: %v", err)
	}
	var stAfter StreamStatusResponse
	_ = json.NewDecoder(stAfterResp.Body).Decode(&stAfter)
	_ = stAfterResp.Body.Close()
	if stAfter.LastActivityAt == 0 || stAfter.ActiveStreams != 0 || stAfter.IdleSeconds < 0 || stAfter.IdleSeconds > 5 {
		t.Fatalf("unexpected stream-status after streaming: %+v", stAfter)
	}

	// 5. Download stream NDJSON to local file -> verify decrypted full match
	destFile := filepath.Join(t.TempDir(), "downloaded.mp4")
	dlBody, _ := json.Marshal(map[string]any{"mountId": "crypt1", "path": "/demo.mp4", "destPath": destFile})
	dlResp, err := http.Post(mgrSrv.URL+"/download-stream", "application/json", bytes.NewReader(dlBody))
	if err != nil {
		t.Fatalf("download-stream failed: %v", err)
	}
	_, _ = io.ReadAll(dlResp.Body)
	_ = dlResp.Body.Close()

	gotFile, err := os.ReadFile(destFile)
	if err != nil || !bytes.Equal(gotFile, videoPayload) {
		t.Fatalf("downloaded decrypted file mismatch err=%v len=%d", err, len(gotFile))
	}

	// 6. Text write + read inside Crypt mount
	twBody, _ := json.Marshal(map[string]any{"mountId": "crypt1", "path": "/notes.md", "content": "Hello VaultPilot 加密笔记"})
	twResp, err := http.Post(mgrSrv.URL+"/text/write", "application/json", bytes.NewReader(twBody))
	if err != nil || twResp.StatusCode != 200 {
		t.Fatalf("text/write failed: %v", err)
	}
	_ = twResp.Body.Close()

	trBody, _ := json.Marshal(map[string]any{"mountId": "crypt1", "path": "/notes.md"})
	trResp, err := http.Post(mgrSrv.URL+"/text/read", "application/json", bytes.NewReader(trBody))
	if err != nil || trResp.StatusCode != 200 {
		t.Fatalf("text/read failed: %v", err)
	}
	var trRes struct {
		Content string `json:"content"`
	}
	_ = json.NewDecoder(trResp.Body).Decode(&trRes)
	_ = trResp.Body.Close()
	if trRes.Content != "Hello VaultPilot 加密笔记" {
		t.Fatalf("text/read mismatch: %q", trRes.Content)
	}

	// 7. Nested ensure-dir inside Crypt mount + idempotent repeat call
	edBody, _ := json.Marshal(map[string]any{"mountId": "crypt1", "path": "/iPhonePhotos/2026/2026-12"})
	for attempt := 1; attempt <= 2; attempt++ {
		edResp, err := http.Post(mgrSrv.URL+"/ensure-dir", "application/json", bytes.NewReader(edBody))
		if err != nil || edResp.StatusCode != 200 {
			raw, _ := io.ReadAll(edResp.Body)
			t.Fatalf("ensure-dir attempt %d failed: err=%v status=%d body=%s", attempt, err, edResp.StatusCode, string(raw))
		}
		_ = edResp.Body.Close()
	}

	// Upload a photo into the newly ensured nested Crypt directory and list it back
	nestedUpURL := fmt.Sprintf("%s/upload?mountId=crypt1&path=%s", mgrSrv.URL, url.QueryEscape("/iPhonePhotos/2026/2026-12/IMG_0001.HEIC"))
	nestedUpResp, err := http.Post(nestedUpURL, "application/octet-stream", bytes.NewReader([]byte("fake-heic-bytes")))
	if err != nil || nestedUpResp.StatusCode != 200 {
		t.Fatalf("nested upload failed: %v", err)
	}
	_ = nestedUpResp.Body.Close()

	nestedListBody, _ := json.Marshal(map[string]any{"mountId": "crypt1", "path": "/iPhonePhotos/2026/2026-12"})
	nestedListResp, err := http.Post(mgrSrv.URL+"/list", "application/json", bytes.NewReader(nestedListBody))
	if err != nil || nestedListResp.StatusCode != 200 {
		t.Fatalf("nested list failed: %v", err)
	}
	var nestedList ListResponse
	_ = json.NewDecoder(nestedListResp.Body).Decode(&nestedList)
	_ = nestedListResp.Body.Close()
	if len(nestedList.Entries) != 1 || nestedList.Entries[0].Name != "IMG_0001.HEIC" || nestedList.Entries[0].Size != int64(len("fake-heic-bytes")) {
		t.Fatalf("unexpected nested crypt list: %+v", nestedList.Entries)
	}
}

func TestVaultPilotSecurityGuards(t *testing.T) {
	// 1. cleanVirtualPath normalizes backslashes & NUL bytes (prevents SMB BasePath escape)
	if got := cleanVirtualPath(`/\..\..\etc\passwd`); got != "/etc/passwd" {
		t.Fatalf("cleanVirtualPath failed to neutralize backslash traversal: got %q", got)
	}
	if got := cleanVirtualPath("/a\x00/b"); got != "/a/b" {
		t.Fatalf("cleanVirtualPath failed to strip NUL: got %q", got)
	}

	// 2. Scoped stream & HLS tokens are locked to exact (mountID, path) / sessionID
	master := "super-secret-master-token"
	streamTok := BuildScopedStreamToken(master, "m1", "/movies/demo.mp4")
	if !VerifyScopedStreamToken(master, streamTok, "m1", "/movies/demo.mp4") {
		t.Fatalf("expected valid scoped stream token")
	}
	if VerifyScopedStreamToken(master, streamTok, "m1", "/movies/other.mp4") {
		t.Fatalf("scoped stream token must not authorize a different path")
	}
	if VerifyScopedStreamToken(master, streamTok, "m2", "/movies/demo.mp4") {
		t.Fatalf("scoped stream token must not authorize a different mount")
	}

	hlsTok := BuildScopedHLSToken(master, "sess123")
	if !VerifyScopedHLSToken(master, hlsTok, "sess123") {
		t.Fatalf("expected valid scoped HLS token")
	}
	if VerifyScopedHLSToken(master, hlsTok, "sess999") {
		t.Fatalf("scoped HLS token must not authorize a different session")
	}

	// 3. Root deletion guard & HLS/Download confinement
	mgr := NewManager(nil, nil)
	defer mgr.Stop()
	srv := httptest.NewServer(mgr)
	defer srv.Close()

	delRootBody, _ := json.Marshal(map[string]any{"mountId": "any", "path": "/", "isDir": true})
	delResp, err := http.Post(srv.URL+"/delete", "application/json", bytes.NewReader(delRootBody))
	if err != nil {
		t.Fatalf("delete root request error: %v", err)
	}
	_ = delResp.Body.Close()
	if delResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 Bad Request when deleting root /, got %d", delResp.StatusCode)
	}

	// Reject HLS registration outside TempDir/VaultHLS
	outsideDir := t.TempDir()
	regBadBody, _ := json.Marshal(map[string]any{"sessionId": "s1", "dir": outsideDir})
	regBadResp, err := http.Post(srv.URL+"/hls/register", "application/json", bytes.NewReader(regBadBody))
	if err != nil {
		t.Fatalf("hls register error: %v", err)
	}
	_ = regBadResp.Body.Close()
	if regBadResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 Bad Request for HLS dir outside VaultHLS, got %d", regBadResp.StatusCode)
	}

	// Allow HLS registration inside TempDir/VaultHLS, and block non-HLS extension reads (.txt)
	hlsBase := filepath.Join(os.TempDir(), "VaultHLS", "test-sec-"+fmt.Sprint(time.Now().UnixNano()))
	if err := os.MkdirAll(hlsBase, 0o755); err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(hlsBase)
	_ = os.WriteFile(filepath.Join(hlsBase, "secret.txt"), []byte("nope"), 0o600)
	_ = os.WriteFile(filepath.Join(hlsBase, "index.m3u8"), []byte("#EXTM3U\nseg_0.ts\n"), 0o600)

	regGoodBody, _ := json.Marshal(map[string]any{"sessionId": "s2", "dir": hlsBase})
	regGoodResp, err := http.Post(srv.URL+"/hls/register", "application/json", bytes.NewReader(regGoodBody))
	if err != nil || regGoodResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for valid VaultHLS dir, err=%v status=%d", err, regGoodResp.StatusCode)
	}
	_ = regGoodResp.Body.Close()

	txtResp, err := http.Get(srv.URL + "/hls/s2/secret.txt")
	if err != nil {
		t.Fatalf("hls secret.txt get error: %v", err)
	}
	_ = txtResp.Body.Close()
	if txtResp.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 for disallowed extension .txt in HLS handler, got %d", txtResp.StatusCode)
	}

	m3u8Resp, err := http.Get(srv.URL + "/hls/s2/index.m3u8?token=" + hlsTok)
	if err != nil || m3u8Resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for valid index.m3u8, err=%v status=%d", err, m3u8Resp.StatusCode)
	}
	m3u8Raw, _ := io.ReadAll(m3u8Resp.Body)
	_ = m3u8Resp.Body.Close()
	if !strings.Contains(string(m3u8Raw), "seg_0.ts?token="+hlsTok) {
		t.Fatalf("expected scoped HLS token rewritten into playlist, got %q", string(m3u8Raw))
	}
}

func TestCryptMetaCacheInvalidationOnOverwriteAndPlaintextPasswordSafety(t *testing.T) {
	// 1. Plaintext >=22-char alphanumeric password must NOT be corrupted by revealOrPlain
	plainPass := "MySuperStrongPlaintextPassword2027"
	if got := revealOrPlain(plainPass); got != plainPass {
		t.Fatalf("revealOrPlain corrupted plaintext password: got %q, want %q", got, plainPass)
	}

	// 2. Overwriting a Crypt file must invalidate cryptMetaCache so immediate stream uses new nonce!
	dav := &simpleDAV{
		files: make(map[string][]byte),
		dirs:  map[string]bool{"/": true, "/vault": true},
	}
	davSrv := httptest.NewServer(dav)
	defer davSrv.Close()

	mgr := NewManager(nil, nil)
	defer mgr.Stop()
	mgrSrv := httptest.NewServer(mgr)
	defer mgrSrv.Close()

	syncPayload := map[string]any{
		"mounts": map[string]MountSpec{
			"c1": {
				Source: SourceConfig{ID: "s1", Name: "DAV", Protocol: ProtoWebDAV, Transport: TransportDirect, URL: davSrv.URL},
				Crypt:  &CryptConfig{ID: "c1", Name: "C1", SourceID: "s1", BasePath: "/vault", Password: "pw1", Salt: "s1", FilenameEncryption: "standard"},
			},
		},
	}
	syncBytes, _ := json.Marshal(syncPayload)
	resp, err := http.Post(mgrSrv.URL+"/mounts/sync", "application/json", bytes.NewReader(syncBytes))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("sync failed: %v", err)
	}
	_ = resp.Body.Close()

	// Write version 1 and stream it (populates cryptMetaCache with nonce #1)
	upURL := mgrSrv.URL + "/upload?mountId=c1&path=" + url.QueryEscape("/note.txt")
	r1, err := http.Post(upURL, "application/octet-stream", strings.NewReader("version-1-content"))
	if err != nil || r1.StatusCode != 200 {
		t.Fatalf("upload v1 failed: %v", err)
	}
	_ = r1.Body.Close()

	stURL := mgrSrv.URL + "/stream?mountId=c1&path=" + url.QueryEscape("/note.txt")
	g1, err := http.Get(stURL)
	if err != nil || g1.StatusCode != 200 {
		t.Fatalf("stream v1 failed: %v", err)
	}
	b1, _ := io.ReadAll(g1.Body)
	_ = g1.Body.Close()
	if string(b1) != "version-1-content" {
		t.Fatalf("v1 mismatch: %q", string(b1))
	}

	// Overwrite with version 2 (generates new random nonce #2) and immediately stream it
	r2, err := http.Post(upURL, "application/octet-stream", strings.NewReader("version-2-brand-new-content"))
	if err != nil || r2.StatusCode != 200 {
		t.Fatalf("upload v2 failed: %v", err)
	}
	_ = r2.Body.Close()

	g2, err := http.Get(stURL)
	if err != nil || g2.StatusCode != 200 {
		t.Fatalf("stream v2 after overwrite failed (stale cryptMetaCache?): err=%v status=%d", err, g2.StatusCode)
	}
	b2, _ := io.ReadAll(g2.Body)
	_ = g2.Body.Close()
	if string(b2) != "version-2-brand-new-content" {
		t.Fatalf("v2 mismatch: %q", string(b2))
	}
}
