package dockerpilot

import (
	"context"
	"errors"
	"fmt"
	"path"
	"sort"
	"strings"
	"time"
)

const composeFileSentinelPrefix = "===OMNIDECK_COMPOSE_FILE:"
const composeFileSentinelSuffix = "==="

type parsedComposeService struct {
	Name          string
	Image         string
	ContainerName string
}

type parsedComposeFile struct {
	ProjectName string
	Services    []parsedComposeService
}

// parseComposeYAML extracts top-level `name:` and `services:` entries from a
// docker-compose.yml / compose.yaml file without requiring external YAML packages
// or resolving .env variables.
func parseComposeYAML(content string, fallbackProject string) parsedComposeFile {
	content = strings.ReplaceAll(content, "\r\n", "\n")
	lines := strings.Split(content, "\n")

	projectName := normalizeComposeProjectName(fallbackProject)
	var services []parsedComposeService

	inServices := false
	servicesBaseIndent := -1
	serviceItemIndent := -1
	currentIdx := -1

	for _, rawLine := range lines {
		trimmed := strings.TrimSpace(rawLine)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}

		// Strip inline comments that are preceded by whitespace (best-effort; preserves URLs).
		cleaned := stripYAMLInlineComment(rawLine)
		if strings.TrimSpace(cleaned) == "" {
			continue
		}

		indent := leadingSpaces(cleaned)
		body := strings.TrimSpace(cleaned)

		// Top-level keys (indent == 0)
		if indent == 0 {
			if strings.HasPrefix(body, "services:") {
				inServices = true
				servicesBaseIndent = 0
				serviceItemIndent = -1
				currentIdx = -1
				continue
			}
			inServices = false
			currentIdx = -1

			if strings.HasPrefix(body, "name:") {
				val := unquoteYAMLValue(strings.TrimSpace(strings.TrimPrefix(body, "name:")))
				if val != "" {
					projectName = normalizeComposeProjectName(val)
				}
			}
			continue
		}

		if !inServices {
			continue
		}

		if indent <= servicesBaseIndent {
			inServices = false
			currentIdx = -1
			continue
		}

		// Determine the indentation level of direct service keys under `services:`.
		if serviceItemIndent == -1 {
			if strings.HasSuffix(body, ":") || strings.Contains(body, ":") {
				serviceItemIndent = indent
			} else {
				continue
			}
		}

		if indent == serviceItemIndent {
			colonIdx := strings.Index(body, ":")
			if colonIdx <= 0 {
				continue
			}
			svcName := unquoteYAMLValue(strings.TrimSpace(body[:colonIdx]))
			if svcName == "" || strings.HasPrefix(svcName, "-") || strings.HasPrefix(svcName, "x-") {
				currentIdx = -1
				continue
			}
			services = append(services, parsedComposeService{Name: svcName})
			currentIdx = len(services) - 1
			continue
		}

		// Direct attributes of the current service (image / container_name).
		if indent > serviceItemIndent && currentIdx >= 0 {
			if strings.HasPrefix(body, "image:") {
				val := unquoteYAMLValue(strings.TrimSpace(strings.TrimPrefix(body, "image:")))
				if val != "" && services[currentIdx].Image == "" {
					services[currentIdx].Image = val
				}
			} else if strings.HasPrefix(body, "container_name:") {
				val := unquoteYAMLValue(strings.TrimSpace(strings.TrimPrefix(body, "container_name:")))
				if val != "" && services[currentIdx].ContainerName == "" {
					services[currentIdx].ContainerName = val
				}
			}
		}
	}

	return parsedComposeFile{
		ProjectName: projectName,
		Services:    services,
	}
}

func leadingSpaces(s string) int {
	count := 0
	for _, r := range s {
		switch r {
		case ' ':
			count++
		case '\t':
			count += 2
		default:
			return count
		}
	}
	return count
}

func stripYAMLInlineComment(line string) string {
	inSingle := false
	inDouble := false
	for i := 0; i < len(line); i++ {
		c := line[i]
		if c == '\'' && !inDouble {
			inSingle = !inSingle
		} else if c == '"' && !inSingle {
			inDouble = !inDouble
		} else if c == '#' && !inSingle && !inDouble {
			if i == 0 || line[i-1] == ' ' || line[i-1] == '\t' {
				return line[:i]
			}
		}
	}
	return line
}

func unquoteYAMLValue(v string) string {
	v = strings.TrimSpace(v)
	if len(v) >= 2 {
		if (v[0] == '"' && v[len(v)-1] == '"') || (v[0] == '\'' && v[len(v)-1] == '\'') {
			return strings.TrimSpace(v[1 : len(v)-1])
		}
	}
	return v
}

func normalizeComposeProjectName(raw string) string {
	s := strings.TrimSpace(strings.ToLower(raw))
	if s == "" {
		return "default"
	}
	return s
}

func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

func (m *Manager) runSSHCommand(ctx context.Context, tr *sessionTransport, cmd string) (string, error) {
	client, err := tr.ensureSSHClient(ctx)
	if err != nil {
		return "", err
	}
	session, err := client.NewSession()
	if err != nil {
		// Retry once on stale SSH client.
		tr.invalidateSSHClient(client)
		client, err = tr.ensureSSHClient(ctx)
		if err != nil {
			return "", err
		}
		session, err = client.NewSession()
		if err != nil {
			return "", err
		}
	}
	defer session.Close()

	type execResult struct {
		out []byte
		err error
	}
	done := make(chan execResult, 1)
	go func() {
		out, runErr := session.CombinedOutput(cmd)
		done <- execResult{out: out, err: runErr}
	}()

	select {
	case <-ctx.Done():
		_ = session.Close()
		return "", ctx.Err()
	case res := <-done:
		return string(res.out), res.err
	}
}

// DiscoverComposeProjects scans configured composePaths (plus working_dir labels from existing
// containers) over SSH and merges declared services with live Docker Engine containers.
func (m *Manager) DiscoverComposeProjects(ctx context.Context, containers []ContainerSummary) ([]ComposeProjectSummary, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return nil, err
	}
	return m.discoverComposeWithTransport(ctx, tr, containers), nil
}

func (m *Manager) discoverComposeWithTransport(ctx context.Context, tr *sessionTransport, containers []ContainerSummary) []ComposeProjectSummary {
	// Index live containers by (composeProject, composeService) and by container name.
	type svcKey struct{ proj, svc string }
	byProjSvc := make(map[svcKey]ContainerSummary)
	byName := make(map[string]ContainerSummary)
	discoveredDirs := make(map[string]bool)
	var scanRoots []string

	for _, rawDir := range tr.cfg.ComposePaths {
		d := strings.TrimSpace(rawDir)
		if d != "" && !discoveredDirs[d] {
			discoveredDirs[d] = true
			scanRoots = append(scanRoots, d)
		}
	}

	for _, c := range containers {
		byName[strings.ToLower(c.Name)] = c
		if c.ComposeProject != "" {
			if c.ComposeService != "" {
				byProjSvc[svcKey{proj: strings.ToLower(c.ComposeProject), svc: strings.ToLower(c.ComposeService)}] = c
			}
			if wd := strings.TrimSpace(c.Labels["com.docker.compose.project.working_dir"]); wd != "" && !discoveredDirs[wd] {
				discoveredDirs[wd] = true
				scanRoots = append(scanRoots, wd)
			}
		}
	}

	projectsByKey := make(map[string]*ComposeProjectSummary)

	// 1. If SSH mode and we have directories to scan, scan all compose files in one fast SSH call.
	if tr.cfg.Mode == "ssh_socket" && len(scanRoots) > 0 {
		scanCtx, cancel := context.WithTimeout(ctx, 12*time.Second)
		filesMap, scanErr := m.scanComposeFilesViaSSH(scanCtx, tr, scanRoots)
		cancel()
		if scanErr != nil && m.logger != nil {
			m.logger.Warn("docker", "compose SSH scan warning: %v", scanErr)
		}

		// Sort paths deterministically.
		paths := make([]string, 0, len(filesMap))
		for p := range filesMap {
			paths = append(paths, p)
		}
		sort.Strings(paths)

		for _, filePath := range paths {
			content := filesMap[filePath]
			workDir := path.Dir(filePath)
			fallbackName := path.Base(workDir)
			parsed := parseComposeYAML(content, fallbackName)
			if len(parsed.Services) == 0 {
				continue
			}

			projKey := strings.ToLower(parsed.ProjectName)
			proj := &ComposeProjectSummary{
				ProjectName: parsed.ProjectName,
				WorkingDir:  workDir,
				ComposeFile: filePath,
				CanControl:  true,
				Services:    make([]ComposeServiceSummary, 0, len(parsed.Services)),
			}

			for _, svc := range parsed.Services {
				var matched *ContainerSummary
				if c, ok := byProjSvc[svcKey{proj: projKey, svc: strings.ToLower(svc.Name)}]; ok {
					cc := c
					matched = &cc
				} else if svc.ContainerName != "" {
					if c, ok := byName[strings.ToLower(svc.ContainerName)]; ok {
						cc := c
						matched = &cc
					}
				} else if c, ok := byName[strings.ToLower(projKey+"-"+svc.Name+"-1")]; ok {
					cc := c
					matched = &cc
				} else if c, ok := byName[strings.ToLower(projKey+"_"+svc.Name+"_1")]; ok {
					cc := c
					matched = &cc
				}

				if matched != nil {
					img := matched.Image
					if img == "" {
						img = svc.Image
					}
					proj.Services = append(proj.Services, ComposeServiceSummary{
						ServiceName:   svc.Name,
						Image:         img,
						ContainerName: matched.Name,
						ContainerID:   matched.ID,
						State:         matched.State,
						Status:        matched.Status,
						Health:        matched.Health,
					})
				} else {
					proj.Services = append(proj.Services, ComposeServiceSummary{
						ServiceName:   svc.Name,
						Image:         svc.Image,
						ContainerName: svc.ContainerName,
						State:         "not_created",
						Status:        "未创建 / 已停止移除",
						Health:        "none",
					})
				}
			}

			recomputeComposeCounters(proj)
			projectsByKey[projKey] = proj
		}
	}

	// 2. Also include any Compose stacks observed via live container labels (for Remote API mode
	// or stacks outside the configured SSH scan directories).
	for _, c := range containers {
		if c.ComposeProject == "" {
			continue
		}
		projKey := strings.ToLower(c.ComposeProject)
		proj, exists := projectsByKey[projKey]
		if !exists {
			wd := strings.TrimSpace(c.Labels["com.docker.compose.project.working_dir"])
			cfgFiles := strings.TrimSpace(c.Labels["com.docker.compose.project.config_files"])
			firstCfg := ""
			if cfgFiles != "" {
				firstCfg = strings.TrimSpace(strings.Split(cfgFiles, ",")[0])
			}
			proj = &ComposeProjectSummary{
				ProjectName: c.ComposeProject,
				WorkingDir:  wd,
				ComposeFile: firstCfg,
				CanControl:  tr.cfg.Mode == "ssh_socket" && (firstCfg != "" || wd != ""),
				Services:    []ComposeServiceSummary{},
			}
			projectsByKey[projKey] = proj
		}

		svcName := c.ComposeService
		if svcName == "" {
			svcName = c.Name
		}
		alreadyPresent := false
		for i := range proj.Services {
			if strings.EqualFold(proj.Services[i].ServiceName, svcName) ||
				(proj.Services[i].ContainerID != "" && proj.Services[i].ContainerID == c.ID) {
				alreadyPresent = true
				break
			}
		}
		if !alreadyPresent {
			proj.Services = append(proj.Services, ComposeServiceSummary{
				ServiceName:   svcName,
				Image:         c.Image,
				ContainerName: c.Name,
				ContainerID:   c.ID,
				State:         c.State,
				Status:        c.Status,
				Health:        c.Health,
			})
			recomputeComposeCounters(proj)
		}
	}

	result := make([]ComposeProjectSummary, 0, len(projectsByKey))
	for _, p := range projectsByKey {
		sort.Slice(p.Services, func(i, j int) bool {
			return strings.ToLower(p.Services[i].ServiceName) < strings.ToLower(p.Services[j].ServiceName)
		})
		result = append(result, *p)
	}
	sort.Slice(result, func(i, j int) bool {
		return strings.ToLower(result[i].ProjectName) < strings.ToLower(result[j].ProjectName)
	})
	return result
}

func recomputeComposeCounters(p *ComposeProjectSummary) {
	p.TotalCount = len(p.Services)
	p.RunningCount = 0
	p.StoppedCount = 0
	p.MissingCount = 0
	for _, s := range p.Services {
		switch s.State {
		case "running":
			p.RunningCount++
		case "not_created":
			p.MissingCount++
		default:
			p.StoppedCount++
		}
	}
}

func (m *Manager) scanComposeFilesViaSSH(ctx context.Context, tr *sessionTransport, roots []string) (map[string]string, error) {
	var quotedRoots []string
	for _, r := range roots {
		quotedRoots = append(quotedRoots, shellQuote(r))
	}

	// Single POSIX shell command: find compose files up to depth 3 in existing roots and emit delimited contents.
	script := fmt.Sprintf(`for d in %s; do
  if [ -d "$d" ]; then
    find "$d" -maxdepth 3 \( -name 'compose.yaml' -o -name 'compose.yml' -o -name 'docker-compose.yml' -o -name 'docker-compose.yaml' \) -type f 2>/dev/null
  fi
done | sort -u | head -n 60 | while IFS= read -r f; do
  printf '%s%%s%s\n' "$f"
  head -c 131072 "$f" 2>/dev/null
  printf '\n'
done`, strings.Join(quotedRoots, " "), composeFileSentinelPrefix, composeFileSentinelSuffix)

	out, err := m.runSSHCommand(ctx, tr, script)
	files := parseScannedComposeOutput(out)
	return files, err
}

func parseScannedComposeOutput(out string) map[string]string {
	result := make(map[string]string)
	out = strings.ReplaceAll(out, "\r\n", "\n")
	lines := strings.Split(out, "\n")

	var curPath string
	var curBuf strings.Builder
	flush := func() {
		if curPath != "" {
			result[curPath] = curBuf.String()
		}
		curBuf.Reset()
	}

	for _, line := range lines {
		if strings.HasPrefix(line, composeFileSentinelPrefix) && strings.HasSuffix(line, composeFileSentinelSuffix) {
			flush()
			inner := strings.TrimPrefix(line, composeFileSentinelPrefix)
			inner = strings.TrimSuffix(inner, composeFileSentinelSuffix)
			curPath = strings.TrimSpace(inner)
			continue
		}
		if curPath != "" {
			curBuf.WriteString(line)
			curBuf.WriteByte('\n')
		}
	}
	flush()
	return result
}

// RunComposeAction runs `docker compose` (or `docker-compose` v1 fallback) over SSH for a stack or single service.
func (m *Manager) RunComposeAction(ctx context.Context, req ComposeActionRequest) (ComposeActionResult, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return ComposeActionResult{}, err
	}
	if tr.cfg.Mode != "ssh_socket" {
		return ComposeActionResult{}, errors.New("Compose 编排操作需要宿主机使用「SSH 隧道 (docker.sock)」连接模式")
	}

	workDir := strings.TrimSpace(req.WorkingDir)
	composeFile := strings.TrimSpace(req.ComposeFile)
	if workDir == "" && composeFile != "" {
		workDir = path.Dir(composeFile)
	}
	if workDir == "" {
		return ComposeActionResult{}, errors.New("缺少 Compose 项目目录路径")
	}

	action := strings.ToLower(strings.TrimSpace(req.Action))
	svc := strings.TrimSpace(req.Service)

	var subCmd string
	switch action {
	case "up":
		subCmd = "up -d"
		if svc != "" {
			subCmd += " " + shellQuote(svc)
		}
	case "down":
		subCmd = "down"
	case "restart":
		subCmd = "restart"
		if svc != "" {
			subCmd += " " + shellQuote(svc)
		}
	case "pull":
		subCmd = "pull"
		if svc != "" {
			subCmd += " " + shellQuote(svc)
		}
	default:
		return ComposeActionResult{}, fmt.Errorf("不支持的 Compose 操作: %s", req.Action)
	}

	fileFlag := ""
	if composeFile != "" {
		fileFlag = "-f " + shellQuote(composeFile) + " "
	}

	fullCmd := fmt.Sprintf(
		`cd %s && if docker compose version >/dev/null 2>&1; then docker compose %s%s; elif command -v docker-compose >/dev/null 2>&1; then docker-compose %s%s; else echo "未找到 docker compose 或 docker-compose 命令" >&2; exit 127; fi`,
		shellQuote(workDir), fileFlag, subCmd, fileFlag, subCmd,
	)

	execCtx, cancel := context.WithTimeout(ctx, 3*time.Minute)
	defer cancel()

	output, runErr := m.runSSHCommand(execCtx, tr, fullCmd)
	trimmedOut := strings.TrimSpace(output)
	if len(trimmedOut) > 4096 {
		trimmedOut = trimmedOut[len(trimmedOut)-4096:]
	}

	if runErr != nil {
		if m.logger != nil {
			m.logger.Warn("docker", "compose action=%s project=%s svc=%s failed: %v", action, req.ProjectName, svc, runErr)
		}
		if trimmedOut != "" {
			return ComposeActionResult{OK: false, Output: trimmedOut, Message: trimmedOut}, fmt.Errorf("Compose %s 失败: %s", action, trimmedOut)
		}
		return ComposeActionResult{OK: false, Message: runErr.Error()}, fmt.Errorf("Compose %s 失败: %w", action, runErr)
	}

	if m.logger != nil {
		m.logger.Info("docker", "compose action=%s project=%s svc=%s ok", action, req.ProjectName, svc)
	}
	targetLabel := req.ProjectName
	if svc != "" {
		targetLabel = req.ProjectName + "/" + svc
	}
	return ComposeActionResult{
		OK:      true,
		Output:  trimmedOut,
		Message: fmt.Sprintf("已执行 %s (%s)", action, targetLabel),
	}, nil
}

// RunDaemonAction executes start / stop / restart / reload (systemctl daemon-reload) on the host over SSH.
func (m *Manager) RunDaemonAction(ctx context.Context, action string) (DaemonActionResult, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return DaemonActionResult{}, err
	}
	if tr.cfg.Mode != "ssh_socket" {
		return DaemonActionResult{}, errors.New("Docker 服务管理需要宿主机使用「SSH 隧道 (docker.sock)」连接模式")
	}

	act := strings.ToLower(strings.TrimSpace(action))
	var cmd string
	switch act {
	case "reload":
		cmd = `SUDO=""; if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then SUDO="sudo -n"; fi
if command -v systemctl >/dev/null 2>&1; then
  $SUDO systemctl daemon-reload
elif command -v service >/dev/null 2>&1; then
  $SUDO service docker reload
elif command -v rc-service >/dev/null 2>&1; then
  $SUDO rc-service docker reload
else
  echo "未找到 systemctl 或支持的 Docker 服务管理命令" >&2
  exit 127
fi`
	case "restart":
		cmd = `SUDO=""; if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then SUDO="sudo -n"; fi
if command -v systemctl >/dev/null 2>&1; then
  $SUDO systemctl restart docker
elif command -v service >/dev/null 2>&1; then
  $SUDO service docker restart
elif command -v rc-service >/dev/null 2>&1; then
  $SUDO rc-service docker restart
elif command -v synosystemctl >/dev/null 2>&1; then
  $SUDO synosystemctl restart pkgctl-Docker
else
  echo "未找到支持的 Docker 服务管理命令 (systemctl/service/rc-service)" >&2
  exit 127
fi`
	case "start":
		cmd = `SUDO=""; if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then SUDO="sudo -n"; fi
if command -v systemctl >/dev/null 2>&1; then
  $SUDO systemctl start docker
elif command -v service >/dev/null 2>&1; then
  $SUDO service docker start
elif command -v rc-service >/dev/null 2>&1; then
  $SUDO rc-service docker start
elif command -v synosystemctl >/dev/null 2>&1; then
  $SUDO synosystemctl start pkgctl-Docker
else
  echo "未找到支持的 Docker 服务管理命令 (systemctl/service/rc-service)" >&2
  exit 127
fi`
	case "stop":
		cmd = `SUDO=""; if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then SUDO="sudo -n"; fi
if command -v systemctl >/dev/null 2>&1; then
  $SUDO systemctl stop docker.socket docker 2>/dev/null || $SUDO systemctl stop docker
elif command -v service >/dev/null 2>&1; then
  $SUDO service docker stop
elif command -v rc-service >/dev/null 2>&1; then
  $SUDO rc-service docker stop
elif command -v synosystemctl >/dev/null 2>&1; then
  $SUDO synosystemctl stop pkgctl-Docker
else
  echo "未找到支持的 Docker 服务管理命令 (systemctl/service/rc-service)" >&2
  exit 127
fi`
	default:
		return DaemonActionResult{}, fmt.Errorf("不支持的 Docker 服务操作: %s（支持 start / stop / restart / reload）", action)
	}

	execCtx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()

	output, runErr := m.runSSHCommand(execCtx, tr, cmd)
	trimmedOut := strings.TrimSpace(output)
	if len(trimmedOut) > 2048 {
		trimmedOut = trimmedOut[len(trimmedOut)-2048:]
	}

	if runErr != nil {
		if m.logger != nil {
			m.logger.Warn("docker", "daemon action=%s failed: %v (%s)", act, runErr, trimmedOut)
		}
		if trimmedOut != "" {
			return DaemonActionResult{OK: false, Action: act, Output: trimmedOut, Message: trimmedOut}, fmt.Errorf("Docker 服务 %s 失败: %s", act, trimmedOut)
		}
		return DaemonActionResult{OK: false, Action: act, Message: runErr.Error()}, fmt.Errorf("Docker 服务 %s 失败: %w", act, runErr)
	}

	if act == "restart" || act == "stop" || act == "start" {
		// Reset cached HTTP/Unix transport because docker.sock lifecycle changed.
		tr.close()
	}

	if m.logger != nil {
		m.logger.Info("docker", "daemon action=%s succeeded", act)
	}
	var msg string
	switch act {
	case "reload":
		msg = "已执行 systemctl daemon-reload"
	case "restart":
		msg = "Docker 服务已重启 (restart)"
	case "start":
		msg = "Docker 服务已启动 (start)"
	case "stop":
		msg = "Docker 服务已停止 (stop)"
	}
	return DaemonActionResult{
		OK:      true,
		Action:  act,
		Output:  trimmedOut,
		Message: msg,
	}, nil
}

// HostMetrics collects live host OS telemetry (CPU, load, RAM, disks, uptime, IPs)
// and Docker service status in a single SSH round-trip.
func (m *Manager) HostMetrics(ctx context.Context) (HostMetrics, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return HostMetrics{}, err
	}
	if tr.cfg.Mode != "ssh_socket" {
		return HostMetrics{
			Supported:     false,
			ServiceStatus: "unknown",
			Message:       "宿主机系统监控与服务控制仅在「SSH 隧道 (docker.sock)」模式下可用",
		}, nil
	}

	script := `echo "HOSTNAME=$(hostname 2>/dev/null)"
echo "KERNEL=$(uname -r 2>/dev/null)"
echo "ARCH=$(uname -m 2>/dev/null)"
if [ -r /etc/os-release ]; then
  OSNAME=$(grep '^PRETTY_NAME=' /etc/os-release | head -n1 | cut -d= -f2- | tr -d '"')
  echo "OSNAME=$OSNAME"
fi
echo "UPTIME=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)"
echo "LOAD=$(cat /proc/loadavg 2>/dev/null)"
echo "CORES=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)"
echo "IPS=$(hostname -I 2>/dev/null | awk '{for(i=1;i<=NF && i<=3;i++) printf "%s ", $i}')"
if command -v systemctl >/dev/null 2>&1; then
  echo "SVC=$(systemctl is-active docker 2>/dev/null || true)"
elif command -v pgrep >/dev/null 2>&1 && pgrep -x dockerd >/dev/null 2>&1; then
  echo "SVC=active"
else
  echo "SVC=unknown"
fi
MEMTOTAL=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
MEMAVAIL=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null)
if [ -z "$MEMAVAIL" ]; then
  MEMAVAIL=$(awk '/^MemFree:/ {print $2}' /proc/meminfo 2>/dev/null)
fi
echo "MEM=$MEMTOTAL $MEMAVAIL"
echo "DISK_ROOT=$(df -Pk / 2>/dev/null | awk 'NR==2 {print $2, $3}')"
if [ -d /var/lib/docker ]; then
  echo "DISK_DOCKER=$(df -Pk /var/lib/docker 2>/dev/null | awk 'NR==2 {print $2, $3}')"
fi
CPU1=$(head -n1 /proc/stat 2>/dev/null)
sleep 0.25
CPU2=$(head -n1 /proc/stat 2>/dev/null)
echo "CPU1=$CPU1"
echo "CPU2=$CPU2"`

	execCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	out, runErr := m.runSSHCommand(execCtx, tr, script)
	if runErr != nil && strings.TrimSpace(out) == "" {
		return HostMetrics{}, fmt.Errorf("采集宿主机监控失败: %w", runErr)
	}
	return parseHostMetricsOutput(out), nil
}

func parseHostMetricsOutput(out string) HostMetrics {
	hm := HostMetrics{
		Supported:     true,
		ServiceStatus: "unknown",
	}
	var cpu1Line, cpu2Line string

	out = strings.ReplaceAll(out, "\r\n", "\n")
	for _, line := range strings.Split(out, "\n") {
		idx := strings.Index(line, "=")
		if idx <= 0 {
			continue
		}
		k := strings.TrimSpace(line[:idx])
		v := strings.TrimSpace(line[idx+1:])
		switch k {
		case "HOSTNAME":
			hm.Hostname = v
		case "KERNEL":
			hm.Kernel = v
		case "ARCH":
			hm.Arch = v
		case "OSNAME":
			hm.OSName = v
		case "IPS":
			hm.IPAddresses = strings.TrimSpace(v)
		case "SVC":
			if v != "" {
				hm.ServiceStatus = strings.ToLower(v)
			}
		case "UPTIME":
			var sec float64
			if _, err := fmt.Sscanf(v, "%f", &sec); err == nil {
				hm.UptimeSeconds = int64(sec)
			}
		case "CORES":
			var cores int
			if _, err := fmt.Sscanf(v, "%d", &cores); err == nil && cores > 0 {
				hm.CPUCores = cores
			}
		case "LOAD":
			_, _ = fmt.Sscanf(v, "%f %f %f", &hm.Load1, &hm.Load5, &hm.Load15)
		case "MEM":
			var totKB, availKB uint64
			if n, _ := fmt.Sscanf(v, "%d %d", &totKB, &availKB); n >= 1 && totKB > 0 {
				hm.MemTotalBytes = totKB * 1024
				if availKB <= totKB {
					hm.MemUsedBytes = (totKB - availKB) * 1024
				}
				hm.MemPercent = (float64(hm.MemUsedBytes) / float64(hm.MemTotalBytes)) * 100.0
			}
		case "DISK_ROOT":
			var totKB, usedKB uint64
			if n, _ := fmt.Sscanf(v, "%d %d", &totKB, &usedKB); n == 2 && totKB > 0 {
				hm.DiskTotalBytes = totKB * 1024
				hm.DiskUsedBytes = usedKB * 1024
				hm.DiskPercent = (float64(usedKB) / float64(totKB)) * 100.0
			}
		case "DISK_DOCKER":
			var totKB, usedKB uint64
			if n, _ := fmt.Sscanf(v, "%d %d", &totKB, &usedKB); n == 2 && totKB > 0 {
				hm.DockerDiskTotal = totKB * 1024
				hm.DockerDiskUsed = usedKB * 1024
				hm.DockerDiskPct = (float64(usedKB) / float64(totKB)) * 100.0
			}
		case "CPU1":
			cpu1Line = v
		case "CPU2":
			cpu2Line = v
		}
	}

	if pct, ok := computeProcStatCPUPercent(cpu1Line, cpu2Line); ok {
		hm.CPUPercent = pct
	}
	return hm
}

func computeProcStatCPUPercent(line1, line2 string) (float64, bool) {
	parse := func(line string) (total, idle uint64, ok bool) {
		fields := strings.Fields(line)
		if len(fields) < 5 || fields[0] != "cpu" {
			return 0, 0, false
		}
		var vals []uint64
		for _, f := range fields[1:] {
			var v uint64
			if _, err := fmt.Sscanf(f, "%d", &v); err == nil {
				vals = append(vals, v)
				total += v
			}
		}
		if len(vals) < 4 {
			return 0, 0, false
		}
		idle = vals[3]
		if len(vals) >= 5 {
			idle += vals[4] // iowait
		}
		return total, idle, true
	}

	t1, i1, ok1 := parse(line1)
	t2, i2, ok2 := parse(line2)
	if !ok1 || !ok2 || t2 <= t1 {
		return 0, false
	}
	dTotal := float64(t2 - t1)
	dIdle := float64(0)
	if i2 >= i1 {
		dIdle = float64(i2 - i1)
	}
	pct := ((dTotal - dIdle) / dTotal) * 100.0
	if pct < 0 {
		pct = 0
	}
	if pct > 100 {
		pct = 100
	}
	return pct, true
}
