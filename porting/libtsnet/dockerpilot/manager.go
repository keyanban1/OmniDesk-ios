package dockerpilot

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"me.wsen.scrcpy-tsnet/pve/applog"
	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

var wsUpgrader = websocket.Upgrader{
	ReadBufferSize:  4096,
	WriteBufferSize: 4096,
	CheckOrigin: func(r *http.Request) bool {
		return true
	},
}

// Manager coordinates Docker Engine connections, API requests, log streaming, and exec PTY sessions.
type Manager struct {
	mu        sync.Mutex
	dialer    tsadapter.Dialer
	logger    *applog.Logger
	active    *sessionTransport
	lastErr   string
	connected bool
	updatedAt time.Time
}

func NewManager(dialer tsadapter.Dialer, logger *applog.Logger) *Manager {
	return &Manager{
		dialer:    dialer,
		logger:    logger,
		updatedAt: time.Now(),
	}
}

func (m *Manager) Stop() {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.active != nil {
		m.active.close()
		m.active = nil
	}
	m.connected = false
}

func (m *Manager) ResetConnections() {
	m.mu.Lock()
	tr := m.active
	m.mu.Unlock()
	if tr != nil {
		tr.close()
	}
}

func (m *Manager) Configure(ctx context.Context, cfg HostConfig) ConnectionStatus {
	cfg.normalize()
	tr := newSessionTransport(cfg, m.dialer, m.logger)

	m.mu.Lock()
	old := m.active
	m.active = tr
	m.connected = false
	m.lastErr = ""
	m.updatedAt = time.Now()
	m.mu.Unlock()

	if old != nil {
		old.close()
	}

	// Probe version immediately to verify reachability & cache route.
	_, err := m.fetchVersion(ctx, tr)
	m.mu.Lock()
	if err != nil {
		m.connected = false
		m.lastErr = err.Error()
	} else {
		m.connected = true
		m.lastErr = ""
	}
	m.updatedAt = time.Now()
	m.mu.Unlock()

	if m.logger != nil {
		route, target, lat := tr.routeInfo()
		if err != nil {
			m.logger.Warn("docker", "configure host=%s mode=%s failed: %v", cfg.Name, cfg.Mode, err)
		} else {
			m.logger.Info("docker", "configured host=%s mode=%s route=%s target=%s (%dms)", cfg.Name, cfg.Mode, route, target, lat)
		}
	}
	return m.Status()
}

func (m *Manager) Status() ConnectionStatus {
	m.mu.Lock()
	tr := m.active
	connected := m.connected
	lastErr := m.lastErr
	updated := m.updatedAt
	m.mu.Unlock()

	if tr == nil {
		return ConnectionStatus{
			Configured: false,
			Connected:  false,
			UpdatedAt:  updated,
		}
	}
	route, target, lat := tr.routeInfo()
	return ConnectionStatus{
		Configured:   true,
		Connected:    connected,
		HostID:       tr.cfg.ID,
		HostName:     tr.cfg.Name,
		Mode:         tr.cfg.Mode,
		RouteMode:    tr.cfg.RouteMode,
		ActiveRoute:  route,
		ActiveTarget: target,
		LatencyMs:    lat,
		LastError:    lastErr,
		UpdatedAt:    updated,
	}
}

func (m *Manager) getActiveTransport() (*sessionTransport, error) {
	m.mu.Lock()
	tr := m.active
	m.mu.Unlock()
	if tr == nil {
		return nil, errors.New("尚未配置 Docker 宿主机，请先在「宿主机」页添加或选择一台主机")
	}
	return tr, nil
}

func (m *Manager) markResult(err error) {
	if errors.Is(err, context.Canceled) {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.updatedAt = time.Now()
	if err != nil {
		m.connected = false
		m.lastErr = err.Error()
	} else {
		m.connected = true
		m.lastErr = ""
	}
}

// Test probes a candidate HostConfig without changing the active transport.
func (m *Manager) Test(ctx context.Context, cfg HostConfig) TestResult {
	cfg.normalize()
	tr := newSessionTransport(cfg, m.dialer, m.logger)
	defer tr.close()

	start := time.Now()
	ver, err := m.fetchVersion(ctx, tr)
	if err != nil {
		route, target, _ := tr.routeInfo()
		return TestResult{
			Reachable: false,
			UsedRoute: route,
			Target:    target,
			LatencyMs: time.Since(start).Milliseconds(),
			Message:   err.Error(),
		}
	}

	info, _ := m.fetchInfo(ctx, tr)
	route, target, lat := tr.routeInfo()
	if lat <= 0 {
		lat = time.Since(start).Milliseconds()
	}

	return TestResult{
		Reachable:       true,
		UsedRoute:       route,
		Target:          target,
		LatencyMs:       lat,
		DockerVersion:   ver.Version,
		APIVersion:      ver.APIVersion,
		OperatingSystem: info.OperatingSystem,
		Hostname:        info.Name,
		ContainersTotal: info.Containers,
		RunningCount:    info.ContainersRunning,
		Message:         fmt.Sprintf("连接成功 · Docker %s · %d/%d 容器运行中", ver.Version, info.ContainersRunning, info.Containers),
	}
}

// MARK: - Raw Docker HTTP Helper

func (m *Manager) doDockerRequest(ctx context.Context, tr *sessionTransport, method, path string, body io.Reader, contentType string) (*http.Response, error) {
	fullURL := tr.baseURL() + path
	req, err := http.NewRequestWithContext(ctx, method, fullURL, body)
	if err != nil {
		return nil, err
	}
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	tr.applyAuthHeaders(req)

	resp, err := tr.getHTTPClient().Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode >= 400 {
		defer resp.Body.Close()
		errBody, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		msg := extractDockerError(errBody)
		if msg == "" {
			msg = resp.Status
		}
		return nil, fmt.Errorf("Docker API HTTP %d: %s", resp.StatusCode, msg)
	}
	return resp, nil
}

func extractDockerError(body []byte) string {
	var parsed struct {
		Message string `json:"message"`
	}
	if json.Unmarshal(body, &parsed) == nil && strings.TrimSpace(parsed.Message) != "" {
		return strings.TrimSpace(parsed.Message)
	}
	return strings.TrimSpace(string(body))
}

type dockerVersionRaw struct {
	Version    string `json:"Version"`
	APIVersion string `json:"ApiVersion"`
}

type dockerInfoRaw struct {
	Name              string `json:"Name"`
	ServerVersion     string `json:"ServerVersion"`
	OperatingSystem   string `json:"OperatingSystem"`
	OSType            string `json:"OSType"`
	Architecture      string `json:"Architecture"`
	KernelVersion     string `json:"KernelVersion"`
	NCPU              int    `json:"NCPU"`
	MemTotal          int64  `json:"MemTotal"`
	Containers        int    `json:"Containers"`
	ContainersRunning int    `json:"ContainersRunning"`
	ContainersPaused  int    `json:"ContainersPaused"`
	ContainersStopped int    `json:"ContainersStopped"`
	Images            int    `json:"Images"`
	Driver            string `json:"Driver"`
}

func (m *Manager) fetchVersion(ctx context.Context, tr *sessionTransport) (dockerVersionRaw, error) {
	resp, err := m.doDockerRequest(ctx, tr, http.MethodGet, "/version", nil, "")
	if err != nil {
		return dockerVersionRaw{}, err
	}
	defer resp.Body.Close()
	var out dockerVersionRaw
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return dockerVersionRaw{}, err
	}
	return out, nil
}

func (m *Manager) fetchInfo(ctx context.Context, tr *sessionTransport) (dockerInfoRaw, error) {
	resp, err := m.doDockerRequest(ctx, tr, http.MethodGet, "/info", nil, "")
	if err != nil {
		return dockerInfoRaw{}, err
	}
	defer resp.Body.Close()
	var out dockerInfoRaw
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return dockerInfoRaw{}, err
	}
	return out, nil
}

// MARK: - Overview & Containers

func (m *Manager) Overview(ctx context.Context) (OverviewResponse, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return OverviewResponse{}, err
	}

	var (
		info       dockerInfoRaw
		infoErr    error
		ver        dockerVersionRaw
		containers []ContainerSummary
		contErr    error
		wg         sync.WaitGroup
	)
	wg.Add(3)
	go func() {
		defer wg.Done()
		info, infoErr = m.fetchInfo(ctx, tr)
	}()
	go func() {
		defer wg.Done()
		ver, _ = m.fetchVersion(ctx, tr)
	}()
	go func() {
		defer wg.Done()
		containers, contErr = m.listContainersWithTransport(ctx, tr)
	}()
	wg.Wait()

	if infoErr != nil {
		m.markResult(infoErr)
		return OverviewResponse{}, infoErr
	}
	if contErr != nil {
		err = contErr
		m.markResult(err)
		return OverviewResponse{}, err
	}
	m.markResult(nil)

	hostInfo := HostInfoSummary{
		Name:              info.Name,
		ServerVersion:     info.ServerVersion,
		APIVersion:        ver.APIVersion,
		OperatingSystem:   info.OperatingSystem,
		OSType:            info.OSType,
		Architecture:      info.Architecture,
		KernelVersion:     info.KernelVersion,
		NCPU:              info.NCPU,
		MemTotal:          info.MemTotal,
		ContainersTotal:   info.Containers,
		ContainersRunning: info.ContainersRunning,
		ContainersPaused:  info.ContainersPaused,
		ContainersStopped: info.ContainersStopped,
		ImagesCount:       info.Images,
		StorageDriver:     info.Driver,
	}
	if hostInfo.ServerVersion == "" {
		hostInfo.ServerVersion = ver.Version
	}

	return OverviewResponse{
		Status:          m.Status(),
		HostInfo:        hostInfo,
		Containers:      containers,
		ComposeProjects: m.discoverComposeWithTransport(ctx, tr, containers),
	}, nil
}

func (m *Manager) ListContainers(ctx context.Context) ([]ContainerSummary, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return nil, err
	}
	list, err := m.listContainersWithTransport(ctx, tr)
	m.markResult(err)
	return list, err
}

func (m *Manager) listContainersWithTransport(ctx context.Context, tr *sessionTransport) ([]ContainerSummary, error) {
	resp, err := m.doDockerRequest(ctx, tr, http.MethodGet, "/containers/json?all=1", nil, "")
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	var rawList []struct {
		ID      string            `json:"Id"`
		Names   []string          `json:"Names"`
		Image   string            `json:"Image"`
		ImageID string            `json:"ImageID"`
		Command string            `json:"Command"`
		Created int64             `json:"Created"`
		State   string            `json:"State"`
		Status  string            `json:"Status"`
		Labels  map[string]string `json:"Labels"`
		Ports   []struct {
			IP          string `json:"IP"`
			PrivatePort int    `json:"PrivatePort"`
			PublicPort  int    `json:"PublicPort"`
			Type        string `json:"Type"`
		} `json:"Ports"`
		NetworkSettings struct {
			Networks map[string]json.RawMessage `json:"Networks"`
		} `json:"NetworkSettings"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&rawList); err != nil {
		return nil, err
	}

	out := make([]ContainerSummary, 0, len(rawList))
	for _, r := range rawList {
		name := r.ID
		if len(r.Names) > 0 {
			name = strings.TrimPrefix(r.Names[0], "/")
		}
		shortID := r.ID
		if len(shortID) > 12 {
			shortID = shortID[:12]
		}
		ports := make([]PortMapping, 0, len(r.Ports))
		for _, p := range r.Ports {
			ports = append(ports, PortMapping{
				IP:          p.IP,
				PrivatePort: p.PrivatePort,
				PublicPort:  p.PublicPort,
				Type:        p.Type,
			})
		}
		nets := make([]string, 0, len(r.NetworkSettings.Networks))
		for k := range r.NetworkSettings.Networks {
			nets = append(nets, k)
		}
		sort.Strings(nets)

		health := "none"
		lowerStatus := strings.ToLower(r.Status)
		switch {
		case strings.Contains(lowerStatus, "(unhealthy)"):
			health = "unhealthy"
		case strings.Contains(lowerStatus, "(healthy)"):
			health = "healthy"
		case strings.Contains(lowerStatus, "(health: starting)"):
			health = "starting"
		}

		out = append(out, ContainerSummary{
			ID:             r.ID,
			ShortID:        shortID,
			Name:           name,
			Image:          r.Image,
			ImageID:        r.ImageID,
			Command:        r.Command,
			Created:        r.Created,
			State:          strings.ToLower(r.State),
			Status:         r.Status,
			Health:         health,
			ComposeProject: r.Labels["com.docker.compose.project"],
			ComposeService: r.Labels["com.docker.compose.service"],
			Ports:          ports,
			Networks:       nets,
			Labels:         r.Labels,
		})
	}

	sort.Slice(out, func(i, j int) bool {
		// Running containers first, then alphabetical by name.
		ri := out[i].State == "running"
		rj := out[j].State == "running"
		if ri != rj {
			return ri
		}
		return strings.ToLower(out[i].Name) < strings.ToLower(out[j].Name)
	})
	return out, nil
}

func (m *Manager) InspectContainer(ctx context.Context, id string) (ContainerDetail, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return ContainerDetail{}, err
	}
	resp, err := m.doDockerRequest(ctx, tr, http.MethodGet, "/containers/"+url.PathEscape(id)+"/json", nil, "")
	if err != nil {
		m.markResult(err)
		return ContainerDetail{}, err
	}
	defer resp.Body.Close()
	m.markResult(nil)

	var raw struct {
		ID           string `json:"Id"`
		Name         string `json:"Name"`
		Created      string `json:"Created"`
		RestartCount int    `json:"RestartCount"`
		State        struct {
			Status     string `json:"Status"`
			Running    bool   `json:"Running"`
			Paused     bool   `json:"Paused"`
			Restarting bool   `json:"Restarting"`
			ExitCode   int    `json:"ExitCode"`
			StartedAt  string `json:"StartedAt"`
			FinishedAt string `json:"FinishedAt"`
			Health     *struct {
				Status string `json:"Status"`
				Log    []struct {
					Start    string `json:"Start"`
					ExitCode int    `json:"ExitCode"`
					Output   string `json:"Output"`
				} `json:"Log"`
			} `json:"Health"`
		} `json:"State"`
		HostConfig struct {
			RestartPolicy struct {
				Name string `json:"Name"`
			} `json:"RestartPolicy"`
		} `json:"HostConfig"`
		Config struct {
			Hostname   string            `json:"Hostname"`
			Image      string            `json:"Image"`
			WorkingDir string            `json:"WorkingDir"`
			User       string            `json:"User"`
			Cmd        []string          `json:"Cmd"`
			Entrypoint []string          `json:"Entrypoint"`
			Env        []string          `json:"Env"`
			Labels     map[string]string `json:"Labels"`
			Tty        bool              `json:"Tty"`
		} `json:"Config"`
		Mounts []struct {
			Type        string `json:"Type"`
			Name        string `json:"Name"`
			Source      string `json:"Source"`
			Destination string `json:"Destination"`
			RW          bool   `json:"RW"`
		} `json:"Mounts"`
		NetworkSettings struct {
			Ports map[string][]struct {
				HostIP   string `json:"HostIp"`
				HostPort string `json:"HostPort"`
			} `json:"Ports"`
			Networks map[string]struct {
				IPAddress  string `json:"IPAddress"`
				Gateway    string `json:"Gateway"`
				MacAddress string `json:"MacAddress"`
			} `json:"Networks"`
		} `json:"NetworkSettings"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&raw); err != nil {
		return ContainerDetail{}, err
	}

	shortID := raw.ID
	if len(shortID) > 12 {
		shortID = shortID[:12]
	}

	healthStatus := "none"
	var healthLog []string
	if raw.State.Health != nil {
		healthStatus = raw.State.Health.Status
		for _, entry := range raw.State.Health.Log {
			outText := strings.TrimSpace(entry.Output)
			if len(outText) > 200 {
				outText = outText[:200] + "…"
			}
			healthLog = append(healthLog, fmt.Sprintf("[%s] exit=%d %s", entry.Start, entry.ExitCode, outText))
		}
	}

	mounts := make([]ContainerMount, 0, len(raw.Mounts))
	for _, mt := range raw.Mounts {
		mounts = append(mounts, ContainerMount{
			Type:        mt.Type,
			Name:        mt.Name,
			Source:      mt.Source,
			Destination: mt.Destination,
			RW:          mt.RW,
		})
	}

	nets := make([]ContainerNetworkEndpoint, 0, len(raw.NetworkSettings.Networks))
	for name, ep := range raw.NetworkSettings.Networks {
		nets = append(nets, ContainerNetworkEndpoint{
			Name:       name,
			IPAddress:  ep.IPAddress,
			Gateway:    ep.Gateway,
			MacAddress: ep.MacAddress,
		})
	}
	sort.Slice(nets, func(i, j int) bool { return nets[i].Name < nets[j].Name })

	ports := make([]PortMapping, 0)
	for containerPortProto, bindings := range raw.NetworkSettings.Ports {
		parts := strings.SplitN(containerPortProto, "/", 2)
		priv, _ := strconv.Atoi(parts[0])
		proto := "tcp"
		if len(parts) == 2 {
			proto = parts[1]
		}
		if len(bindings) == 0 {
			ports = append(ports, PortMapping{PrivatePort: priv, Type: proto})
		} else {
			for _, b := range bindings {
				pub, _ := strconv.Atoi(b.HostPort)
				ports = append(ports, PortMapping{
					IP:          b.HostIP,
					PrivatePort: priv,
					PublicPort:  pub,
					Type:        proto,
				})
			}
		}
	}
	sort.Slice(ports, func(i, j int) bool { return ports[i].PrivatePort < ports[j].PrivatePort })

	if raw.Config.Cmd == nil {
		raw.Config.Cmd = []string{}
	}
	if raw.Config.Entrypoint == nil {
		raw.Config.Entrypoint = []string{}
	}
	if raw.Config.Env == nil {
		raw.Config.Env = []string{}
	}
	if raw.Config.Labels == nil {
		raw.Config.Labels = map[string]string{}
	}
	if healthLog == nil {
		healthLog = []string{}
	}

	return ContainerDetail{
		ID:            raw.ID,
		ShortID:       shortID,
		Name:          strings.TrimPrefix(raw.Name, "/"),
		Image:         raw.Config.Image,
		Created:       raw.Created,
		State:         strings.ToLower(raw.State.Status),
		Status:        raw.State.Status,
		Running:       raw.State.Running,
		Paused:        raw.State.Paused,
		Restarting:    raw.State.Restarting,
		StartedAt:     raw.State.StartedAt,
		FinishedAt:    raw.State.FinishedAt,
		ExitCode:      raw.State.ExitCode,
		RestartCount:  raw.RestartCount,
		RestartPolicy: raw.HostConfig.RestartPolicy.Name,
		HealthStatus:  healthStatus,
		HealthLog:     healthLog,
		Hostname:      raw.Config.Hostname,
		WorkingDir:    raw.Config.WorkingDir,
		User:          raw.Config.User,
		Cmd:           raw.Config.Cmd,
		Entrypoint:    raw.Config.Entrypoint,
		Env:           raw.Config.Env,
		Mounts:        mounts,
		Networks:      nets,
		Ports:         ports,
		Labels:        raw.Config.Labels,
		TTY:           raw.Config.Tty,
	}, nil
}

func (m *Manager) ContainerAction(ctx context.Context, id, action string, force bool) error {
	_, err := m.ContainerActionWithOutput(ctx, id, action, force)
	return err
}

func (m *Manager) ContainerActionWithOutput(ctx context.Context, id, action string, force bool) (OperationResult, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return OperationResult{}, err
	}

	actLower := strings.ToLower(strings.TrimSpace(action))
	escaped := url.PathEscape(id)
	method := http.MethodPost
	var apiPath string
	switch actLower {
	case "start":
		apiPath = "/containers/" + escaped + "/start"
	case "stop":
		apiPath = "/containers/" + escaped + "/stop?t=10"
	case "restart":
		apiPath = "/containers/" + escaped + "/restart?t=10"
	case "pause":
		apiPath = "/containers/" + escaped + "/pause"
	case "unpause":
		apiPath = "/containers/" + escaped + "/unpause"
	case "kill":
		apiPath = "/containers/" + escaped + "/kill"
	case "remove", "delete":
		method = http.MethodDelete
		if force {
			apiPath = "/containers/" + escaped + "?force=1"
		} else {
			apiPath = "/containers/" + escaped
		}
	default:
		return OperationResult{}, fmt.Errorf("不支持的容器操作: %s", action)
	}

	shortID := id
	if len(shortID) > 12 {
		shortID = shortID[:12]
	}

	var logLines []string
	logLines = append(logLines, fmt.Sprintf("[%s] 执行容器操作: %s (target=%s)", time.Now().Format("15:04:05"), actLower, shortID))
	logLines = append(logLines, fmt.Sprintf("→ %s %s", method, apiPath))

	startAt := time.Now()
	resp, err := m.doDockerRequest(ctx, tr, method, apiPath, nil, "")
	elapsedMs := time.Since(startAt).Milliseconds()
	if err != nil {
		m.markResult(err)
		logLines = append(logLines, fmt.Sprintf("✗ 失败 (%dms): %v", elapsedMs, err))
		return OperationResult{
			OK:      false,
			Action:  actLower,
			Target:  shortID,
			Output:  strings.Join(logLines, "\n"),
			Message: err.Error(),
		}, err
	}
	statusStr := resp.Status
	bodyBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	_ = resp.Body.Close()
	m.markResult(nil)

	logLines = append(logLines, fmt.Sprintf("✓ 完成: HTTP %s (%dms)", statusStr, elapsedMs))
	if trimmed := strings.TrimSpace(string(bodyBytes)); trimmed != "" {
		logLines = append(logLines, trimmed)
	}
	if actLower != "remove" && actLower != "delete" {
		if detail, iErr := m.InspectContainer(ctx, id); iErr == nil {
			logLines = append(logLines, fmt.Sprintf("当前状态: %s · 容器名: %s · 镜像: %s", detail.State, detail.Name, detail.Image))
		}
	}

	if m.logger != nil {
		m.logger.Info("docker", "container action=%s id=%s status=%s (%dms)", actLower, shortID, statusStr, elapsedMs)
	}
	return OperationResult{
		OK:      true,
		Action:  actLower,
		Target:  shortID,
		Output:  strings.Join(logLines, "\n"),
		Message: fmt.Sprintf("容器 %s 操作成功 (%dms)", actLower, elapsedMs),
	}, nil
}

// CreateContainer creates a Docker container (optionally pulling a missing image and starting it).
func (m *Manager) CreateContainer(ctx context.Context, req CreateContainerRequest) (CreateContainerResponse, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return CreateContainerResponse{}, err
	}
	imageRef := strings.TrimSpace(req.Image)
	if imageRef == "" {
		return CreateContainerResponse{}, errors.New("镜像名称不能为空")
	}

	exposedPorts := make(map[string]struct{})
	portBindings := make(map[string][]map[string]string)
	for _, p := range req.Ports {
		cPort := strings.TrimSpace(p.ContainerPort)
		if cPort == "" {
			continue
		}
		proto := strings.ToLower(strings.TrimSpace(p.Protocol))
		if proto != "udp" {
			proto = "tcp"
		}
		key := cPort + "/" + proto
		exposedPorts[key] = struct{}{}
		hPort := strings.TrimSpace(p.HostPort)
		if hPort != "" {
			binding := map[string]string{"HostPort": hPort}
			if ip := strings.TrimSpace(p.HostIP); ip != "" {
				binding["HostIp"] = ip
			}
			portBindings[key] = append(portBindings[key], binding)
		}
	}

	binds := make([]string, 0, len(req.Mounts))
	for _, mt := range req.Mounts {
		src := strings.TrimSpace(mt.Source)
		dst := strings.TrimSpace(mt.Target)
		if src == "" || dst == "" {
			continue
		}
		spec := src + ":" + dst
		if mt.ReadOnly {
			spec += ":ro"
		}
		binds = append(binds, spec)
	}

	envs := make([]string, 0, len(req.Env))
	for _, e := range req.Env {
		trimmed := strings.TrimSpace(e)
		if trimmed != "" {
			envs = append(envs, trimmed)
		}
	}

	restartName := strings.TrimSpace(req.RestartPolicy)
	if restartName == "" {
		restartName = "no"
	}
	restartPolicy := map[string]any{"Name": restartName}
	if restartName == "on-failure" {
		restartPolicy["MaximumRetryCount"] = 5
	}

	hostCfg := map[string]any{
		"Binds":         binds,
		"PortBindings":  portBindings,
		"RestartPolicy": restartPolicy,
		"Privileged":    req.Privileged,
	}
	if netMode := strings.TrimSpace(req.Network); netMode != "" {
		hostCfg["NetworkMode"] = netMode
	}

	bodyMap := map[string]any{
		"Image":        imageRef,
		"Env":          envs,
		"ExposedPorts": exposedPorts,
		"HostConfig":   hostCfg,
		"Tty":          req.TTY,
		"OpenStdin":    req.TTY,
	}
	if len(req.Cmd) > 0 {
		bodyMap["Cmd"] = req.Cmd
	}

	payloadBytes, err := json.Marshal(bodyMap)
	if err != nil {
		return CreateContainerResponse{}, err
	}

	createPath := "/containers/create"
	if name := strings.TrimSpace(req.Name); name != "" {
		createPath += "?name=" + url.QueryEscape(name)
	}

	pulled := false
	resp, err := m.doDockerRequest(ctx, tr, http.MethodPost, createPath, bytes.NewReader(payloadBytes), "application/json")
	if err != nil && req.AutoPull && strings.Contains(err.Error(), "HTTP 404") {
		if pullErr := m.PullImage(ctx, imageRef); pullErr != nil {
			return CreateContainerResponse{}, fmt.Errorf("自动拉取镜像 %s 失败: %w", imageRef, pullErr)
		}
		pulled = true
		resp, err = m.doDockerRequest(ctx, tr, http.MethodPost, createPath, bytes.NewReader(payloadBytes), "application/json")
	}
	if err != nil {
		m.markResult(err)
		return CreateContainerResponse{}, err
	}
	defer resp.Body.Close()

	var created struct {
		ID       string   `json:"Id"`
		Warnings []string `json:"Warnings"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&created); err != nil {
		return CreateContainerResponse{}, err
	}

	started := false
	if req.StartImmediately && created.ID != "" {
		if startErr := m.ContainerAction(ctx, created.ID, "start", false); startErr != nil {
			return CreateContainerResponse{
				ID:       created.ID,
				Started:  false,
				Pulled:   pulled,
				Warnings: append(created.Warnings, "容器已创建但启动失败: "+startErr.Error()),
			}, nil
		}
		started = true
	}

	if m.logger != nil {
		m.logger.Info("docker", "created container id=%s image=%s started=%v pulled=%v", created.ID, imageRef, started, pulled)
	}
	return CreateContainerResponse{
		ID:       created.ID,
		Started:  started,
		Pulled:   pulled,
		Warnings: created.Warnings,
	}, nil
}

// MARK: - Container Stats

func (m *Manager) ContainerStats(ctx context.Context, id string) (ContainerStats, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return ContainerStats{}, err
	}
	resp, err := m.doDockerRequest(ctx, tr, http.MethodGet, "/containers/"+url.PathEscape(id)+"/stats?stream=false", nil, "")
	if err != nil {
		return ContainerStats{}, err
	}
	defer resp.Body.Close()

	var raw struct {
		Read     string `json:"read"`
		PidsStats struct {
			Current uint64 `json:"current"`
		} `json:"pids_stats"`
		CPUStats struct {
			CPUUsage struct {
				TotalUsage  uint64   `json:"total_usage"`
				PercpuUsage []uint64 `json:"percpu_usage"`
			} `json:"cpu_usage"`
			SystemCPUUsage uint64 `json:"system_cpu_usage"`
			OnlineCPUs     uint32 `json:"online_cpus"`
		} `json:"cpu_stats"`
		PreCPUStats struct {
			CPUUsage struct {
				TotalUsage uint64 `json:"total_usage"`
			} `json:"cpu_usage"`
			SystemCPUUsage uint64 `json:"system_cpu_usage"`
		} `json:"precpu_stats"`
		MemoryStats struct {
			Usage uint64            `json:"usage"`
			Limit uint64            `json:"limit"`
			Stats map[string]uint64 `json:"stats"`
		} `json:"memory_stats"`
		Networks map[string]struct {
			RxBytes uint64 `json:"rx_bytes"`
			TxBytes uint64 `json:"tx_bytes"`
		} `json:"networks"`
		BlkioStats struct {
			IoServiceBytesRecursive []struct {
				Op    string `json:"op"`
				Value uint64 `json:"value"`
			} `json:"io_service_bytes_recursive"`
		} `json:"blkio_stats"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&raw); err != nil {
		return ContainerStats{}, err
	}

	onlineCPUs := raw.CPUStats.OnlineCPUs
	if onlineCPUs == 0 {
		onlineCPUs = uint32(len(raw.CPUStats.CPUUsage.PercpuUsage))
	}
	if onlineCPUs == 0 {
		onlineCPUs = 1
	}

	var cpuPercent float64
	if raw.CPUStats.CPUUsage.TotalUsage > raw.PreCPUStats.CPUUsage.TotalUsage &&
		raw.CPUStats.SystemCPUUsage > raw.PreCPUStats.SystemCPUUsage {
		cpuDelta := float64(raw.CPUStats.CPUUsage.TotalUsage - raw.PreCPUStats.CPUUsage.TotalUsage)
		sysDelta := float64(raw.CPUStats.SystemCPUUsage - raw.PreCPUStats.SystemCPUUsage)
		cpuPercent = (cpuDelta / sysDelta) * float64(onlineCPUs) * 100.0
	}

	memCache := raw.MemoryStats.Stats["inactive_file"]
	if memCache == 0 {
		memCache = raw.MemoryStats.Stats["cache"]
	}
	memUsage := raw.MemoryStats.Usage
	if memUsage > memCache {
		memUsage -= memCache
	}
	var memPercent float64
	if raw.MemoryStats.Limit > 0 {
		memPercent = (float64(memUsage) / float64(raw.MemoryStats.Limit)) * 100.0
	}

	var rxBytes, txBytes uint64
	for _, n := range raw.Networks {
		rxBytes += n.RxBytes
		txBytes += n.TxBytes
	}

	var blkRead, blkWrite uint64
	for _, b := range raw.BlkioStats.IoServiceBytesRecursive {
		switch strings.ToLower(b.Op) {
		case "read":
			blkRead += b.Value
		case "write":
			blkWrite += b.Value
		}
	}

	return ContainerStats{
		ContainerID:     id,
		CPUPercent:      cpuPercent,
		MemoryUsage:     memUsage,
		MemoryLimit:     raw.MemoryStats.Limit,
		MemoryPercent:   memPercent,
		NetworkRxBytes:  rxBytes,
		NetworkTxBytes:  txBytes,
		BlockReadBytes:  blkRead,
		BlockWriteBytes: blkWrite,
		PIDs:            raw.PidsStats.Current,
		OnlineCPUs:      onlineCPUs,
		ReadAt:          raw.Read,
	}, nil
}

// MARK: - Container Logs (One-Shot + Live WebSocket Stream)

func (m *Manager) ContainerLogs(ctx context.Context, id string, tail int, timestamps bool) (LogsResponse, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return LogsResponse{}, err
	}
	if tail <= 0 {
		tail = 200
	}
	tsFlag := "0"
	if timestamps {
		tsFlag = "1"
	}
	path := fmt.Sprintf("/containers/%s/logs?stdout=1&stderr=1&tail=%d&timestamps=%s", url.PathEscape(id), tail, tsFlag)
	resp, err := m.doDockerRequest(ctx, tr, http.MethodGet, path, nil, "")
	if err != nil {
		return LogsResponse{}, err
	}
	defer resp.Body.Close()

	rawBytes, err := io.ReadAll(io.LimitReader(resp.Body, 4*1024*1024))
	if err != nil {
		return LogsResponse{}, err
	}

	isMultiplexed := strings.Contains(resp.Header.Get("Content-Type"), "multiplexed-stream") || looksLikeDockerMultiplexed(rawBytes)
	lines := decodeDockerLogBytes(rawBytes, isMultiplexed)
	return LogsResponse{ContainerID: id, Lines: lines}, nil
}

func looksLikeDockerMultiplexed(b []byte) bool {
	if len(b) < 8 {
		return false
	}
	if (b[0] == 1 || b[0] == 2) && b[1] == 0 && b[2] == 0 && b[3] == 0 {
		size := binary.BigEndian.Uint32(b[4:8])
		return size > 0 && int(8+size) <= len(b)+4096
	}
	return false
}

func decodeDockerLogBytes(raw []byte, multiplexed bool) []LogLine {
	if !multiplexed {
		return splitLinesToLogLines("stdout", string(raw))
	}
	var out []LogLine
	offset := 0
	for offset+8 <= len(raw) {
		streamType := raw[offset]
		if (streamType != 0 && streamType != 1 && streamType != 2) || raw[offset+1] != 0 || raw[offset+2] != 0 || raw[offset+3] != 0 {
			// Fallback to raw text for remaining bytes if framing is unexpected.
			out = append(out, splitLinesToLogLines("stdout", string(raw[offset:]))...)
			break
		}
		size := int(binary.BigEndian.Uint32(raw[offset+4 : offset+8]))
		offset += 8
		if size < 0 || offset+size > len(raw) {
			if offset < len(raw) {
				stream := "stdout"
				if streamType == 2 {
					stream = "stderr"
				}
				out = append(out, splitLinesToLogLines(stream, string(raw[offset:]))...)
			}
			break
		}
		stream := "stdout"
		if streamType == 2 {
			stream = "stderr"
		}
		out = append(out, splitLinesToLogLines(stream, string(raw[offset:offset+size]))...)
		offset += size
	}
	if out == nil {
		out = []LogLine{}
	}
	return out
}

func splitLinesToLogLines(stream, text string) []LogLine {
	text = strings.ReplaceAll(text, "\r\n", "\n")
	parts := strings.Split(text, "\n")
	out := make([]LogLine, 0, len(parts))
	for _, p := range parts {
		if p == "" {
			continue
		}
		out = append(out, LogLine{Stream: stream, Text: p})
	}
	return out
}

func (m *Manager) serveLogsWebSocket(w http.ResponseWriter, r *http.Request) {
	tr, err := m.getActiveTransport()
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	containerID := strings.TrimSpace(r.URL.Query().Get("container"))
	if containerID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "container query param required"})
		return
	}
	tail := 200
	if tRaw := r.URL.Query().Get("tail"); tRaw != "" {
		if v, err := strconv.Atoi(tRaw); err == nil && v > 0 {
			tail = v
		}
	}
	tsFlag := "1"
	if r.URL.Query().Get("timestamps") == "0" {
		tsFlag = "0"
	}

	ws, err := wsUpgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	defer ws.Close()

	streamCtx, cancel := context.WithCancel(r.Context())
	defer cancel()

	// Monitor client close frames.
	go func() {
		defer cancel()
		for {
			if _, _, readErr := ws.ReadMessage(); readErr != nil {
				return
			}
		}
	}()

	// Use a dedicated HTTP client without the 35s request timeout for streaming follow=1.
	streamClient := &http.Client{
		Transport: tr.getHTTPClient().Transport,
		Timeout:   0,
	}
	logURL := fmt.Sprintf("%s/containers/%s/logs?stdout=1&stderr=1&follow=1&tail=%d&timestamps=%s",
		tr.baseURL(), url.PathEscape(containerID), tail, tsFlag)
	req, err := http.NewRequestWithContext(streamCtx, http.MethodGet, logURL, nil)
	if err != nil {
		_ = ws.WriteJSON(LogLine{Stream: "stderr", Text: "构造日志请求失败: " + err.Error()})
		return
	}
	tr.applyAuthHeaders(req)

	resp, err := streamClient.Do(req)
	if err != nil {
		_ = ws.WriteJSON(LogLine{Stream: "stderr", Text: "连接容器日志流失败: " + err.Error()})
		return
	}
	defer resp.Body.Close()

	if resp.StatusCode >= 400 {
		errBody, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
		_ = ws.WriteJSON(LogLine{Stream: "stderr", Text: fmt.Sprintf("Docker API HTTP %d: %s", resp.StatusCode, extractDockerError(errBody))})
		return
	}

	isMultiplexed := strings.Contains(resp.Header.Get("Content-Type"), "multiplexed-stream")
	br := bufio.NewReaderSize(resp.Body, 8192)

	if !isMultiplexed {
		if peek, peekErr := br.Peek(8); peekErr == nil && looksLikeDockerMultiplexed(peek) {
			isMultiplexed = true
		}
	}

	if isMultiplexed {
		hdr := make([]byte, 8)
		for {
			if _, err := io.ReadFull(br, hdr); err != nil {
				return
			}
			stream := "stdout"
			if hdr[0] == 2 {
				stream = "stderr"
			}
			size := int(binary.BigEndian.Uint32(hdr[4:8]))
			if size <= 0 {
				continue
			}
			if size > 2*1024*1024 {
				return
			}
			payload := make([]byte, size)
			if _, err := io.ReadFull(br, payload); err != nil {
				return
			}
			for _, line := range splitLinesToLogLines(stream, string(payload)) {
				if writeErr := ws.WriteJSON(line); writeErr != nil {
					return
				}
			}
		}
	} else {
		for {
			lineStr, err := br.ReadString('\n')
			if len(lineStr) > 0 {
				clean := strings.TrimRight(lineStr, "\r\n")
				if writeErr := ws.WriteJSON(LogLine{Stream: "stdout", Text: clean}); writeErr != nil {
					return
				}
			}
			if err != nil {
				return
			}
		}
	}
}

// MARK: - Interactive Container Exec Terminal (WebSocket <-> Docker Hijacked PTY)

func (m *Manager) serveExecWebSocket(w http.ResponseWriter, r *http.Request) {
	tr, err := m.getActiveTransport()
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	containerID := strings.TrimSpace(r.URL.Query().Get("container"))
	if containerID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "container query param required"})
		return
	}
	cmdStr := strings.TrimSpace(r.URL.Query().Get("cmd"))
	if cmdStr == "" {
		cmdStr = "/bin/sh"
	}
	cols, _ := strconv.Atoi(r.URL.Query().Get("cols"))
	rows, _ := strconv.Atoi(r.URL.Query().Get("rows"))

	ws, err := wsUpgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	defer ws.Close()

	// 1. Create exec instance on Docker Engine.
	cmdParts := strings.Fields(cmdStr)
	if len(cmdParts) == 0 {
		cmdParts = []string{"/bin/sh"}
	}
	createPayload, _ := json.Marshal(map[string]any{
		"AttachStdin":  true,
		"AttachStdout": true,
		"AttachStderr": true,
		"Tty":          true,
		"Cmd":          cmdParts,
		"Env":          []string{"TERM=xterm-256color"},
	})

	createResp, err := m.doDockerRequest(r.Context(), tr, http.MethodPost,
		"/containers/"+url.PathEscape(containerID)+"/exec",
		bytes.NewReader(createPayload), "application/json")
	if err != nil {
		_ = ws.WriteMessage(websocket.BinaryMessage, []byte("\r\n\x1b[31m[DockerPilot] 创建 Exec 会话失败: "+err.Error()+"\x1b[0m\r\n"))
		return
	}
	var execCreated struct {
		ID string `json:"Id"`
	}
	decodeErr := json.NewDecoder(createResp.Body).Decode(&execCreated)
	_ = createResp.Body.Close()
	if decodeErr != nil || execCreated.ID == "" {
		_ = ws.WriteMessage(websocket.BinaryMessage, []byte("\r\n\x1b[31m[DockerPilot] 无法获取 Exec ID\x1b[0m\r\n"))
		return
	}

	// 2. Dial raw Docker Engine connection and hijack POST /exec/{id}/start.
	rawConn, err := tr.dialDockerRaw(r.Context())
	if err != nil {
		_ = ws.WriteMessage(websocket.BinaryMessage, []byte("\r\n\x1b[31m[DockerPilot] 打开容器终端隧道失败: "+err.Error()+"\x1b[0m\r\n"))
		return
	}
	defer rawConn.Close()

	startBody := []byte(`{"Detach":false,"Tty":true}`)
	var reqBuf bytes.Buffer
	fmt.Fprintf(&reqBuf, "POST /exec/%s/start HTTP/1.1\r\n", url.PathEscape(execCreated.ID))
	fmt.Fprintf(&reqBuf, "Host: docker\r\n")
	fmt.Fprintf(&reqBuf, "Content-Type: application/json\r\n")
	fmt.Fprintf(&reqBuf, "Connection: Upgrade\r\n")
	fmt.Fprintf(&reqBuf, "Upgrade: tcp\r\n")
	if tr.cfg.Mode == "remote_api" && strings.TrimSpace(tr.cfg.AuthHeaderName) != "" && tr.cfg.AuthHeaderValue != "" {
		cleanName := strings.NewReplacer("\r", "", "\n", "").Replace(strings.TrimSpace(tr.cfg.AuthHeaderName))
		cleanVal := strings.NewReplacer("\r", "", "\n", "").Replace(tr.cfg.AuthHeaderValue)
		if cleanName != "" {
			fmt.Fprintf(&reqBuf, "%s: %s\r\n", cleanName, cleanVal)
		}
	}
	fmt.Fprintf(&reqBuf, "Content-Length: %d\r\n\r\n", len(startBody))
	reqBuf.Write(startBody)

	if _, err := rawConn.Write(reqBuf.Bytes()); err != nil {
		_ = ws.WriteMessage(websocket.BinaryMessage, []byte("\r\n\x1b[31m[DockerPilot] 启动 Exec 失败: "+err.Error()+"\x1b[0m\r\n"))
		return
	}

	br := bufio.NewReaderSize(rawConn, 8192)
	dummyReq, _ := http.NewRequest(http.MethodPost, "/exec/"+execCreated.ID+"/start", nil)
	httpResp, err := http.ReadResponse(br, dummyReq)
	if err != nil {
		_ = ws.WriteMessage(websocket.BinaryMessage, []byte("\r\n\x1b[31m[DockerPilot] 读取 Exec 响应失败: "+err.Error()+"\x1b[0m\r\n"))
		return
	}
	if httpResp.StatusCode != http.StatusSwitchingProtocols && httpResp.StatusCode != http.StatusOK {
		errBytes, _ := io.ReadAll(io.LimitReader(httpResp.Body, 2048))
		_ = ws.WriteMessage(websocket.BinaryMessage, []byte(fmt.Sprintf("\r\n\x1b[31m[DockerPilot] Exec 启动拒绝 HTTP %d: %s\x1b[0m\r\n", httpResp.StatusCode, extractDockerError(errBytes))))
		return
	}

	if cols > 0 && rows > 0 {
		go m.resizeExec(context.Background(), tr, execCreated.ID, cols, rows)
	}

	if m.logger != nil {
		m.logger.Info("docker", "exec terminal started container=%s cmd=%s", containerID, cmdStr)
	}

	done := make(chan struct{})
	var closeOnce sync.Once
	var wsWriteMu sync.Mutex
	finish := func() {
		closeOnce.Do(func() {
			close(done)
			_ = rawConn.Close()
			wsWriteMu.Lock()
			_ = ws.WriteControl(
				websocket.CloseMessage,
				websocket.FormatCloseMessage(websocket.CloseNormalClosure, "exec ended"),
				time.Now().Add(time.Second),
			)
			wsWriteMu.Unlock()
			_ = ws.Close()
		})
	}

	// Container PTY -> WebSocket
	go func() {
		defer finish()
		buf := make([]byte, 4096)
		for {
			n, readErr := br.Read(buf)
			if n > 0 {
				wsWriteMu.Lock()
				writeErr := ws.WriteMessage(websocket.BinaryMessage, buf[:n])
				wsWriteMu.Unlock()
				if writeErr != nil {
					return
				}
			}
			if readErr != nil {
				return
			}
		}
	}()

	// WebSocket -> Container PTY (+ resize control messages)
	for {
		msgType, data, readErr := ws.ReadMessage()
		if readErr != nil {
			finish()
			return
		}
		if msgType == websocket.TextMessage && len(data) > 0 && data[0] == '{' {
			var ctrl struct {
				Type string `json:"type"`
				Cols int    `json:"cols"`
				Rows int    `json:"rows"`
			}
			if json.Unmarshal(data, &ctrl) == nil && ctrl.Type == "resize" && ctrl.Cols > 0 && ctrl.Rows > 0 {
				go m.resizeExec(context.Background(), tr, execCreated.ID, ctrl.Cols, ctrl.Rows)
				continue
			}
		}
		if len(data) > 0 {
			if _, writeErr := rawConn.Write(data); writeErr != nil {
				finish()
				return
			}
		}
	}
}

func (m *Manager) resizeExec(ctx context.Context, tr *sessionTransport, execID string, cols, rows int) {
	resizeCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	path := fmt.Sprintf("/exec/%s/resize?h=%d&w=%d", url.PathEscape(execID), rows, cols)
	resp, err := m.doDockerRequest(resizeCtx, tr, http.MethodPost, path, nil, "")
	if err == nil {
		_ = resp.Body.Close()
	}
}

// MARK: - Images, Volumes, Networks

func (m *Manager) ListImages(ctx context.Context) ([]ImageSummary, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return nil, err
	}
	resp, err := m.doDockerRequest(ctx, tr, http.MethodGet, "/images/json", nil, "")
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	var rawList []struct {
		ID         string   `json:"Id"`
		RepoTags   []string `json:"RepoTags"`
		Size       int64    `json:"Size"`
		Created    int64    `json:"Created"`
		Containers int64    `json:"Containers"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&rawList); err != nil {
		return nil, err
	}

	out := make([]ImageSummary, 0, len(rawList))
	for _, r := range rawList {
		trimmed := strings.TrimPrefix(r.ID, "sha256:")
		shortID := trimmed
		if len(shortID) > 12 {
			shortID = shortID[:12]
		}
		tags := r.RepoTags
		dangling := len(tags) == 0 || (len(tags) == 1 && tags[0] == "<none>:<none>")
		if len(tags) == 0 {
			tags = []string{"<none>:<none>"}
		}
		out = append(out, ImageSummary{
			ID:         r.ID,
			ShortID:    shortID,
			RepoTags:   tags,
			Size:       r.Size,
			Created:    r.Created,
			Containers: r.Containers,
			Dangling:   dangling,
		})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Created > out[j].Created })
	return out, nil
}

// normalizeImagePullRef validates and splits a Docker image reference for pulling.
// Importantly, if no explicit tag or @sha256 digest is provided (e.g.
// "dockerimages.isong.fun/calciumion/new-api"), it defaults tag to "latest" so Docker Engine's
// /images/create API does NOT attempt to pull all tags (/v2/<repo>/tags/list), which many
// custom registries and mirror proxies reject.
func normalizeImagePullRef(raw string) (fullRef, repo, tag string, isDigest bool, err error) {
	s := strings.TrimSpace(raw)
	// Gracefully strip accidental "docker pull " prefix if pasted directly.
	if len(s) >= 12 && strings.EqualFold(s[:12], "docker pull ") {
		s = strings.TrimSpace(s[12:])
	}
	if s == "" {
		return "", "", "", false, errors.New("镜像名称不能为空")
	}
	if strings.HasPrefix(s, "-") {
		return "", "", "", false, errors.New("镜像名称不能以 '-' 开头")
	}
	for _, r := range s {
		if r <= 0x20 || r == 0x7f || strings.ContainsRune("'\";&|`$()<>\\", r) {
			return "", "", "", false, fmt.Errorf("镜像名称包含非法字符: %q", r)
		}
	}

	if idx := strings.Index(s, "@"); idx >= 0 {
		repoPart := s[:idx]
		digestPart := s[idx+1:]
		if repoPart == "" || !strings.Contains(digestPart, ":") {
			return "", "", "", false, errors.New("镜像 Digest 格式无效")
		}
		return s, s, "", true, nil
	}

	lastSlash := strings.LastIndex(s, "/")
	lastColon := strings.LastIndex(s, ":")
	if lastColon > lastSlash {
		repo = s[:lastColon]
		tag = s[lastColon+1:]
		if repo == "" {
			return "", "", "", false, errors.New("镜像仓库名不能为空")
		}
		if tag == "" {
			tag = "latest"
		}
		return repo + ":" + tag, repo, tag, false, nil
	}

	// No explicit tag -> default to :latest
	return s + ":latest", s, "latest", false, nil
}

func (m *Manager) PullImage(ctx context.Context, imageRef string) error {
	_, err := m.PullImageWithOutput(ctx, imageRef)
	return err
}

func (m *Manager) PullImageWithOutput(ctx context.Context, imageRef string) (OperationResult, error) {
	return m.PullImageStream(ctx, imageRef, nil)
}

func (m *Manager) PullImageStream(ctx context.Context, imageRef string, onLine func(string)) (OperationResult, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return OperationResult{}, err
	}
	fullRef, repo, tag, isDigest, err := normalizeImagePullRef(imageRef)
	if err != nil {
		return OperationResult{}, err
	}

	var logMu sync.Mutex
	var logLines []string
	lastLine := ""
	appendLine := func(line string) {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			return
		}
		logMu.Lock()
		if trimmed == lastLine {
			logMu.Unlock()
			return
		}
		lastLine = trimmed
		if len(logLines) < 400 {
			logLines = append(logLines, trimmed)
		}
		logMu.Unlock()
		if onLine != nil {
			onLine(trimmed)
		}
	}

	// In SSH mode, prefer running `docker pull -- <fullRef>` on the host first so custom/private
	// registries automatically inherit host ~/.docker/config.json auth, credential helpers,
	// daemon mirrors, and stream real-time progress logs.
	if tr.cfg.Mode == "ssh_socket" {
		pullCtx, cancel := context.WithTimeout(ctx, 5*time.Minute)
		defer cancel()

		startAt := time.Now()
		appendLine(fmt.Sprintf("[%s] $ docker pull %s", startAt.Format("15:04:05"), fullRef))
		cmd := fmt.Sprintf("docker pull -- %s", shellQuote(fullRef))

		var capturedLines []string
		sshErr := m.runSSHCommandStream(pullCtx, tr, cmd, func(line string) {
			capturedLines = append(capturedLines, line)
			appendLine(line)
		})
		elapsedMs := time.Since(startAt).Milliseconds()
		trimmedOut := strings.TrimSpace(strings.Join(capturedLines, "\n"))

		if sshErr == nil {
			appendLine(fmt.Sprintf("✓ 拉取完成 (%dms)", elapsedMs))
			if m.logger != nil {
				m.logger.Info("docker", "pulled image via ssh cli %s (%dms)", fullRef, elapsedMs)
			}
			return OperationResult{
				OK:      true,
				Action:  "pull",
				Target:  fullRef,
				Output:  strings.Join(logLines, "\n"),
				Message: fmt.Sprintf("镜像 %s 拉取完成", fullRef),
			}, nil
		}

		lowerOut := strings.ToLower(trimmedOut)
		cliMissing := strings.Contains(lowerOut, "command not found") || (strings.Contains(lowerOut, "not found") && strings.Contains(lowerOut, "docker"))
		if !cliMissing {
			errMsg := sshErr.Error()
			if trimmedOut != "" {
				errMsg = trimmedOut
			}
			appendLine(fmt.Sprintf("✗ 拉取失败 (%dms): %s", elapsedMs, errMsg))
			if m.logger != nil {
				m.logger.Warn("docker", "ssh docker pull %s failed: %v", fullRef, sshErr)
			}
			return OperationResult{
				OK:      false,
				Action:  "pull",
				Target:  fullRef,
				Output:  strings.Join(logLines, "\n"),
				Message: errMsg,
			}, fmt.Errorf("拉取镜像 %s 失败: %s", fullRef, errMsg)
		}
		appendLine("未检测到宿主机 docker CLI，自动切换至 Docker Engine HTTP API 拉取…")
	}

	// Remote API mode (or SSH fallback when docker CLI is unavailable):
	// Always pass explicit fromImage + tag so custom registries don't fail on tags/list.
	pullURL := tr.baseURL() + "/images/create?fromImage=" + url.QueryEscape(repo)
	if !isDigest && tag != "" {
		pullURL += "&tag=" + url.QueryEscape(tag)
	}

	startAt := time.Now()
	appendLine(fmt.Sprintf("[%s] POST /images/create (%s)", startAt.Format("15:04:05"), fullRef))

	pullClient := &http.Client{
		Transport: tr.getHTTPClient().Transport,
		Timeout:   5 * time.Minute,
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, pullURL, nil)
	if err != nil {
		return OperationResult{}, err
	}
	tr.applyAuthHeaders(req)
	resp, err := pullClient.Do(req)
	if err != nil {
		appendLine("✗ 请求失败: " + err.Error())
		return OperationResult{
			OK:      false,
			Action:  "pull",
			Target:  fullRef,
			Output:  strings.Join(logLines, "\n"),
			Message: err.Error(),
		}, err
	}
	defer resp.Body.Close()

	if resp.StatusCode >= 400 {
		errBody, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		errText := extractDockerError(errBody)
		appendLine(fmt.Sprintf("✗ Docker API HTTP %d: %s", resp.StatusCode, errText))
		return OperationResult{
			OK:      false,
			Action:  "pull",
			Target:  fullRef,
			Output:  strings.Join(logLines, "\n"),
			Message: errText,
		}, fmt.Errorf("Docker API HTTP %d: %s", resp.StatusCode, errText)
	}

	// Stream NDJSON pull progress events line-by-line in real time.
	scanner := bufio.NewScanner(resp.Body)
	scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	lastProgressEmit := make(map[string]time.Time)
	for scanner.Scan() {
		var evt struct {
			Status      string `json:"status"`
			ID          string `json:"id"`
			Progress    string `json:"progress"`
			Error       string `json:"error"`
			ErrorDetail struct {
				Message string `json:"message"`
			} `json:"errorDetail"`
		}
		if json.Unmarshal(scanner.Bytes(), &evt) != nil {
			continue
		}
		errMsg := strings.TrimSpace(evt.Error)
		if errMsg == "" {
			errMsg = strings.TrimSpace(evt.ErrorDetail.Message)
		}
		if errMsg != "" {
			appendLine("✗ " + errMsg)
			return OperationResult{
				OK:      false,
				Action:  "pull",
				Target:  fullRef,
				Output:  strings.Join(logLines, "\n"),
				Message: errMsg,
			}, errors.New(errMsg)
		}
		st := strings.TrimSpace(evt.Status)
		if st == "" {
			continue
		}
		// Throttle noisy byte-by-byte Downloading/Extracting ticks per layer to ~1/sec so live UI stays smooth.
		if st == "Downloading" || st == "Extracting" {
			key := evt.ID + "|" + st
			now := time.Now()
			if prev, ok := lastProgressEmit[key]; ok && now.Sub(prev) < 900*time.Millisecond {
				continue
			}
			lastProgressEmit[key] = now
		}
		line := st
		if evt.ID != "" {
			line = evt.ID + ": " + st
		}
		if prog := strings.TrimSpace(evt.Progress); prog != "" {
			line += " " + prog
		}
		appendLine(line)
	}
	if scanErr := scanner.Err(); scanErr != nil {
		appendLine("✗ 读取拉取响应流中断: " + scanErr.Error())
		return OperationResult{
			OK:      false,
			Action:  "pull",
			Target:  fullRef,
			Output:  strings.Join(logLines, "\n"),
			Message: scanErr.Error(),
		}, scanErr
	}

	elapsedMs := time.Since(startAt).Milliseconds()
	appendLine(fmt.Sprintf("✓ 拉取完成 (%dms)", elapsedMs))
	if m.logger != nil {
		m.logger.Info("docker", "pulled image %s (%dms)", fullRef, elapsedMs)
	}
	return OperationResult{
		OK:      true,
		Action:  "pull",
		Target:  fullRef,
		Output:  strings.Join(logLines, "\n"),
		Message: fmt.Sprintf("镜像 %s 拉取完成", fullRef),
	}, nil
}

// RetagImage applies a new repo:tag to an image and optionally untags the old reference.
func (m *Manager) RetagImage(ctx context.Context, id string, req RetagImageRequest) (RetagImageResult, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return RetagImageResult{}, err
	}
	newRepo := strings.TrimSpace(req.NewRepo)
	newTag := strings.TrimSpace(req.NewTag)
	if newRepo == "" {
		return RetagImageResult{}, errors.New("新仓库名不能为空")
	}
	if newTag == "" {
		newTag = "latest"
	}

	tagPath := fmt.Sprintf("/images/%s/tag?repo=%s&tag=%s",
		url.PathEscape(id), url.QueryEscape(newRepo), url.QueryEscape(newTag))
	resp, err := m.doDockerRequest(ctx, tr, http.MethodPost, tagPath, nil, "")
	if err != nil {
		return RetagImageResult{}, err
	}
	_, _ = io.Copy(io.Discard, resp.Body)
	_ = resp.Body.Close()

	newRef := newRepo + ":" + newTag
	deletedOld := false
	warning := ""

	oldRef := strings.TrimSpace(req.OldRef)
	if req.DeleteOldTag && oldRef != "" && oldRef != "<none>:<none>" && oldRef != newRef {
		delPath := "/images/" + url.PathEscape(oldRef)
		delResp, delErr := m.doDockerRequest(ctx, tr, http.MethodDelete, delPath, nil, "")
		if delErr != nil {
			warning = "新 Tag 已添加，但移除原 Tag 失败: " + delErr.Error()
		} else {
			_, _ = io.Copy(io.Discard, delResp.Body)
			_ = delResp.Body.Close()
			deletedOld = true
		}
	}

	if m.logger != nil {
		m.logger.Info("docker", "retagged image %s -> %s (deletedOld=%v)", id, newRef, deletedOld)
	}
	return RetagImageResult{
		OK:         true,
		NewRef:     newRef,
		DeletedOld: deletedOld,
		Warning:    warning,
	}, nil
}

func (m *Manager) RemoveImage(ctx context.Context, id string, force bool) error {
	tr, err := m.getActiveTransport()
	if err != nil {
		return err
	}
	path := "/images/" + url.PathEscape(id)
	if force {
		path += "?force=1"
	}
	resp, err := m.doDockerRequest(ctx, tr, http.MethodDelete, path, nil, "")
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, resp.Body)
	return nil
}

func (m *Manager) PruneImages(ctx context.Context) (PruneResult, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return PruneResult{}, err
	}
	resp, err := m.doDockerRequest(ctx, tr, http.MethodPost, "/images/prune", nil, "")
	if err != nil {
		return PruneResult{}, err
	}
	defer resp.Body.Close()

	var raw struct {
		ImagesDeleted  []json.RawMessage `json:"ImagesDeleted"`
		SpaceReclaimed uint64            `json:"SpaceReclaimed"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&raw); err != nil {
		return PruneResult{}, err
	}
	return PruneResult{
		DeletedCount:   len(raw.ImagesDeleted),
		SpaceReclaimed: raw.SpaceReclaimed,
		Message:        fmt.Sprintf("已清理 %d 个无用镜像层", len(raw.ImagesDeleted)),
	}, nil
}

func (m *Manager) ListVolumes(ctx context.Context) ([]VolumeSummary, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return nil, err
	}
	resp, err := m.doDockerRequest(ctx, tr, http.MethodGet, "/volumes", nil, "")
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	var raw struct {
		Volumes []struct {
			Name       string            `json:"Name"`
			Driver     string            `json:"Driver"`
			Mountpoint string            `json:"Mountpoint"`
			CreatedAt  string            `json:"CreatedAt"`
			Scope      string            `json:"Scope"`
			Labels     map[string]string `json:"Labels"`
		} `json:"Volumes"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&raw); err != nil {
		return nil, err
	}
	out := make([]VolumeSummary, 0, len(raw.Volumes))
	for _, v := range raw.Volumes {
		out = append(out, VolumeSummary{
			Name:       v.Name,
			Driver:     v.Driver,
			Mountpoint: v.Mountpoint,
			CreatedAt:  v.CreatedAt,
			Scope:      v.Scope,
			Labels:     v.Labels,
		})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

// ListBindMounts extracts host bind mounts across all containers from /containers/json?all=1.
func (m *Manager) ListBindMounts(ctx context.Context) ([]BindMountSummary, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return nil, err
	}
	resp, err := m.doDockerRequest(ctx, tr, http.MethodGet, "/containers/json?all=1", nil, "")
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	var rawList []struct {
		Names  []string `json:"Names"`
		Mounts []struct {
			Type        string `json:"Type"`
			Source      string `json:"Source"`
			Destination string `json:"Destination"`
			RW          bool   `json:"RW"`
		} `json:"Mounts"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&rawList); err != nil {
		return nil, err
	}

	type key struct {
		src, dst string
		rw       bool
	}
	grouped := make(map[key]*BindMountSummary)
	for _, c := range rawList {
		cName := ""
		if len(c.Names) > 0 {
			cName = strings.TrimPrefix(c.Names[0], "/")
		}
		for _, mt := range c.Mounts {
			if strings.ToLower(mt.Type) != "bind" || mt.Source == "" {
				continue
			}
			k := key{src: mt.Source, dst: mt.Destination, rw: mt.RW}
			entry, ok := grouped[k]
			if !ok {
				entry = &BindMountSummary{
					Source:      mt.Source,
					Destination: mt.Destination,
					RW:          mt.RW,
					Containers:  []string{},
				}
				grouped[k] = entry
			}
			if cName != "" {
				exists := false
				for _, existing := range entry.Containers {
					if existing == cName {
						exists = true
						break
					}
				}
				if !exists {
					entry.Containers = append(entry.Containers, cName)
				}
			}
		}
	}

	out := make([]BindMountSummary, 0, len(grouped))
	for _, v := range grouped {
		sort.Strings(v.Containers)
		out = append(out, *v)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Source != out[j].Source {
			return out[i].Source < out[j].Source
		}
		return out[i].Destination < out[j].Destination
	})
	return out, nil
}

func (m *Manager) RemoveVolume(ctx context.Context, name string, force bool) error {
	tr, err := m.getActiveTransport()
	if err != nil {
		return err
	}
	path := "/volumes/" + url.PathEscape(name)
	if force {
		path += "?force=1"
	}
	resp, err := m.doDockerRequest(ctx, tr, http.MethodDelete, path, nil, "")
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, resp.Body)
	return nil
}

func (m *Manager) PruneVolumes(ctx context.Context) (PruneResult, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return PruneResult{}, err
	}
	resp, err := m.doDockerRequest(ctx, tr, http.MethodPost, "/volumes/prune", nil, "")
	if err != nil {
		return PruneResult{}, err
	}
	defer resp.Body.Close()
	var raw struct {
		VolumesDeleted []string `json:"VolumesDeleted"`
		SpaceReclaimed uint64   `json:"SpaceReclaimed"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&raw); err != nil {
		return PruneResult{}, err
	}
	return PruneResult{
		DeletedCount:   len(raw.VolumesDeleted),
		SpaceReclaimed: raw.SpaceReclaimed,
		Message:        fmt.Sprintf("已清理 %d 个未使用数据卷", len(raw.VolumesDeleted)),
	}, nil
}

func (m *Manager) ListNetworks(ctx context.Context) ([]NetworkSummary, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return nil, err
	}
	resp, err := m.doDockerRequest(ctx, tr, http.MethodGet, "/networks", nil, "")
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	var rawList []struct {
		ID       string `json:"Id"`
		Name     string `json:"Name"`
		Driver   string `json:"Driver"`
		Scope    string `json:"Scope"`
		Internal bool   `json:"Internal"`
		IPAM     struct {
			Config []struct {
				Subnet  string `json:"Subnet"`
				Gateway string `json:"Gateway"`
			} `json:"Config"`
		} `json:"IPAM"`
		Containers map[string]json.RawMessage `json:"Containers"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&rawList); err != nil {
		return nil, err
	}

	out := make([]NetworkSummary, 0, len(rawList))
	for _, n := range rawList {
		shortID := n.ID
		if len(shortID) > 12 {
			shortID = shortID[:12]
		}
		var subnet, gw string
		if len(n.IPAM.Config) > 0 {
			subnet = n.IPAM.Config[0].Subnet
			gw = n.IPAM.Config[0].Gateway
		}
		out = append(out, NetworkSummary{
			ID:             n.ID,
			ShortID:        shortID,
			Name:           n.Name,
			Driver:         n.Driver,
			Scope:          n.Scope,
			Internal:       n.Internal,
			Subnet:         subnet,
			Gateway:        gw,
			ContainerCount: len(n.Containers),
		})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

func (m *Manager) RemoveNetwork(ctx context.Context, id string) error {
	tr, err := m.getActiveTransport()
	if err != nil {
		return err
	}
	resp, err := m.doDockerRequest(ctx, tr, http.MethodDelete, "/networks/"+url.PathEscape(id), nil, "")
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, resp.Body)
	return nil
}

func (m *Manager) PruneNetworks(ctx context.Context) (PruneResult, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return PruneResult{}, err
	}
	resp, err := m.doDockerRequest(ctx, tr, http.MethodPost, "/networks/prune", nil, "")
	if err != nil {
		return PruneResult{}, err
	}
	defer resp.Body.Close()
	var raw struct {
		NetworksDeleted []string `json:"NetworksDeleted"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&raw); err != nil {
		return PruneResult{}, err
	}
	return PruneResult{
		DeletedCount: len(raw.NetworksDeleted),
		Message:      fmt.Sprintf("已清理 %d 个未使用网络", len(raw.NetworksDeleted)),
	}, nil
}

// MARK: - HTTP Router (Mounted at /_bridge/docker/)

func (m *Manager) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	path := strings.TrimPrefix(r.URL.Path, "/")

	switch {
	case path == "status" && r.Method == http.MethodGet:
		writeJSON(w, http.StatusOK, m.Status())
		return

	case path == "config" && r.Method == http.MethodPost:
		var cfg HostConfig
		if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&cfg); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid config JSON: " + err.Error()})
			return
		}
		st := m.Configure(r.Context(), cfg)
		writeJSON(w, http.StatusOK, st)
		return

	case path == "test" && r.Method == http.MethodPost:
		var cfg HostConfig
		if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&cfg); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid test JSON: " + err.Error()})
			return
		}
		res := m.Test(r.Context(), cfg)
		writeJSON(w, http.StatusOK, res)
		return

	case path == "reset" && r.Method == http.MethodPost:
		m.ResetConnections()
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return

	case path == "overview" && r.Method == http.MethodGet:
		ov, err := m.Overview(r.Context())
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, ov)
		return

	case path == "host/metrics" && r.Method == http.MethodGet:
		metrics, err := m.HostMetrics(r.Context())
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, metrics)
		return

	case path == "daemon/action" && r.Method == http.MethodPost:
		var body DaemonActionRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 16*1024)).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		res, err := m.RunDaemonAction(r.Context(), body.Action)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error(), "output": res.Output})
			return
		}
		writeJSON(w, http.StatusOK, res)
		return

	case path == "compose" && r.Method == http.MethodGet:
		containers, err := m.ListContainers(r.Context())
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		projects, err := m.DiscoverComposeProjects(r.Context(), containers)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"projects": projects})
		return

	case path == "compose/action-stream" && r.Method == http.MethodPost:
		var body ComposeActionRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 64*1024)).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		w.Header().Set("Content-Type", "application/x-ndjson; charset=utf-8")
		w.Header().Set("Cache-Control", "no-cache")
		w.Header().Set("X-Accel-Buffering", "no")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)

		var writeMu sync.Mutex
		sendEvt := func(evt map[string]any) {
			data, err := json.Marshal(evt)
			if err != nil {
				return
			}
			writeMu.Lock()
			_, _ = w.Write(append(data, '\n'))
			if flusher != nil {
				flusher.Flush()
			}
			writeMu.Unlock()
		}

		res, err := m.RunComposeActionStream(r.Context(), body, func(line string) {
			sendEvt(map[string]any{"type": "line", "text": line})
		})
		if err != nil {
			sendEvt(map[string]any{"type": "error", "ok": false, "error": err.Error(), "message": err.Error()})
			return
		}
		sendEvt(map[string]any{"type": "done", "ok": true, "message": res.Message})
		return

	case path == "compose/action" && r.Method == http.MethodPost:
		var body ComposeActionRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 64*1024)).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		res, err := m.RunComposeAction(r.Context(), body)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error(), "output": res.Output})
			return
		}
		writeJSON(w, http.StatusOK, res)
		return

	case path == "compose/read" && r.Method == http.MethodPost:
		var body ComposeFileRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 64*1024)).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		res, err := m.ReadComposeFile(r.Context(), body)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, res)
		return

	case path == "compose/validate" && r.Method == http.MethodPost:
		var body ComposeValidateRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 2<<20)).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		res, err := m.ValidateComposeFile(r.Context(), body)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, res)
		return

	case path == "compose/save" && r.Method == http.MethodPost:
		var body ComposeSaveRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 2<<20)).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		res, err := m.SaveAndApplyComposeFile(r.Context(), body)
		if err != nil && !res.Saved {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error(), "output": res.Output, "saved": res.Saved, "validated": res.Validated})
			return
		}
		writeJSON(w, http.StatusOK, res)
		return

	case path == "containers" && r.Method == http.MethodGet:
		list, err := m.ListContainers(r.Context())
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"containers": list})
		return

	case path == "containers/create" && r.Method == http.MethodPost:
		var body CreateContainerRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 256*1024)).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		res, err := m.CreateContainer(r.Context(), body)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, res)
		return

	case strings.HasPrefix(path, "containers/"):
		m.handleContainerSubroute(w, r, strings.TrimPrefix(path, "containers/"))
		return

	case path == "images" && r.Method == http.MethodGet:
		list, err := m.ListImages(r.Context())
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"images": list})
		return

	case path == "images/pull-stream" && r.Method == http.MethodPost:
		var body struct {
			Image string `json:"image"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 64*1024)).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		w.Header().Set("Content-Type", "application/x-ndjson; charset=utf-8")
		w.Header().Set("Cache-Control", "no-cache")
		w.Header().Set("X-Accel-Buffering", "no")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)

		var writeMu sync.Mutex
		sendEvt := func(evt map[string]any) {
			data, err := json.Marshal(evt)
			if err != nil {
				return
			}
			writeMu.Lock()
			_, _ = w.Write(append(data, '\n'))
			if flusher != nil {
				flusher.Flush()
			}
			writeMu.Unlock()
		}

		res, err := m.PullImageStream(r.Context(), body.Image, func(line string) {
			sendEvt(map[string]any{
				"type": "line",
				"text": line,
			})
		})
		if err != nil {
			sendEvt(map[string]any{
				"type":    "error",
				"ok":      false,
				"target":  res.Target,
				"error":   err.Error(),
				"message": err.Error(),
			})
			return
		}
		sendEvt(map[string]any{
			"type":    "done",
			"ok":      true,
			"target":  res.Target,
			"message": res.Message,
		})
		return

	case path == "images/pull" && r.Method == http.MethodPost:
		var body struct {
			Image string `json:"image"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 64*1024)).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		res, err := m.PullImageWithOutput(r.Context(), body.Image)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error(), "output": res.Output})
			return
		}
		writeJSON(w, http.StatusOK, res)
		return

	case path == "images/prune" && r.Method == http.MethodPost:
		res, err := m.PruneImages(r.Context())
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, res)
		return

	case strings.HasPrefix(path, "images/") && strings.HasSuffix(path, "/retag") && r.Method == http.MethodPost:
		id := strings.TrimSuffix(strings.TrimPrefix(path, "images/"), "/retag")
		var body RetagImageRequest
		if err := json.NewDecoder(io.LimitReader(r.Body, 64*1024)).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		res, err := m.RetagImage(r.Context(), id, body)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, res)
		return

	case strings.HasPrefix(path, "images/") && r.Method == http.MethodDelete:
		id := strings.TrimPrefix(path, "images/")
		force := r.URL.Query().Get("force") == "1" || r.URL.Query().Get("force") == "true"
		if err := m.RemoveImage(r.Context(), id, force); err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return

	case path == "volumes" && r.Method == http.MethodGet:
		list, err := m.ListVolumes(r.Context())
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		bindMounts, _ := m.ListBindMounts(r.Context())
		if bindMounts == nil {
			bindMounts = []BindMountSummary{}
		}
		writeJSON(w, http.StatusOK, map[string]any{"volumes": list, "bindMounts": bindMounts})
		return

	case path == "volumes/prune" && r.Method == http.MethodPost:
		res, err := m.PruneVolumes(r.Context())
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, res)
		return

	case strings.HasPrefix(path, "volumes/") && r.Method == http.MethodDelete:
		name := strings.TrimPrefix(path, "volumes/")
		force := r.URL.Query().Get("force") == "1" || r.URL.Query().Get("force") == "true"
		if err := m.RemoveVolume(r.Context(), name, force); err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return

	case path == "networks" && r.Method == http.MethodGet:
		list, err := m.ListNetworks(r.Context())
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"networks": list})
		return

	case path == "networks/prune" && r.Method == http.MethodPost:
		res, err := m.PruneNetworks(r.Context())
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, res)
		return

	case strings.HasPrefix(path, "networks/") && r.Method == http.MethodDelete:
		id := strings.TrimPrefix(path, "networks/")
		if err := m.RemoveNetwork(r.Context(), id); err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return

	case path == "ws/logs":
		m.serveLogsWebSocket(w, r)
		return

	case path == "ws/exec":
		m.serveExecWebSocket(w, r)
		return
	}

	writeJSON(w, http.StatusNotFound, map[string]any{"error": "unknown docker bridge endpoint: " + path})
}

func (m *Manager) handleContainerSubroute(w http.ResponseWriter, r *http.Request, rest string) {
	parts := strings.SplitN(rest, "/", 2)
	if len(parts) != 2 || parts[0] == "" {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "invalid container path"})
		return
	}
	id, sub := parts[0], parts[1]

	switch {
	case sub == "inspect" && r.Method == http.MethodGet:
		detail, err := m.InspectContainer(r.Context(), id)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, detail)

	case sub == "stats" && r.Method == http.MethodGet:
		stats, err := m.ContainerStats(r.Context(), id)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, stats)

	case sub == "logs" && r.Method == http.MethodGet:
		tail := 200
		if tRaw := r.URL.Query().Get("tail"); tRaw != "" {
			if v, err := strconv.Atoi(tRaw); err == nil && v > 0 {
				tail = v
			}
		}
		timestamps := r.URL.Query().Get("timestamps") != "0"
		logsResp, err := m.ContainerLogs(r.Context(), id, tail, timestamps)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, logsResp)

	case sub == "action" && r.Method == http.MethodPost:
		var body struct {
			Action string `json:"action"`
			Force  bool   `json:"force"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 64*1024)).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		res, err := m.ContainerActionWithOutput(r.Context(), id, body.Action, body.Force)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error(), "output": res.Output})
			return
		}
		writeJSON(w, http.StatusOK, res)

	default:
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "unknown container action: " + sub})
	}
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}
