package shellpilot

import "time"

// HostConfig defines how ShellPilot connects to an SSH host (with optional JumpHost).
type HostConfig struct {
	ID                  string      `json:"id"`
	Name                string      `json:"name"`
	RouteMode           string      `json:"routeMode"` // "auto", "lan", "tailscale"
	LANHost             string      `json:"lanHost"`
	TailscaleHost       string      `json:"tailscaleHost"`
	Port                int         `json:"port"`
	Username            string      `json:"username"`
	AuthType            string      `json:"authType"` // "password" or "private_key"
	Password            string      `json:"password,omitempty"`
	PrivateKey          string      `json:"privateKey,omitempty"`
	Passphrase          string      `json:"passphrase,omitempty"`
	ExpectedFingerprint string      `json:"expectedFingerprint,omitempty"`
	TrustChangedHostKey bool        `json:"trustChangedHostKey,omitempty"`
	JumpHost            *HostConfig `json:"jumpHost,omitempty"`
}

func (c *HostConfig) normalize() {
	if c.RouteMode == "" {
		c.RouteMode = "auto"
	}
	if c.Port <= 0 {
		c.Port = 22
	}
	if c.Username == "" {
		c.Username = "root"
	}
	if c.AuthType == "" {
		if c.PrivateKey != "" {
			c.AuthType = "private_key"
		} else {
			c.AuthType = "password"
		}
	}
	if c.JumpHost != nil {
		c.JumpHost.normalize()
	}
}

// TerminalStartRequest is sent as the first WebSocket text frame to open an interactive PTY session.
type TerminalStartRequest struct {
	Host           HostConfig `json:"host"`
	Cols           int        `json:"cols"`
	Rows           int        `json:"rows"`
	Term           string     `json:"term,omitempty"`
	StartupCommand string     `json:"startupCommand,omitempty"`
}

// ProbeResult reports reachability and latency for a target SSH host.
type ProbeResult struct {
	Reachable bool   `json:"reachable"`
	UsedRoute string `json:"usedRoute"`
	Target    string `json:"target"`
	LatencyMs int64  `json:"latencyMs"`
	Message   string `json:"message"`
}

// KeygenRequest requests generating an ED25519 OpenSSH keypair.
type KeygenRequest struct {
	Comment    string `json:"comment,omitempty"`
	Passphrase string `json:"passphrase,omitempty"`
}

// KeygenResult contains the newly generated OpenSSH private/public keys and SHA256 fingerprint.
type KeygenResult struct {
	Algorithm     string `json:"algorithm"`
	PrivateKeyPEM string `json:"privateKeyPem"`
	PublicKey     string `json:"publicKey"`
	Fingerprint   string `json:"fingerprint"`
}

// SFTPFileEntry describes one remote file or directory returned by SFTP readdir.
type SFTPFileEntry struct {
	Name       string `json:"name"`
	Path       string `json:"path"`
	Size       uint64 `json:"size"`
	IsDir      bool   `json:"isDir"`
	IsSymlink  bool   `json:"isSymlink"`
	ModeString string `json:"modeString"`
	ModTime    int64  `json:"modTime"`
}

// SFTPListRequest requests directory listing on an SSH host.
type SFTPListRequest struct {
	Host HostConfig `json:"host"`
	Path string     `json:"path"`
}

// SFTPListResponse returns normalized current directory and sorted entries.
type SFTPListResponse struct {
	Path    string          `json:"path"`
	Entries []SFTPFileEntry `json:"entries"`
}

// SFTPPathRequest operates on a single remote path (mkdir, delete, download, read-text).
type SFTPPathRequest struct {
	Host  HostConfig `json:"host"`
	Path  string     `json:"path"`
	IsDir bool       `json:"isDir,omitempty"`
}

// SFTPRenameRequest renames or moves a remote file/directory.
type SFTPRenameRequest struct {
	Host    HostConfig `json:"host"`
	OldPath string     `json:"oldPath"`
	NewPath string     `json:"newPath"`
}

// SFTPTextResponse returns UTF-8 text content for small files.
type SFTPTextResponse struct {
	Path    string `json:"path"`
	Content string `json:"content"`
	Size    int    `json:"size"`
}

// SFTPWriteTextRequest writes UTF-8 text content to a remote file.
type SFTPWriteTextRequest struct {
	Host    HostConfig `json:"host"`
	Path    string     `json:"path"`
	Content string     `json:"content"`
}

// SFTPChmodRequest changes POSIX permissions (e.g. "755" or "0644") on a remote path.
type SFTPChmodRequest struct {
	Host HostConfig `json:"host"`
	Path string     `json:"path"`
	Mode string     `json:"mode"` // Octal string such as "755" or "0644"
}

// ForwardRuleConfig starts a local SSH port forward (-L 127.0.0.1:LocalPort -> RemoteHost:RemotePort).
type ForwardRuleConfig struct {
	ID         string     `json:"id"`
	Name       string     `json:"name"`
	Host       HostConfig `json:"host"`
	LocalPort  int        `json:"localPort"` // 0 = auto assign
	RemoteHost string     `json:"remoteHost"`
	RemotePort int        `json:"remotePort"`
}

// ForwardRuleStatus describes a running local SSH port forward.
type ForwardRuleStatus struct {
	ID          string    `json:"id"`
	Name        string    `json:"name"`
	HostID      string    `json:"hostId"`
	HostName    string    `json:"hostName"`
	ListenAddr  string    `json:"listenAddr"`
	LocalPort   int       `json:"localPort"`
	RemoteAddr  string    `json:"remoteAddr"`
	UsedRoute   string    `json:"usedRoute"`
	ActiveConns int64     `json:"activeConns"`
	TotalConns  int64     `json:"totalConns"`
	BytesSent   int64     `json:"bytesSent"`
	BytesRecv   int64     `json:"bytesRecv"`
	StartedAt   time.Time `json:"startedAt"`
	LastError   string    `json:"lastError,omitempty"`
}
