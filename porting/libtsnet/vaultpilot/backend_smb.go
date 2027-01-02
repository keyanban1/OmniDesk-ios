package vaultpilot

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/hirochachacha/go-smb2"
	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

// Pure-Go SMB2/SMB3 backend supporting NTLM authentication over Tailscale or LAN.
// When Share is left empty, "/" dynamically lists all visible SMB shares as top-level folders!
type smbBackend struct {
	cfg       SourceConfig
	tsDialer  tsadapter.Dialer
	mu        sync.Mutex
	conn      net.Conn
	session   *smb2.Session
	shares    map[string]*smb2.Share
	lastRoute string
}

func newSMBBackend(cfg SourceConfig, tsDialer tsadapter.Dialer) (*smbBackend, error) {
	if strings.TrimSpace(cfg.Host) == "" {
		return nil, errors.New("SMB 主机地址不能为空")
	}
	return &smbBackend{
		cfg:      cfg,
		tsDialer: tsDialer,
		shares:   make(map[string]*smb2.Share),
	}, nil
}

func (b *smbBackend) ensureSessionLocked(ctx context.Context) error {
	if b.session != nil {
		return nil
	}
	b.closeLocked()

	port := b.cfg.Port
	if port <= 0 {
		port = 445
	}
	addr := net.JoinHostPort(strings.TrimSpace(b.cfg.Host), strconv.Itoa(port))
	conn, route, err := dialWithTransport(ctx, b.tsDialer, addr, b.cfg.Transport)
	if err != nil {
		return fmt.Errorf("SMB 连接失败: %w", err)
	}
	b.lastRoute = route

	d := &smb2.Dialer{
		Initiator: &smb2.NTLMInitiator{
			User:     strings.TrimSpace(b.cfg.Username),
			Password: b.cfg.Password,
			Domain:   strings.TrimSpace(b.cfg.Domain),
		},
	}
	sess, err := d.DialContext(ctx, conn)
	if err != nil {
		_ = conn.Close()
		return fmt.Errorf("SMB NTLM 认证失败: %w", err)
	}
	b.conn = conn
	b.session = sess
	return nil
}

func (b *smbBackend) mountShareLocked(shareName string) (*smb2.Share, error) {
	if s, ok := b.shares[shareName]; ok {
		return s, nil
	}
	s, err := b.session.Mount(shareName)
	if err != nil {
		return nil, fmt.Errorf("挂载 SMB 共享 [%s] 失败: %w", shareName, err)
	}
	b.shares[shareName] = s
	return s, nil
}

func (b *smbBackend) closeLocked() {
	for k, s := range b.shares {
		_ = s.Umount()
		delete(b.shares, k)
	}
	if b.session != nil {
		_ = b.session.Logoff()
		b.session = nil
	}
	if b.conn != nil {
		_ = b.conn.Close()
		b.conn = nil
	}
}

// resolveShareAndRel splits virtualPath into (shareName, relativePathInsideShare).
func (b *smbBackend) resolveShareAndRel(virtualPath string) (string, string, error) {
	clean := cleanVirtualPath(virtualPath)
	fixedShare := strings.TrimSpace(b.cfg.Share)
	if fixedShare != "" {
		joined := joinVirtualPath(b.cfg.BasePath, clean)
		rel := strings.TrimPrefix(joined, "/")
		return fixedShare, rel, nil
	}
	// Multi-share mode: first path segment is the share name.
	trimmed := strings.TrimPrefix(clean, "/")
	if trimmed == "" {
		return "", "", nil
	}
	parts := strings.SplitN(trimmed, "/", 2)
	rel := ""
	if len(parts) == 2 {
		rel = parts[1]
	}
	return parts[0], rel, nil
}

func (b *smbBackend) Test(ctx context.Context) TestResult {
	start := time.Now()
	tCtx, cancel := context.WithTimeout(ctx, 18*time.Second)
	defer cancel()

	b.mu.Lock()
	err := b.ensureSessionLocked(tCtx)
	route := b.lastRoute
	if err != nil {
		b.mu.Unlock()
		return TestResult{Reachable: false, LatencyMs: time.Since(start).Milliseconds(), UsedRoute: route, Error: err.Error()}
	}
	rawShares, _ := b.session.ListSharenames()
	var visibleShares []string
	for _, s := range rawShares {
		if !strings.HasSuffix(s, "$") {
			visibleShares = append(visibleShares, s)
		}
	}
	fixedShare := strings.TrimSpace(b.cfg.Share)
	if fixedShare != "" {
		if _, mErr := b.mountShareLocked(fixedShare); mErr != nil {
			b.mu.Unlock()
			return TestResult{
				Reachable: false,
				LatencyMs: time.Since(start).Milliseconds(),
				UsedRoute: route,
				Shares:    visibleShares,
				Error:     mErr.Error(),
			}
		}
	}
	b.mu.Unlock()

	latency := time.Since(start).Milliseconds()
	msg := fmt.Sprintf("SMB 连接成功 (%dms · 发现 %d 个共享)", latency, len(visibleShares))
	if fixedShare != "" {
		msg = fmt.Sprintf("SMB 共享 [%s] 连接成功 (%dms)", fixedShare, latency)
	}
	return TestResult{
		Reachable: true,
		LatencyMs: latency,
		UsedRoute: route,
		Message:   msg,
		Shares:    visibleShares,
	}
}

func (b *smbBackend) List(ctx context.Context, dirPath string) ([]FileEntry, error) {
	b.mu.Lock()
	defer b.mu.Unlock()

	if err := b.ensureSessionLocked(ctx); err != nil {
		return nil, err
	}
	cleanDir := cleanVirtualPath(dirPath)
	shareName, rel, err := b.resolveShareAndRel(cleanDir)
	if err != nil {
		return nil, err
	}

	// Root listing in multi-share mode returns all non-administrative shares.
	if shareName == "" {
		names, err := b.session.ListSharenames()
		if err != nil {
			b.closeLocked()
			return nil, fmt.Errorf("枚举 SMB 共享列表失败: %w", err)
		}
		var out []FileEntry
		for _, name := range names {
			if strings.HasSuffix(name, "$") {
				continue
			}
			out = append(out, FileEntry{
				Name:     name,
				Path:     "/" + name,
				IsDir:    true,
				MimeType: "inode/directory",
			})
		}
		sortEntries(out)
		return out, nil
	}

	share, err := b.mountShareLocked(shareName)
	if err != nil {
		return nil, err
	}
	smbDir := rel
	if smbDir == "" {
		smbDir = "."
	}
	infos, err := share.WithContext(ctx).ReadDir(smbDir)
	if err != nil {
		if !os.IsNotExist(err) {
			b.closeLocked()
		}
		return nil, fmt.Errorf("读取 SMB 目录失败: %w", err)
	}

	out := make([]FileEntry, 0, len(infos))
	for _, info := range infos {
		name := info.Name()
		if name == "." || name == ".." {
			continue
		}
		out = append(out, FileEntry{
			Name:     name,
			Path:     joinVirtualPath(cleanDir, name),
			IsDir:    info.IsDir(),
			Size:     info.Size(),
			ModTime:  info.ModTime(),
			MimeType: guessMimeType(name, info.IsDir()),
		})
	}
	sortEntries(out)
	return out, nil
}

func (b *smbBackend) Stat(ctx context.Context, filePath string) (FileEntry, error) {
	b.mu.Lock()
	defer b.mu.Unlock()

	if err := b.ensureSessionLocked(ctx); err != nil {
		return FileEntry{}, err
	}
	cleanPath := cleanVirtualPath(filePath)
	shareName, rel, err := b.resolveShareAndRel(cleanPath)
	if err != nil {
		return FileEntry{}, err
	}
	if shareName == "" || rel == "" {
		return FileEntry{Name: path.Base(cleanPath), Path: cleanPath, IsDir: true}, nil
	}
	share, err := b.mountShareLocked(shareName)
	if err != nil {
		return FileEntry{}, err
	}
	info, err := share.Stat(rel)
	if err != nil {
		return FileEntry{}, err
	}
	name := path.Base(cleanPath)
	return FileEntry{
		Name:     name,
		Path:     cleanPath,
		IsDir:    info.IsDir(),
		Size:     info.Size(),
		ModTime:  info.ModTime(),
		MimeType: guessMimeType(name, info.IsDir()),
	}, nil
}

func (b *smbBackend) OpenRange(ctx context.Context, filePath string, offset, length int64) (io.ReadCloser, int64, error) {
	b.mu.Lock()
	defer b.mu.Unlock()

	if err := b.ensureSessionLocked(ctx); err != nil {
		return nil, 0, err
	}
	shareName, rel, err := b.resolveShareAndRel(filePath)
	if err != nil || shareName == "" || rel == "" {
		return nil, 0, errors.New("无效的 SMB 文件路径")
	}
	share, err := b.mountShareLocked(shareName)
	if err != nil {
		return nil, 0, err
	}
	f, err := share.Open(rel)
	if err != nil {
		return nil, 0, fmt.Errorf("打开 SMB 文件失败: %w", err)
	}
	info, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return nil, 0, err
	}
	if info.IsDir() {
		_ = f.Close()
		return nil, 0, errors.New("cannot stream a directory")
	}
	if offset > 0 {
		if _, err := f.Seek(offset, io.SeekStart); err != nil {
			_ = f.Close()
			return nil, 0, err
		}
	}
	if length >= 0 {
		return &limitedReadCloser{r: io.LimitReader(f, length), c: f}, info.Size(), nil
	}
	return f, info.Size(), nil
}

func (b *smbBackend) Put(ctx context.Context, filePath string, r io.Reader, size int64) error {
	b.mu.Lock()
	defer b.mu.Unlock()

	if err := b.ensureSessionLocked(ctx); err != nil {
		return err
	}
	shareName, rel, err := b.resolveShareAndRel(filePath)
	if err != nil || shareName == "" || rel == "" {
		return errors.New("无效的 SMB 目标路径")
	}
	share, err := b.mountShareLocked(shareName)
	if err != nil {
		return err
	}
	f, err := share.Create(rel)
	if err != nil {
		return fmt.Errorf("创建 SMB 文件失败: %w", err)
	}
	_, copyErr := io.Copy(f, r)
	closeErr := f.Close()
	if copyErr != nil {
		return copyErr
	}
	return closeErr
}

func (b *smbBackend) Mkdir(ctx context.Context, dirPath string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.ensureSessionLocked(ctx); err != nil {
		return err
	}
	shareName, rel, err := b.resolveShareAndRel(dirPath)
	if err != nil || shareName == "" || rel == "" {
		return errors.New("请先进入具体的 SMB 共享目录后再新建文件夹")
	}
	share, err := b.mountShareLocked(shareName)
	if err != nil {
		return err
	}
	return share.MkdirAll(rel, 0o755)
}

func (b *smbBackend) Rename(ctx context.Context, oldPath, newPath string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.ensureSessionLocked(ctx); err != nil {
		return err
	}
	oldShare, oldRel, err := b.resolveShareAndRel(oldPath)
	if err != nil || oldShare == "" || oldRel == "" {
		return errors.New("无效的源路径")
	}
	newShare, newRel, err := b.resolveShareAndRel(newPath)
	if err != nil || newShare != oldShare || newRel == "" {
		return errors.New("不支持跨 SMB 共享重命名")
	}
	share, err := b.mountShareLocked(oldShare)
	if err != nil {
		return err
	}
	return share.Rename(oldRel, newRel)
}

func (b *smbBackend) Delete(ctx context.Context, targetPath string, isDir bool) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.ensureSessionLocked(ctx); err != nil {
		return err
	}
	shareName, rel, err := b.resolveShareAndRel(targetPath)
	if err != nil || shareName == "" || rel == "" {
		return errors.New("不能删除 SMB 共享根目录")
	}
	share, err := b.mountShareLocked(shareName)
	if err != nil {
		return err
	}
	if isDir {
		return share.RemoveAll(rel)
	}
	return share.Remove(rel)
}

func (b *smbBackend) Close() error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.closeLocked()
	return nil
}
