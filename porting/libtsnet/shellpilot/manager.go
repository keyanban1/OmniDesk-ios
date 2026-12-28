package shellpilot

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"path"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"golang.org/x/crypto/ssh"
	"me.wsen.scrcpy-tsnet/pve/applog"
	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

var wsUpgrader = websocket.Upgrader{
	ReadBufferSize:  8192,
	WriteBufferSize: 8192,
	CheckOrigin: func(r *http.Request) bool {
		return true
	},
}

// Manager handles all ShellPilot HTTP and WebSocket endpoints mounted at /_bridge/shell/.
type Manager struct {
	dialer   tsadapter.Dialer
	logger   *applog.Logger
	pool     *sshPool
	forwards *forwardManager

	liveMu      sync.RWMutex
	liveByKey   map[string][]*ssh.Client
	liveByID    map[string][]*ssh.Client
}

func NewManager(dialer tsadapter.Dialer, logger *applog.Logger) *Manager {
	return &Manager{
		dialer:    dialer,
		logger:    logger,
		pool:      newSSHPool(),
		forwards:  newForwardManager(dialer, logger),
		liveByKey: make(map[string][]*ssh.Client),
		liveByID:  make(map[string][]*ssh.Client),
	}
}

func (m *Manager) registerLiveClient(cfg HostConfig, client *ssh.Client) {
	if client == nil {
		return
	}
	key := hostPoolKey(cfg)
	m.liveMu.Lock()
	defer m.liveMu.Unlock()
	m.liveByKey[key] = append(m.liveByKey[key], client)
	if cfg.ID != "" {
		m.liveByID[cfg.ID] = append(m.liveByID[cfg.ID], client)
	}
}

func (m *Manager) unregisterLiveClient(cfg HostConfig, client *ssh.Client) {
	if client == nil {
		return
	}
	key := hostPoolKey(cfg)
	m.liveMu.Lock()
	defer m.liveMu.Unlock()
	remove := func(list []*ssh.Client) []*ssh.Client {
		out := list[:0]
		for _, c := range list {
			if c != client {
				out = append(out, c)
			}
		}
		return out
	}
	if rem := remove(m.liveByKey[key]); len(rem) == 0 {
		delete(m.liveByKey, key)
	} else {
		m.liveByKey[key] = rem
	}
	if cfg.ID != "" {
		if rem := remove(m.liveByID[cfg.ID]); len(rem) == 0 {
			delete(m.liveByID, cfg.ID)
		} else {
			m.liveByID[cfg.ID] = rem
		}
	}
}

func (m *Manager) getLiveTerminalClient(cfg HostConfig) *ssh.Client {
	key := hostPoolKey(cfg)
	m.liveMu.RLock()
	defer m.liveMu.RUnlock()
	if list := m.liveByKey[key]; len(list) > 0 {
		return list[len(list)-1]
	}
	if cfg.ID != "" {
		if list := m.liveByID[cfg.ID]; len(list) > 0 {
			return list[len(list)-1]
		}
	}
	return nil
}

func (m *Manager) Stop() {
	m.pool.closeAll()
	m.forwards.StopAll()
}

func (m *Manager) ResetPool() {
	m.pool.closeAll()
}

// Probe tests TCP reachability and route latency to an SSH host.
func (m *Manager) Probe(ctx context.Context, cfg HostConfig) ProbeResult {
	cfg.normalize()
	start := time.Now()
	if cfg.JumpHost != nil {
		// For JumpHost targets, validate the outer jump host TCP reachability.
		conn, cand, lat, err := dialDirectOrTS(ctx, *cfg.JumpHost, m.dialer)
		if err != nil {
			return ProbeResult{
				Reachable: false,
				LatencyMs: time.Since(start).Milliseconds(),
				Message:   "跳板机不可达: " + err.Error(),
			}
		}
		_ = conn.Close()
		return ProbeResult{
			Reachable: true,
			UsedRoute: "jump:" + cand.route,
			Target:    cand.target,
			LatencyMs: lat,
			Message:   fmt.Sprintf("跳板机可达 (%s · %dms)", cand.route, lat),
		}
	}

	conn, cand, lat, err := dialDirectOrTS(ctx, cfg, m.dialer)
	if err != nil {
		return ProbeResult{
			Reachable: false,
			LatencyMs: time.Since(start).Milliseconds(),
			Message:   err.Error(),
		}
	}
	_ = conn.Close()
	return ProbeResult{
		Reachable: true,
		UsedRoute: cand.route,
		Target:    cand.target,
		LatencyMs: lat,
		Message:   fmt.Sprintf("连接可达 (%s · %dms)", cand.route, lat),
	}
}

// GenerateED25519Key creates a fresh OpenSSH ED25519 key pair (optionally passphrase-protected).
func (m *Manager) GenerateED25519Key(req KeygenRequest) (KeygenResult, error) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return KeygenResult{}, err
	}
	comment := strings.TrimSpace(req.Comment)
	if comment == "" {
		comment = "omnidesk-shellpilot"
	}

	var pemBlock *pem.Block
	if req.Passphrase != "" {
		pemBlock, err = ssh.MarshalPrivateKeyWithPassphrase(priv, comment, []byte(req.Passphrase))
	} else {
		pemBlock, err = ssh.MarshalPrivateKey(priv, comment)
	}
	if err != nil {
		return KeygenResult{}, fmt.Errorf("编码私钥失败: %w", err)
	}

	sshPub, err := ssh.NewPublicKey(pub)
	if err != nil {
		return KeygenResult{}, err
	}
	authKey := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(sshPub))) + " " + comment

	return KeygenResult{
		Algorithm:     "ED25519",
		PrivateKeyPEM: string(pem.EncodeToMemory(pemBlock)),
		PublicKey:     authKey,
		Fingerprint:   ssh.FingerprintSHA256(sshPub),
	}, nil
}

// withSFTP opens an SFTP client, preferring any live connected terminal SSH session
// for the same host before falling back to the safe checkout/checkin SSH pool.
func (m *Manager) withSFTP(ctx context.Context, cfg HostConfig, fn func(*sftpClient) error) error {
	if live := m.getLiveTerminalClient(cfg); live != nil {
		if client, err := newSFTPClient(live); err == nil {
			opErr := fn(client)
			client.Close()
			return opErr
		}
	}

	key := hostPoolKey(cfg)
	for attempt := 0; attempt < 2; attempt++ {
		chain := m.pool.checkout(key)
		fromPool := chain != nil
		if chain == nil {
			var err error
			chain, err = dialSSHChain(ctx, cfg, m.dialer, m.logger, false, 0)
			if err != nil {
				return err
			}
		}

		client, err := newSFTPClient(chain.client)
		if err != nil {
			chain.Close()
			if fromPool && attempt == 0 {
				continue
			}
			return err
		}
		opErr := fn(client)
		client.Close()
		if opErr != nil {
			// Discard potentially broken SSH connection instead of returning it to pool.
			chain.Close()
			return opErr
		}
		m.pool.checkin(key, chain)
		return nil
	}
	return errors.New("SFTP 会话建立失败")
}

// DetectOS probes the remote host's OS & vendor identity, reusing a live/pooled SSH connection when available.
func (m *Manager) DetectOS(ctx context.Context, cfg HostConfig) (OSInfo, error) {
	if live := m.getLiveTerminalClient(cfg); live != nil {
		info := detectHostOS(ctx, live)
		if info.VendorID != "" {
			return info, nil
		}
	}
	key := hostPoolKey(cfg)
	chain := m.pool.checkout(key)
	if chain == nil {
		var err error
		chain, err = dialSSHChain(ctx, cfg, m.dialer, m.logger, false, 0)
		if err != nil {
			return OSInfo{}, err
		}
	}
	info := detectHostOS(ctx, chain.client)
	if info.VendorID == "" {
		chain.Close()
	} else {
		m.pool.checkin(key, chain)
	}
	return info, nil
}

// MARK: - Interactive WebSocket SSH Terminal

func (m *Manager) serveTerminalWebSocket(w http.ResponseWriter, r *http.Request) {
	ws, err := wsUpgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	defer ws.Close()

	var wsWriteMu sync.Mutex
	sendJSON := func(v any) error {
		wsWriteMu.Lock()
		defer wsWriteMu.Unlock()
		return ws.WriteJSON(v)
	}
	sendBinary := func(b []byte) error {
		wsWriteMu.Lock()
		defer wsWriteMu.Unlock()
		return ws.WriteMessage(websocket.BinaryMessage, b)
	}

	// 1. Wait for initial TerminalStartRequest JSON frame (secrets stay out of URL query).
	_ = ws.SetReadDeadline(time.Now().Add(15 * time.Second))
	_, startBytes, err := ws.ReadMessage()
	_ = ws.SetReadDeadline(time.Time{})
	if err != nil {
		return
	}
	var startReq TerminalStartRequest
	if err := json.Unmarshal(startBytes, &startReq); err != nil {
		_ = sendJSON(map[string]any{"type": "error", "message": "无效的终端启动参数: " + err.Error()})
		return
	}
	if startReq.Cols <= 0 {
		startReq.Cols = 80
	}
	if startReq.Rows <= 0 {
		startReq.Rows = 24
	}
	if strings.TrimSpace(startReq.Term) == "" {
		startReq.Term = "xterm-256color"
	}

	// 2. Establish SSH connection (with TOFU check and optional JumpHost).
	chain, err := dialSSHChain(r.Context(), startReq.Host, m.dialer, m.logger, true, 0)
	if err != nil {
		var mismatch *HostKeyMismatchError
		if errors.As(err, &mismatch) {
			_ = sendJSON(map[string]any{
				"type":     "host_key_mismatch",
				"expected": mismatch.Expected,
				"actual":   mismatch.Actual,
				"keyType":  mismatch.KeyType,
			})
			return
		}
		_ = sendJSON(map[string]any{"type": "error", "message": err.Error()})
		return
	}
	defer chain.Close()
	m.registerLiveClient(startReq.Host, chain.client)
	defer m.unregisterLiveClient(startReq.Host, chain.client)

	// 3. Allocate PTY and start remote interactive shell.
	session, err := chain.client.NewSession()
	if err != nil {
		_ = sendJSON(map[string]any{"type": "error", "message": "创建 SSH 会话失败: " + err.Error()})
		return
	}
	defer session.Close()

	modes := ssh.TerminalModes{
		ssh.ECHO:          1,
		ssh.TTY_OP_ISPEED: 14400,
		ssh.TTY_OP_OSPEED: 14400,
	}
	if err := session.RequestPty(startReq.Term, startReq.Rows, startReq.Cols, modes); err != nil {
		_ = sendJSON(map[string]any{"type": "error", "message": "申请 PTY 失败: " + err.Error()})
		return
	}

	stdin, err := session.StdinPipe()
	if err != nil {
		_ = sendJSON(map[string]any{"type": "error", "message": err.Error()})
		return
	}
	stdout, err := session.StdoutPipe()
	if err != nil {
		_ = sendJSON(map[string]any{"type": "error", "message": err.Error()})
		return
	}
	stderr, err := session.StderrPipe()
	if err != nil {
		_ = sendJSON(map[string]any{"type": "error", "message": err.Error()})
		return
	}

	if err := session.Shell(); err != nil {
		_ = sendJSON(map[string]any{"type": "error", "message": "启动远程 Shell 失败: " + err.Error()})
		return
	}

	_ = sendJSON(map[string]any{
		"type":        "connected",
		"route":       chain.usedRoute,
		"target":      chain.targetAddr,
		"latencyMs":   chain.latencyMs,
		"fingerprint": chain.fingerprint,
		"keyType":     chain.keyType,
	})

	// Detect server OS / vendor asynchronously on a separate exec channel and notify UI.
	go func(client *ssh.Client) {
		info := detectHostOS(context.Background(), client)
		if info.VendorID != "" {
			_ = sendJSON(map[string]any{
				"type":        "os_info",
				"vendorId":    info.VendorID,
				"displayName": info.DisplayName,
			})
		}
	}(chain.client)

	if startup := strings.TrimSpace(startReq.StartupCommand); startup != "" {
		_, _ = io.WriteString(stdin, startup+"\n")
	}

	done := make(chan struct{})
	var closeOnce sync.Once
	finish := func() {
		closeOnce.Do(func() {
			close(done)
			_ = stdin.Close()
			_ = session.Close()
			wsWriteMu.Lock()
			_ = ws.WriteControl(
				websocket.CloseMessage,
				websocket.FormatCloseMessage(websocket.CloseNormalClosure, "ssh session closed"),
				time.Now().Add(time.Second),
			)
			wsWriteMu.Unlock()
			_ = ws.Close()
		})
	}

	// Keepalive loop (every 25s) to prevent NAT/Tailscale idle drop.
	go func() {
		ticker := time.NewTicker(25 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-done:
				return
			case <-ticker.C:
				_, _, kaErr := chain.client.SendRequest("keepalive@openssh.com", true, nil)
				if kaErr != nil {
					finish()
					return
				}
			}
		}
	}()

	// Stream stdout & stderr -> WebSocket binary frames.
	pipeToWS := func(rd io.Reader) {
		buf := make([]byte, 4096)
		for {
			n, rErr := rd.Read(buf)
			if n > 0 {
				if wErr := sendBinary(buf[:n]); wErr != nil {
					finish()
					return
				}
			}
			if rErr != nil {
				return
			}
		}
	}
	go func() {
		var wg sync.WaitGroup
		wg.Add(2)
		go func() { defer wg.Done(); pipeToWS(stdout) }()
		go func() { defer wg.Done(); pipeToWS(stderr) }()
		wg.Wait()
		_ = session.Wait()
		_ = sendJSON(map[string]any{"type": "closed", "message": "远程会话已关闭"})
		finish()
	}()

	// WebSocket -> SSH stdin + resize control messages.
	for {
		msgType, data, rErr := ws.ReadMessage()
		if rErr != nil {
			finish()
			return
		}
		if msgType == websocket.TextMessage && len(data) > 0 && data[0] == '{' {
			var ctrl struct {
				Type string `json:"type"`
				Cols int    `json:"cols"`
				Rows int    `json:"rows"`
			}
			if json.Unmarshal(data, &ctrl) == nil && ctrl.Type == "resize" && ctrl.Cols > 0 && ctrl.Rows > 0 {
				_ = session.WindowChange(ctrl.Rows, ctrl.Cols)
				continue
			}
		}
		if len(data) > 0 {
			if _, wErr := stdin.Write(data); wErr != nil {
				finish()
				return
			}
		}
	}
}

// MARK: - HTTP Router (Mounted at /_bridge/shell/)

func (m *Manager) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	p := strings.TrimPrefix(r.URL.Path, "/")

	switch {
	case p == "ws/terminal":
		m.serveTerminalWebSocket(w, r)
		return

	case p == "reset" && r.Method == http.MethodPost:
		m.ResetPool()
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return

	case p == "probe" && r.Method == http.MethodPost:
		var cfg HostConfig
		if err := json.NewDecoder(io.LimitReader(r.Body, 256*1024)).Decode(&cfg); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, m.Probe(r.Context(), cfg))
		return

	case p == "detect-os" && r.Method == http.MethodPost:
		var cfg HostConfig
		if err := json.NewDecoder(io.LimitReader(r.Body, 256*1024)).Decode(&cfg); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		info, err := m.DetectOS(r.Context(), cfg)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, info)
		return

	case p == "keygen" && r.Method == http.MethodPost:
		var req KeygenRequest
		_ = json.NewDecoder(io.LimitReader(r.Body, 32*1024)).Decode(&req)
		res, err := m.GenerateED25519Key(req)
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, res)
		return

	case p == "sftp/list" && r.Method == http.MethodPost:
		var req SFTPListRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 256*1024)).Decode(&req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		var resp SFTPListResponse
		err := m.withSFTP(r.Context(), req.Host, func(sc *sftpClient) error {
			resolved, entries, lErr := sc.ListDir(req.Path)
			if lErr != nil {
				return lErr
			}
			resp = SFTPListResponse{Path: resolved, Entries: entries}
			return nil
		})
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, resp)
		return

	case p == "sftp/mkdir" && r.Method == http.MethodPost:
		var req SFTPPathRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 256*1024)).Decode(&req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		err := m.withSFTP(r.Context(), req.Host, func(sc *sftpClient) error {
			return sc.Mkdir(req.Path)
		})
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return

	case p == "sftp/rename" && r.Method == http.MethodPost:
		var req SFTPRenameRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 256*1024)).Decode(&req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		err := m.withSFTP(r.Context(), req.Host, func(sc *sftpClient) error {
			return sc.Rename(req.OldPath, req.NewPath)
		})
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return

	case p == "sftp/chmod" && r.Method == http.MethodPost:
		var req SFTPChmodRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 256*1024)).Decode(&req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		modeStr := strings.TrimSpace(req.Mode)
		parsed, parseErr := strconv.ParseUint(modeStr, 8, 32)
		if parseErr != nil || parsed > 0o7777 {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "无效的八进制权限值（示例：755 或 0644）"})
			return
		}
		err := m.withSFTP(r.Context(), req.Host, func(sc *sftpClient) error {
			return sc.Chmod(req.Path, uint32(parsed))
		})
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return

	case p == "sftp/delete" && r.Method == http.MethodPost:
		var req SFTPPathRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 256*1024)).Decode(&req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		err := m.withSFTP(r.Context(), req.Host, func(sc *sftpClient) error {
			return sc.Remove(req.Path, req.IsDir)
		})
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return

	case p == "sftp/read-text" && r.Method == http.MethodPost:
		var req SFTPPathRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 256*1024)).Decode(&req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		var buf bytes.Buffer
		err := m.withSFTP(r.Context(), req.Host, func(sc *sftpClient) error {
			_, dErr := sc.Download(req.Path, &buf, 2*1024*1024)
			return dErr
		})
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, SFTPTextResponse{
			Path:    req.Path,
			Content: buf.String(),
			Size:    buf.Len(),
		})
		return

	case p == "sftp/write-text" && r.Method == http.MethodPost:
		var req SFTPWriteTextRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 2<<20)).Decode(&req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		err := m.withSFTP(r.Context(), req.Host, func(sc *sftpClient) error {
			_, uErr := sc.Upload(req.Path, strings.NewReader(req.Content))
			return uErr
		})
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return

	case p == "sftp/download" && r.Method == http.MethodPost:
		var req SFTPPathRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 256*1024)).Decode(&req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		fileName := path.Base(req.Path)
		lw := &lazyDownloadWriter{
			w:        w,
			fileName: fileName,
		}
		err := m.withSFTP(r.Context(), req.Host, func(sc *sftpClient) error {
			_, dErr := sc.Download(req.Path, lw, 0)
			return dErr
		})
		if err != nil {
			if !lw.started {
				writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			}
			return
		}
		if !lw.started {
			// Empty file (0 bytes) — still emit HTTP 200 attachment headers cleanly.
			lw.ensureHeaders()
		}
		return

	case p == "sftp/upload" && r.Method == http.MethodPost:
		// Multipart form: field "meta" = JSON SFTPPathRequest, field "file" = uploaded file bytes.
		mr, err := r.MultipartReader()
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "multipart upload required: " + err.Error()})
			return
		}
		var meta SFTPPathRequest
		var uploadedBytes int64
		gotMeta := false
		gotFile := false

		for {
			part, pErr := mr.NextPart()
			if pErr == io.EOF {
				break
			}
			if pErr != nil {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": pErr.Error()})
				return
			}
			switch part.FormName() {
			case "meta":
				if decErr := json.NewDecoder(io.LimitReader(part, 256*1024)).Decode(&meta); decErr != nil {
					_ = part.Close()
					writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid meta JSON: " + decErr.Error()})
					return
				}
				gotMeta = true
			case "file":
				if !gotMeta {
					_ = part.Close()
					writeJSON(w, http.StatusBadRequest, map[string]any{"error": "meta part must precede file part"})
					return
				}
				upErr := m.withSFTP(r.Context(), meta.Host, func(sc *sftpClient) error {
					n, uErr := sc.Upload(meta.Path, part)
					uploadedBytes = n
					return uErr
				})
				_ = part.Close()
				if upErr != nil {
					writeJSON(w, http.StatusBadGateway, map[string]any{"error": upErr.Error()})
					return
				}
				gotFile = true
			default:
				_ = part.Close()
			}
		}
		if !gotMeta || !gotFile {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "missing meta or file part"})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "bytes": uploadedBytes})
		return

	case p == "forward/list" && r.Method == http.MethodGet:
		writeJSON(w, http.StatusOK, map[string]any{"forwards": m.forwards.List()})
		return

	case p == "forward/start" && r.Method == http.MethodPost:
		var cfg ForwardRuleConfig
		if err := json.NewDecoder(io.LimitReader(r.Body, 256*1024)).Decode(&cfg); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		st, err := m.forwards.Start(r.Context(), cfg)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, st)
		return

	case p == "forward/stop" && r.Method == http.MethodPost:
		var body struct {
			ID string `json:"id"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 16*1024)).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		stopped := m.forwards.Stop(body.ID)
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "stopped": stopped})
		return
	}

	writeJSON(w, http.StatusNotFound, map[string]any{"error": "unknown shell bridge endpoint: " + p})
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

type lazyDownloadWriter struct {
	w        http.ResponseWriter
	fileName string
	started  bool
}

func (lw *lazyDownloadWriter) ensureHeaders() {
	if lw.started {
		return
	}
	lw.started = true
	lw.w.Header().Set("Content-Type", "application/octet-stream")
	lw.w.Header().Set("Content-Disposition", fmt.Sprintf("attachment; filename=%q", lw.fileName))
	lw.w.WriteHeader(http.StatusOK)
}

func (lw *lazyDownloadWriter) Write(p []byte) (int, error) {
	lw.ensureHeaders()
	return lw.w.Write(p)
}
