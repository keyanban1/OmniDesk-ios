package vaultpilot

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"path"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/jlaffaye/ftp"
	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

// Pure-Go FTP / FTPS backend supporting Tailscale & LAN routing, explicit/implicit TLS,
// REST offset seeking for Range video playback, and full CRUD.
type ftpBackend struct {
	cfg       SourceConfig
	tsDialer  tsadapter.Dialer
	mu        sync.Mutex
	lastRoute string
}

func newFTPBackend(cfg SourceConfig, tsDialer tsadapter.Dialer) (*ftpBackend, error) {
	if strings.TrimSpace(cfg.Host) == "" {
		return nil, errors.New("FTP 主机地址不能为空")
	}
	return &ftpBackend{
		cfg:      cfg,
		tsDialer: tsDialer,
	}, nil
}

func (b *ftpBackend) dial(ctx context.Context) (*ftp.ServerConn, error) {
	port := b.cfg.Port
	if port <= 0 {
		if strings.EqualFold(b.cfg.TLSMode, "implicit") {
			port = 990
		} else {
			port = 21
		}
	}
	host := strings.TrimSpace(b.cfg.Host)
	addr := net.JoinHostPort(host, strconv.Itoa(port))

	opts := []ftp.DialOption{
		ftp.DialWithContext(ctx),
		ftp.DialWithDialFunc(func(network, targetAddr string) (net.Conn, error) {
			conn, route, err := dialWithTransport(ctx, b.tsDialer, targetAddr, b.cfg.Transport)
			if err == nil {
				b.mu.Lock()
				b.lastRoute = route
				b.mu.Unlock()
			}
			return conn, err
		}),
	}

	tlsCfg := &tls.Config{
		ServerName:         host,
		InsecureSkipVerify: b.cfg.AllowInsecureTLS,
		MinVersion:         tls.VersionTLS12,
	}
	switch strings.ToLower(strings.TrimSpace(b.cfg.TLSMode)) {
	case "explicit":
		opts = append(opts, ftp.DialWithExplicitTLS(tlsCfg))
	case "implicit":
		opts = append(opts, ftp.DialWithTLS(tlsCfg))
	}

	conn, err := ftp.Dial(addr, opts...)
	if err != nil {
		return nil, fmt.Errorf("FTP 连接失败: %w", err)
	}
	user := strings.TrimSpace(b.cfg.Username)
	pass := b.cfg.Password
	if user == "" {
		user = "anonymous"
		if pass == "" {
			pass = "anonymous@omnidesk"
		}
	}
	if err := conn.Login(user, pass); err != nil {
		_ = conn.Quit()
		return nil, fmt.Errorf("FTP 登录失败: %w", err)
	}
	return conn, nil
}

func (b *ftpBackend) remotePath(virtualPath string) string {
	return joinVirtualPath(b.cfg.BasePath, virtualPath)
}

func (b *ftpBackend) Test(ctx context.Context) TestResult {
	start := time.Now()
	tCtx, cancel := context.WithTimeout(ctx, 18*time.Second)
	defer cancel()

	entries, err := b.List(tCtx, "/")
	latency := time.Since(start).Milliseconds()
	b.mu.Lock()
	route := b.lastRoute
	b.mu.Unlock()
	if err != nil {
		return TestResult{Reachable: false, LatencyMs: latency, UsedRoute: route, Error: err.Error()}
	}
	return TestResult{
		Reachable: true,
		LatencyMs: latency,
		UsedRoute: route,
		Message:   fmt.Sprintf("FTP 连接成功 (%dms · 根目录 %d 项)", latency, len(entries)),
	}
}

func (b *ftpBackend) List(ctx context.Context, dirPath string) ([]FileEntry, error) {
	conn, err := b.dial(ctx)
	if err != nil {
		return nil, err
	}
	defer conn.Quit()

	cleanDir := cleanVirtualPath(dirPath)
	rawEntries, err := conn.List(b.remotePath(cleanDir))
	if err != nil {
		return nil, fmt.Errorf("FTP 列目录失败: %w", err)
	}
	out := make([]FileEntry, 0, len(rawEntries))
	for _, e := range rawEntries {
		if e.Name == "." || e.Name == ".." || e.Name == "" {
			continue
		}
		isDir := e.Type == ftp.EntryTypeFolder
		out = append(out, FileEntry{
			Name:     e.Name,
			Path:     joinVirtualPath(cleanDir, e.Name),
			IsDir:    isDir,
			Size:     int64(e.Size),
			ModTime:  e.Time,
			MimeType: guessMimeType(e.Name, isDir),
		})
	}
	sortEntries(out)
	return out, nil
}

func (b *ftpBackend) Stat(ctx context.Context, filePath string) (FileEntry, error) {
	cleanPath := cleanVirtualPath(filePath)
	if cleanPath == "/" {
		return FileEntry{Name: "/", Path: "/", IsDir: true}, nil
	}
	conn, err := b.dial(ctx)
	if err != nil {
		return FileEntry{}, err
	}
	defer conn.Quit()

	rPath := b.remotePath(cleanPath)
	name := path.Base(cleanPath)
	if sz, err := conn.FileSize(rPath); err == nil {
		modTime, _ := conn.GetTime(rPath)
		return FileEntry{
			Name:     name,
			Path:     cleanPath,
			IsDir:    false,
			Size:     sz,
			ModTime:  modTime,
			MimeType: guessMimeType(name, false),
		}, nil
	}
	// Fallback: inspect parent directory listing
	parent := path.Dir(cleanPath)
	entries, err := conn.List(b.remotePath(parent))
	if err != nil {
		return FileEntry{}, err
	}
	for _, e := range entries {
		if e.Name == name {
			isDir := e.Type == ftp.EntryTypeFolder
			return FileEntry{
				Name:     name,
				Path:     cleanPath,
				IsDir:    isDir,
				Size:     int64(e.Size),
				ModTime:  e.Time,
				MimeType: guessMimeType(name, isDir),
			}, nil
		}
	}
	return FileEntry{}, errors.New("FTP 文件不存在")
}

func (b *ftpBackend) OpenRange(ctx context.Context, filePath string, offset, length int64) (io.ReadCloser, int64, error) {
	conn, err := b.dial(ctx)
	if err != nil {
		return nil, 0, err
	}
	rPath := b.remotePath(filePath)
	totalSize, _ := conn.FileSize(rPath)

	resp, err := conn.RetrFrom(rPath, uint64(max(offset, 0)))
	if err != nil {
		_ = conn.Quit()
		return nil, 0, fmt.Errorf("FTP 读取文件失败: %w", err)
	}
	var reader io.Reader = resp
	if length >= 0 {
		reader = io.LimitReader(resp, length)
	}
	return &ftpStreamCloser{r: reader, resp: resp, conn: conn}, totalSize, nil
}

type ftpStreamCloser struct {
	r    io.Reader
	resp *ftp.Response
	conn *ftp.ServerConn
}

func (f *ftpStreamCloser) Read(p []byte) (int, error) { return f.r.Read(p) }
func (f *ftpStreamCloser) Close() error {
	_ = f.resp.Close()
	return f.conn.Quit()
}

func (b *ftpBackend) Put(ctx context.Context, filePath string, r io.Reader, size int64) error {
	conn, err := b.dial(ctx)
	if err != nil {
		return err
	}
	defer conn.Quit()
	return conn.Stor(b.remotePath(filePath), r)
}

func (b *ftpBackend) Mkdir(ctx context.Context, dirPath string) error {
	conn, err := b.dial(ctx)
	if err != nil {
		return err
	}
	defer conn.Quit()
	return conn.MakeDir(b.remotePath(dirPath))
}

func (b *ftpBackend) Rename(ctx context.Context, oldPath, newPath string) error {
	conn, err := b.dial(ctx)
	if err != nil {
		return err
	}
	defer conn.Quit()
	return conn.Rename(b.remotePath(oldPath), b.remotePath(newPath))
}

func (b *ftpBackend) Delete(ctx context.Context, targetPath string, isDir bool) error {
	conn, err := b.dial(ctx)
	if err != nil {
		return err
	}
	defer conn.Quit()
	rPath := b.remotePath(targetPath)
	if isDir {
		return conn.RemoveDirRecur(rPath)
	}
	return conn.Delete(rPath)
}

func (b *ftpBackend) Close() error { return nil }
