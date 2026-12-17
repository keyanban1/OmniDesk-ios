package libtsnet_forwarder

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/pem"
	"io"
	"net"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

type testSSHServer struct {
	listener    net.Listener
	hostPort    int
	fingerprint string
	keyType     string
	stopOnce    sync.Once
}

func startTestSSHServer(t *testing.T, expectedUser, expectedPass string, allowedPubKey ssh.PublicKey) *testSSHServer {
	t.Helper()

	_, hostPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("failed to generate host key: %v", err)
	}
	hostSigner, err := ssh.NewSignerFromKey(hostPriv)
	if err != nil {
		t.Fatalf("failed to create host signer: %v", err)
	}

	serverCfg := &ssh.ServerConfig{
		PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			if c.User() == expectedUser && expectedPass != "" && string(pass) == expectedPass {
				return nil, nil
			}
			return nil, io.EOF
		},
		PublicKeyCallback: func(c ssh.ConnMetadata, pubKey ssh.PublicKey) (*ssh.Permissions, error) {
			if c.User() == expectedUser && allowedPubKey != nil && string(pubKey.Marshal()) == string(allowedPubKey.Marshal()) {
				return nil, nil
			}
			return nil, io.EOF
		},
	}
	serverCfg.AddHostKey(hostSigner)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("failed to listen: %v", err)
	}

	srv := &testSSHServer{
		listener:    ln,
		hostPort:    ln.Addr().(*net.TCPAddr).Port,
		fingerprint: ssh.FingerprintSHA256(hostSigner.PublicKey()),
		keyType:     hostSigner.PublicKey().Type(),
	}

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				sConn, chans, reqs, err := ssh.NewServerConn(c, serverCfg)
				if err != nil {
					return
				}
				defer sConn.Close()
				go ssh.DiscardRequests(reqs)

				for newChan := range chans {
					if newChan.ChannelType() != "session" {
						_ = newChan.Reject(ssh.UnknownChannelType, "unknown channel type")
						continue
					}
					ch, chReqs, err := newChan.Accept()
					if err != nil {
						continue
					}
					go func(channel ssh.Channel, requests <-chan *ssh.Request) {
						defer channel.Close()
						for req := range requests {
							switch req.Type {
							case "pty-req", "window-change":
								_ = req.Reply(true, nil)
							case "shell":
								_ = req.Reply(true, nil)
								_, _ = channel.Write([]byte("WELCOME-SSH\r\n"))
								go func() {
									_, _ = io.Copy(channel, channel)
									_ = channel.Close()
								}()
							default:
								_ = req.Reply(false, nil)
							}
						}
					}(ch, chReqs)
				}
			}(conn)
		}
	}()

	return srv
}

func (s *testSSHServer) close() {
	s.stopOnce.Do(func() {
		_ = s.listener.Close()
	})
}

func waitForSSHStatus(t *testing.T, mgr *SSHManager, id int64, timeout time.Duration) int {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		st := mgr.GetStatus(id)
		if st != SSHStatusConnecting {
			return st
		}
		time.Sleep(20 * time.Millisecond)
	}
	return mgr.GetStatus(id)
}

func TestSSHPasswordEchoResizeAndTOFU(t *testing.T) {
	srv := startTestSSHServer(t, "alice", "s3cr3t", nil)
	defer srv.close()

	mgr := NewSSHManager()

	// 1. First connection (TOFU): empty expected fingerprint should succeed and capture host fingerprint
	id := mgr.ConnectAsync(SSHConnectConfig{
		Host:     "127.0.0.1",
		Port:     srv.hostPort,
		Username: "alice",
		Password: "s3cr3t",
		Cols:     80,
		Rows:     24,
	})
	defer mgr.Disconnect(id)

	if st := waitForSSHStatus(t, mgr, id, 5*time.Second); st != SSHStatusConnected {
		t.Fatalf("expected connected status, got %d (err=%s)", st, mgr.GetLastError(id))
	}

	if gotFP := mgr.GetHostFingerprint(id); gotFP != srv.fingerprint {
		t.Fatalf("expected fingerprint %q, got %q", srv.fingerprint, gotFP)
	}
	if gotType := mgr.GetHostKeyType(id); gotType != srv.keyType {
		t.Fatalf("expected key type %q, got %q", srv.keyType, gotType)
	}

	// Read welcome banner & echo test
	buf := make([]byte, 256)
	n := mgr.Read(id, buf, 2000)
	if n <= 0 || !strings.Contains(string(buf[:n]), "WELCOME-SSH") {
		t.Fatalf("expected WELCOME-SSH banner, got n=%d data=%q", n, string(buf[:max(n, 0)]))
	}

	if written := mgr.Write(id, []byte("hello-pty\n")); written <= 0 {
		t.Fatalf("expected positive write count, got %d", written)
	}
	n = mgr.Read(id, buf, 2000)
	if n <= 0 || !strings.Contains(string(buf[:n]), "hello-pty") {
		t.Fatalf("expected echoed hello-pty, got n=%d data=%q", n, string(buf[:max(n, 0)]))
	}

	if err := mgr.Resize(id, 120, 40); err != nil {
		t.Fatalf("Resize failed: %v", err)
	}
	mgr.Disconnect(id)

	// 2. Host key mismatch should fail with SSHStatusHostKeyMismatch
	idMismatch := mgr.ConnectAsync(SSHConnectConfig{
		Host:                "127.0.0.1",
		Port:                srv.hostPort,
		Username:            "alice",
		Password:            "s3cr3t",
		ExpectedFingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		TrustChangedHostKey: false,
	})
	defer mgr.Disconnect(idMismatch)

	if st := waitForSSHStatus(t, mgr, idMismatch, 5*time.Second); st != SSHStatusHostKeyMismatch {
		t.Fatalf("expected SSHStatusHostKeyMismatch (-2), got %d (err=%s)", st, mgr.GetLastError(idMismatch))
	}
	if gotFP := mgr.GetHostFingerprint(idMismatch); gotFP != srv.fingerprint {
		t.Fatalf("expected new fingerprint %q to be recorded on mismatch, got %q", srv.fingerprint, gotFP)
	}

	// 3. Trusting changed host key should succeed
	idTrusted := mgr.ConnectAsync(SSHConnectConfig{
		Host:                "127.0.0.1",
		Port:                srv.hostPort,
		Username:            "alice",
		Password:            "s3cr3t",
		ExpectedFingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		TrustChangedHostKey: true,
	})
	defer mgr.Disconnect(idTrusted)

	if st := waitForSSHStatus(t, mgr, idTrusted, 5*time.Second); st != SSHStatusConnected {
		t.Fatalf("expected connected when TrustChangedHostKey=true, got %d (err=%s)", st, mgr.GetLastError(idTrusted))
	}
}

func TestSSHPrivateKeyWithPassphraseAuth(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("failed to generate client key: %v", err)
	}
	sshPub, err := ssh.NewPublicKey(pub)
	if err != nil {
		t.Fatalf("failed to convert client public key: %v", err)
	}
	pemBlock, err := ssh.MarshalPrivateKeyWithPassphrase(priv, "test-key", []byte("pass-123"))
	if err != nil {
		t.Fatalf("failed to marshal encrypted private key: %v", err)
	}
	pemBytes := pem.EncodeToMemory(pemBlock)

	srv := startTestSSHServer(t, "bob", "", sshPub)
	defer srv.close()

	mgr := NewSSHManager()
	id := mgr.ConnectAsync(SSHConnectConfig{
		Host:          "127.0.0.1",
		Port:          srv.hostPort,
		Username:      "bob",
		PrivateKeyPEM: string(pemBytes),
		Passphrase:    "pass-123",
	})
	defer mgr.Disconnect(id)

	if st := waitForSSHStatus(t, mgr, id, 5*time.Second); st != SSHStatusConnected {
		t.Fatalf("expected encrypted private key login to succeed, got %d (err=%s)", st, mgr.GetLastError(id))
	}
}
