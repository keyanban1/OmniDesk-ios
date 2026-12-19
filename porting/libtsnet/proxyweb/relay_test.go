package proxyweb

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"sync/atomic"
	"testing"
	"time"
)

type mockTSDialer struct {
	running  atomic.Bool
	dialHits atomic.Int32
}

func (m *mockTSDialer) IsRunning() bool {
	return m.running.Load()
}

func (m *mockTSDialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	m.dialHits.Add(1)
	if !m.running.Load() {
		return nil, errors.New("mock tsnet offline")
	}
	d := &net.Dialer{}
	return d.DialContext(ctx, network, address)
}

func startMockTargetHTTPServer(t *testing.T, body string) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, body)
	}))
	t.Cleanup(srv.Close)
	return srv
}

func startMockSOCKS5Server(t *testing.T, expectUser, expectPass string) (string, int) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen mock socks5: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go serveMockSOCKS5Conn(c, expectUser, expectPass)
		}
	}()

	tcpAddr := ln.Addr().(*net.TCPAddr)
	return "127.0.0.1", tcpAddr.Port
}

func serveMockSOCKS5Conn(c net.Conn, expectUser, expectPass string) {
	defer c.Close()
	var hdr [2]byte
	if _, err := io.ReadFull(c, hdr[:]); err != nil {
		return
	}
	methods := make([]byte, int(hdr[1]))
	if _, err := io.ReadFull(c, methods); err != nil {
		return
	}

	if expectUser != "" || expectPass != "" {
		_, _ = c.Write([]byte{socks5Version, socks5AuthUserPass})
		var uHdr [2]byte
		if _, err := io.ReadFull(c, uHdr[:]); err != nil {
			return
		}
		u := make([]byte, int(uHdr[1]))
		if _, err := io.ReadFull(c, u); err != nil {
			return
		}
		var pLen [1]byte
		if _, err := io.ReadFull(c, pLen[:]); err != nil {
			return
		}
		p := make([]byte, int(pLen[0]))
		if _, err := io.ReadFull(c, p); err != nil {
			return
		}
		if string(u) != expectUser || string(p) != expectPass {
			_, _ = c.Write([]byte{0x01, 0x01})
			return
		}
		_, _ = c.Write([]byte{0x01, 0x00})
	} else {
		_, _ = c.Write([]byte{socks5Version, socks5AuthNone})
	}

	var req [4]byte
	if _, err := io.ReadFull(c, req[:]); err != nil {
		return
	}
	host, err := readSOCKS5Address(c, req[3])
	if err != nil {
		return
	}
	var portBuf [2]byte
	if _, err := io.ReadFull(c, portBuf[:]); err != nil {
		return
	}
	port := int(binary.BigEndian.Uint16(portBuf[:]))
	remote, err := net.DialTimeout("tcp", net.JoinHostPort(host, strconv.Itoa(port)), 5*time.Second)
	if err != nil {
		_ = writeSOCKS5Reply(c, socks5RepUnreach)
		return
	}
	defer remote.Close()
	_ = writeSOCKS5Reply(c, socks5RepSucceeded)

	done := make(chan struct{}, 2)
	go func() { _, _ = io.Copy(remote, c); done <- struct{}{} }()
	go func() { _, _ = io.Copy(c, remote); done <- struct{}{} }()
	<-done
}

func startMockHTTPConnectProxy(t *testing.T, expectUser, expectPass string, useTLS bool) (string, int) {
	t.Helper()
	var ln net.Listener
	var err error
	if useTLS {
		// Reuse httptest's self-signed TLS cert
		ts := httptest.NewTLSServer(nil)
		cert := ts.Certificate()
		_ = cert
		tlsCfg := ts.TLS.Clone()
		ts.Close()
		ln, err = tls.Listen("tcp", "127.0.0.1:0", tlsCfg)
	} else {
		ln, err = net.Listen("tcp", "127.0.0.1:0")
	}
	if err != nil {
		t.Fatalf("listen mock http proxy: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go serveMockHTTPConnectConn(c, expectUser, expectPass)
		}
	}()

	tcpAddr := ln.Addr().(*net.TCPAddr)
	return "127.0.0.1", tcpAddr.Port
}

func serveMockHTTPConnectConn(c net.Conn, expectUser, expectPass string) {
	defer c.Close()
	br := bufio.NewReader(c)
	req, err := http.ReadRequest(br)
	if err != nil || req.Method != http.MethodConnect {
		return
	}

	if expectUser != "" || expectPass != "" {
		want := "Basic " + base64.StdEncoding.EncodeToString([]byte(expectUser+":"+expectPass))
		if req.Header.Get("Proxy-Authorization") != want {
			_, _ = io.WriteString(c, "HTTP/1.1 407 Proxy Authentication Required\r\n\r\n")
			return
		}
	}

	remote, err := net.DialTimeout("tcp", req.Host, 5*time.Second)
	if err != nil {
		_, _ = io.WriteString(c, "HTTP/1.1 502 Bad Gateway\r\n\r\n")
		return
	}
	defer remote.Close()

	_, _ = io.WriteString(c, "HTTP/1.1 200 Connection Established\r\n\r\n")

	done := make(chan struct{}, 2)
	go func() {
		if br.Buffered() > 0 {
			_, _ = io.CopyN(remote, br, int64(br.Buffered()))
		}
		_, _ = io.Copy(remote, c)
		done <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(c, remote)
		done <- struct{}{}
	}()
	<-done
}

func fetchViaLoopbackRelay(t *testing.T, localPort int, targetURL string) string {
	t.Helper()
	proxyURL, _ := url.Parse(fmt.Sprintf("socks5://127.0.0.1:%d", localPort))
	client := &http.Client{
		Timeout: 5 * time.Second,
		Transport: &http.Transport{
			Proxy: http.ProxyURL(proxyURL),
		},
	}
	resp, err := client.Get(targetURL)
	if err != nil {
		t.Fatalf("GET %s via relay %d: %v", targetURL, localPort, err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	return string(raw)
}

func TestRelaySOCKS5AuthAndHTTPConnectAndHTTPSConnect(t *testing.T) {
	target := startMockTargetHTTPServer(t, "hello-from-upstream")
	ts := &mockTSDialer{}
	ts.running.Store(true)

	relay := NewRelay(ts, nil)
	defer relay.Stop()

	// 1. Upstream SOCKS5 with username/password auth
	sHost, sPort := startMockSOCKS5Server(t, "alice", "s3cr3t")
	st, err := relay.Configure(RelayConfig{
		Mode:      ModeSOCKS5,
		Transport: TransportDirect,
		Host:      sHost,
		Port:      sPort,
		Username:  "alice",
		Password:  "s3cr3t",
	})
	if err != nil || !st.Listening || st.LocalPort == 0 {
		t.Fatalf("configure socks5 relay failed: st=%+v err=%v", st, err)
	}
	if got := fetchViaLoopbackRelay(t, st.LocalPort, target.URL); got != "hello-from-upstream" {
		t.Fatalf("unexpected socks5 body: %q", got)
	}

	// Verify TestUpstream rejects bad password and accepts right password
	badRes := relay.TestUpstream(context.Background(), RelayConfig{
		Mode:      ModeSOCKS5,
		Transport: TransportDirect,
		Host:      sHost,
		Port:      sPort,
		Username:  "alice",
		Password:  "wrong",
	})
	if badRes.Reachable {
		t.Fatalf("expected bad password TestUpstream to fail")
	}
	okRes := relay.TestUpstream(context.Background(), RelayConfig{
		Mode:      ModeSOCKS5,
		Transport: TransportDirect,
		Host:      sHost,
		Port:      sPort,
		Username:  "alice",
		Password:  "s3cr3t",
	})
	if !okRes.Reachable || okRes.UsedRoute != "direct" {
		t.Fatalf("expected ok socks5 TestUpstream, got %+v", okRes)
	}

	// 2. Upstream HTTP CONNECT with Basic Auth
	hHost, hPort := startMockHTTPConnectProxy(t, "bob", "hunter2", false)
	st, err = relay.Configure(RelayConfig{
		Mode:      ModeHTTP,
		Transport: TransportDirect,
		Host:      hHost,
		Port:      hPort,
		Username:  "bob",
		Password:  "hunter2",
	})
	if err != nil {
		t.Fatalf("configure http relay: %v", err)
	}
	if got := fetchViaLoopbackRelay(t, st.LocalPort, target.URL); got != "hello-from-upstream" {
		t.Fatalf("unexpected http proxy body: %q", got)
	}

	// 3. Upstream HTTPS CONNECT (self-signed cert) with AllowInsecureTLS
	hsHost, hsPort := startMockHTTPConnectProxy(t, "carol", "pass99", true)
	st, err = relay.Configure(RelayConfig{
		Mode:             ModeHTTPS,
		Transport:        TransportDirect,
		Host:             hsHost,
		Port:             hsPort,
		Username:         "carol",
		Password:         "pass99",
		AllowInsecureTLS: true,
	})
	if err != nil {
		t.Fatalf("configure https relay: %v", err)
	}
	if got := fetchViaLoopbackRelay(t, st.LocalPort, target.URL); got != "hello-from-upstream" {
		t.Fatalf("unexpected https proxy body: %q", got)
	}
}

func TestRelayTransportRoutingAndTailscaleSelection(t *testing.T) {
	target := startMockTargetHTTPServer(t, "via-ts-tunnel")
	ts := &mockTSDialer{}
	ts.running.Store(true)

	relay := NewRelay(ts, nil)
	defer relay.Stop()

	sHost, sPort := startMockSOCKS5Server(t, "", "")
	st, err := relay.Configure(RelayConfig{
		Mode:      ModeSOCKS5,
		Transport: TransportTailscale,
		Host:      sHost,
		Port:      sPort,
	})
	if err != nil {
		t.Fatalf("configure tailscale transport: %v", err)
	}
	if got := fetchViaLoopbackRelay(t, st.LocalPort, target.URL); got != "via-ts-tunnel" {
		t.Fatalf("unexpected body via tailscale transport: %q", got)
	}
	if ts.dialHits.Load() == 0 {
		t.Fatalf("expected TransportTailscale to dial through tsDialer")
	}

	// Builtin mode over Tailscale when offline must report offline in TestUpstream
	ts.running.Store(false)
	res := relay.TestUpstream(context.Background(), RelayConfig{
		Mode:      ModeBuiltin,
		Transport: TransportTailscale,
	})
	if res.Reachable {
		t.Fatalf("expected builtin+tailscale offline test to return Reachable=false")
	}

	// Auto detection helpers
	if !isTailscaleTarget("100.88.12.34") || !isTailscaleTarget("proxy.tail123.ts.net") {
		t.Fatalf("expected Tailscale targets to be recognized")
	}
	if isTailscaleTarget("8.8.8.8") || isTailscaleTarget("192.168.1.20") {
		t.Fatalf("did not expect public/LAN IP to be classified as Tailscale CGNAT")
	}
	if !isPrivateLANIP("192.168.1.20") || isPrivateLANIP("8.8.8.8") {
		t.Fatalf("private LAN IP check mismatch")
	}

	// Auto mode fallback to tsnet when direct dial fails while tsnet is running
	ts.running.Store(true)
	beforeHits := ts.dialHits.Load()
	relay.directDialer = func(ctx context.Context, network, address string) (net.Conn, error) {
		return nil, errors.New("simulated LAN unreachable")
	}
	conn, usedRoute, dialErr := relay.dialTransport(context.Background(), net.JoinHostPort(sHost, strconv.Itoa(sPort)), TransportAuto)
	if dialErr != nil {
		t.Fatalf("expected auto fallback to tsnet to succeed, got %v", dialErr)
	}
	_ = conn.Close()
	if usedRoute != "tailscale" || ts.dialHits.Load() <= beforeHits {
		t.Fatalf("expected fallback route 'tailscale', got %q", usedRoute)
	}
}

func TestRelayRejectsInvalidConfig(t *testing.T) {
	relay := NewRelay(nil, nil)
	defer relay.Stop()

	if _, err := relay.Configure(RelayConfig{Mode: ModeSOCKS5, Host: "", Port: 1080}); err == nil {
		t.Fatalf("expected empty host error")
	}
	if _, err := relay.Configure(RelayConfig{Mode: ModeHTTP, Host: "1.2.3.4", Port: 70000}); err == nil {
		t.Fatalf("expected invalid port error")
	}
	if _, err := relay.Configure(RelayConfig{Mode: "ftp", Host: "1.2.3.4", Port: 80}); err == nil {
		t.Fatalf("expected unsupported mode error")
	}
	// Builtin mode allows empty host/port
	st, err := relay.Configure(RelayConfig{Mode: ModeBuiltin, Transport: TransportAuto})
	if err != nil || !st.Listening {
		t.Fatalf("expected builtin config to succeed: st=%+v err=%v", st, err)
	}
}

type interceptTSDialer struct {
	running   atomic.Bool
	targetMap map[string]string
	badDials  atomic.Int32
}

func (d *interceptTSDialer) IsRunning() bool { return d.running.Load() }

func (d *interceptTSDialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	if mapped, ok := d.targetMap[address]; ok {
		return (&net.Dialer{}).DialContext(ctx, network, mapped)
	}
	// If probeSite mistakenly dials www.baidu.com:443 or www.google.com:443 directly instead of the proxy, fail loudly.
	d.badDials.Add(1)
	return nil, fmt.Errorf("unexpected direct dial to %s instead of upstream proxy", address)
}

func TestUpstreamSiteProbeTunnelsThroughTailscaleProxy(t *testing.T) {
	// Mock HTTPS web server standing in for both www.baidu.com and www.google.com behind the V2Ray proxy.
	siteSrv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "ok")
	}))
	defer siteSrv.Close()
	siteAddr := siteSrv.Listener.Addr().String()

	// Start a mock SOCKS5 proxy that forwards any requested host:443 (www.baidu.com / www.google.com) to siteSrv.
	proxyLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen mock proxy: %v", err)
	}
	defer proxyLn.Close()
	go func() {
		for {
			c, acceptErr := proxyLn.Accept()
			if acceptErr != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				var hdr [2]byte
				if _, e := io.ReadFull(conn, hdr[:]); e != nil {
					return
				}
				methods := make([]byte, int(hdr[1]))
				if _, e := io.ReadFull(conn, methods); e != nil {
					return
				}
				_, _ = conn.Write([]byte{socks5Version, socks5AuthNone})

				var req [4]byte
				if _, e := io.ReadFull(conn, req[:]); e != nil {
					return
				}
				if _, e := readSOCKS5Address(conn, req[3]); e != nil {
					return
				}
				var portBuf [2]byte
				if _, e := io.ReadFull(conn, portBuf[:]); e != nil {
					return
				}
				remote, e := net.DialTimeout("tcp", siteAddr, 3*time.Second)
				if e != nil {
					_ = writeSOCKS5Reply(conn, socks5RepUnreach)
					return
				}
				defer remote.Close()
				_ = writeSOCKS5Reply(conn, socks5RepSucceeded)
				done := make(chan struct{}, 2)
				go func() { _, _ = io.Copy(remote, conn); done <- struct{}{} }()
				go func() { _, _ = io.Copy(conn, remote); done <- struct{}{} }()
				<-done
			}(c)
		}
	}()

	// Simulate LAN proxy 192.168.129.22:10808 reachable only over Tailscale subnet router.
	ts := &interceptTSDialer{
		targetMap: map[string]string{
			"192.168.129.22:10808": proxyLn.Addr().String(),
		},
	}
	ts.running.Store(true)

	relay := NewRelay(ts, nil)
	defer relay.Stop()
	relay.directDialer = func(ctx context.Context, network, address string) (net.Conn, error) {
		return nil, errors.New("direct LAN unreachable")
	}
	relay.siteProbeTLSConfig = &tls.Config{InsecureSkipVerify: true}

	res := relay.TestUpstream(context.Background(), RelayConfig{
		Mode:      ModeSOCKS5,
		Transport: TransportTailscale,
		Host:      "192.168.129.22",
		Port:      10808,
	})
	if !res.Reachable {
		t.Fatalf("expected TestUpstream Reachable=true, got %+v", res)
	}
	if ts.badDials.Load() != 0 {
		t.Fatalf("probeSite must tunnel via upstream proxy, not dial websites directly (badDials=%d)", ts.badDials.Load())
	}
	if len(res.Sites) != 2 {
		t.Fatalf("expected 2 site results, got %+v", res.Sites)
	}
	for _, s := range res.Sites {
		if !s.Reachable || s.StatusCode != 200 {
			t.Fatalf("expected site %s reachable with 200 through Tailscale proxy, got %+v", s.Site, s)
		}
	}
}
