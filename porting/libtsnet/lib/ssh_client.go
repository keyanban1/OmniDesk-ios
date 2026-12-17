package libtsnet_forwarder

import (
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"
)

const (
	SSHStatusConnecting      = 0
	SSHStatusConnected       = 1
	SSHStatusClosed          = 2
	SSHStatusError           = -1
	SSHStatusHostKeyMismatch = -2
)

// SSHConnectConfig describes all parameters needed to open an interactive SSH PTY session.
type SSHConnectConfig struct {
	Host                string
	Port                int
	Username            string
	Password            string
	PrivateKeyPEM       string
	Passphrase          string
	ExpectedFingerprint string
	TrustChangedHostKey bool
	Cols                int
	Rows                int
	Term                string
	ConnectTimeout      time.Duration
}

type sshSessionHandle struct {
	id int64

	mu              sync.RWMutex
	status          int
	lastError       string
	hostFingerprint string
	hostKeyType     string
	sshClient       *ssh.Client
	sshSession      *ssh.Session
	stdin           io.WriteCloser

	writeMu   sync.Mutex
	readMu    sync.Mutex
	pending   []byte
	outputCh  chan []byte
	doneCh    chan struct{}
	closeOnce sync.Once
}

// SSHManager manages active SSH sessions addressed by opaque int64 handles for C-FFI callers.
type SSHManager struct {
	mu       sync.RWMutex
	sessions map[int64]*sshSessionHandle
	nextID   atomic.Int64
}

var (
	globalSSHManager     *SSHManager
	globalSSHManagerOnce sync.Once
)

// GetSSHManager returns the process-wide SSHManager singleton.
func GetSSHManager() *SSHManager {
	globalSSHManagerOnce.Do(func() {
		globalSSHManager = NewSSHManager()
	})
	return globalSSHManager
}

// NewSSHManager creates an isolated SSHManager (used by singleton and unit tests).
func NewSSHManager() *SSHManager {
	return &SSHManager{
		sessions: make(map[int64]*sshSessionHandle),
	}
}

func (s *sshSessionHandle) setFailure(status int, msg string) {
	s.mu.Lock()
	s.status = status
	s.lastError = msg
	s.mu.Unlock()
	s.closeResources()
}

func (s *sshSessionHandle) closeResources() {
	s.closeOnce.Do(func() {
		close(s.doneCh)
		s.mu.Lock()
		if s.status == SSHStatusConnected || s.status == SSHStatusConnecting {
			s.status = SSHStatusClosed
		}
		stdin := s.stdin
		sess := s.sshSession
		client := s.sshClient
		s.stdin = nil
		s.sshSession = nil
		s.sshClient = nil
		s.mu.Unlock()

		if stdin != nil {
			_ = stdin.Close()
		}
		if sess != nil {
			_ = sess.Close()
		}
		if client != nil {
			_ = client.Close()
		}
	})
}

func (s *sshSessionHandle) enqueueOutput(data []byte) {
	if len(data) == 0 {
		return
	}
	cp := make([]byte, len(data))
	copy(cp, data)
	select {
	case s.outputCh <- cp:
	case <-s.doneCh:
	}
}

func buildAuthMethods(cfg SSHConnectConfig) ([]ssh.AuthMethod, error) {
	var methods []ssh.AuthMethod

	trimmedKey := strings.TrimSpace(cfg.PrivateKeyPEM)
	if trimmedKey != "" {
		var (
			signer ssh.Signer
			err    error
		)
		if cfg.Passphrase != "" {
			signer, err = ssh.ParsePrivateKeyWithPassphrase([]byte(trimmedKey), []byte(cfg.Passphrase))
		} else {
			signer, err = ssh.ParsePrivateKey([]byte(trimmedKey))
		}
		if err != nil {
			return nil, fmt.Errorf("failed to parse SSH private key: %w", err)
		}
		methods = append(methods, ssh.PublicKeys(signer))
	}

	if cfg.Password != "" {
		pwd := cfg.Password
		methods = append(methods, ssh.Password(pwd))
		methods = append(methods, ssh.KeyboardInteractive(func(user, instruction string, questions []string, echos []bool) ([]string, error) {
			answers := make([]string, len(questions))
			for i := range questions {
				answers[i] = pwd
			}
			return answers, nil
		}))
	}

	if len(methods) == 0 {
		return nil, errors.New("no SSH authentication credentials provided (password or private key required)")
	}
	return methods, nil
}

// ConnectAsync initiates an SSH connection in a background goroutine and returns its session handle immediately.
func (m *SSHManager) ConnectAsync(cfg SSHConnectConfig) int64 {
	id := m.nextID.Add(1)
	handle := &sshSessionHandle{
		id:       id,
		status:   SSHStatusConnecting,
		outputCh: make(chan []byte, 256),
		doneCh:   make(chan struct{}),
	}

	m.mu.Lock()
	m.sessions[id] = handle
	m.mu.Unlock()

	go m.runSession(handle, cfg)
	return id
}

func (m *SSHManager) runSession(handle *sshSessionHandle, cfg SSHConnectConfig) {
	// Reap naturally exited / failed session handles after a grace window so callers
	// can still query GetStatus/GetLastError/GetHostFingerprint without leaking m.sessions.
	defer func() {
		id := handle.id
		time.AfterFunc(2*time.Minute, func() {
			m.mu.Lock()
			if m.sessions[id] == handle {
				delete(m.sessions, id)
			}
			m.mu.Unlock()
		})
	}()

	if strings.TrimSpace(cfg.Host) == "" {
		handle.setFailure(SSHStatusError, "SSH host is empty")
		return
	}
	if cfg.Port <= 0 || cfg.Port > 65535 {
		cfg.Port = 22
	}
	if strings.TrimSpace(cfg.Username) == "" {
		cfg.Username = "root"
	}
	if cfg.Cols <= 0 {
		cfg.Cols = 80
	}
	if cfg.Rows <= 0 {
		cfg.Rows = 24
	}
	if cfg.Term == "" {
		cfg.Term = "xterm-256color"
	}
	if cfg.ConnectTimeout <= 0 {
		cfg.ConnectTimeout = 15 * time.Second
	}

	authMethods, err := buildAuthMethods(cfg)
	if err != nil {
		handle.setFailure(SSHStatusError, err.Error())
		return
	}

	errHostKeyMismatch := errors.New("SSH host key fingerprint mismatch")
	expectedFP := strings.TrimSpace(cfg.ExpectedFingerprint)

	clientCfg := &ssh.ClientConfig{
		User:            cfg.Username,
		Auth:            authMethods,
		Timeout:         cfg.ConnectTimeout,
		ClientVersion:   "SSH-2.0-ScrcpyRemote",
		HostKeyCallback: func(hostname string, remote net.Addr, key ssh.PublicKey) error {
			fp := ssh.FingerprintSHA256(key)
			keyType := key.Type()
			handle.mu.Lock()
			handle.hostFingerprint = fp
			handle.hostKeyType = keyType
			handle.mu.Unlock()

			if expectedFP != "" && !cfg.TrustChangedHostKey && fp != expectedFP {
				return errHostKeyMismatch
			}
			return nil
		},
	}

	addr := net.JoinHostPort(cfg.Host, fmt.Sprintf("%d", cfg.Port))
	dialer := &net.Dialer{Timeout: cfg.ConnectTimeout, KeepAlive: 30 * time.Second}
	rawConn, err := dialer.Dial("tcp", addr)
	if err != nil {
		handle.setFailure(SSHStatusError, fmt.Sprintf("TCP connection failed: %v", err))
		return
	}

	// Check if already disconnected while dialing
	select {
	case <-handle.doneCh:
		_ = rawConn.Close()
		return
	default:
	}

	_ = rawConn.SetDeadline(time.Now().Add(cfg.ConnectTimeout))
	sshConn, chans, reqs, err := ssh.NewClientConn(rawConn, addr, clientCfg)
	if err != nil {
		_ = rawConn.Close()
		if errors.Is(err, errHostKeyMismatch) {
			handle.setFailure(SSHStatusHostKeyMismatch, "Host key fingerprint changed")
		} else {
			handle.setFailure(SSHStatusError, fmt.Sprintf("SSH handshake/auth failed: %v", err))
		}
		return
	}
	_ = rawConn.SetDeadline(time.Time{})

	client := ssh.NewClient(sshConn, chans, reqs)
	session, err := client.NewSession()
	if err != nil {
		_ = client.Close()
		handle.setFailure(SSHStatusError, fmt.Sprintf("Failed to open SSH session: %v", err))
		return
	}

	modes := ssh.TerminalModes{
		ssh.ECHO:          1,
		ssh.TTY_OP_ISPEED: 14400,
		ssh.TTY_OP_OSPEED: 14400,
	}
	// Note: RequestPty takes (term, rows/height, cols/width, modes)
	if err := session.RequestPty(cfg.Term, cfg.Rows, cfg.Cols, modes); err != nil {
		_ = session.Close()
		_ = client.Close()
		handle.setFailure(SSHStatusError, fmt.Sprintf("Failed to allocate PTY: %v", err))
		return
	}

	stdin, err := session.StdinPipe()
	if err != nil {
		_ = session.Close()
		_ = client.Close()
		handle.setFailure(SSHStatusError, fmt.Sprintf("Failed to open stdin pipe: %v", err))
		return
	}

	stdout, err := session.StdoutPipe()
	if err != nil {
		_ = stdin.Close()
		_ = session.Close()
		_ = client.Close()
		handle.setFailure(SSHStatusError, fmt.Sprintf("Failed to open stdout pipe: %v", err))
		return
	}

	stderr, err := session.StderrPipe()
	if err != nil {
		_ = stdin.Close()
		_ = session.Close()
		_ = client.Close()
		handle.setFailure(SSHStatusError, fmt.Sprintf("Failed to open stderr pipe: %v", err))
		return
	}

	if err := session.Shell(); err != nil {
		_ = stdin.Close()
		_ = session.Close()
		_ = client.Close()
		handle.setFailure(SSHStatusError, fmt.Sprintf("Failed to start remote shell: %v", err))
		return
	}

	handle.mu.Lock()
	select {
	case <-handle.doneCh:
		handle.mu.Unlock()
		_ = stdin.Close()
		_ = session.Close()
		_ = client.Close()
		return
	default:
		handle.sshClient = client
		handle.sshSession = session
		handle.stdin = stdin
		handle.status = SSHStatusConnected
		handle.lastError = ""
		handle.mu.Unlock()
	}

	log.Printf("[SSH] Connected session %d to %s as %s (%dx%d)", handle.id, addr, cfg.Username, cfg.Cols, cfg.Rows)

	var pipeWG sync.WaitGroup
	pump := func(r io.Reader) {
		defer pipeWG.Done()
		buf := make([]byte, 8192)
		for {
			n, rerr := r.Read(buf)
			if n > 0 {
				handle.enqueueOutput(buf[:n])
			}
			if rerr != nil {
				return
			}
		}
	}
	pipeWG.Add(2)
	go pump(stdout)
	go pump(stderr)

	// Periodic SSH keepalive to prevent NAT / cellular / Tailscale idle drops
	go func() {
		ticker := time.NewTicker(20 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-handle.doneCh:
				return
			case <-ticker.C:
				_, _, kerr := client.SendRequest("keepalive@openssh.com", true, nil)
				if kerr != nil {
					log.Printf("[SSH] Keepalive failed on session %d: %v", handle.id, kerr)
					handle.mu.Lock()
					if handle.status == SSHStatusConnected {
						handle.lastError = "Connection lost (keepalive timeout)"
					}
					handle.mu.Unlock()
					handle.closeResources()
					return
				}
			}
		}
	}()

	// Wait for remote shell exit, then give stdout/stderr pumps a brief window to flush
	// trailing output before closing resources. Closing doneCh inside closeResources()
	// guarantees pumps blocked on a full outputCh unblock immediately (no circular deadlock).
	waitErr := session.Wait()
	pipesDone := make(chan struct{})
	go func() {
		pipeWG.Wait()
		close(pipesDone)
	}()
	select {
	case <-pipesDone:
	case <-handle.doneCh:
	case <-time.After(500 * time.Millisecond):
	}

	if waitErr != nil {
		handle.mu.Lock()
		if handle.status == SSHStatusConnected && handle.lastError == "" {
			handle.lastError = waitErr.Error()
		}
		handle.mu.Unlock()
	}
	handle.closeResources()
	<-pipesDone
	log.Printf("[SSH] Session %d closed", handle.id)
}

func (m *SSHManager) getHandle(id int64) *sshSessionHandle {
	m.mu.RLock()
	h := m.sessions[id]
	m.mu.RUnlock()
	return h
}

// GetStatus returns the session status code (SSHStatus*).
func (m *SSHManager) GetStatus(id int64) int {
	h := m.getHandle(id)
	if h == nil {
		return SSHStatusClosed
	}
	h.mu.RLock()
	st := h.status
	h.mu.RUnlock()
	return st
}

// GetLastError returns the last error message recorded for the session.
func (m *SSHManager) GetLastError(id int64) string {
	h := m.getHandle(id)
	if h == nil {
		return ""
	}
	h.mu.RLock()
	msg := h.lastError
	h.mu.RUnlock()
	return msg
}

// GetHostFingerprint returns the SHA256 fingerprint observed during handshake.
func (m *SSHManager) GetHostFingerprint(id int64) string {
	h := m.getHandle(id)
	if h == nil {
		return ""
	}
	h.mu.RLock()
	fp := h.hostFingerprint
	h.mu.RUnlock()
	return fp
}

// GetHostKeyType returns the SSH host public key algorithm (e.g. "ssh-ed25519").
func (m *SSHManager) GetHostKeyType(id int64) string {
	h := m.getHandle(id)
	if h == nil {
		return ""
	}
	h.mu.RLock()
	kt := h.hostKeyType
	h.mu.RUnlock()
	return kt
}

// Read copies up to len(dst) bytes from the remote shell output, blocking up to timeoutMs.
// Returns >0 bytes read, 0 on timeout with session still open, or -1 on EOF/closed.
func (m *SSHManager) Read(id int64, dst []byte, timeoutMs int) int {
	h := m.getHandle(id)
	if h == nil || len(dst) == 0 {
		return -1
	}

	h.readMu.Lock()
	defer h.readMu.Unlock()

	if len(h.pending) > 0 {
		n := copy(dst, h.pending)
		h.pending = h.pending[n:]
		return n
	}

	// Non-blocking fast path: drain queued output before checking doneCh
	select {
	case chunk := <-h.outputCh:
		n := copy(dst, chunk)
		if n < len(chunk) {
			h.pending = append(h.pending[:0], chunk[n:]...)
		}
		return n
	default:
	}

	if timeoutMs <= 0 {
		timeoutMs = 50
	}
	timer := time.NewTimer(time.Duration(timeoutMs) * time.Millisecond)
	defer timer.Stop()

	select {
	case chunk := <-h.outputCh:
		n := copy(dst, chunk)
		if n < len(chunk) {
			h.pending = append(h.pending[:0], chunk[n:]...)
		}
		return n
	case <-h.doneCh:
		// Final non-blocking drain in case output arrived right before close
		select {
		case chunk := <-h.outputCh:
			n := copy(dst, chunk)
			if n < len(chunk) {
				h.pending = append(h.pending[:0], chunk[n:]...)
			}
			return n
		default:
			return -1
		}
	case <-timer.C:
		return 0
	}
}

// Write sends bytes to the remote shell's stdin.
func (m *SSHManager) Write(id int64, data []byte) int {
	h := m.getHandle(id)
	if h == nil {
		return -1
	}
	if len(data) == 0 {
		return 0
	}

	h.mu.RLock()
	stdin := h.stdin
	h.mu.RUnlock()
	if stdin == nil {
		return -1
	}

	h.writeMu.Lock()
	n, err := stdin.Write(data)
	h.writeMu.Unlock()
	if err != nil {
		return -1
	}
	return n
}

// Resize notifies the remote PTY of updated terminal dimensions.
func (m *SSHManager) Resize(id int64, cols int, rows int) error {
	h := m.getHandle(id)
	if h == nil {
		return errors.New("SSH session not found")
	}
	if cols <= 0 || rows <= 0 {
		return nil
	}

	h.mu.RLock()
	sess := h.sshSession
	h.mu.RUnlock()
	if sess == nil {
		return errors.New("SSH session not connected")
	}
	// Note: WindowChange takes (rows/height, cols/width)
	return sess.WindowChange(rows, cols)
}

// Disconnect terminates and removes an SSH session handle.
func (m *SSHManager) Disconnect(id int64) {
	m.mu.Lock()
	h := m.sessions[id]
	delete(m.sessions, id)
	m.mu.Unlock()

	if h != nil {
		h.closeResources()
	}
}
