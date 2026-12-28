package dockerpilot

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
	"me.wsen.scrcpy-tsnet/pve/applog"
	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

type routeCandidate struct {
	route  string // "lan" or "tailscale"
	host   string
	port   int
	useTS  bool
	target string
}

// sessionTransport encapsulates an active connection to a single Docker host
// (either SSH-tunneled unix socket or direct Remote API over LAN/Tailscale).
type sessionTransport struct {
	mu              sync.Mutex
	connectMu       sync.Mutex
	cfg             HostConfig
	dialer          tsadapter.Dialer
	logger          *applog.Logger
	activeRoute     string
	activeHost      string
	latencyMs       int64
	sshClient       *ssh.Client
	keepaliveCancel context.CancelFunc
	httpClient      *http.Client
}

func newSessionTransport(cfg HostConfig, dialer tsadapter.Dialer, logger *applog.Logger) *sessionTransport {
	cfg.normalize()
	return &sessionTransport{
		cfg:    cfg,
		dialer: dialer,
		logger: logger,
	}
}

func (t *sessionTransport) close() {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.keepaliveCancel != nil {
		t.keepaliveCancel()
		t.keepaliveCancel = nil
	}
	if t.httpClient != nil {
		if tr, ok := t.httpClient.Transport.(*http.Transport); ok {
			tr.CloseIdleConnections()
		}
		t.httpClient = nil
	}
	if t.sshClient != nil {
		_ = t.sshClient.Close()
		t.sshClient = nil
	}
}

func (t *sessionTransport) candidates() ([]routeCandidate, error) {
	lan := strings.TrimSpace(t.cfg.LANHost)
	ts := strings.TrimSpace(t.cfg.TailscaleHost)
	port := t.cfg.Port

	// Strip optional http(s):// prefix or trailing slash if user pasted a URL into host field.
	lan, lanPort := splitHostAndOptionalPort(lan, port)
	ts, tsPort := splitHostAndOptionalPort(ts, port)

	var list []routeCandidate
	switch strings.ToLower(t.cfg.RouteMode) {
	case "lan":
		if lan == "" {
			return nil, errors.New("已选择仅内网直连，但未填写内网地址")
		}
		list = append(list, routeCandidate{
			route:  "lan",
			host:   lan,
			port:   lanPort,
			useTS:  false,
			target: net.JoinHostPort(lan, strconv.Itoa(lanPort)),
		})
	case "tailscale":
		if ts == "" {
			if lan != "" {
				// Allow routing LAN subnet address through Tailscale exit/subnet router.
				ts = lan
				tsPort = lanPort
			} else {
				return nil, errors.New("已选择 Tailscale 路由，但未填写 Tailscale 地址")
			}
		}
		list = append(list, routeCandidate{
			route:  "tailscale",
			host:   ts,
			port:   tsPort,
			useTS:  true,
			target: net.JoinHostPort(ts, strconv.Itoa(tsPort)),
		})
	default: // "auto"
		if lan != "" {
			list = append(list, routeCandidate{
				route:  "lan",
				host:   lan,
				port:   lanPort,
				useTS:  false,
				target: net.JoinHostPort(lan, strconv.Itoa(lanPort)),
			})
		}
		if ts != "" {
			list = append(list, routeCandidate{
				route:  "tailscale",
				host:   ts,
				port:   tsPort,
				useTS:  true,
				target: net.JoinHostPort(ts, strconv.Itoa(tsPort)),
			})
		} else if lan != "" && t.dialer != nil && t.dialer.IsRunning() {
			// If only LAN host is provided (e.g. 192.168.x.x advertised via subnet router or 100.x.x.x),
			// also allow falling back to Tailscale dialer if direct TCP fails.
			list = append(list, routeCandidate{
				route:  "tailscale",
				host:   lan,
				port:   lanPort,
				useTS:  true,
				target: net.JoinHostPort(lan, strconv.Itoa(lanPort)),
			})
		}
	}

	if len(list) == 0 {
		return nil, errors.New("请至少填写一个内网地址或 Tailscale 地址")
	}
	return list, nil
}

func splitHostAndOptionalPort(raw string, defaultPort int) (string, int) {
	s := strings.TrimSpace(raw)
	s = strings.TrimPrefix(s, "http://")
	s = strings.TrimPrefix(s, "https://")
	s = strings.TrimPrefix(s, "ssh://")
	if idx := strings.Index(s, "/"); idx >= 0 {
		s = s[:idx]
	}
	if s == "" {
		return "", defaultPort
	}
	if h, pStr, err := net.SplitHostPort(s); err == nil {
		if p, err2 := strconv.Atoi(pStr); err2 == nil && p > 0 {
			return h, p
		}
		return h, defaultPort
	}
	return s, defaultPort
}

// dialTCP dials the target host via LAN direct or Tailscale tsnet.
func (t *sessionTransport) dialTCP(ctx context.Context, cand routeCandidate) (net.Conn, error) {
	if cand.useTS {
		if t.dialer == nil || !t.dialer.IsRunning() {
			return nil, errors.New("Tailscale 共享节点未连接")
		}
		return t.dialer.DialContext(ctx, "tcp", cand.target)
	}
	d := &net.Dialer{Timeout: 3500 * time.Millisecond, KeepAlive: 20 * time.Second}
	return d.DialContext(ctx, "tcp", cand.target)
}

// selectAndDialTCP tries candidate routes in priority order (preferring cached active route).
func (t *sessionTransport) selectAndDialTCP(ctx context.Context) (net.Conn, routeCandidate, int64, error) {
	cands, err := t.candidates()
	if err != nil {
		return nil, routeCandidate{}, 0, err
	}

	t.mu.Lock()
	preferred := t.activeRoute
	t.mu.Unlock()

	// Put previously working route first if in auto mode.
	if preferred != "" && len(cands) > 1 {
		ordered := make([]routeCandidate, 0, len(cands))
		for _, c := range cands {
			if c.route == preferred {
				ordered = append(ordered, c)
			}
		}
		for _, c := range cands {
			if c.route != preferred {
				ordered = append(ordered, c)
			}
		}
		cands = ordered
	}

	var errs []string
	for _, cand := range cands {
		attemptTimeout := 4 * time.Second
		if cand.useTS {
			attemptTimeout = 10 * time.Second
		}
		dialCtx, cancel := context.WithTimeout(ctx, attemptTimeout)
		start := time.Now()
		conn, dialErr := t.dialTCP(dialCtx, cand)
		cancel()
		if dialErr == nil {
			lat := time.Since(start).Milliseconds()
			if lat < 1 {
				lat = 1
			}
			t.mu.Lock()
			t.activeRoute = cand.route
			t.activeHost = cand.target
			t.latencyMs = lat
			t.mu.Unlock()
			return conn, cand, lat, nil
		}
		errs = append(errs, fmt.Sprintf("%s(%s): %v", cand.route, cand.target, dialErr))
	}
	return nil, routeCandidate{}, 0, fmt.Errorf("无法连接到 Docker 宿主机 [%s]", strings.Join(errs, "; "))
}

func (t *sessionTransport) buildSSHClientConfig() (*ssh.ClientConfig, error) {
	user := strings.TrimSpace(t.cfg.SSHUser)
	if user == "" {
		return nil, errors.New("SSH 用户名不能为空")
	}

	var authMethods []ssh.AuthMethod
	switch t.cfg.SSHAuthType {
	case "private_key":
		keyPEM := strings.TrimSpace(t.cfg.SSHPrivateKey)
		if keyPEM == "" {
			return nil, errors.New("SSH 私钥不能为空")
		}
		var signer ssh.Signer
		var err error
		if t.cfg.SSHPassphrase != "" {
			signer, err = ssh.ParsePrivateKeyWithPassphrase([]byte(keyPEM), []byte(t.cfg.SSHPassphrase))
		} else {
			signer, err = ssh.ParsePrivateKey([]byte(keyPEM))
		}
		if err != nil {
			return nil, fmt.Errorf("解析 SSH 私钥失败: %w", err)
		}
		authMethods = append(authMethods, ssh.PublicKeys(signer))
	default:
		if t.cfg.SSHPassword == "" {
			return nil, errors.New("SSH 密码不能为空")
		}
		pwd := t.cfg.SSHPassword
		authMethods = append(authMethods,
			ssh.Password(pwd),
			ssh.KeyboardInteractive(func(user, instruction string, questions []string, echos []bool) ([]string, error) {
				answers := make([]string, len(questions))
				for i := range questions {
					answers[i] = pwd
				}
				return answers, nil
			}),
		)
	}

	return &ssh.ClientConfig{
		User:            user,
		Auth:            authMethods,
		HostKeyCallback: ssh.InsecureIgnoreHostKey(),
		Timeout:         10 * time.Second,
	}, nil
}

// ensureSSHClient returns a live pooled *ssh.Client, reconnecting if closed.
// Uses connectMu double-checked locking so concurrent requests share a single handshake
// without closing each other's active clients.
func (t *sessionTransport) ensureSSHClient(ctx context.Context) (*ssh.Client, error) {
	t.mu.Lock()
	existing := t.sshClient
	t.mu.Unlock()
	if existing != nil {
		return existing, nil
	}

	t.connectMu.Lock()
	defer t.connectMu.Unlock()

	t.mu.Lock()
	existing = t.sshClient
	t.mu.Unlock()
	if existing != nil {
		return existing, nil
	}

	sshCfg, err := t.buildSSHClientConfig()
	if err != nil {
		return nil, err
	}

	rawConn, cand, lat, err := t.selectAndDialTCP(ctx)
	if err != nil {
		return nil, err
	}

	// Enforce handshake deadline & ctx cancellation on rawConn (ssh.NewClientConn ignores sshCfg.Timeout).
	handshakeDeadline := time.Now().Add(15 * time.Second)
	if dl, ok := ctx.Deadline(); ok && dl.Before(handshakeDeadline) {
		handshakeDeadline = dl
	}
	_ = rawConn.SetDeadline(handshakeDeadline)
	handshakeDone := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			_ = rawConn.Close()
		case <-handshakeDone:
		}
	}()

	c, chans, reqs, err := ssh.NewClientConn(rawConn, cand.target, sshCfg)
	close(handshakeDone)
	if err != nil {
		_ = rawConn.Close()
		return nil, fmt.Errorf("SSH 握手/认证失败 (%s via %s): %w", cand.target, cand.route, err)
	}
	_ = rawConn.SetDeadline(time.Time{})
	client := ssh.NewClient(c, chans, reqs)

	kaCtx, kaCancel := context.WithCancel(context.Background())

	t.mu.Lock()
	if t.keepaliveCancel != nil {
		t.keepaliveCancel()
	}
	if t.sshClient != nil {
		_ = t.sshClient.Close()
	}
	t.sshClient = client
	t.keepaliveCancel = kaCancel
	t.mu.Unlock()

	go t.runSSHKeepalive(kaCtx, client)

	if t.logger != nil {
		t.logger.Info("docker", "SSH connected to %s via %s (%dms), socket=%s", cand.target, cand.route, lat, t.cfg.SocketPath)
	}
	return client, nil
}

func (t *sessionTransport) runSSHKeepalive(ctx context.Context, client *ssh.Client) {
	ticker := time.NewTicker(25 * time.Second)
	defer ticker.Stop()

	waitCh := make(chan error, 1)
	go func() {
		waitCh <- client.Wait()
	}()

	failures := 0
	for {
		select {
		case <-ctx.Done():
			return
		case <-waitCh:
			t.invalidateSSHClient(client)
			return
		case <-ticker.C:
			resCh := make(chan error, 1)
			go func() {
				_, _, err := client.SendRequest("keepalive@openssh.com", true, nil)
				resCh <- err
			}()
			select {
			case err := <-resCh:
				if err != nil {
					failures++
					if failures >= 2 {
						t.invalidateSSHClient(client)
						return
					}
				} else {
					failures = 0
				}
			case <-time.After(10 * time.Second):
				t.invalidateSSHClient(client)
				return
			case <-ctx.Done():
				return
			}
		}
	}
}

func (t *sessionTransport) invalidateSSHClient(bad *ssh.Client) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.sshClient == bad && bad != nil {
		if t.keepaliveCancel != nil {
			t.keepaliveCancel()
			t.keepaliveCancel = nil
		}
		_ = t.sshClient.Close()
		t.sshClient = nil
	}
}

// dialDockerRaw opens a raw net.Conn to the Docker Engine (unix socket over SSH or TCP/TLS for Remote API).
func (t *sessionTransport) dialDockerRaw(ctx context.Context) (net.Conn, error) {
	if t.cfg.Mode == "ssh_socket" {
		for attempt := 0; attempt < 2; attempt++ {
			client, err := t.ensureSSHClient(ctx)
			if err != nil {
				return nil, err
			}
			conn, dialErr := client.Dial("unix", t.cfg.SocketPath)
			if dialErr == nil {
				return conn, nil
			}
			errMsg := dialErr.Error()
			// If the server explicitly rejected unix socket forwarding or permission denied, do not silently loop.
			if strings.Contains(strings.ToLower(errMsg), "administratively prohibited") {
				return nil, fmt.Errorf("SSH 服务器拒绝 Unix Socket 转发 (%s)：请检查服务端 /etc/ssh/sshd_config 中 AllowStreamLocalForwarding 是否开启，且当前用户具有访问 docker.sock 的权限 (%v)", t.cfg.SocketPath, dialErr)
			}
			// Stale/broken SSH connection — drop and reconnect once.
			t.invalidateSSHClient(client)
			if attempt == 1 {
				return nil, fmt.Errorf("通过 SSH 连接 %s 失败: %w（请确认 Docker 已启动且用户 %s 在 docker 用户组中）", t.cfg.SocketPath, dialErr, t.cfg.SSHUser)
			}
		}
		return nil, errors.New("SSH unix socket dial exhausted retries")
	}

	// Remote API mode: dial TCP (+ optional TLS)
	rawConn, cand, _, err := t.selectAndDialTCP(ctx)
	if err != nil {
		return nil, err
	}
	if !t.cfg.UseTLS {
		return rawConn, nil
	}
	tlsConn := tls.Client(rawConn, &tls.Config{
		ServerName:         cand.host,
		InsecureSkipVerify: t.cfg.AllowInsecureTLS,
	})
	if err := tlsConn.HandshakeContext(ctx); err != nil {
		_ = rawConn.Close()
		return nil, fmt.Errorf("Docker TLS 握手失败 (%s): %w", cand.target, err)
	}
	return tlsConn, nil
}

// getHTTPClient returns a configured *http.Client talking to the Docker Engine.
func (t *sessionTransport) getHTTPClient() *http.Client {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.httpClient != nil {
		return t.httpClient
	}

	tr := &http.Transport{
		MaxIdleConns:        16,
		MaxIdleConnsPerHost: 8,
		IdleConnTimeout:     45 * time.Second,
		DisableCompression:  false,
	}

	if t.cfg.Mode == "ssh_socket" {
		tr.DialContext = func(ctx context.Context, _, _ string) (net.Conn, error) {
			return t.dialDockerRaw(ctx)
		}
	} else {
		tr.DialContext = func(ctx context.Context, _, _ string) (net.Conn, error) {
			raw, _, _, err := t.selectAndDialTCP(ctx)
			return raw, err
		}
		if t.cfg.UseTLS {
			tr.TLSClientConfig = &tls.Config{
				InsecureSkipVerify: t.cfg.AllowInsecureTLS,
			}
		}
	}

	t.httpClient = &http.Client{
		Transport: tr,
		Timeout:   35 * time.Second,
	}
	return t.httpClient
}

// baseURL returns the HTTP scheme + authority used for Docker Engine requests.
func (t *sessionTransport) baseURL() string {
	if t.cfg.Mode == "ssh_socket" {
		return "http://docker"
	}
	scheme := "http"
	if t.cfg.UseTLS {
		scheme = "https"
	}
	t.mu.Lock()
	hostPort := t.activeHost
	t.mu.Unlock()
	if hostPort == "" {
		if cands, err := t.candidates(); err == nil && len(cands) > 0 {
			hostPort = cands[0].target
		} else {
			hostPort = "127.0.0.1:2375"
		}
	}
	return fmt.Sprintf("%s://%s", scheme, hostPort)
}

func (t *sessionTransport) applyAuthHeaders(req *http.Request) {
	if t.cfg.Mode == "remote_api" && strings.TrimSpace(t.cfg.AuthHeaderName) != "" && t.cfg.AuthHeaderValue != "" {
		req.Header.Set(strings.TrimSpace(t.cfg.AuthHeaderName), t.cfg.AuthHeaderValue)
	}
}

func (t *sessionTransport) routeInfo() (route string, target string, latencyMs int64) {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.activeRoute, t.activeHost, t.latencyMs
}
