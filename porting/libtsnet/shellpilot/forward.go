package shellpilot

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"me.wsen.scrcpy-tsnet/pve/applog"
	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

type activeForward struct {
	id         string
	name       string
	hostID     string
	hostName   string
	listenAddr string
	localPort  int
	remoteAddr string
	usedRoute  string
	startedAt  time.Time

	listener net.Listener
	chain    *sshConnChain
	cancel   context.CancelFunc

	activeConns atomic.Int64
	totalConns  atomic.Int64
	bytesSent   atomic.Int64
	bytesRecv   atomic.Int64

	errMu   sync.Mutex
	lastErr string
}

func (f *activeForward) setErr(err error) {
	if err == nil {
		return
	}
	f.errMu.Lock()
	f.lastErr = err.Error()
	f.errMu.Unlock()
}

func (f *activeForward) status() ForwardRuleStatus {
	f.errMu.Lock()
	le := f.lastErr
	f.errMu.Unlock()
	return ForwardRuleStatus{
		ID:          f.id,
		Name:        f.name,
		HostID:      f.hostID,
		HostName:    f.hostName,
		ListenAddr:  f.listenAddr,
		LocalPort:   f.localPort,
		RemoteAddr:  f.remoteAddr,
		UsedRoute:   f.usedRoute,
		ActiveConns: f.activeConns.Load(),
		TotalConns:  f.totalConns.Load(),
		BytesSent:   f.bytesSent.Load(),
		BytesRecv:   f.bytesRecv.Load(),
		StartedAt:   f.startedAt,
		LastError:   le,
	}
}

func (f *activeForward) stop() {
	if f.cancel != nil {
		f.cancel()
	}
	if f.listener != nil {
		_ = f.listener.Close()
	}
	if f.chain != nil {
		f.chain.Close()
	}
}

type forwardManager struct {
	mu       sync.Mutex
	forwards map[string]*activeForward
	dialer   tsadapter.Dialer
	logger   *applog.Logger
}

func newForwardManager(dialer tsadapter.Dialer, logger *applog.Logger) *forwardManager {
	return &forwardManager{
		forwards: make(map[string]*activeForward),
		dialer:   dialer,
		logger:   logger,
	}
}

func (fm *forwardManager) Start(ctx context.Context, cfg ForwardRuleConfig) (ForwardRuleStatus, error) {
	id := strings.TrimSpace(cfg.ID)
	if id == "" {
		return ForwardRuleStatus{}, errors.New("转发规则 ID 不能为空")
	}
	remoteHost := strings.TrimSpace(cfg.RemoteHost)
	if remoteHost == "" {
		remoteHost = "127.0.0.1"
	}
	if cfg.RemotePort <= 0 || cfg.RemotePort > 65535 {
		return ForwardRuleStatus{}, errors.New("远端端口必须在 1-65535 之间")
	}
	if cfg.LocalPort < 0 || cfg.LocalPort > 65535 {
		return ForwardRuleStatus{}, errors.New("本地端口必须在 0-65535 之间")
	}

	// Stop existing rule with same ID first so re-starting cleanly rebinds.
	fm.Stop(id)

	chain, err := dialSSHChain(ctx, cfg.Host, fm.dialer, fm.logger, false, 0)
	if err != nil {
		return ForwardRuleStatus{}, err
	}

	ln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", cfg.LocalPort))
	if err != nil {
		chain.Close()
		return ForwardRuleStatus{}, fmt.Errorf("监听本地端口 127.0.0.1:%d 失败: %w", cfg.LocalPort, err)
	}
	actualPort := ln.Addr().(*net.TCPAddr).Port
	remoteAddr := net.JoinHostPort(remoteHost, strconv.Itoa(cfg.RemotePort))

	runCtx, cancel := context.WithCancel(context.Background())
	af := &activeForward{
		id:         id,
		name:       cfg.Name,
		hostID:     cfg.Host.ID,
		hostName:   cfg.Host.Name,
		listenAddr: fmt.Sprintf("127.0.0.1:%d", actualPort),
		localPort:  actualPort,
		remoteAddr: remoteAddr,
		usedRoute:  chain.usedRoute,
		startedAt:  time.Now(),
		listener:   ln,
		chain:      chain,
		cancel:     cancel,
	}

	fm.mu.Lock()
	fm.forwards[id] = af
	fm.mu.Unlock()

	go fm.acceptLoop(runCtx, af)
	go fm.monitorForwardSSH(runCtx, af)

	if fm.logger != nil {
		fm.logger.Info("shell", "started SSH local forward %s: %s -> %s via %s", cfg.Name, af.listenAddr, remoteAddr, cfg.Host.Name)
	}
	return af.status(), nil
}

// monitorForwardSSH watches SSH connection liveness and tears down zombie listeners
// if the underlying SSH transport drops (e.g. after NAT timeout or iOS backgrounding).
func (fm *forwardManager) monitorForwardSSH(ctx context.Context, af *activeForward) {
	waitCh := make(chan error, 1)
	go func() {
		waitCh <- af.chain.client.Wait()
	}()

	ticker := time.NewTicker(25 * time.Second)
	defer ticker.Stop()

	failures := 0
	for {
		select {
		case <-ctx.Done():
			return
		case err := <-waitCh:
			if err != nil {
				af.setErr(err)
			}
			fm.stopIfSame(af)
			return
		case <-ticker.C:
			kaCh := make(chan error, 1)
			go func() {
				_, _, err := af.chain.client.SendRequest("keepalive@openssh.com", true, nil)
				kaCh <- err
			}()
			select {
			case err := <-kaCh:
				if err != nil {
					failures++
					if failures >= 2 {
						af.setErr(err)
						fm.stopIfSame(af)
						return
					}
				} else {
					failures = 0
				}
			case <-time.After(10 * time.Second):
				af.setErr(errors.New("SSH 转发心跳超时"))
				fm.stopIfSame(af)
				return
			case <-ctx.Done():
				return
			}
		}
	}
}

func (fm *forwardManager) stopIfSame(af *activeForward) {
	fm.mu.Lock()
	cur, ok := fm.forwards[af.id]
	if ok && cur == af {
		delete(fm.forwards, af.id)
	} else {
		ok = false
	}
	fm.mu.Unlock()
	if ok {
		af.cancel()
		_ = af.listener.Close()
		af.chain.Close()
	}
}

func (fm *forwardManager) acceptLoop(ctx context.Context, af *activeForward) {
	for {
		localConn, err := af.listener.Accept()
		if err != nil {
			select {
			case <-ctx.Done():
				return
			default:
				af.setErr(err)
				return
			}
		}

		af.totalConns.Add(1)
		af.activeConns.Add(1)

		go func(lc net.Conn) {
			defer func() {
				_ = lc.Close()
				af.activeConns.Add(-1)
			}()

			rc, dialErr := af.chain.client.Dial("tcp", af.remoteAddr)
			if dialErr != nil {
				af.setErr(dialErr)
				return
			}
			defer rc.Close()

			var wg sync.WaitGroup
			wg.Add(2)
			go func() {
				defer wg.Done()
				n, _ := io.Copy(rc, lc)
				af.bytesSent.Add(n)
				if cw, ok := rc.(interface{ CloseWrite() error }); ok {
					_ = cw.CloseWrite()
				}
			}()
			go func() {
				defer wg.Done()
				n, _ := io.Copy(lc, rc)
				af.bytesRecv.Add(n)
				if cw, ok := lc.(interface{ CloseWrite() error }); ok {
					_ = cw.CloseWrite()
				}
			}()
			wg.Wait()
		}(localConn)
	}
}

func (fm *forwardManager) Stop(id string) bool {
	fm.mu.Lock()
	af, ok := fm.forwards[id]
	if ok {
		delete(fm.forwards, id)
	}
	fm.mu.Unlock()
	if ok {
		af.stop()
		if fm.logger != nil {
			fm.logger.Info("shell", "stopped SSH local forward %s (%s)", af.name, af.listenAddr)
		}
	}
	return ok
}

func (fm *forwardManager) List() []ForwardRuleStatus {
	fm.mu.Lock()
	list := make([]ForwardRuleStatus, 0, len(fm.forwards))
	for _, af := range fm.forwards {
		list = append(list, af.status())
	}
	fm.mu.Unlock()
	sort.Slice(list, func(i, j int) bool { return list[i].StartedAt.Before(list[j].StartedAt) })
	return list
}

func (fm *forwardManager) StopAll() {
	fm.mu.Lock()
	all := make([]*activeForward, 0, len(fm.forwards))
	for id, af := range fm.forwards {
		all = append(all, af)
		delete(fm.forwards, id)
	}
	fm.mu.Unlock()
	for _, af := range all {
		af.stop()
	}
}
