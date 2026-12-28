package vaultpilot

import "time"

// Protocol identifies a supported remote storage backend protocol.
type Protocol string

const (
	ProtoWebDAV Protocol = "webdav"
	ProtoSFTP   Protocol = "sftp"
	ProtoSMB    Protocol = "smb"
	ProtoFTP    Protocol = "ftp"
	ProtoS3     Protocol = "s3"
)

// TransportMode selects how the backend dials the remote host.
type TransportMode string

const (
	TransportAuto      TransportMode = "auto"
	TransportTailscale TransportMode = "tailscale"
	TransportDirect    TransportMode = "direct"
)

// SourceConfig describes connection parameters for a base remote storage source.
type SourceConfig struct {
	ID               string        `json:"id"`
	Name             string        `json:"name"`
	Protocol         Protocol      `json:"protocol"`
	Transport        TransportMode `json:"transport,omitempty"` // auto | tailscale | direct
	URL              string        `json:"url,omitempty"`       // WebDAV full URL or S3 endpoint URL
	Host             string        `json:"host,omitempty"`      // SFTP / SMB / FTP host
	Port             int           `json:"port,omitempty"`
	Username         string        `json:"username,omitempty"`
	Password         string        `json:"password,omitempty"`
	PrivateKey       string        `json:"privateKey,omitempty"`       // SFTP PEM private key
	PrivateKeyPass   string        `json:"privateKeyPass,omitempty"`   // SFTP key passphrase
	Share            string        `json:"share,omitempty"`            // SMB share name
	Domain           string        `json:"domain,omitempty"`           // SMB domain
	Bucket           string        `json:"bucket,omitempty"`           // S3 bucket
	Region           string        `json:"region,omitempty"`           // S3 region (default us-east-1)
	AccessKey        string        `json:"accessKey,omitempty"`        // S3 access key ID
	SecretKey        string        `json:"secretKey,omitempty"`        // S3 secret access key
	ForcePathStyle   bool          `json:"forcePathStyle,omitempty"`   // S3 path-style addressing
	TLSMode          string        `json:"tlsMode,omitempty"`          // FTP: none | explicit | implicit
	BasePath         string        `json:"basePath,omitempty"`         // Optional root path prefix
	AllowInsecureTLS bool          `json:"allowInsecureTls,omitempty"` // Self-signed HTTPS/FTPS
}

// CryptConfig describes an Rclone Crypt overlay layered on top of a SourceConfig.
type CryptConfig struct {
	ID                      string `json:"id,omitempty"`
	Name                    string `json:"name,omitempty"`
	SourceID                string `json:"sourceId,omitempty"`
	BasePath                string `json:"basePath,omitempty"`                // Encrypted subpath inside source
	Password                string `json:"password"`                          // Plaintext or rclone-obscured password
	PasswordIsObscured      bool   `json:"passwordIsObscured,omitempty"`      // Auto-detected if true
	Salt                    string `json:"salt,omitempty"`                    // Optional password2 (salt)
	SaltIsObscured          bool   `json:"saltIsObscured,omitempty"`          // Auto-detected if true
	FilenameEncryption      string `json:"filenameEncryption,omitempty"`      // standard | obfuscate | off
	DirectoryNameEncryption *bool  `json:"directoryNameEncryption,omitempty"` // default true
	FilenameEncoding        string `json:"filenameEncoding,omitempty"`        // base32 | base64 | base32768 (default base32)
	Suffix                  string `json:"suffix,omitempty"`                  // Optional encrypted file suffix (off defaults to ".bin"; "none" disables; custom e.g. ".bin"/".mp4"/".enc")
}

// MountSpec combines a base storage source with an optional Rclone Crypt overlay.
type MountSpec struct {
	Source SourceConfig `json:"source"`
	Crypt  *CryptConfig `json:"crypt,omitempty"`
}

// FileEntry describes a single file or directory returned by List / Stat.
type FileEntry struct {
	Name      string    `json:"name"`
	Path      string    `json:"path"` // Virtual path relative to mount root (starts with "/")
	IsDir     bool      `json:"isDir"`
	Size      int64     `json:"size"`
	ModTime   time.Time `json:"modTime"`
	MimeType  string    `json:"mimeType,omitempty"`
	Encrypted bool      `json:"encrypted,omitempty"`
}

// TestResult reports connection test latency, active route, and optional SMB shares.
type TestResult struct {
	Reachable bool     `json:"reachable"`
	LatencyMs int64    `json:"latencyMs"`
	UsedRoute string   `json:"usedRoute,omitempty"`
	Message   string   `json:"message,omitempty"`
	Error     string   `json:"error,omitempty"`
	Shares    []string `json:"shares,omitempty"`
}

// ListResponse is returned by POST /_bridge/vault/list.
type ListResponse struct {
	Path    string      `json:"path"`
	Entries []FileEntry `json:"entries"`
	Error   string      `json:"error,omitempty"`
}

// DownloadEvent is emitted as NDJSON lines during POST /_bridge/vault/download-stream.
type DownloadEvent struct {
	Type             string `json:"type"` // "progress" | "done" | "error"
	ReceivedBytes    int64  `json:"receivedBytes,omitempty"`
	TotalBytes       int64  `json:"totalBytes,omitempty"`
	SpeedBytesPerSec int64  `json:"speedBytesPerSec,omitempty"`
	Path             string `json:"path,omitempty"`
	Error            string `json:"error,omitempty"`
}

// RcloneParseResult summarizes sources & crypt mounts parsed from an rclone.conf snippet.
type RcloneParseResult struct {
	Sources  []SourceConfig `json:"sources"`
	Crypts   []CryptConfig  `json:"crypts"`
	Warnings []string       `json:"warnings,omitempty"`
}
