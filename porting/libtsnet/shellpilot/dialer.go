package shellpilot

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
	"me.wsen.scrcpy-tsnet/pve/applog"
	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

// HostKeyMismatchError is returned when a host's presented SSH key fingerprint
// does not match the caller's expected TOFU fingerprint.
type HostKeyMismatchError struct {
	Expected string
	Actual   string
	KeyType  string
}

func (e *HostKeyMismatchError) Error() string {
	return fmt.Sprintf("SSH 主机指纹不匹配（期望 %s，实际 %s）", e.Expected, e.Actual)
}

// tsStartupWaiter is optionally implemented by tsadapter.Controller so dialing can
// wait briefly while the shared tsnet node is actively booting or waking up.
type tsStartupWaiter interface {
	IsStarting() bool
	WaitUntilRunning(ctx context.Context) bool
}

type routeCandidate struct {
	route  string // "lan" or "tailscale"
	host   string
	port   int
	useTS  bool
	target string
}

// sshConnChain wraps the target *ssh.Client along with any parent JumpHost clients
// so closing the chain cleanly releases every hop.
type sshConnChain struct {
	client      *ssh.Client
	parents     []*ssh.Client
	usedRoute   string
	targetAddr  string
	latencyMs   int64
	fingerprint string
	keyType     string
}

func (c *sshConnChain) Close() {
	if c == nil {
		return
	}
	if c.client != nil {
		_ = c.client.Close()
		c.client = nil
	}
	for i := len(c.parents) - 1; i >= 0; i-- {
		if c.parents[i] != nil {
			_ = c.parents[i].Close()
		}
	}
	c.parents = nil
}

type pooledSSH struct {
	key      string
	chain    *sshConnChain
	lastUsed time.Time
}

// sshPool keeps idle SSH clients warm for SFTP browsing using safe checkout/checkin
// ownership so concurrent callers never close a chain that is actively in use.
type sshPool struct {
	mu    sync.Mutex
	items map[string][]*pooledSSH
}

func newSSHPool() *sshPool {
	return &sshPool{items: make(map[string][]*pooledSSH)}
}

func (p *sshPool) pruneLocked(now time.Time) {
	for k, list := range p.items {
		kept := list[:0]
		for _, item := range list {
			if now.Sub(item.lastUsed) > 90*time.Second {
				item.chain.Close()
			} else {
				kept = append(kept, item)
			}
		}
		if len(kept) == 0 {
			delete(p.items, k)
		} else {
			p.items[k] = kept
		}
	}
}

func (p *sshPool) checkout(key string) *sshConnChain {
	p.mu.Lock()
	defer p.mu.Unlock()
	now := time.Now()
	p.pruneLocked(now)
	list := p.items[key]
	if len(list) == 0 {
		return nil
	}
	item := list[len(list)-1]
	if len(list) == 1 {
		delete(p.items, key)
	} else {
		p.items[key] = list[:len(list)-1]
	}
	return item.chain
}

func (p *sshPool) checkin(key string, chain *sshConnChain) {
	if chain == nil {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	now := time.Now()
	p.pruneLocked(now)
	list := p.items[key]
	if len(list) >= 3 {
		chain.Close()
		return
	}
	p.items[key] = append(list, &pooledSSH{key: key, chain: chain, lastUsed: now})
}

func (p *sshPool) get(key string) *sshConnChain {
	return p.checkout(key)
}

func (p *sshPool) put(key string, chain *sshConnChain) {
	p.checkin(key, chain)
}

func (p *sshPool) evict(key string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if list, ok := p.items[key]; ok {
		for _, item := range list {
			item.chain.Close()
		}
		delete(p.items, key)
	}
}

func (p *sshPool) closeAll() {
	p.mu.Lock()
	defer p.mu.Unlock()
	for k, list := range p.items {
		for _, item := range list {
			item.chain.Close()
		}
		delete(p.items, k)
	}
}

func hostPoolKey(cfg HostConfig) string {
	cfg.normalize()
	jumpKey := ""
	if cfg.JumpHost != nil {
		jumpKey = hostPoolKey(*cfg.JumpHost)
	}
	credHash := sha256.Sum256([]byte(cfg.Password + "\x00" + cfg.PrivateKey + "\x00" + cfg.Passphrase + "\x00" + cfg.ExpectedFingerprint))
	return fmt.Sprintf("%s|%s|%s|%s|%d|%s|%s|%s|%s",
		cfg.ID, cfg.RouteMode, cfg.LANHost, cfg.TailscaleHost, cfg.Port, cfg.Username, cfg.AuthType, hex.EncodeToString(credHash[:8]), jumpKey)
}

func splitHostOptionalPort(raw string, defaultPort int) (string, int) {
	s := strings.TrimSpace(raw)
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

func resolveCandidates(cfg HostConfig, dialer tsadapter.Dialer) ([]routeCandidate, error) {
	cfg.normalize()
	lan, lanPort := splitHostOptionalPort(cfg.LANHost, cfg.Port)
	ts, tsPort := splitHostOptionalPort(cfg.TailscaleHost, cfg.Port)

	var list []routeCandidate
	switch strings.ToLower(cfg.RouteMode) {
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
	default: // auto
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
		} else if lan != "" && dialer != nil {
			canWait := false
			if w, ok := dialer.(tsStartupWaiter); ok && w.IsStarting() {
				canWait = true
			}
			if dialer.IsRunning() || canWait {
				list = append(list, routeCandidate{
					route:  "tailscale",
					host:   lan,
					port:   lanPort,
					useTS:  true,
					target: net.JoinHostPort(lan, strconv.Itoa(lanPort)),
				})
			}
		}
	}

	if len(list) == 0 {
		return nil, errors.New("请至少填写内网地址或 Tailscale 地址")
	}
	return list, nil
}

func dialDirectOrTS(ctx context.Context, cfg HostConfig, dialer tsadapter.Dialer) (net.Conn, routeCandidate, int64, error) {
	cands, err := resolveCandidates(cfg, dialer)
	if err != nil {
		return nil, routeCandidate{}, 0, err
	}

	var errs []string
	for _, cand := range cands {
		timeout := 4 * time.Second
		if cand.useTS {
			timeout = 10 * time.Second
		}
		attemptCtx, cancel := context.WithTimeout(ctx, timeout)
		start := time.Now()
		var conn net.Conn
		var dialErr error
		if cand.useTS {
			tsReady := dialer != nil && dialer.IsRunning()
			if !tsReady && dialer != nil {
				if waiter, ok := dialer.(tsStartupWaiter); ok && waiter.IsStarting() {
					waitCtx, waitCancel := context.WithTimeout(ctx, 8*time.Second)
					tsReady = waiter.WaitUntilRunning(waitCtx)
					waitCancel()
				}
			}
			if tsReady {
				conn, dialErr = dialer.DialContext(attemptCtx, "tcp", cand.target)
			} else {
				// Fallback: if the user is on LAN or using system Tailscale VPN while
				// OmniDesk's embedded tsnet node is offline, try a quick direct TCP dial first.
				fbCtx, fbCancel := context.WithTimeout(ctx, 2500*time.Millisecond)
				d := &net.Dialer{Timeout: 2500 * time.Millisecond, KeepAlive: 20 * time.Second}
				conn, dialErr = d.DialContext(fbCtx, "tcp", cand.target)
				fbCancel()
				if dialErr == nil {
					cand.route = "lan"
					cand.useTS = false
				} else {
					dialErr = errors.New("Tailscale 共享节点未连接")
				}
			}
		} else {
			d := &net.Dialer{Timeout: timeout, KeepAlive: 20 * time.Second}
			conn, dialErr = d.DialContext(attemptCtx, "tcp", cand.target)
		}
		cancel()

		if dialErr == nil {
			lat := time.Since(start).Milliseconds()
			if lat < 1 {
				lat = 1
			}
			return conn, cand, lat, nil
		}
		errs = append(errs, fmt.Sprintf("%s(%s): %v", cand.route, cand.target, dialErr))
	}
	return nil, routeCandidate{}, 0, fmt.Errorf("无法连接到 %s [%s]", cfg.Name, strings.Join(errs, "; "))
}

func buildSSHClientConfig(cfg HostConfig, checkTOFU bool, capturedFP *string, capturedKeyType *string) (*ssh.ClientConfig, error) {
	cfg.normalize()

	var authMethods []ssh.AuthMethod
	if cfg.AuthType == "private_key" && strings.TrimSpace(cfg.PrivateKey) != "" {
		var signer ssh.Signer
		var err error
		if cfg.Passphrase != "" {
			signer, err = ssh.ParsePrivateKeyWithPassphrase([]byte(cfg.PrivateKey), []byte(cfg.Passphrase))
		} else {
			signer, err = ssh.ParsePrivateKey([]byte(cfg.PrivateKey))
		}
		if err != nil {
			return nil, fmt.Errorf("解析 SSH 私钥失败: %w", err)
		}
		authMethods = append(authMethods, ssh.PublicKeys(signer))
	}
	if cfg.Password != "" {
		pwd := cfg.Password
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
	if len(authMethods) == 0 {
		return nil, errors.New("未配置 SSH 密码或私钥")
	}

	hostKeyCB := func(hostname string, remote net.Addr, key ssh.PublicKey) error {
		fp := ssh.FingerprintSHA256(key)
		kt := key.Type()
		if capturedFP != nil {
			*capturedFP = fp
		}
		if capturedKeyType != nil {
			*capturedKeyType = kt
		}
		if checkTOFU && cfg.ExpectedFingerprint != "" && !cfg.TrustChangedHostKey && cfg.ExpectedFingerprint != fp {
			return &HostKeyMismatchError{
				Expected: cfg.ExpectedFingerprint,
				Actual:   fp,
				KeyType:  kt,
			}
		}
		return nil
	}

	return &ssh.ClientConfig{
		User:            cfg.Username,
		Auth:            authMethods,
		HostKeyCallback: hostKeyCB,
		Timeout:         12 * time.Second,
	}, nil
}

// dialSSHChain establishes an SSH connection (recursively dialing JumpHost if configured).
func dialSSHChain(ctx context.Context, cfg HostConfig, dialer tsadapter.Dialer, logger *applog.Logger, checkTOFU bool, depth int) (*sshConnChain, error) {
	if depth > 3 {
		return nil, errors.New("跳板机层级超过上限（最多 3 跳），请检查是否存在循环引用")
	}
	cfg.normalize()

	var capturedFP, capturedKeyType string
	sshCfg, err := buildSSHClientConfig(cfg, checkTOFU, &capturedFP, &capturedKeyType)
	if err != nil {
		return nil, err
	}

	var rawConn net.Conn
	var usedRoute, targetAddr string
	var latencyMs int64
	var parents []*ssh.Client

	if cfg.JumpHost != nil {
		jumpChain, jumpErr := dialSSHChain(ctx, *cfg.JumpHost, dialer, logger, false, depth+1)
		if jumpErr != nil {
			return nil, fmt.Errorf("跳板机 (%s) 连接失败: %w", cfg.JumpHost.Name, jumpErr)
		}
		parents = append(parents, jumpChain.parents...)
		parents = append(parents, jumpChain.client)

		cands, candErr := resolveCandidates(cfg, nil)
		if candErr != nil {
			for _, p := range parents {
				_ = p.Close()
			}
			return nil, candErr
		}
		targetAddr = cands[0].target
		start := time.Now()
		type jumpDialResult struct {
			conn net.Conn
			err  error
		}
		jCh := make(chan jumpDialResult, 1)
		go func() {
			jc, jErr := jumpChain.client.Dial("tcp", targetAddr)
			jCh <- jumpDialResult{conn: jc, err: jErr}
		}()

		dialTimeout := 15 * time.Second
		if dl, ok := ctx.Deadline(); ok {
			if rem := time.Until(dl); rem > 0 && rem < dialTimeout {
				dialTimeout = rem
			}
		}
		timer := time.NewTimer(dialTimeout)
		var c net.Conn
		var dialErr error
		select {
		case res := <-jCh:
			timer.Stop()
			c, dialErr = res.conn, res.err
		case <-timer.C:
			dialErr = fmt.Errorf("通过跳板机连接 %s 超时 (%v)", targetAddr, dialTimeout)
			go func() {
				if late := <-jCh; late.conn != nil {
					_ = late.conn.Close()
				}
			}()
		case <-ctx.Done():
			timer.Stop()
			dialErr = ctx.Err()
			go func() {
				if late := <-jCh; late.conn != nil {
					_ = late.conn.Close()
				}
			}()
		}
		if dialErr != nil {
			for _, p := range parents {
				_ = p.Close()
			}
			return nil, fmt.Errorf("通过跳板机连接 %s 失败: %w", targetAddr, dialErr)
		}
		rawConn = c
		usedRoute = "jump:" + jumpChain.usedRoute
		latencyMs = time.Since(start).Milliseconds()
		if latencyMs < 1 {
			latencyMs = 1
		}
	} else {
		c, cand, lat, dialErr := dialDirectOrTS(ctx, cfg, dialer)
		if dialErr != nil {
			return nil, dialErr
		}
		rawConn = c
		usedRoute = cand.route
		targetAddr = cand.target
		latencyMs = lat
	}

	clientConn, chans, reqs, err := ssh.NewClientConn(rawConn, targetAddr, sshCfg)
	if err != nil {
		_ = rawConn.Close()
		for i := len(parents) - 1; i >= 0; i-- {
			_ = parents[i].Close()
		}
		var mismatch *HostKeyMismatchError
		if errors.As(err, &mismatch) {
			return nil, mismatch
		}
		return nil, fmt.Errorf("SSH 认证/握手失败 (%s): %w", targetAddr, err)
	}

	client := ssh.NewClient(clientConn, chans, reqs)
	if logger != nil {
		logger.Info("shell", "SSH connected to %s (%s) via %s (%dms)", cfg.Name, targetAddr, usedRoute, latencyMs)
	}
	return &sshConnChain{
		client:      client,
		parents:     parents,
		usedRoute:   usedRoute,
		targetAddr:  targetAddr,
		latencyMs:   latencyMs,
		fingerprint: capturedFP,
		keyType:     capturedKeyType,
	}, nil
}
