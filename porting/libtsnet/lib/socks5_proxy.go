package libtsnet_forwarder

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"strconv"
	"time"
)

const (
	socks5Version        = 0x05
	socks5AuthNone       = 0x00
	socks5AuthNoAccept   = 0xFF
	socks5CmdConnect     = 0x01
	socks5AtypIPv4       = 0x01
	socks5AtypDomain     = 0x03
	socks5AtypIPv6       = 0x04
	socks5RepSucceeded   = 0x00
	socks5RepGenFailure  = 0x01
	socks5RepUnreachable = 0x04
	socks5RepRefused     = 0x05
	socks5RepCmdNotSupp  = 0x07
	socks5RepAtypNotSupp = 0x08
)

type socks5DialFunc func(ctx context.Context, network, address string) (net.Conn, error)

// TsnetStartSocks5Proxy starts (or reuses) a loopback-only SOCKS5 proxy whose outbound
// connections dial through the active tsnet.Server (supporting Tailscale IPs, MagicDNS,
// and advertised LAN subnet routes via RouteAll=true). Returns the bound 127.0.0.1 port.
func (f *TSNetForwarder) TsnetStartSocks5Proxy() (int, error) {
	f.socks5Mu.Lock()
	if f.socks5Listener != nil && f.socks5Port > 0 {
		port := f.socks5Port
		f.socks5Mu.Unlock()
		return port, nil
	}
	f.socks5Mu.Unlock()

	// Ensure tsnet.Server is running before exposing the proxy listener
	f.connectMu.Lock()
	err := f.startServerLocked()
	f.connectMu.Unlock()
	if err != nil {
		return 0, fmt.Errorf("failed to start tsnet server for SOCKS5 proxy: %w", err)
	}

	return f.startSocks5WithDialer(f.dialViaTsnet)
}

func (f *TSNetForwarder) startSocks5WithDialer(dialFn socks5DialFunc) (int, error) {
	f.socks5Mu.Lock()
	defer f.socks5Mu.Unlock()

	if f.socks5Listener != nil && f.socks5Port > 0 {
		return f.socks5Port, nil
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return 0, fmt.Errorf("failed to bind loopback SOCKS5 proxy: %w", err)
	}

	tcpAddr, ok := ln.Addr().(*net.TCPAddr)
	if !ok || tcpAddr.Port <= 0 {
		_ = ln.Close()
		return 0, errors.New("unexpected SOCKS5 listener address")
	}

	ctx, cancel := context.WithCancel(context.Background())
	f.socks5Listener = ln
	f.socks5Port = tcpAddr.Port
	f.socks5Cancel = cancel

	log.Printf("[SOCKS5] Started loopback Tailscale proxy on 127.0.0.1:%d", tcpAddr.Port)

	go f.serveSocks5(ctx, ln, dialFn)
	return tcpAddr.Port, nil
}

// TsnetStopSocks5Proxy shuts down the loopback SOCKS5 proxy listener and active tunnels.
func (f *TSNetForwarder) TsnetStopSocks5Proxy() {
	f.socks5Mu.Lock()
	ln := f.socks5Listener
	cancel := f.socks5Cancel
	port := f.socks5Port
	f.socks5Listener = nil
	f.socks5Cancel = nil
	f.socks5Port = 0
	f.socks5Mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if ln != nil {
		_ = ln.Close()
		log.Printf("[SOCKS5] Stopped loopback Tailscale proxy on 127.0.0.1:%d", port)
	}
}

// TsnetGetSocks5ProxyPort returns the active loopback SOCKS5 proxy port, or 0 if stopped.
func (f *TSNetForwarder) TsnetGetSocks5ProxyPort() int {
	f.socks5Mu.Lock()
	defer f.socks5Mu.Unlock()
	if f.socks5Listener == nil {
		return 0
	}
	return f.socks5Port
}

func (f *TSNetForwarder) dialViaTsnet(ctx context.Context, network, address string) (net.Conn, error) {
	f.mutex.RLock()
	srv := f.server
	f.mutex.RUnlock()
	if srv == nil && f.IsStarting() {
		waitCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
		_ = f.WaitUntilRunning(waitCtx)
		cancel()
		f.mutex.RLock()
		srv = f.server
		f.mutex.RUnlock()
	}
	if srv == nil {
		return nil, errors.New("tsnet server is not running")
	}
	return srv.Dial(ctx, network, address)
}

func (f *TSNetForwarder) serveSocks5(ctx context.Context, ln net.Listener, dialFn socks5DialFunc) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			select {
			case <-ctx.Done():
				return
			default:
				if errors.Is(err, net.ErrClosed) {
					return
				}
				log.Printf("[SOCKS5] Accept error: %v", err)
				return
			}
		}
		go handleSocks5Conn(ctx, conn, dialFn)
	}
}

func handleSocks5Conn(ctx context.Context, clientConn net.Conn, dialFn socks5DialFunc) {
	defer clientConn.Close()

	// Handshake deadline so malformed or stalled clients cannot linger
	_ = clientConn.SetDeadline(time.Now().Add(15 * time.Second))

	// 1. Greeting: VER | NMETHODS | METHODS...
	var hdr [2]byte
	if _, err := io.ReadFull(clientConn, hdr[:]); err != nil {
		return
	}
	if hdr[0] != socks5Version {
		return
	}
	nMethods := int(hdr[1])
	if nMethods <= 0 {
		_, _ = clientConn.Write([]byte{socks5Version, socks5AuthNoAccept})
		return
	}
	methods := make([]byte, nMethods)
	if _, err := io.ReadFull(clientConn, methods); err != nil {
		return
	}
	supportsNoAuth := false
	for _, m := range methods {
		if m == socks5AuthNone {
			supportsNoAuth = true
			break
		}
	}
	if !supportsNoAuth {
		_, _ = clientConn.Write([]byte{socks5Version, socks5AuthNoAccept})
		return
	}
	if _, err := clientConn.Write([]byte{socks5Version, socks5AuthNone}); err != nil {
		return
	}

	// 2. Request: VER | CMD | RSV | ATYP | DST.ADDR | DST.PORT
	var req [4]byte
	if _, err := io.ReadFull(clientConn, req[:]); err != nil {
		return
	}
	if req[0] != socks5Version {
		return
	}
	if req[1] != socks5CmdConnect {
		writeSocks5Reply(clientConn, socks5RepCmdNotSupp)
		return
	}

	var host string
	switch req[3] {
	case socks5AtypIPv4:
		var addr [4]byte
		if _, err := io.ReadFull(clientConn, addr[:]); err != nil {
			return
		}
		host = net.IP(addr[:]).String()
	case socks5AtypDomain:
		var lenBuf [1]byte
		if _, err := io.ReadFull(clientConn, lenBuf[:]); err != nil {
			return
		}
		domainLen := int(lenBuf[0])
		if domainLen == 0 {
			writeSocks5Reply(clientConn, socks5RepGenFailure)
			return
		}
		domainBuf := make([]byte, domainLen)
		if _, err := io.ReadFull(clientConn, domainBuf); err != nil {
			return
		}
		host = string(domainBuf)
	case socks5AtypIPv6:
		var addr [16]byte
		if _, err := io.ReadFull(clientConn, addr[:]); err != nil {
			return
		}
		host = net.IP(addr[:]).String()
	default:
		writeSocks5Reply(clientConn, socks5RepAtypNotSupp)
		return
	}

	var portBuf [2]byte
	if _, err := io.ReadFull(clientConn, portBuf[:]); err != nil {
		return
	}
	port := int(binary.BigEndian.Uint16(portBuf[:]))
	targetAddr := net.JoinHostPort(host, strconv.Itoa(port))

	// 3. Dial target via tsnet (or injected test dialer)
	dialCtx, dialCancel := context.WithTimeout(ctx, 15*time.Second)
	remoteConn, err := dialFn(dialCtx, "tcp", targetAddr)
	dialCancel()
	if err != nil {
		log.Printf("[SOCKS5] Dial %s failed: %v", targetAddr, err)
		writeSocks5Reply(clientConn, socks5RepUnreachable)
		return
	}
	defer remoteConn.Close()

	// Clear handshake deadline for full-duplex streaming (HTTP/HTTPS/WebSocket)
	_ = clientConn.SetDeadline(time.Time{})

	if err := writeSocks5Reply(clientConn, socks5RepSucceeded); err != nil {
		return
	}

	// 4. Bidirectional relay; also abort cleanly when proxy context is cancelled
	done := make(chan struct{}, 2)
	go func() {
		_, _ = io.Copy(remoteConn, clientConn)
		done <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(clientConn, remoteConn)
		done <- struct{}{}
	}()

	select {
	case <-done:
	case <-ctx.Done():
	}
}

func writeSocks5Reply(w io.Writer, rep byte) error {
	// VER=5, REP, RSV=0, ATYP=IPv4, BND.ADDR=0.0.0.0, BND.PORT=0
	reply := [10]byte{socks5Version, rep, 0x00, socks5AtypIPv4, 0, 0, 0, 0, 0, 0}
	_, err := w.Write(reply[:])
	return err
}
