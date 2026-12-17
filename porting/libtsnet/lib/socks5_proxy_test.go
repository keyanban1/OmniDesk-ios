package libtsnet_forwarder

import (
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"testing"
	"time"
)

func TestSocks5ProxyIPv4AndDomainRelay(t *testing.T) {
	// Start local echo server acting as remote intranet target
	echoLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("failed to start echo server: %v", err)
	}
	defer echoLn.Close()
	echoPort := echoLn.Addr().(*net.TCPAddr).Port

	go func() {
		for {
			c, err := echoLn.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}(c)
		}
	}()

	dialedCh := make(chan string, 1)
	f := newTestForwarder()
	proxyPort, err := f.startSocks5WithDialer(func(ctx context.Context, network, address string) (net.Conn, error) {
		select {
		case dialedCh <- address:
		default:
		}
		var d net.Dialer
		return d.DialContext(ctx, network, fmt.Sprintf("127.0.0.1:%d", echoPort))
	})
	if err != nil {
		t.Fatalf("startSocks5WithDialer failed: %v", err)
	}
	defer f.TsnetStopSocks5Proxy()

	if got := f.TsnetGetSocks5ProxyPort(); got != proxyPort {
		t.Fatalf("expected proxy port %d, got %d", proxyPort, got)
	}

	// Connect to SOCKS5 proxy and request a domain address (e.g. nas.tailnet.ts.net)
	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", proxyPort), 2*time.Second)
	if err != nil {
		t.Fatalf("dial proxy failed: %v", err)
	}
	defer conn.Close()

	// Greeting: VER=5, NMETHODS=1, METHOD=NO_AUTH
	if _, err := conn.Write([]byte{0x05, 0x01, 0x00}); err != nil {
		t.Fatalf("write greeting: %v", err)
	}
	var greetResp [2]byte
	if _, err := io.ReadFull(conn, greetResp[:]); err != nil {
		t.Fatalf("read greeting resp: %v", err)
	}
	if greetResp != [2]byte{0x05, 0x00} {
		t.Fatalf("unexpected greeting response: %v", greetResp)
	}

	// CONNECT request using domain name
	domain := "router.lan"
	req := []byte{0x05, 0x01, 0x00, 0x03, byte(len(domain))}
	req = append(req, []byte(domain)...)
	var portBytes [2]byte
	binary.BigEndian.PutUint16(portBytes[:], 8080)
	req = append(req, portBytes[:]...)
	if _, err := conn.Write(req); err != nil {
		t.Fatalf("write connect req: %v", err)
	}

	var connResp [10]byte
	if _, err := io.ReadFull(conn, connResp[:]); err != nil {
		t.Fatalf("read connect resp: %v", err)
	}
	if connResp[1] != 0x00 {
		t.Fatalf("expected SOCKS5 success reply 0x00, got 0x%02x", connResp[1])
	}
	select {
	case dialed := <-dialedCh:
		if dialed != "router.lan:8080" {
			t.Fatalf("expected dialed address router.lan:8080, got %q", dialed)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for dialed address")
	}

	// Verify bidirectional payload relay
	payload := []byte("GET / HTTP/1.1\r\nHost: router.lan\r\n\r\n")
	if _, err := conn.Write(payload); err != nil {
		t.Fatalf("write payload: %v", err)
	}
	got := make([]byte, len(payload))
	if _, err := io.ReadFull(conn, got); err != nil {
		t.Fatalf("read echoed payload: %v", err)
	}
	if string(got) != string(payload) {
		t.Fatalf("echo mismatch: got %q, want %q", string(got), string(payload))
	}

	// Stop proxy and ensure port resets to 0
	f.TsnetStopSocks5Proxy()
	if gotPort := f.TsnetGetSocks5ProxyPort(); gotPort != 0 {
		t.Fatalf("expected port 0 after stop, got %d", gotPort)
	}
}
