package shellpilot

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net"
	"net/http"
	"net/http/httptest"
	"path"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"golang.org/x/crypto/ssh"
)

type mockSSHOpts struct {
	allowDirectTCPIP bool
	allowSFTP        bool
	onResize         func(cols, rows int)
}

func startTestSSHServer(t *testing.T, user, pass string, opts mockSSHOpts) (addr string, fingerprint string, closeFn func()) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	sshPub, _ := ssh.NewPublicKey(pub)
	fp := ssh.FingerprintSHA256(sshPub)

	srvCfg := &ssh.ServerConfig{
		PasswordCallback: func(c ssh.ConnMetadata, p []byte) (*ssh.Permissions, error) {
			if c.User() == user && string(p) == pass {
				return &ssh.Permissions{}, nil
			}
			return nil, fmt.Errorf("denied")
		},
	}
	srvCfg.AddHostKey(signer)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}

	// In-memory filesystem for mock SFTP v3 server
	var fsMu sync.Mutex
	files := map[string][]byte{
		"/home/dev/hello.txt": []byte("hello shellpilot"),
	}
	dirs := map[string]bool{
		"/":         true,
		"/home":     true,
		"/home/dev": true,
	}

	go func() {
		for {
			raw, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				sc, chans, reqs, err := ssh.NewServerConn(c, srvCfg)
				if err != nil {
					return
				}
				defer sc.Close()
				go ssh.DiscardRequests(reqs)

				for newChan := range chans {
					switch newChan.ChannelType() {
					case "direct-tcpip":
						if !opts.allowDirectTCPIP {
							_ = newChan.Reject(ssh.Prohibited, "direct-tcpip disabled")
							continue
						}
						var payload struct {
							DestHost string
							DestPort uint32
							OrigHost string
							OrigPort uint32
						}
						if err := ssh.Unmarshal(newChan.ExtraData(), &payload); err != nil {
							_ = newChan.Reject(ssh.ConnectionFailed, "bad payload")
							continue
						}
						target := net.JoinHostPort(payload.DestHost, strconv.Itoa(int(payload.DestPort)))
						up, dialErr := net.DialTimeout("tcp", target, 3*time.Second)
						if dialErr != nil {
							_ = newChan.Reject(ssh.ConnectionFailed, dialErr.Error())
							continue
						}
						ch, chReqs, err := newChan.Accept()
						if err != nil {
							_ = up.Close()
							continue
						}
						go ssh.DiscardRequests(chReqs)
						go func() {
							defer ch.Close()
							defer up.Close()
							go func() { _, _ = io.Copy(up, ch); _ = up.Close() }()
							_, _ = io.Copy(ch, up)
						}()

					case "session":
						ch, chReqs, err := newChan.Accept()
						if err != nil {
							continue
						}
						go func() {
							defer ch.Close()
							for req := range chReqs {
								switch req.Type {
								case "pty-req":
									_ = req.Reply(true, nil)
								case "window-change":
									var wc struct{ Cols, Rows, W, H uint32 }
									if ssh.Unmarshal(req.Payload, &wc) == nil && opts.onResize != nil {
										opts.onResize(int(wc.Cols), int(wc.Rows))
									}
									_ = req.Reply(true, nil)
								case "shell":
									_ = req.Reply(true, nil)
									go func() {
										_, _ = io.WriteString(ch, "prompt$ ")
										buf := make([]byte, 512)
										for {
											n, rErr := ch.Read(buf)
											if n > 0 {
												_, _ = ch.Write([]byte("got:" + string(buf[:n])))
											}
											if rErr != nil {
												return
											}
										}
									}()
								case "subsystem":
									var sub struct{ Name string }
									_ = ssh.Unmarshal(req.Payload, &sub)
									if opts.allowSFTP && sub.Name == "sftp" {
										_ = req.Reply(true, nil)
										serveMockSFTP(ch, &fsMu, files, dirs)
										return
									}
									_ = req.Reply(false, nil)
								default:
									_ = req.Reply(false, nil)
								}
							}
						}()
					default:
						_ = newChan.Reject(ssh.UnknownChannelType, "unknown")
					}
				}
			}(raw)
		}
	}()

	return ln.Addr().String(), fp, func() { _ = ln.Close() }
}

func serveMockSFTP(rw io.ReadWriter, mu *sync.Mutex, files map[string][]byte, dirs map[string]bool) {
	writePkt := func(t byte, payload []byte) {
		hdr := make([]byte, 5)
		binary.BigEndian.PutUint32(hdr[0:4], uint32(1+len(payload)))
		hdr[4] = t
		_, _ = rw.Write(hdr)
		if len(payload) > 0 {
			_, _ = rw.Write(payload)
		}
	}
	sendStatus := func(id, code uint32, msg string) {
		var b bytes.Buffer
		_ = binary.Write(&b, binary.BigEndian, id)
		_ = binary.Write(&b, binary.BigEndian, code)
		appendSFTPString(&b, msg)
		appendSFTPString(&b, "en")
		writePkt(sshFXPStatus, b.Bytes())
	}

	openDirs := map[string]string{}
	dirReadDone := map[string]bool{}
	openFiles := map[string]string{}
	fileEOF := map[string]bool{}
	nextH := 1

	for {
		hdr := make([]byte, 4)
		if _, err := io.ReadFull(rw, hdr); err != nil {
			return
		}
		n := binary.BigEndian.Uint32(hdr)
		buf := make([]byte, n)
		if _, err := io.ReadFull(rw, buf); err != nil {
			return
		}
		pktType := buf[0]
		r := bytes.NewReader(buf[1:])

		switch pktType {
		case sshFXPInit:
			var out bytes.Buffer
			_ = binary.Write(&out, binary.BigEndian, uint32(3))
			writePkt(sshFXPVersion, out.Bytes())

		case sshFXPRealpath:
			var id uint32
			_ = binary.Read(r, binary.BigEndian, &id)
			p, _ := readSFTPString(r)
			if p == "." || p == "" {
				p = "/home/dev"
			}
			var out bytes.Buffer
			_ = binary.Write(&out, binary.BigEndian, id)
			_ = binary.Write(&out, binary.BigEndian, uint32(1))
			appendSFTPString(&out, path.Clean(p))
			appendSFTPString(&out, path.Clean(p))
			_ = binary.Write(&out, binary.BigEndian, uint32(0))
			writePkt(sshFXPName, out.Bytes())

		case sshFXPOpendir:
			var id uint32
			_ = binary.Read(r, binary.BigEndian, &id)
			p, _ := readSFTPString(r)
			h := fmt.Sprintf("d%d", nextH)
			nextH++
			openDirs[h] = path.Clean(p)
			var out bytes.Buffer
			_ = binary.Write(&out, binary.BigEndian, id)
			appendSFTPString(&out, h)
			writePkt(sshFXPHandle, out.Bytes())

		case sshFXPReaddir:
			var id uint32
			_ = binary.Read(r, binary.BigEndian, &id)
			h, _ := readSFTPString(r)
			if dirReadDone[h] {
				sendStatus(id, sshFXEOF, "EOF")
				continue
			}
			dirReadDone[h] = true
			dir := openDirs[h]
			mu.Lock()
			type item struct {
				name  string
				isDir bool
				size  uint64
			}
			var list []item
			for d := range dirs {
				if d != dir && path.Dir(d) == dir {
					list = append(list, item{name: path.Base(d), isDir: true})
				}
			}
			for f, data := range files {
				if path.Dir(f) == dir {
					list = append(list, item{name: path.Base(f), isDir: false, size: uint64(len(data))})
				}
			}
			mu.Unlock()
			var out bytes.Buffer
			_ = binary.Write(&out, binary.BigEndian, id)
			_ = binary.Write(&out, binary.BigEndian, uint32(len(list)))
			for _, it := range list {
				appendSFTPString(&out, it.name)
				appendSFTPString(&out, it.name)
				_ = binary.Write(&out, binary.BigEndian, sshFileXferAttrSize|sshFileXferAttrPermissions)
				_ = binary.Write(&out, binary.BigEndian, it.size)
				mode := uint32(0o100644)
				if it.isDir {
					mode = 0o040755
				}
				_ = binary.Write(&out, binary.BigEndian, mode)
			}
			writePkt(sshFXPName, out.Bytes())

		case sshFXPOpen:
			var id, flags uint32
			_ = binary.Read(r, binary.BigEndian, &id)
			p, _ := readSFTPString(r)
			_ = binary.Read(r, binary.BigEndian, &flags)
			clean := path.Clean(p)
			if flags&sshFXFTrunc != 0 {
				mu.Lock()
				files[clean] = []byte{}
				mu.Unlock()
			}
			h := fmt.Sprintf("f%d", nextH)
			nextH++
			openFiles[h] = clean
			var out bytes.Buffer
			_ = binary.Write(&out, binary.BigEndian, id)
			appendSFTPString(&out, h)
			writePkt(sshFXPHandle, out.Bytes())

		case sshFXPRead:
			var id, reqLen uint32
			var off uint64
			_ = binary.Read(r, binary.BigEndian, &id)
			h, _ := readSFTPString(r)
			_ = binary.Read(r, binary.BigEndian, &off)
			_ = binary.Read(r, binary.BigEndian, &reqLen)
			mu.Lock()
			data := files[openFiles[h]]
			mu.Unlock()
			if fileEOF[h] || int(off) >= len(data) {
				sendStatus(id, sshFXEOF, "EOF")
				continue
			}
			end := int(off) + int(reqLen)
			if end > len(data) {
				end = len(data)
				fileEOF[h] = true
			}
			var out bytes.Buffer
			_ = binary.Write(&out, binary.BigEndian, id)
			appendSFTPBytes(&out, data[off:end])
			writePkt(sshFXPData, out.Bytes())

		case sshFXPWrite:
			var id uint32
			var off uint64
			_ = binary.Read(r, binary.BigEndian, &id)
			h, _ := readSFTPString(r)
			_ = binary.Read(r, binary.BigEndian, &off)
			chunk, _ := readSFTPString(r)
			mu.Lock()
			cur := files[openFiles[h]]
			needed := int(off) + len(chunk)
			if needed > len(cur) {
				grown := make([]byte, needed)
				copy(grown, cur)
				cur = grown
			}
			copy(cur[off:], []byte(chunk))
			files[openFiles[h]] = cur
			mu.Unlock()
			sendStatus(id, sshFXOk, "OK")

		case sshFXPMkdir:
			var id uint32
			_ = binary.Read(r, binary.BigEndian, &id)
			p, _ := readSFTPString(r)
			mu.Lock()
			dirs[path.Clean(p)] = true
			mu.Unlock()
			sendStatus(id, sshFXOk, "OK")

		case sshFXPRename:
			var id uint32
			_ = binary.Read(r, binary.BigEndian, &id)
			oldP, _ := readSFTPString(r)
			newP, _ := readSFTPString(r)
			mu.Lock()
			if d, ok := files[path.Clean(oldP)]; ok {
				files[path.Clean(newP)] = d
				delete(files, path.Clean(oldP))
			}
			mu.Unlock()
			sendStatus(id, sshFXOk, "OK")

		case sshFXPRemove:
			var id uint32
			_ = binary.Read(r, binary.BigEndian, &id)
			p, _ := readSFTPString(r)
			mu.Lock()
			delete(files, path.Clean(p))
			mu.Unlock()
			sendStatus(id, sshFXOk, "OK")

		case sshFXPRmdir:
			var id uint32
			_ = binary.Read(r, binary.BigEndian, &id)
			p, _ := readSFTPString(r)
			mu.Lock()
			delete(dirs, path.Clean(p))
			mu.Unlock()
			sendStatus(id, sshFXOk, "OK")

		case sshFXPSetstat:
			var id uint32
			_ = binary.Read(r, binary.BigEndian, &id)
			_, _ = readSFTPString(r)
			_, _ = readSFTPAttrs(r)
			sendStatus(id, sshFXOk, "OK")

		case sshFXPClose:
			var id uint32
			_ = binary.Read(r, binary.BigEndian, &id)
			sendStatus(id, sshFXOk, "OK")
		}
	}
}

func TestGenerateED25519KeyWithAndWithoutPassphrase(t *testing.T) {
	mgr := NewManager(nil, nil)
	defer mgr.Stop()

	res1, err := mgr.GenerateED25519Key(KeygenRequest{Comment: "test@omnidesk"})
	if err != nil {
		t.Fatalf("GenerateED25519Key failed: %v", err)
	}
	signer1, err := ssh.ParsePrivateKey([]byte(res1.PrivateKeyPEM))
	if err != nil {
		t.Fatalf("ParsePrivateKey failed: %v", err)
	}
	if ssh.FingerprintSHA256(signer1.PublicKey()) != res1.Fingerprint {
		t.Fatalf("fingerprint mismatch: %s vs %s", ssh.FingerprintSHA256(signer1.PublicKey()), res1.Fingerprint)
	}

	res2, err := mgr.GenerateED25519Key(KeygenRequest{Comment: "enc@omnidesk", Passphrase: "secret!"})
	if err != nil {
		t.Fatalf("GenerateED25519Key with passphrase failed: %v", err)
	}
	if _, err := ssh.ParsePrivateKey([]byte(res2.PrivateKeyPEM)); err == nil {
		t.Fatalf("expected encrypted key to fail without passphrase")
	}
	if _, err := ssh.ParsePrivateKeyWithPassphrase([]byte(res2.PrivateKeyPEM), []byte("secret!")); err != nil {
		t.Fatalf("ParsePrivateKeyWithPassphrase failed: %v", err)
	}
}

func TestTerminalWebSocketJumpHostTOFUAndResize(t *testing.T) {
	var resizedCols, resizedRows int
	var mu sync.Mutex

	targetAddr, targetFP, stopTarget := startTestSSHServer(t, "app", "targetpwd", mockSSHOpts{
		onResize: func(cols, rows int) {
			mu.Lock()
			resizedCols = cols
			resizedRows = rows
			mu.Unlock()
		},
	})
	defer stopTarget()

	jumpAddr, _, stopJump := startTestSSHServer(t, "bastion", "jumppwd", mockSSHOpts{
		allowDirectTCPIP: true,
	})
	defer stopJump()

	jh, jpStr, _ := net.SplitHostPort(jumpAddr)
	jp, _ := strconv.Atoi(jpStr)
	th, tpStr, _ := net.SplitHostPort(targetAddr)
	tp, _ := strconv.Atoi(tpStr)

	mgr := NewManager(nil, nil)
	defer mgr.Stop()

	srv := httptest.NewServer(mgr)
	defer srv.Close()
	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/ws/terminal"

	jumpCfg := &HostConfig{
		ID: "jump1", Name: "Bastion", RouteMode: "lan", LANHost: jh, Port: jp,
		Username: "bastion", AuthType: "password", Password: "jumppwd",
	}

	// 1. TOFU mismatch must be rejected cleanly with host_key_mismatch event
	ws1, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatal(err)
	}
	_ = ws1.WriteJSON(TerminalStartRequest{
		Host: HostConfig{
			ID: "tgt1", Name: "Target", RouteMode: "lan", LANHost: th, Port: tp,
			Username: "app", AuthType: "password", Password: "targetpwd",
			ExpectedFingerprint: "SHA256:wrongfingerprint",
			JumpHost:            jumpCfg,
		},
		Cols: 80, Rows: 24,
	})
	var ev1 map[string]any
	if err := ws1.ReadJSON(&ev1); err != nil || ev1["type"] != "host_key_mismatch" || ev1["actual"] != targetFP {
		t.Fatalf("expected host_key_mismatch with %s, got %+v err=%v", targetFP, ev1, err)
	}
	_ = ws1.Close()

	// 2. Trusted fingerprint connects through 2-hop JumpHost, echoes PTY bytes, and applies resize
	ws2, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer ws2.Close()

	_ = ws2.WriteJSON(TerminalStartRequest{
		Host: HostConfig{
			ID: "tgt1", Name: "Target", RouteMode: "lan", LANHost: th, Port: tp,
			Username: "app", AuthType: "password", Password: "targetpwd",
			ExpectedFingerprint: targetFP,
			JumpHost:            jumpCfg,
		},
		Cols: 90, Rows: 28,
	})

	var ev2 map[string]any
	if err := ws2.ReadJSON(&ev2); err != nil || ev2["type"] != "connected" {
		t.Fatalf("expected connected event, got %+v err=%v", ev2, err)
	}
	if !strings.HasPrefix(fmt.Sprint(ev2["route"]), "jump:") {
		t.Fatalf("expected jump route, got %v", ev2["route"])
	}

	_, promptBytes, err := ws2.ReadMessage()
	if err != nil || !bytes.Contains(promptBytes, []byte("prompt$ ")) {
		t.Fatalf("expected prompt, got %q err=%v", string(promptBytes), err)
	}

	_ = ws2.WriteMessage(websocket.TextMessage, []byte(`{"type":"resize","cols":132,"rows":42}`))
	_ = ws2.WriteMessage(websocket.BinaryMessage, []byte("uname\n"))

	_, echoed, err := ws2.ReadMessage()
	if err != nil || !bytes.Contains(echoed, []byte("got:uname\n")) {
		t.Fatalf("expected echoed input, got %q err=%v", string(echoed), err)
	}

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		c, r := resizedCols, resizedRows
		mu.Unlock()
		if c == 132 && r == 42 {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("resize 132x42 not received")
}

func TestPureGoSFTPClientFullLifecycle(t *testing.T) {
	sshAddr, _, stopSSH := startTestSSHServer(t, "dev", "devpwd", mockSSHOpts{allowSFTP: true})
	defer stopSSH()
	h, pStr, _ := net.SplitHostPort(sshAddr)
	p, _ := strconv.Atoi(pStr)

	mgr := NewManager(nil, nil)
	defer mgr.Stop()
	srv := httptest.NewServer(mgr)
	defer srv.Close()

	hostCfg := HostConfig{
		ID: "sftp1", Name: "SFTP Host", RouteMode: "lan", LANHost: h, Port: p,
		Username: "dev", AuthType: "password", Password: "devpwd",
	}

	postJSON := func(endpoint string, body any) *http.Response {
		b, _ := json.Marshal(body)
		resp, err := http.Post(srv.URL+endpoint, "application/json", bytes.NewReader(b))
		if err != nil {
			t.Fatalf("POST %s failed: %v", endpoint, err)
		}
		return resp
	}

	// 1. List initial directory
	rList := postJSON("/sftp/list", SFTPListRequest{Host: hostCfg, Path: "."})
	var listResp SFTPListResponse
	_ = json.NewDecoder(rList.Body).Decode(&listResp)
	_ = rList.Body.Close()
	if listResp.Path != "/home/dev" || len(listResp.Entries) != 1 || listResp.Entries[0].Name != "hello.txt" {
		t.Fatalf("unexpected initial SFTP list: %+v", listResp)
	}

	// 2. Mkdir
	rMk := postJSON("/sftp/mkdir", SFTPPathRequest{Host: hostCfg, Path: "/home/dev/sub"})
	if rMk.StatusCode != 200 {
		t.Fatalf("mkdir status %d", rMk.StatusCode)
	}
	_ = rMk.Body.Close()

	// 3. Multipart upload
	var mpBuf bytes.Buffer
	mw := multipart.NewWriter(&mpBuf)
	metaW, _ := mw.CreateFormField("meta")
	_ = json.NewEncoder(metaW).Encode(SFTPPathRequest{Host: hostCfg, Path: "/home/dev/uploaded.txt"})
	fileW, _ := mw.CreateFormFile("file", "uploaded.txt")
	_, _ = fileW.Write([]byte("uploaded-payload-123"))
	_ = mw.Close()

	rUp, err := http.Post(srv.URL+"/sftp/upload", mw.FormDataContentType(), &mpBuf)
	if err != nil || rUp.StatusCode != 200 {
		t.Fatalf("upload failed: err=%v status=%v", err, rUp)
	}
	_ = rUp.Body.Close()

	// 4. Download uploaded file
	rDl := postJSON("/sftp/download", SFTPPathRequest{Host: hostCfg, Path: "/home/dev/uploaded.txt"})
	dlBytes, _ := io.ReadAll(rDl.Body)
	_ = rDl.Body.Close()
	if string(dlBytes) != "uploaded-payload-123" {
		t.Fatalf("unexpected downloaded content: %q", string(dlBytes))
	}

	// 5. Rename & Delete
	rRen := postJSON("/sftp/rename", SFTPRenameRequest{Host: hostCfg, OldPath: "/home/dev/uploaded.txt", NewPath: "/home/dev/renamed.txt"})
	if rRen.StatusCode != 200 {
		t.Fatalf("rename status %d", rRen.StatusCode)
	}
	_ = rRen.Body.Close()

	rDel := postJSON("/sftp/delete", SFTPPathRequest{Host: hostCfg, Path: "/home/dev/renamed.txt", IsDir: false})
	if rDel.StatusCode != 200 {
		t.Fatalf("delete status %d", rDel.StatusCode)
	}
	_ = rDel.Body.Close()
}

func TestLocalPortForwardingEndToEnd(t *testing.T) {
	// Target echo TCP server behind SSH
	echoLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer echoLn.Close()
	go func() {
		for {
			c, err := echoLn.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				buf := make([]byte, 256)
				n, err := conn.Read(buf)
				if err == nil && n > 0 {
					_, _ = conn.Write([]byte("ECHO:" + string(buf[:n])))
				}
			}(c)
		}
	}()
	echoHost, echoPortStr, _ := net.SplitHostPort(echoLn.Addr().String())
	echoPort, _ := strconv.Atoi(echoPortStr)

	sshAddr, _, stopSSH := startTestSSHServer(t, "fwd", "fwdpwd", mockSSHOpts{allowDirectTCPIP: true})
	defer stopSSH()
	sh, spStr, _ := net.SplitHostPort(sshAddr)
	sp, _ := strconv.Atoi(spStr)

	mgr := NewManager(nil, nil)
	defer mgr.Stop()

	st, err := mgr.forwards.Start(context.Background(), ForwardRuleConfig{
		ID:         "rule-1",
		Name:       "Echo Tunnel",
		LocalPort:  0,
		RemoteHost: echoHost,
		RemotePort: echoPort,
		Host: HostConfig{
			ID: "h1", Name: "SSH Host", RouteMode: "lan", LANHost: sh, Port: sp,
			Username: "fwd", AuthType: "password", Password: "fwdpwd",
		},
	})
	if err != nil {
		t.Fatalf("Start forward failed: %v", err)
	}

	c, err := net.DialTimeout("tcp", st.ListenAddr, 2*time.Second)
	if err != nil {
		t.Fatalf("dial local forward failed: %v", err)
	}
	_, _ = c.Write([]byte("ping"))
	reply, _ := io.ReadAll(c)
	_ = c.Close()

	if string(reply) != "ECHO:ping" {
		t.Fatalf("unexpected forwarded reply: %q", string(reply))
	}

	list := mgr.forwards.List()
	if len(list) != 1 || list[0].TotalConns != 1 {
		t.Fatalf("unexpected forward list: %+v", list)
	}
	if !mgr.forwards.Stop("rule-1") {
		t.Fatalf("expected Stop(rule-1) to return true")
	}
}

func TestParseOSProbeOutputAndSFTPTailscaleFallback(t *testing.T) {
	cases := []struct {
		raw      string
		wantID   string
		wantName string
	}{
		{raw: "Linux\n---OS---\nID=ubuntu\nPRETTY_NAME=\"Ubuntu 24.04.1 LTS\"\n---EXTRA---\n", wantID: "ubuntu", wantName: "Ubuntu 24.04.1 LTS"},
		{raw: "Linux\n---OS---\nID=debian\nPRETTY_NAME=\"Debian GNU/Linux 12 (bookworm)\"\n---EXTRA---\nPROXMOX\n", wantID: "proxmox", wantName: "Proxmox VE"},
		{raw: "Linux\n---OS---\nID=debian\nPRETTY_NAME=\"Debian GNU/Linux 12\"\n---EXTRA---\nFNOS\n", wantID: "fnos", wantName: "飞牛 fnOS"},
		{raw: "Linux\n---OS---\nID=rocky\nPRETTY_NAME=\"Rocky Linux 9.4\"\n---EXTRA---\n", wantID: "rocky", wantName: "Rocky Linux 9.4"},
		{raw: "Linux\n---OS---\nID=openwrt\nPRETTY_NAME=\"OpenWrt 23.05\"\n---EXTRA---\n", wantID: "openwrt", wantName: "OpenWrt 23.05"},
		{raw: "Linux\n---OS---\n---EXTRA---\nSYNOLOGY\n", wantID: "synology", wantName: "Synology DSM"},
		{raw: "Darwin\n---OS---\nProductName: macOS\n---EXTRA---\n", wantID: "macos", wantName: "macOS"},
		{raw: "Linux\n---OS---\nID=alinux\nPRETTY_NAME=\"Alibaba Cloud Linux 3\"\n---EXTRA---\n", wantID: "aliyun", wantName: "Alibaba Cloud Linux 3"},
	}
	for _, tc := range cases {
		got := parseOSProbeOutput(tc.raw)
		if got.VendorID != tc.wantID || got.DisplayName != tc.wantName {
			t.Fatalf("parseOSProbeOutput(%q) = %+v, want (%s, %s)", tc.raw, got, tc.wantID, tc.wantName)
		}
	}

	// Verify tailscale routeMode falls back to direct TCP when reachable (e.g. LAN / system VPN) even with nil embedded dialer.
	sshAddr, _, stopSSH := startTestSSHServer(t, "sftp", "sftppwd", mockSSHOpts{allowSFTP: true})
	defer stopSSH()
	sh, spStr, _ := net.SplitHostPort(sshAddr)
	sp, _ := strconv.Atoi(spStr)

	mgr := NewManager(nil, nil)
	defer mgr.Stop()

	cfg := HostConfig{
		ID:            "ts-fallback-host",
		Name:          "TS Fallback",
		RouteMode:     "tailscale",
		TailscaleHost: sh,
		Port:          sp,
		Username:      "sftp",
		AuthType:      "password",
		Password:      "sftppwd",
	}
	var resolved string
	err := mgr.withSFTP(context.Background(), cfg, func(sc *sftpClient) error {
		var lErr error
		resolved, _, lErr = sc.ListDir(".")
		if lErr != nil {
			return lErr
		}
		return sc.Chmod("/home/dev/readme.txt", 0o755)
	})
	if err != nil || resolved != "/home/dev" {
		t.Fatalf("expected SFTP direct fallback to succeed, got resolved=%q err=%v", resolved, err)
	}
}
