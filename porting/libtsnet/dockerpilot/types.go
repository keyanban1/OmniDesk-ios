package dockerpilot

import "time"

// HostConfig defines how DockerPilot connects to a target Docker Engine host.
type HostConfig struct {
	ID               string `json:"id"`
	Name             string `json:"name"`
	Mode             string `json:"mode"`             // "ssh_socket" or "remote_api"
	RouteMode        string `json:"routeMode"`        // "auto", "lan", "tailscale"
	LANHost          string `json:"lanHost"`          // e.g. "192.168.1.50"
	TailscaleHost    string `json:"tailscaleHost"`    // e.g. "100.64.0.10" or "docker-host.ts.net"
	Port             int    `json:"port"`             // default 22 for ssh_socket, 2375/2376 for remote_api
	SSHUser          string `json:"sshUser"`          // e.g. "root" or "ubuntu"
	SSHAuthType      string `json:"sshAuthType"`      // "password" or "private_key"
	SSHPassword      string `json:"sshPassword,omitempty"`
	SSHPrivateKey    string `json:"sshPrivateKey,omitempty"`
	SSHPassphrase    string `json:"sshPassphrase,omitempty"`
	SocketPath       string `json:"socketPath"`       // default "/var/run/docker.sock"
	UseTLS           bool   `json:"useTLS"`           // for remote_api
	AllowInsecureTLS bool   `json:"allowInsecureTLS"` // for remote_api
	AuthHeaderName   string `json:"authHeaderName,omitempty"`
	AuthHeaderValue  string `json:"authHeaderValue,omitempty"`
}

func (c *HostConfig) normalize() {
	if c.Mode == "" {
		c.Mode = "ssh_socket"
	}
	if c.RouteMode == "" {
		c.RouteMode = "auto"
	}
	if c.SocketPath == "" {
		c.SocketPath = "/var/run/docker.sock"
	}
	if c.Port <= 0 {
		if c.Mode == "ssh_socket" {
			c.Port = 22
		} else if c.UseTLS {
			c.Port = 2376
		} else {
			c.Port = 2375
		}
	}
	if c.SSHAuthType == "" {
		if c.SSHPrivateKey != "" {
			c.SSHAuthType = "private_key"
		} else {
			c.SSHAuthType = "password"
		}
	}
}

// ConnectionStatus reports current active host & route diagnostics.
type ConnectionStatus struct {
	Configured   bool      `json:"configured"`
	Connected    bool      `json:"connected"`
	HostID       string    `json:"hostId"`
	HostName     string    `json:"hostName"`
	Mode         string    `json:"mode"`
	RouteMode    string    `json:"routeMode"`
	ActiveRoute  string    `json:"activeRoute"` // "lan", "tailscale", or ""
	ActiveTarget string    `json:"activeTarget"`
	LatencyMs    int64     `json:"latencyMs"`
	LastError    string    `json:"lastError,omitempty"`
	UpdatedAt    time.Time `json:"updatedAt"`
}

// TestResult is returned by POST /_bridge/docker/test.
type TestResult struct {
	Reachable       bool   `json:"reachable"`
	UsedRoute       string `json:"usedRoute"`
	Target          string `json:"target"`
	LatencyMs       int64  `json:"latencyMs"`
	DockerVersion   string `json:"dockerVersion,omitempty"`
	APIVersion      string `json:"apiVersion,omitempty"`
	OperatingSystem string `json:"operatingSystem,omitempty"`
	Hostname        string `json:"hostname,omitempty"`
	ContainersTotal int    `json:"containersTotal"`
	RunningCount    int    `json:"runningCount"`
	Message         string `json:"message"`
}

// HostInfoSummary summarizes Docker Engine host capabilities and counters.
type HostInfoSummary struct {
	Name              string `json:"name"`
	ServerVersion     string `json:"serverVersion"`
	APIVersion        string `json:"apiVersion"`
	OperatingSystem   string `json:"operatingSystem"`
	OSType            string `json:"osType"`
	Architecture      string `json:"architecture"`
	KernelVersion     string `json:"kernelVersion"`
	NCPU              int    `json:"ncpu"`
	MemTotal          int64  `json:"memTotal"`
	ContainersTotal   int    `json:"containersTotal"`
	ContainersRunning int    `json:"containersRunning"`
	ContainersPaused  int    `json:"containersPaused"`
	ContainersStopped int    `json:"containersStopped"`
	ImagesCount       int    `json:"imagesCount"`
	StorageDriver     string `json:"storageDriver"`
}

// PortMapping describes a container published or exposed port.
type PortMapping struct {
	IP          string `json:"ip,omitempty"`
	PrivatePort int    `json:"privatePort"`
	PublicPort  int    `json:"publicPort,omitempty"`
	Type        string `json:"type"`
}

// ContainerSummary represents a container in overview & list views.
type ContainerSummary struct {
	ID             string            `json:"id"`
	ShortID        string            `json:"shortId"`
	Name           string            `json:"name"`
	Image          string            `json:"image"`
	ImageID        string            `json:"imageId"`
	Command        string            `json:"command"`
	Created        int64             `json:"created"`
	State          string            `json:"state"`  // running, exited, paused, restarting, dead, created
	Status         string            `json:"status"` // e.g. "Up 3 days (healthy)"
	Health         string            `json:"health"` // healthy, unhealthy, starting, none
	ComposeProject string            `json:"composeProject,omitempty"`
	ComposeService string            `json:"composeService,omitempty"`
	Ports          []PortMapping     `json:"ports"`
	Networks       []string          `json:"networks"`
	Labels         map[string]string `json:"labels,omitempty"`
}

// OverviewResponse combines host status, host info, and all containers.
type OverviewResponse struct {
	Status     ConnectionStatus   `json:"status"`
	HostInfo   HostInfoSummary    `json:"hostInfo"`
	Containers []ContainerSummary `json:"containers"`
}

// ContainerStats holds computed resource metrics for a single container.
type ContainerStats struct {
	ContainerID    string  `json:"containerId"`
	CPUPercent     float64 `json:"cpuPercent"`
	MemoryUsage    uint64  `json:"memoryUsage"`
	MemoryLimit    uint64  `json:"memoryLimit"`
	MemoryPercent  float64 `json:"memoryPercent"`
	NetworkRxBytes uint64  `json:"networkRxBytes"`
	NetworkTxBytes uint64  `json:"networkTxBytes"`
	BlockReadBytes uint64  `json:"blockReadBytes"`
	BlockWriteBytes uint64 `json:"blockWriteBytes"`
	PIDs           uint64  `json:"pids"`
	OnlineCPUs     uint32  `json:"onlineCpus"`
	ReadAt         string  `json:"readAt"`
}

// ContainerMount describes a bind/volume mount from container inspect.
type ContainerMount struct {
	Type        string `json:"type"`
	Name        string `json:"name,omitempty"`
	Source      string `json:"source"`
	Destination string `json:"destination"`
	RW          bool   `json:"rw"`
}

// ContainerNetworkEndpoint describes a network attached to a container.
type ContainerNetworkEndpoint struct {
	Name       string `json:"name"`
	IPAddress  string `json:"ipAddress"`
	Gateway    string `json:"gateway"`
	MacAddress string `json:"macAddress"`
}

// ContainerDetail represents parsed output of /containers/{id}/json.
type ContainerDetail struct {
	ID            string                     `json:"id"`
	ShortID       string                     `json:"shortId"`
	Name          string                     `json:"name"`
	Image         string                     `json:"image"`
	Created       string                     `json:"created"`
	State         string                     `json:"state"`
	Status        string                     `json:"status"`
	Running       bool                       `json:"running"`
	Paused        bool                       `json:"paused"`
	Restarting    bool                       `json:"restarting"`
	StartedAt     string                     `json:"startedAt"`
	FinishedAt    string                     `json:"finishedAt"`
	ExitCode      int                        `json:"exitCode"`
	RestartCount  int                        `json:"restartCount"`
	RestartPolicy string                     `json:"restartPolicy"`
	HealthStatus  string                     `json:"healthStatus"`
	HealthLog     []string                   `json:"healthLog"`
	Hostname      string                     `json:"hostname"`
	WorkingDir    string                     `json:"workingDir"`
	User          string                     `json:"user"`
	Cmd           []string                   `json:"cmd"`
	Entrypoint    []string                   `json:"entrypoint"`
	Env           []string                   `json:"env"`
	Mounts        []ContainerMount           `json:"mounts"`
	Networks      []ContainerNetworkEndpoint `json:"networks"`
	Ports         []PortMapping              `json:"ports"`
	Labels        map[string]string          `json:"labels"`
	TTY           bool                       `json:"tty"`
}

// LogLine represents one demultiplexed log line.
type LogLine struct {
	Stream string `json:"stream"` // "stdout" or "stderr"
	Text   string `json:"text"`
}

// LogsResponse is returned by GET /_bridge/docker/containers/{id}/logs.
type LogsResponse struct {
	ContainerID string    `json:"containerId"`
	Lines       []LogLine `json:"lines"`
}

// ImageSummary represents a Docker image.
type ImageSummary struct {
	ID          string   `json:"id"`
	ShortID     string   `json:"shortId"`
	RepoTags    []string `json:"repoTags"`
	Size        int64    `json:"size"`
	Created     int64    `json:"created"`
	Containers  int64    `json:"containers"`
	Dangling    bool     `json:"dangling"`
}

// VolumeSummary represents a Docker volume.
type VolumeSummary struct {
	Name       string            `json:"name"`
	Driver     string            `json:"driver"`
	Mountpoint string            `json:"mountpoint"`
	CreatedAt  string            `json:"createdAt"`
	Scope      string            `json:"scope"`
	Labels     map[string]string `json:"labels,omitempty"`
}

// NetworkSummary represents a Docker network.
type NetworkSummary struct {
	ID             string `json:"id"`
	ShortID        string `json:"shortId"`
	Name           string `json:"name"`
	Driver         string `json:"driver"`
	Scope          string `json:"scope"`
	Internal       bool   `json:"internal"`
	Subnet         string `json:"subnet,omitempty"`
	Gateway        string `json:"gateway,omitempty"`
	ContainerCount int    `json:"containerCount"`
}

// PruneResult summarizes space or items reclaimed by prune operations.
type PruneResult struct {
	DeletedCount   int    `json:"deletedCount"`
	SpaceReclaimed uint64 `json:"spaceReclaimed"`
	Message        string `json:"message"`
}
