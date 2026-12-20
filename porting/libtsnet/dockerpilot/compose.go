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

// RunDaemonAction reloads or restarts the Docker daemon on the target host over SSH.
func (m *Manager) RunDaemonAction(ctx context.Context, action string) (DaemonActionResult, error) {
	tr, err := m.getActiveTransport()
	if err != nil {
		return DaemonActionResult{}, err
	}
	if tr.cfg.Mode != "ssh_socket" {
		return DaemonActionResult{}, errors.New("Docker 服务 Reload / Restart 需要宿主机使用「SSH 隧道 (docker.sock)」连接模式")
	}

	act := strings.ToLower(strings.TrimSpace(action))
	var cmd string
	switch act {
	case "reload":
		cmd = `SUDO=""; if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then SUDO="sudo -n"; fi
if command -v systemctl >/dev/null 2>&1; then
  $SUDO systemctl reload docker
elif command -v service >/dev/null 2>&1; then
  $SUDO service docker reload
elif command -v rc-service >/dev/null 2>&1; then
  $SUDO rc-service docker reload
elif command -v pidof >/dev/null 2>&1 && [ -n "$(pidof dockerd)" ]; then
  $SUDO kill -HUP $(pidof dockerd)
else
  echo "未找到支持的 Docker 服务管理命令 (systemctl/service/rc-service)" >&2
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
	default:
		return DaemonActionResult{}, fmt.Errorf("不支持的 Docker 服务操作: %s（仅支持 reload / restart）", action)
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

	if act == "restart" {
		// Drop cached HTTP/Unix connections because dockerd recreated /var/run/docker.sock.
		tr.close()
	}

	if m.logger != nil {
		m.logger.Info("docker", "daemon action=%s succeeded", act)
	}
	msg := "Docker 服务配置已重载 (reload)"
	if act == "restart" {
		msg = "Docker 服务已重启 (restart)"
	}
	return DaemonActionResult{
		OK:      true,
		Action:  act,
		Output:  trimmedOut,
		Message: msg,
	}, nil
}
