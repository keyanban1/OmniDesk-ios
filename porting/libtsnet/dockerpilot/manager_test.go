package dockerpilot

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"golang.org/x/crypto/ssh"
)

type fakeTSDialer struct {
	running bool
	target  string
	mu      sync.Mutex
	dialed  []string
}

func (f *fakeTSDialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	f.mu.Lock()
	f.dialed = append(f.dialed, address)
	f.mu.Unlock()
	dest := f.target
	if dest == "" {
		dest = address
	}
	return (&net.Dialer{Timeout: 3 * time.Second}).DialContext(ctx, network, dest)
}

func (f *fakeTSDialer) IsRunning() bool { return f.running }

func encodeDockerLogFrame(stream byte, msg string) []byte {
	b := make([]byte, 8+len(msg))
	b[0] = stream
	binary.BigEndian.PutUint32(b[4:8], uint32(len(msg)))
	copy(b[8:], msg)
	return b
}

func newMockDockerServer(t *testing.T, requiredAuth string, resizeRecorder func(w, h string)) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("/version", func(w http.ResponseWriter, r *http.Request) {
		if requiredAuth != "" && r.Header.Get("X-Docker-Token") != requiredAuth {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"message":"bad token"}`))
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"Version":    "27.3.1",
			"ApiVersion": "1.47",
		})
	})
	mux.HandleFunc("/info", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"Name":              "lab-docker-01",
			"ServerVersion":     "27.3.1",
			"OperatingSystem":   "Debian GNU/Linux 12",
			"OSType":            "linux",
			"Architecture":      "x86_64",
			"KernelVersion":     "6.8.12",
			"NCPU":              8,
			"MemTotal":          int64(16 * 1024 * 1024 * 1024),
			"Containers":        2,
			"ContainersRunning": 1,
			"ContainersPaused":  0,
			"ContainersStopped": 1,
			"Images":            5,
			"Driver":            "overlay2",
		})
	})
	mux.HandleFunc("/containers/json", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode([]map[string]any{
			{
				"Id":      "abcdef1234567890",
				"Names":   []string{"/nginx-proxy"},
				"Image":   "nginx:alpine",
				"ImageID": "sha256:111",
				"Command": "nginx -g daemon off;",
				"Created": int64(1700000000),
				"State":   "running",
				"Status":  "Up 2 hours (healthy)",
				"Labels": map[string]string{
					"com.docker.compose.project": "edge-stack",
					"com.docker.compose.service": "nginx",
				},
				"Ports": []map[string]any{
					{"IP": "0.0.0.0", "PrivatePort": 80, "PublicPort": 8080, "Type": "tcp"},
				},
				"Mounts": []map[string]any{
					{"Type": "bind", "Source": "/opt/docker/nginx/conf", "Destination": "/etc/nginx", "RW": false},
				},
				"NetworkSettings": map[string]any{
					"Networks": map[string]any{"bridge": map[string]any{}},
				},
			},
			{
				"Id":      "fedcba0987654321",
				"Names":   []string{"/redis-cache"},
				"Image":   "redis:7",
				"ImageID": "sha256:222",
				"Command": "redis-server",
				"Created": int64(1700000100),
				"State":   "exited",
				"Status":  "Exited (0) 10 minutes ago",
				"Labels":  map[string]string{},
				"Ports":   []map[string]any{},
				"NetworkSettings": map[string]any{
					"Networks": map[string]any{},
				},
			},
		})
	})
	mux.HandleFunc("/containers/abcdef1234567890/json", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"Id":           "abcdef1234567890",
			"Name":         "/nginx-proxy",
			"Created":      "2026-01-01T00:00:00Z",
			"RestartCount": 1,
			"State": map[string]any{
				"Status":    "running",
				"Running":   true,
				"StartedAt": "2026-01-01T00:01:00Z",
				"Health": map[string]any{
					"Status": "healthy",
					"Log": []map[string]any{
						{"Start": "2026-01-01T00:02:00Z", "ExitCode": 0, "Output": "OK"},
					},
				},
			},
			"HostConfig": map[string]any{
				"RestartPolicy": map[string]any{"Name": "unless-stopped"},
			},
			"Config": map[string]any{
				"Hostname": "nginx-proxy",
				"Image":    "nginx:alpine",
				"Cmd":      []string{"nginx", "-g", "daemon off;"},
				"Env":      []string{"NGINX_PORT=80", "API_TOKEN=secret123"},
				"Labels":   map[string]string{"com.docker.compose.project": "edge-stack"},
				"Tty":      false,
			},
			"Mounts": []map[string]any{
				{"Type": "bind", "Source": "/etc/nginx", "Destination": "/etc/nginx", "RW": false},
			},
			"NetworkSettings": map[string]any{
				"Networks": map[string]any{
					"bridge": map[string]any{"IPAddress": "172.17.0.2", "Gateway": "172.17.0.1", "MacAddress": "02:42:ac:11:00:02"},
				},
			},
		})
	})
	mux.HandleFunc("/containers/abcdef1234567890/stats", func(w http.ResponseWriter, r *http.Request) {
		// cpuDelta = 500, sysDelta = 2000, onlineCPUs = 2 => 50.0%
		// memUsage = 300MB - 100MB cache = 200MB; limit = 1000MB => 20.0%
		_ = json.NewEncoder(w).Encode(map[string]any{
			"read":       "2026-01-01T00:05:00Z",
			"pids_stats": map[string]any{"current": 12},
			"cpu_stats": map[string]any{
				"cpu_usage":        map[string]any{"total_usage": 1500},
				"system_cpu_usage": 5000,
				"online_cpus":      2,
			},
			"precpu_stats": map[string]any{
				"cpu_usage":        map[string]any{"total_usage": 1000},
				"system_cpu_usage": 3000,
			},
			"memory_stats": map[string]any{
				"usage": 300_000_000,
				"limit": 1_000_000_000,
				"stats": map[string]any{"inactive_file": 100_000_000},
			},
			"networks": map[string]any{
				"eth0": map[string]any{"rx_bytes": 4096, "tx_bytes": 8192},
			},
			"blkio_stats": map[string]any{
				"io_service_bytes_recursive": []map[string]any{
					{"op": "Read", "value": 1024},
					{"op": "Write", "value": 2048},
				},
			},
		})
	})
	mux.HandleFunc("/containers/abcdef1234567890/restart", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	})
	mux.HandleFunc("/containers/abcdef1234567890/logs", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/vnd.docker.multiplexed-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(encodeDockerLogFrame(1, "2026-01-01T00:00:01Z nginx ready\n"))
		_, _ = w.Write(encodeDockerLogFrame(2, "2026-01-01T00:00:02Z minor warning\n"))
		if f, ok := w.(http.Flusher); ok {
			f.Flush()
		}
	})
	mux.HandleFunc("/containers/abcdef1234567890/exec", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"Id": "exec123"})
	})
	mux.HandleFunc("/exec/exec123/start", func(w http.ResponseWriter, r *http.Request) {
		hj, ok := w.(http.Hijacker)
		if !ok {
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		conn, rw, err := hj.Hijack()
		if err != nil {
			return
		}
		defer conn.Close()
		_, _ = rw.WriteString("HTTP/1.1 101 UPGRADED\r\nContent-Type: application/vnd.docker.raw-stream\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n")
		_ = rw.Flush()
		_, _ = conn.Write([]byte("welcome# "))
		buf := make([]byte, 256)
		n, err := conn.Read(buf)
		if err == nil && n > 0 {
			_, _ = conn.Write([]byte("echo:" + string(buf[:n])))
		}
	})
	mux.HandleFunc("/exec/exec123/resize", func(w http.ResponseWriter, r *http.Request) {
		if resizeRecorder != nil {
			resizeRecorder(r.URL.Query().Get("w"), r.URL.Query().Get("h"))
		}
		w.WriteHeader(http.StatusOK)
	})
	mux.HandleFunc("/images/json", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode([]map[string]any{
			{"Id": "sha256:aaa111222333444", "RepoTags": []string{"nginx:alpine"}, "Size": 42_000_000, "Created": 1700000000, "Containers": 1},
		})
	})
	mux.HandleFunc("/images/create", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("{\"status\":\"Pulling\"}\n{\"status\":\"Downloaded\"}\n"))
	})
	mux.HandleFunc("/images/prune", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"ImagesDeleted": []any{map[string]any{"Deleted": "sha256:old"}}, "SpaceReclaimed": 123456})
	})
	mux.HandleFunc("/volumes", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"Volumes": []map[string]any{
				{"Name": "pg_data", "Driver": "local", "Mountpoint": "/var/lib/docker/volumes/pg_data/_data", "Scope": "local"},
			},
		})
	})
	mux.HandleFunc("/volumes/prune", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"VolumesDeleted": []string{"unused_vol"}, "SpaceReclaimed": 65536})
	})
	mux.HandleFunc("/networks", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode([]map[string]any{
			{
				"Id":     "net1234567890abcdef",
				"Name":   "edge_net",
				"Driver": "bridge",
				"Scope":  "local",
				"IPAM":   map[string]any{"Config": []map[string]any{{"Subnet": "172.20.0.0/16", "Gateway": "172.20.0.1"}}},
				"Containers": map[string]any{
					"abcdef1234567890": map[string]any{},
				},
			},
		})
	})
	mux.HandleFunc("/networks/prune", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"NetworksDeleted": []string{"old_net"}})
	})

	return httptest.NewServer(mux)
}

func TestRemoteAPIOverviewStatsActionsAndResources(t *testing.T) {
	dockerSrv := newMockDockerServer(t, "secret-token", nil)
	defer dockerSrv.Close()

	host, portStr, _ := net.SplitHostPort(strings.TrimPrefix(dockerSrv.URL, "http://"))
	port, _ := strconv.Atoi(portStr)

	mgr := NewManager(nil, nil)
	defer mgr.Stop()

	cfg := HostConfig{
		ID:              "host-1",
		Name:            "Lab Docker",
		Mode:            "remote_api",
		RouteMode:       "lan",
		LANHost:         host,
		Port:            port,
		AuthHeaderName:  "X-Docker-Token",
		AuthHeaderValue: "secret-token",
	}

	testRes := mgr.Test(context.Background(), cfg)
	if !testRes.Reachable || testRes.DockerVersion != "27.3.1" || testRes.RunningCount != 1 {
		t.Fatalf("unexpected test result: %+v", testRes)
	}

	st := mgr.Configure(context.Background(), cfg)
	if !st.Connected || st.ActiveRoute != "lan" {
		t.Fatalf("expected connected via lan, got %+v", st)
	}

	ov, err := mgr.Overview(context.Background())
	if err != nil {
		t.Fatalf("Overview failed: %v", err)
	}
	if len(ov.Containers) != 2 || ov.Containers[0].Name != "nginx-proxy" || ov.Containers[0].Health != "healthy" || ov.Containers[0].ComposeProject != "edge-stack" {
		t.Fatalf("unexpected containers: %+v", ov.Containers)
	}

	detail, err := mgr.InspectContainer(context.Background(), "abcdef1234567890")
	if err != nil || !detail.Running || detail.RestartPolicy != "unless-stopped" || len(detail.Mounts) != 1 {
		t.Fatalf("unexpected inspect detail: %+v err=%v", detail, err)
	}

	stats, err := mgr.ContainerStats(context.Background(), "abcdef1234567890")
	if err != nil {
		t.Fatalf("ContainerStats failed: %v", err)
	}
	if stats.CPUPercent < 49.9 || stats.CPUPercent > 50.1 {
		t.Fatalf("expected ~50%% CPU, got %.2f", stats.CPUPercent)
	}
	if stats.MemoryUsage != 200_000_000 || stats.MemoryPercent < 19.9 || stats.MemoryPercent > 20.1 {
		t.Fatalf("expected 200MB (20%%) memory, got %+v", stats)
	}

	if err := mgr.ContainerAction(context.Background(), "abcdef1234567890", "restart", false); err != nil {
		t.Fatalf("ContainerAction restart failed: %v", err)
	}

	logsResp, err := mgr.ContainerLogs(context.Background(), "abcdef1234567890", 50, true)
	if err != nil || len(logsResp.Lines) != 2 {
		t.Fatalf("expected 2 demuxed log lines, got %+v err=%v", logsResp, err)
	}
	if logsResp.Lines[0].Stream != "stdout" || logsResp.Lines[1].Stream != "stderr" {
		t.Fatalf("unexpected streams: %+v", logsResp.Lines)
	}

	imgs, err := mgr.ListImages(context.Background())
	if err != nil || len(imgs) != 1 {
		t.Fatalf("unexpected images: %+v err=%v", imgs, err)
	}
	if err := mgr.PullImage(context.Background(), "nginx:alpine"); err != nil {
		t.Fatalf("PullImage failed: %v", err)
	}
	pruneImg, err := mgr.PruneImages(context.Background())
	if err != nil || pruneImg.DeletedCount != 1 || pruneImg.SpaceReclaimed != 123456 {
		t.Fatalf("unexpected prune images: %+v err=%v", pruneImg, err)
	}

	vols, err := mgr.ListVolumes(context.Background())
	if err != nil || len(vols) != 1 || vols[0].Name != "pg_data" {
		t.Fatalf("unexpected volumes: %+v err=%v", vols, err)
	}
	pruneVol, err := mgr.PruneVolumes(context.Background())
	if err != nil || pruneVol.DeletedCount != 1 {
		t.Fatalf("unexpected prune volumes: %+v err=%v", pruneVol, err)
	}

	nets, err := mgr.ListNetworks(context.Background())
	if err != nil || len(nets) != 1 || nets[0].Subnet != "172.20.0.0/16" {
		t.Fatalf("unexpected networks: %+v err=%v", nets, err)
	}
	pruneNet, err := mgr.PruneNetworks(context.Background())
	if err != nil || pruneNet.DeletedCount != 1 {
		t.Fatalf("unexpected prune networks: %+v err=%v", pruneNet, err)
	}
}

func startMockSSHStreamlocalServer(t *testing.T, dockerAddr string, expectedSocket string) (string, func()) {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}

	srvCfg := &ssh.ServerConfig{
		PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			if c.User() == "ops" && string(pass) == "pass123" {
				return &ssh.Permissions{}, nil
			}
			return nil, fmt.Errorf("unauthorized")
		},
	}
	srvCfg.AddHostKey(signer)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}

	go func() {
		for {
			raw, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				sshConn, chans, reqs, err := ssh.NewServerConn(c, srvCfg)
				if err != nil {
					return
				}
				defer sshConn.Close()
				go ssh.DiscardRequests(reqs)

				for newChan := range chans {
					if newChan.ChannelType() != "direct-streamlocal@openssh.com" {
						_ = newChan.Reject(ssh.UnknownChannelType, "unsupported")
						continue
					}
					var payload struct {
						SocketPath string
						Reserved1  string
						Reserved2  uint32
					}
					if err := ssh.Unmarshal(newChan.ExtraData(), &payload); err != nil || payload.SocketPath != expectedSocket {
						_ = newChan.Reject(ssh.Prohibited, "bad socket path")
						continue
					}
					ch, chReqs, err := newChan.Accept()
					if err != nil {
						continue
					}
					go ssh.DiscardRequests(chReqs)

					go func() {
						defer ch.Close()
						upstream, dialErr := net.Dial("tcp", dockerAddr)
						if dialErr != nil {
							return
						}
						defer upstream.Close()
						go func() {
							_, _ = io.Copy(upstream, ch)
							_ = upstream.Close()
						}()
						_, _ = io.Copy(ch, upstream)
					}()
				}
			}(raw)
		}
	}()

	return ln.Addr().String(), func() { _ = ln.Close() }
}

func TestSSHSocketTunnelOverTailscaleDialer(t *testing.T) {
	dockerSrv := newMockDockerServer(t, "", nil)
	defer dockerSrv.Close()
	dockerAddr := strings.TrimPrefix(dockerSrv.URL, "http://")

	sshAddr, stopSSH := startMockSSHStreamlocalServer(t, dockerAddr, "/var/run/docker.sock")
	defer stopSSH()

	tsDialer := &fakeTSDialer{running: true, target: sshAddr}
	mgr := NewManager(tsDialer, nil)
	defer mgr.Stop()

	cfg := HostConfig{
		ID:            "ts-ssh-host",
		Name:          "Tailscale Docker Host",
		Mode:          "ssh_socket",
		RouteMode:     "tailscale",
		TailscaleHost: "100.64.10.20",
		Port:          22,
		SSHUser:       "ops",
		SSHAuthType:   "password",
		SSHPassword:   "pass123",
		SocketPath:    "/var/run/docker.sock",
	}

	st := mgr.Configure(context.Background(), cfg)
	if !st.Connected || st.ActiveRoute != "tailscale" {
		t.Fatalf("expected SSH socket connected via tailscale, got %+v", st)
	}

	ov, err := mgr.Overview(context.Background())
	if err != nil {
		t.Fatalf("Overview over SSH tunnel failed: %v", err)
	}
	if ov.HostInfo.Name != "lab-docker-01" || len(ov.Containers) != 2 {
		t.Fatalf("unexpected overview via SSH tunnel: %+v", ov)
	}

	tsDialer.mu.Lock()
	dialed := append([]string(nil), tsDialer.dialed...)
	tsDialer.mu.Unlock()
	if len(dialed) == 0 || dialed[0] != "100.64.10.20:22" {
		t.Fatalf("expected Tailscale dialer to dial 100.64.10.20:22, got %v", dialed)
	}
}

func TestWebSocketLiveLogsAndExecHijack(t *testing.T) {
	var resizedW, resizedH string
	var mu sync.Mutex
	dockerSrv := newMockDockerServer(t, "", func(w, h string) {
		mu.Lock()
		resizedW = w
		resizedH = h
		mu.Unlock()
	})
	defer dockerSrv.Close()

	host, portStr, _ := net.SplitHostPort(strings.TrimPrefix(dockerSrv.URL, "http://"))
	port, _ := strconv.Atoi(portStr)

	mgr := NewManager(nil, nil)
	defer mgr.Stop()
	mgr.Configure(context.Background(), HostConfig{
		ID:        "ws-host",
		Name:      "WS Docker",
		Mode:      "remote_api",
		RouteMode: "lan",
		LANHost:   host,
		Port:      port,
	})

	apiSrv := httptest.NewServer(mgr)
	defer apiSrv.Close()

	wsBase := "ws" + strings.TrimPrefix(apiSrv.URL, "http")

	// 1. Live logs WebSocket
	logConn, _, err := websocket.DefaultDialer.Dial(wsBase+"/ws/logs?container=abcdef1234567890&tail=50", nil)
	if err != nil {
		t.Fatalf("dial ws/logs failed: %v", err)
	}
	var gotLines []LogLine
	for i := 0; i < 2; i++ {
		var line LogLine
		if err := logConn.ReadJSON(&line); err != nil {
			t.Fatalf("read ws log line %d failed: %v", i, err)
		}
		gotLines = append(gotLines, line)
	}
	_ = logConn.Close()
	if gotLines[0].Stream != "stdout" || gotLines[1].Stream != "stderr" {
		t.Fatalf("unexpected ws log lines: %+v", gotLines)
	}

	// 2. Interactive Exec WebSocket + Resize
	execConn, _, err := websocket.DefaultDialer.Dial(wsBase+"/ws/exec?container=abcdef1234567890&cmd=/bin/sh&cols=80&rows=24", nil)
	if err != nil {
		t.Fatalf("dial ws/exec failed: %v", err)
	}
	defer execConn.Close()

	_, greeting, err := execConn.ReadMessage()
	if err != nil || !bytes.Contains(greeting, []byte("welcome# ")) {
		t.Fatalf("expected welcome prompt, got %q err=%v", string(greeting), err)
	}

	if err := execConn.WriteMessage(websocket.TextMessage, []byte(`{"type":"resize","cols":120,"rows":40}`)); err != nil {
		t.Fatalf("write resize failed: %v", err)
	}
	if err := execConn.WriteMessage(websocket.BinaryMessage, []byte("ls\n")); err != nil {
		t.Fatalf("write stdin failed: %v", err)
	}

	_, echoed, err := execConn.ReadMessage()
	if err != nil || string(echoed) != "echo:ls\n" {
		t.Fatalf("expected echoed stdin, got %q err=%v", string(echoed), err)
	}

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		w, h := resizedW, resizedH
		mu.Unlock()
		if w == "120" && h == "40" {
			return
		}
		time.Sleep(25 * time.Millisecond)
	}
	mu.Lock()
	t.Fatalf("expected resize 120x40, got %sx%s", resizedW, resizedH)
	mu.Unlock()
}

func TestParseComposeYAMLAndSSHComposeDiscoveryAndAction(t *testing.T) {
	sampleYAML := `
# Sample compose stack
name: MediaStack
services:
  jellyfin:
    image: "jellyfin/jellyfin:latest" # media server
    container_name: jellyfin_main
    restart: unless-stopped
  sonarr:
    image: lscr.io/linuxserver/sonarr:latest
  qbittorrent:
    image: lscr.io/linuxserver/qbittorrent:latest
`
	parsed := parseComposeYAML(sampleYAML, "media")
	if parsed.ProjectName != "mediastack" {
		t.Fatalf("expected project name mediastack, got %q", parsed.ProjectName)
	}
	if len(parsed.Services) != 3 {
		t.Fatalf("expected 3 services, got %+v", parsed.Services)
	}
	if parsed.Services[0].Name != "jellyfin" || parsed.Services[0].Image != "jellyfin/jellyfin:latest" || parsed.Services[0].ContainerName != "jellyfin_main" {
		t.Fatalf("unexpected service[0]: %+v", parsed.Services[0])
	}

	// Start mock Docker server + SSH server supporting both streamlocal & exec sessions.
	dockerSrv := newMockDockerServer(t, "", nil)
	defer dockerSrv.Close()
	dockerAddr := strings.TrimPrefix(dockerSrv.URL, "http://")

	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}

	var lastExecCmd string
	var cmdMu sync.Mutex

	srvCfg := &ssh.ServerConfig{
		PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			return &ssh.Permissions{}, nil
		},
	}
	srvCfg.AddHostKey(signer)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	go func() {
		for {
			raw, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				sshConn, chans, reqs, err := ssh.NewServerConn(c, srvCfg)
				if err != nil {
					return
				}
				defer sshConn.Close()
				go ssh.DiscardRequests(reqs)

				for newChan := range chans {
					switch newChan.ChannelType() {
					case "direct-streamlocal@openssh.com":
						ch, chReqs, err := newChan.Accept()
						if err != nil {
							continue
						}
						go ssh.DiscardRequests(chReqs)
						go func() {
							defer ch.Close()
							up, err := net.Dial("tcp", dockerAddr)
							if err != nil {
								return
							}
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
								if req.Type == "exec" {
									var execReq struct{ Command string }
									_ = ssh.Unmarshal(req.Payload, &execReq)
									_ = req.Reply(true, nil)

									if strings.Contains(execReq.Command, composeFileSentinelPrefix) {
										_, _ = fmt.Fprintf(ch, "%s/opt/docker/edge-stack/docker-compose.yml%s\nservices:\n  nginx:\n    image: nginx:alpine\n  worker:\n    image: alpine:3.20\n",
											composeFileSentinelPrefix, composeFileSentinelSuffix)
									} else {
										cmdMu.Lock()
										lastExecCmd = execReq.Command
										cmdMu.Unlock()
										_, _ = io.WriteString(ch, "Container edge-stack-worker-1 Started\n")
									}
									_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{Status: 0}))
									return
								}
							}
						}()
					default:
						_ = newChan.Reject(ssh.UnknownChannelType, "unsupported")
					}
				}
			}(raw)
		}
	}()

	host, portStr, _ := net.SplitHostPort(ln.Addr().String())
	port, _ := strconv.Atoi(portStr)

	mgr := NewManager(nil, nil)
	defer mgr.Stop()

	st := mgr.Configure(context.Background(), HostConfig{
		ID:           "compose-host",
		Name:         "Compose Host",
		Mode:         "ssh_socket",
		RouteMode:    "lan",
		LANHost:      host,
		Port:         port,
		SSHUser:      "root",
		SSHAuthType:  "password",
		SSHPassword:  "ok",
		ComposePaths: []string{"/opt/docker"},
	})
	if !st.Connected {
		t.Fatalf("expected connected, got %+v", st)
	}

	ov, err := mgr.Overview(context.Background())
	if err != nil {
		t.Fatalf("Overview failed: %v", err)
	}
	if len(ov.ComposeProjects) != 1 {
		t.Fatalf("expected 1 compose project, got %+v", ov.ComposeProjects)
	}
	proj := ov.ComposeProjects[0]
	if proj.ProjectName != "edge-stack" || proj.RunningCount != 1 || proj.MissingCount != 1 || !proj.CanControl {
		t.Fatalf("expected 1 running + 1 not_created in edge-stack, got %+v", proj)
	}

	res, err := mgr.RunComposeAction(context.Background(), ComposeActionRequest{
		ProjectName: "edge-stack",
		WorkingDir:  "/opt/docker/edge-stack",
		ComposeFile: "/opt/docker/edge-stack/docker-compose.yml",
		Action:      "up",
		Service:     "worker",
	})
	if err != nil || !res.OK {
		t.Fatalf("RunComposeAction failed: %+v err=%v", res, err)
	}
	cmdMu.Lock()
	gotCmd := lastExecCmd
	cmdMu.Unlock()
	if !strings.Contains(gotCmd, "up -d -- 'worker'") {
		t.Fatalf("unexpected compose command: %q", gotCmd)
	}

	pullUpRes, err := mgr.RunComposeAction(context.Background(), ComposeActionRequest{
		ProjectName: "edge-stack",
		WorkingDir:  "/opt/docker/edge-stack",
		ComposeFile: "/opt/docker/edge-stack/docker-compose.yml",
		Action:      "pull_up",
		Service:     "worker",
	})
	if err != nil || !pullUpRes.OK {
		t.Fatalf("RunComposeAction pull_up failed: %+v err=%v", pullUpRes, err)
	}
	cmdMu.Lock()
	gotPullUp := lastExecCmd
	cmdMu.Unlock()
	if !strings.Contains(gotPullUp, "pull -- 'worker'") || !strings.Contains(gotPullUp, "up -d -- 'worker'") {
		t.Fatalf("unexpected compose pull_up command: %q", gotPullUp)
	}

	svcDownRes, err := mgr.RunComposeAction(context.Background(), ComposeActionRequest{
		ProjectName: "edge-stack",
		WorkingDir:  "/opt/docker/edge-stack",
		ComposeFile: "/opt/docker/edge-stack/docker-compose.yml",
		Action:      "down",
		Service:     "worker",
	})
	if err != nil || !svcDownRes.OK {
		t.Fatalf("RunComposeAction single-service down failed: %+v err=%v", svcDownRes, err)
	}
	cmdMu.Lock()
	gotSvcDown := lastExecCmd
	cmdMu.Unlock()
	if !strings.Contains(gotSvcDown, "rm -s -f -- 'worker'") {
		t.Fatalf("unexpected single-service compose down command: %q", gotSvcDown)
	}

	// Verify daemon reload (systemctl daemon-reload), start, stop, restart commands over SSH
	reloadRes, err := mgr.RunDaemonAction(context.Background(), "reload")
	if err != nil || !reloadRes.OK {
		t.Fatalf("RunDaemonAction reload failed: %+v err=%v", reloadRes, err)
	}
	cmdMu.Lock()
	gotReload := lastExecCmd
	cmdMu.Unlock()
	if !strings.Contains(gotReload, "systemctl daemon-reload") {
		t.Fatalf("unexpected reload cmd: %q", gotReload)
	}

	if startRes, err := mgr.RunDaemonAction(context.Background(), "start"); err != nil || !startRes.OK {
		t.Fatalf("RunDaemonAction start failed: %+v err=%v", startRes, err)
	}
	if stopRes, err := mgr.RunDaemonAction(context.Background(), "stop"); err != nil || !stopRes.OK {
		t.Fatalf("RunDaemonAction stop failed: %+v err=%v", stopRes, err)
	}
	if restartRes, err := mgr.RunDaemonAction(context.Background(), "restart"); err != nil || !restartRes.OK {
		t.Fatalf("RunDaemonAction restart failed: %+v err=%v", restartRes, err)
	}

	// Verify host metrics parser
	sampleMetrics := strings.Join([]string{
		"HOSTNAME=lab-node",
		"OSNAME=Debian GNU/Linux 12 (bookworm)",
		"KERNEL=6.8.12",
		"ARCH=x86_64",
		"UPTIME=172800.5",
		"CORES=8",
		"LOAD=0.45 0.62 0.58 1/320 999",
		"IPS=192.168.1.50 100.64.0.10",
		"SVC=active",
		"MEM=16000000 8000000",
		"DISK_ROOT=100000000 40000000",
		"DISK_DOCKER=100000000 40000000",
		"CPU1=cpu  100 0 100 800 0 0 0 0 0 0",
		"CPU2=cpu  200 0 200 1000 0 0 0 0 0 0",
	}, "\n")
	hm := parseHostMetricsOutput(sampleMetrics)
	if hm.Hostname != "lab-node" || hm.ServiceStatus != "active" || hm.CPUCores != 8 || hm.MemPercent < 49.9 || hm.MemPercent > 50.1 || hm.DiskPercent < 39.9 || hm.DiskPercent > 40.1 || hm.CPUPercent < 49.9 || hm.CPUPercent > 50.1 {
		t.Fatalf("unexpected parsed HostMetrics: %+v", hm)
	}

	bindMounts, err := mgr.ListBindMounts(context.Background())
	if err != nil || len(bindMounts) != 1 || bindMounts[0].Source != "/opt/docker/nginx/conf" || len(bindMounts[0].Containers) != 1 {
		t.Fatalf("unexpected bindMounts: %+v err=%v", bindMounts, err)
	}
}

func TestCreateContainerWithAutoPullAndRetagImage(t *testing.T) {
	var pulled, started, tagged, deletedOld bool
	var createdCalls int

	mux := http.NewServeMux()
	mux.HandleFunc("/version", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"Version": "27.3.1", "ApiVersion": "1.47"})
	})
	mux.HandleFunc("/containers/create", func(w http.ResponseWriter, r *http.Request) {
		createdCalls++
		if createdCalls == 1 {
			w.WriteHeader(http.StatusNotFound)
			_, _ = w.Write([]byte(`{"message":"No such image: alpine:3.20"}`))
			return
		}
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body["Image"] != "alpine:3.20" {
			t.Errorf("expected image alpine:3.20, got %v", body["Image"])
		}
		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(map[string]any{"Id": "newcontainer999"})
	})
	mux.HandleFunc("/images/create", func(w http.ResponseWriter, r *http.Request) {
		pulled = true
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("{\"status\":\"Pulled\"}\n"))
	})
	mux.HandleFunc("/containers/newcontainer999/start", func(w http.ResponseWriter, r *http.Request) {
		started = true
		w.WriteHeader(http.StatusNoContent)
	})
	mux.HandleFunc("/images/sha256:img1/tag", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("repo") == "myrepo/app" && r.URL.Query().Get("tag") == "v2" {
			tagged = true
			w.WriteHeader(http.StatusCreated)
			return
		}
		w.WriteHeader(http.StatusBadRequest)
	})
	mux.HandleFunc("/images/myrepo%2Fapp:v1", func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodDelete {
			deletedOld = true
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`[{"Untagged":"myrepo/app:v1"}]`))
		}
	})
	mux.HandleFunc("/images/myrepo/app:v1", func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodDelete {
			deletedOld = true
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`[{"Untagged":"myrepo/app:v1"}]`))
		}
	})

	srv := httptest.NewServer(mux)
	defer srv.Close()
	host, portStr, _ := net.SplitHostPort(strings.TrimPrefix(srv.URL, "http://"))
	port, _ := strconv.Atoi(portStr)

	mgr := NewManager(nil, nil)
	defer mgr.Stop()
	mgr.Configure(context.Background(), HostConfig{
		ID:        "create-host",
		Name:      "Create Host",
		Mode:      "remote_api",
		RouteMode: "lan",
		LANHost:   host,
		Port:      port,
	})

	createRes, err := mgr.CreateContainer(context.Background(), CreateContainerRequest{
		Name:             "test-alpine",
		Image:            "alpine:3.20",
		AutoPull:         true,
		Ports:            []CreatePortBinding{{HostPort: "8088", ContainerPort: "80", Protocol: "tcp"}},
		Mounts:           []CreateMountBinding{{Source: "/tmp/data", Target: "/data", ReadOnly: true}},
		Env:              []string{"FOO=bar"},
		RestartPolicy:    "unless-stopped",
		StartImmediately: true,
	})
	if err != nil {
		t.Fatalf("CreateContainer failed: %v", err)
	}
	if createRes.ID != "newcontainer999" || !createRes.Pulled || !createRes.Started || !pulled || !started {
		t.Fatalf("unexpected CreateContainer result: %+v pulled=%v started=%v", createRes, pulled, started)
	}

	retagRes, err := mgr.RetagImage(context.Background(), "sha256:img1", RetagImageRequest{
		NewRepo:      "myrepo/app",
		NewTag:       "v2",
		OldRef:       "myrepo/app:v1",
		DeleteOldTag: true,
	})
	if err != nil {
		t.Fatalf("RetagImage failed: %v", err)
	}
	if !retagRes.OK || retagRes.NewRef != "myrepo/app:v2" || !retagRes.DeletedOld || !tagged || !deletedOld {
		t.Fatalf("unexpected RetagImage result: %+v tagged=%v deletedOld=%v", retagRes, tagged, deletedOld)
	}
}

func TestComposeReadValidateSaveAndUpdate(t *testing.T) {
	dockerSrv := newMockDockerServer(t, "", nil)
	defer dockerSrv.Close()
	dockerAddr := strings.TrimPrefix(dockerSrv.URL, "http://")

	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}

	var mu sync.Mutex
	var execHistory []string
	var execStdins []string
	failValidate := false

	srvCfg := &ssh.ServerConfig{
		PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			return &ssh.Permissions{}, nil
		},
	}
	srvCfg.AddHostKey(signer)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	sampleYAML := "services:\n  web:\n    image: nginx:alpine\n"
	sampleEnv := "PORT=8080\n"

	go func() {
		for {
			raw, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				sshConn, chans, reqs, err := ssh.NewServerConn(c, srvCfg)
				if err != nil {
					return
				}
				defer sshConn.Close()
				go ssh.DiscardRequests(reqs)

				for newChan := range chans {
					switch newChan.ChannelType() {
					case "direct-streamlocal@openssh.com":
						ch, chReqs, err := newChan.Accept()
						if err != nil {
							continue
						}
						go ssh.DiscardRequests(chReqs)
						go func() {
							defer ch.Close()
							up, err := net.Dial("tcp", dockerAddr)
							if err != nil {
								return
							}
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
								if req.Type == "exec" {
									var execReq struct{ Command string }
									_ = ssh.Unmarshal(req.Payload, &execReq)
									_ = req.Reply(true, nil)

									mu.Lock()
									shouldFailVal := failValidate
									mu.Unlock()

									stdinPayload := ""
									if strings.Contains(execReq.Command, "head -c") && !(shouldFailVal && strings.Contains(execReq.Command, "config -q")) {
										if data, rErr := io.ReadAll(ch); rErr == nil {
											stdinPayload = string(data)
										}
									}

									mu.Lock()
									execHistory = append(execHistory, execReq.Command)
									execStdins = append(execStdins, stdinPayload)
									mu.Unlock()

									exitCode := uint32(0)
									switch {
									case strings.Contains(execReq.Command, composeReadYamlMarker):
										_, _ = fmt.Fprintf(ch, "%s\n%s\n%s1\n%s\n%s\n",
											composeReadYamlMarker,
											base64.StdEncoding.EncodeToString([]byte(sampleYAML)),
											composeReadEnvExists,
											composeReadEnvMarker,
											base64.StdEncoding.EncodeToString([]byte(sampleEnv)),
										)
									case strings.Contains(execReq.Command, "config -q"):
										if shouldFailVal {
											_, _ = io.WriteString(ch, "yaml: line 3: mapping values are not allowed in this context\n")
											exitCode = 1
										}
									case strings.Contains(execReq.Command, "up -d"):
										_, _ = io.WriteString(ch, "Container web Recreated\nContainer web Started\n")
									}
									_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{Status: exitCode}))
									return
								}
							}
						}()
					default:
						_ = newChan.Reject(ssh.UnknownChannelType, "unsupported")
					}
				}
			}(raw)
		}
	}()

	host, portStr, _ := net.SplitHostPort(ln.Addr().String())
	port, _ := strconv.Atoi(portStr)

	mgr := NewManager(nil, nil)
	defer mgr.Stop()
	mgr.Configure(context.Background(), HostConfig{
		ID:          "edit-host",
		Name:        "Edit Host",
		Mode:        "ssh_socket",
		RouteMode:   "lan",
		LANHost:     host,
		Port:        port,
		SSHUser:     "root",
		SSHAuthType: "password",
		SSHPassword: "ok",
	})

	// 1. Read Compose + .env
	readRes, err := mgr.ReadComposeFile(context.Background(), ComposeFileRequest{
		WorkingDir:  "/opt/docker/demo",
		ComposeFile: "/opt/docker/demo/docker-compose.yml",
	})
	if err != nil {
		t.Fatalf("ReadComposeFile failed: %v", err)
	}
	if readRes.Content != sampleYAML || !readRes.EnvExists || readRes.EnvContent != sampleEnv {
		t.Fatalf("unexpected ReadComposeFile result: %+v", readRes)
	}

	// 2. Failed validation must block SaveAndApplyComposeFile
	mu.Lock()
	failValidate = true
	mu.Unlock()
	_, saveErr := mgr.SaveAndApplyComposeFile(context.Background(), ComposeSaveRequest{
		ProjectName:   "demo",
		WorkingDir:    "/opt/docker/demo",
		ComposeFile:   "/opt/docker/demo/docker-compose.yml",
		Content:       "services:\n  bad: [",
		ApplyUpdate:   true,
		RemoveOrphans: true,
	})
	if saveErr == nil || !strings.Contains(saveErr.Error(), "校验未通过") {
		t.Fatalf("expected validation failure to block save, got err=%v", saveErr)
	}

	// 3. Passing validation saves with .bak + pull + up -d --remove-orphans
	mu.Lock()
	failValidate = false
	execHistory = nil
	execStdins = nil
	mu.Unlock()

	saveRes, err := mgr.SaveAndApplyComposeFile(context.Background(), ComposeSaveRequest{
		ProjectName:   "demo",
		WorkingDir:    "/opt/docker/demo",
		ComposeFile:   "/opt/docker/demo/docker-compose.yml",
		Content:       sampleYAML,
		EnvContent:    "PORT=9090\n",
		SaveEnv:       true,
		ApplyUpdate:   true,
		PullBeforeUp:  true,
		RemoveOrphans: true,
	})
	if err != nil {
		t.Fatalf("SaveAndApplyComposeFile failed: %v", err)
	}
	if !saveRes.OK || !saveRes.Validated || !saveRes.Saved || !saveRes.Applied || !strings.Contains(saveRes.Output, "Recreated") {
		t.Fatalf("unexpected SaveAndApplyComposeFile result: %+v", saveRes)
	}

	mu.Lock()
	hist := append([]string(nil), execHistory...)
	stdins := append([]string(nil), execStdins...)
	mu.Unlock()
	if len(hist) != 3 {
		t.Fatalf("expected 3 SSH commands (validate, save, apply), got %d", len(hist))
	}
	if !strings.Contains(hist[0], "config -q") || !strings.Contains(hist[1], ".bak") || !strings.Contains(hist[2], "pull &&") || !strings.Contains(hist[2], "--remove-orphans") {
		t.Fatalf("unexpected SSH command sequence: %#v", hist)
	}
	expectedPayload := sampleYAML + "PORT=9090\n"
	if stdins[0] != expectedPayload || stdins[1] != expectedPayload {
		t.Fatalf("expected YAML+.env payload delivered over SSH stdin, got validate=%q save=%q", stdins[0], stdins[1])
	}
	if strings.Contains(hist[0], "PORT=9090") || strings.Contains(hist[1], "PORT=9090") {
		t.Fatalf("expected .env secret NOT to appear in SSH command line: %#v", hist)
	}

	// 4. Security validation checks: reject non-YAML files, invalid paths, and option-like service names.
	if _, err := validateComposeFilePath("/etc/passwd"); err == nil {
		t.Fatalf("expected non-yaml path /etc/passwd to be rejected")
	}
	if _, err := validateHostPath("relative/path"); err == nil {
		t.Fatalf("expected relative path to be rejected")
	}
	if _, err := validateHostPath("/opt/docker\nrm"); err == nil {
		t.Fatalf("expected newline in path to be rejected")
	}
	if _, err := validateComposeService("--force-recreate"); err == nil {
		t.Fatalf("expected leading-dash service name to be rejected")
	}
	if _, err := validateComposeService("web;id"); err == nil {
		t.Fatalf("expected metacharacter service name to be rejected")
	}
	if got, err := validateComposeService("web_app-1.0"); err != nil || got != "web_app-1.0" {
		t.Fatalf("expected valid service name to pass, got %q err=%v", got, err)
	}
}

func TestNormalizeImagePullRefAndPullWithOutput(t *testing.T) {
	cases := []struct {
		raw      string
		wantFull string
		wantRepo string
		wantTag  string
		digest   bool
		wantErr  bool
	}{
		{"dockerimages.isong.fun/calciumion/new-api", "dockerimages.isong.fun/calciumion/new-api:latest", "dockerimages.isong.fun/calciumion/new-api", "latest", false, false},
		{"docker pull dockerimages.isong.fun/calciumion/new-api:v1.2", "dockerimages.isong.fun/calciumion/new-api:v1.2", "dockerimages.isong.fun/calciumion/new-api", "v1.2", false, false},
		{"192.168.1.5:5000/team/app", "192.168.1.5:5000/team/app:latest", "192.168.1.5:5000/team/app", "latest", false, false},
		{"192.168.1.5:5000/team/app:2.0", "192.168.1.5:5000/team/app:2.0", "192.168.1.5:5000/team/app", "2.0", false, false},
		{"nginx", "nginx:latest", "nginx", "latest", false, false},
		{"dockerimages.isong.fun/calciumion/new-api@sha256:abcdef1234", "dockerimages.isong.fun/calciumion/new-api@sha256:abcdef1234", "dockerimages.isong.fun/calciumion/new-api@sha256:abcdef1234", "", true, false},
		{"nginx; rm -rf /", "", "", "", false, true},
		{"--all-tags", "", "", "", false, true},
	}

	for _, tc := range cases {
		full, repo, tag, isDigest, err := normalizeImagePullRef(tc.raw)
		if tc.wantErr {
			if err == nil {
				t.Fatalf("normalizeImagePullRef(%q) expected error, got %q", tc.raw, full)
			}
			continue
		}
		if err != nil {
			t.Fatalf("normalizeImagePullRef(%q) unexpected error: %v", tc.raw, err)
		}
		if full != tc.wantFull || repo != tc.wantRepo || tag != tc.wantTag || isDigest != tc.digest {
			t.Fatalf("normalizeImagePullRef(%q) = (%q,%q,%q,%v), want (%q,%q,%q,%v)",
				tc.raw, full, repo, tag, isDigest, tc.wantFull, tc.wantRepo, tc.wantTag, tc.digest)
		}
	}

	// Verify Remote API mode sends both fromImage & tag=latest and returns NDJSON log output.
	var gotFromImage, gotTag string
	mux := http.NewServeMux()
	mux.HandleFunc("/version", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"Version": "27.3.1", "ApiVersion": "1.47"})
	})
	mux.HandleFunc("/images/create", func(w http.ResponseWriter, r *http.Request) {
		gotFromImage = r.URL.Query().Get("fromImage")
		gotTag = r.URL.Query().Get("tag")
		_, _ = w.Write([]byte("{\"status\":\"Pulling from calciumion/new-api\",\"id\":\"latest\"}\n"))
		_, _ = w.Write([]byte("{\"status\":\"Digest: sha256:123456\"}\n"))
		_, _ = w.Write([]byte("{\"status\":\"Status: Downloaded newer image for dockerimages.isong.fun/calciumion/new-api:latest\"}\n"))
	})
	mux.HandleFunc("/containers/c123/restart", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	})
	mux.HandleFunc("/containers/c123/json", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"Id":     "c1234567890ab",
			"Name":   "/new-api",
			"Config": map[string]any{"Image": "dockerimages.isong.fun/calciumion/new-api:latest"},
			"State":  map[string]any{"Status": "running", "Running": true},
		})
	})

	srv := httptest.NewServer(mux)
	defer srv.Close()
	host, portStr, _ := net.SplitHostPort(strings.TrimPrefix(srv.URL, "http://"))
	port, _ := strconv.Atoi(portStr)

	mgr := NewManager(nil, nil)
	mgr.Configure(context.Background(), HostConfig{
		ID:        "remote-1",
		Name:      "Remote",
		Mode:      "remote_api",
		RouteMode: "lan",
		LANHost:   host,
		Port:      port,
	})

	pullRes, err := mgr.PullImageWithOutput(context.Background(), "dockerimages.isong.fun/calciumion/new-api")
	if err != nil {
		t.Fatalf("PullImageWithOutput failed: %v", err)
	}
	if gotFromImage != "dockerimages.isong.fun/calciumion/new-api" || gotTag != "latest" {
		t.Fatalf("expected fromImage=dockerimages.isong.fun/calciumion/new-api & tag=latest, got %q & %q", gotFromImage, gotTag)
	}
	if !pullRes.OK || !strings.Contains(pullRes.Output, "Digest: sha256:123456") {
		t.Fatalf("expected pull log output, got %+v", pullRes)
	}

	actRes, err := mgr.ContainerActionWithOutput(context.Background(), "c123", "restart", false)
	if err != nil {
		t.Fatalf("ContainerActionWithOutput failed: %v", err)
	}
	if !actRes.OK || !strings.Contains(actRes.Output, "new-api") || !strings.Contains(actRes.Output, "restart") {
		t.Fatalf("expected container action log output, got %+v", actRes)
	}

	// Verify /images/pull-stream emits NDJSON line events + done event in real time.
	req := httptest.NewRequest(http.MethodPost, "/images/pull-stream", strings.NewReader(`{"image":"dockerimages.isong.fun/calciumion/new-api"}`))
	rec := httptest.NewRecorder()
	mgr.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 from pull-stream, got %d: %s", rec.Code, rec.Body.String())
	}
	streamBody := rec.Body.String()
	if !strings.Contains(streamBody, `"type":"line"`) || !strings.Contains(streamBody, `"type":"done"`) || !strings.Contains(streamBody, "Digest: sha256:123456") {
		t.Fatalf("unexpected pull-stream NDJSON body: %s", streamBody)
	}
}
