package vaultpilot

import (
	"context"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

// Backend defines the unified virtual filesystem contract implemented by
// WebDAV, SFTP, SMB, FTP/FTPS, S3, and the transparent Rclone Crypt wrapper.
type Backend interface {
	Test(ctx context.Context) TestResult
	List(ctx context.Context, dirPath string) ([]FileEntry, error)
	Stat(ctx context.Context, filePath string) (FileEntry, error)
	// OpenRange opens a byte stream starting at offset (length < 0 means to EOF).
	// Returns the stream, total file size, and any error.
	OpenRange(ctx context.Context, filePath string, offset, length int64) (io.ReadCloser, int64, error)
	Put(ctx context.Context, filePath string, r io.Reader, size int64) error
	Mkdir(ctx context.Context, dirPath string) error
	Rename(ctx context.Context, oldPath, newPath string) error
	Delete(ctx context.Context, targetPath string, isDir bool) error
	Close() error
}

// ReadSeekerBackend is an optional fast-path interface for backends (like CryptBackend)
// that can return an io.ReadSeekCloser directly for http.ServeContent.
type ReadSeekerBackend interface {
	OpenReadSeeker(ctx context.Context, filePath string) (io.ReadSeekCloser, FileEntry, error)
}

// rangeBackedReadSeeker adapts any Backend's OpenRange into an io.ReadSeekCloser
// suitable for http.ServeContent (HTTP 206 Partial Content video seeking).
type rangeBackedReadSeeker struct {
	ctx     context.Context
	backend Backend
	path    string
	size    int64
	pos     int64
	stream  io.ReadCloser
	strPos  int64
}

func newRangeBackedReadSeeker(ctx context.Context, b Backend, filePath string, size int64) *rangeBackedReadSeeker {
	return &rangeBackedReadSeeker{
		ctx:     ctx,
		backend: b,
		path:    filePath,
		size:    size,
		strPos:  -1,
	}
}

func (r *rangeBackedReadSeeker) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if r.size >= 0 && r.pos >= r.size {
		return 0, io.EOF
	}
	if r.stream == nil || r.strPos != r.pos {
		if r.stream != nil {
			_ = r.stream.Close()
			r.stream = nil
		}
		rc, total, err := r.backend.OpenRange(r.ctx, r.path, r.pos, -1)
		if err != nil {
			return 0, err
		}
		if r.size < 0 && total >= 0 {
			r.size = total
		}
		r.stream = rc
		r.strPos = r.pos
	}
	n, err := r.stream.Read(p)
	r.pos += int64(n)
	r.strPos += int64(n)
	return n, err
}

func (r *rangeBackedReadSeeker) Seek(offset int64, whence int) (int64, error) {
	var next int64
	switch whence {
	case io.SeekStart:
		next = offset
	case io.SeekCurrent:
		next = r.pos + offset
	case io.SeekEnd:
		if r.size < 0 {
			return 0, errors.New("cannot seek from end when file size is unknown")
		}
		next = r.size + offset
	default:
		return 0, errors.New("invalid seek whence")
	}
	if next < 0 {
		return 0, errors.New("negative seek position")
	}
	r.pos = next
	return r.pos, nil
}

func (r *rangeBackedReadSeeker) Close() error {
	if r.stream != nil {
		err := r.stream.Close()
		r.stream = nil
		r.strPos = -1
		return err
	}
	return nil
}

// MARK: - Transparent Rclone Crypt Backend Wrapper

type CryptBackend struct {
	base     Backend
	cipher   *RcloneCipher
	basePath string
}

func NewCryptBackend(base Backend, cfg CryptConfig) (*CryptBackend, error) {
	c, err := NewRcloneCipher(cfg)
	if err != nil {
		return nil, err
	}
	return &CryptBackend{
		base:     base,
		cipher:   c,
		basePath: cleanVirtualPath(cfg.BasePath),
	}, nil
}

func (cb *CryptBackend) mapPath(virtualPath string, isDir bool) string {
	encRel := cb.cipher.EncryptPath(virtualPath, isDir)
	return joinVirtualPath(cb.basePath, encRel)
}

func (cb *CryptBackend) Test(ctx context.Context) TestResult {
	res := cb.base.Test(ctx)
	if !res.Reachable {
		return res
	}
	if _, err := cb.List(ctx, "/"); err != nil {
		res.Reachable = false
		res.Error = fmt.Sprintf("底层连接成功，但读取加密目录失败: %v", err)
		return res
	}
	res.Message = "Rclone Crypt 解密视图就绪 · " + res.Message
	return res
}

func (cb *CryptBackend) List(ctx context.Context, dirPath string) ([]FileEntry, error) {
	cleanDir := cleanVirtualPath(dirPath)
	remoteDir := cb.mapPath(cleanDir, true)
	rawEntries, err := cb.base.List(ctx, remoteDir)
	if err != nil {
		return nil, err
	}
	out := make([]FileEntry, 0, len(rawEntries))
	for _, entry := range rawEntries {
		plainName, ok := cb.cipher.DecryptSegment(entry.Name, entry.IsDir)
		if !ok || plainName == "" {
			continue
		}
		plainSize := entry.Size
		if !entry.IsDir {
			if entry.Size < 0 {
				plainSize = -1
			} else if ds, err := DecryptedSize(entry.Size); err == nil {
				plainSize = ds
			} else {
				continue
			}
		}
		vPath := joinVirtualPath(cleanDir, plainName)
		out = append(out, FileEntry{
			Name:      plainName,
			Path:      vPath,
			IsDir:     entry.IsDir,
			Size:      plainSize,
			ModTime:   entry.ModTime,
			MimeType:  guessMimeType(plainName, entry.IsDir),
			Encrypted: true,
		})
	}
	sortEntries(out)
	return out, nil
}

func (cb *CryptBackend) Stat(ctx context.Context, filePath string) (FileEntry, error) {
	cleanPath := cleanVirtualPath(filePath)
	if cleanPath == "/" {
		return FileEntry{Name: "/", Path: "/", IsDir: true, Encrypted: true}, nil
	}
	remoteFile := cb.mapPath(cleanPath, false)
	st, err := cb.base.Stat(ctx, remoteFile)
	if err != nil {
		// Retry as directory in case directory_name_encryption differs or filename_encryption == off
		remoteDir := cb.mapPath(cleanPath, true)
		if remoteDir != remoteFile {
			if dst, dErr := cb.base.Stat(ctx, remoteDir); dErr == nil && dst.IsDir {
				return FileEntry{
					Name:      path.Base(cleanPath),
					Path:      cleanPath,
					IsDir:     true,
					ModTime:   dst.ModTime,
					Encrypted: true,
				}, nil
			}
		}
		return FileEntry{}, err
	}
	plainSize := st.Size
	if !st.IsDir {
		ds, dErr := DecryptedSize(st.Size)
		if dErr != nil {
			return FileEntry{}, dErr
		}
		plainSize = ds
	}
	name := path.Base(cleanPath)
	return FileEntry{
		Name:      name,
		Path:      cleanPath,
		IsDir:     st.IsDir,
		Size:      plainSize,
		ModTime:   st.ModTime,
		MimeType:  guessMimeType(name, st.IsDir),
		Encrypted: true,
	}, nil
}

type cryptCachedMeta struct {
	cipherSize int64
	modTime    time.Time
	hasNonce   bool
	baseNonce  [rcloneNonceSize]byte
	cachedAt   time.Time
}

func (cb *CryptBackend) OpenReadSeeker(ctx context.Context, filePath string) (io.ReadSeekCloser, FileEntry, error) {
	return cb.OpenReadSeekerCached(ctx, filePath, nil, nil, -1)
}

func (cb *CryptBackend) OpenReadSeekerCached(
	ctx context.Context,
	filePath string,
	cached *cryptCachedMeta,
	onUpdate func(cryptCachedMeta),
	hintPlainEnd int64,
) (io.ReadSeekCloser, FileEntry, error) {
	cleanPath := cleanVirtualPath(filePath)
	remoteFile := cb.mapPath(cleanPath, false)

	var cipherSize int64
	var modTime time.Time
	if cached != nil && cached.cipherSize >= rcloneFileHeaderSize {
		cipherSize = cached.cipherSize
		modTime = cached.modTime
	} else {
		st, err := cb.base.Stat(ctx, remoteFile)
		if err != nil {
			return nil, FileEntry{}, err
		}
		if st.IsDir {
			return nil, FileEntry{}, errors.New("cannot stream a directory")
		}
		cipherSize = st.Size
		modTime = st.ModTime
		if onUpdate != nil {
			onUpdate(cryptCachedMeta{
				cipherSize: cipherSize,
				modTime:    modTime,
				cachedAt:   time.Now(),
			})
		}
	}

	rs, err := NewCryptReadSeeker(ctx, cb.cipher, cipherSize, func(rCtx context.Context, cipherOffset, length int64) (io.ReadCloser, error) {
		rc, _, oErr := cb.base.OpenRange(rCtx, remoteFile, cipherOffset, length)
		return rc, oErr
	})
	if err != nil {
		return nil, FileEntry{}, err
	}
	if cached != nil && cached.hasNonce {
		rs.SetPreloadedHeader(cached.baseNonce)
	} else if onUpdate != nil {
		rs.SetOnHeaderLoaded(func(nonce [rcloneNonceSize]byte) {
			onUpdate(cryptCachedMeta{
				cipherSize: cipherSize,
				modTime:    modTime,
				hasNonce:   true,
				baseNonce:  nonce,
				cachedAt:   time.Now(),
			})
		})
	}
	if hintPlainEnd >= 0 {
		rs.SetHintEnd(hintPlainEnd)
	}

	name := path.Base(cleanPath)
	entry := FileEntry{
		Name:      name,
		Path:      cleanPath,
		IsDir:     false,
		Size:      rs.PlainSize(),
		ModTime:   modTime,
		MimeType:  guessMimeType(name, false),
		Encrypted: true,
	}
	return rs, entry, nil
}

func (cb *CryptBackend) OpenRange(ctx context.Context, filePath string, offset, length int64) (io.ReadCloser, int64, error) {
	rs, entry, err := cb.OpenReadSeeker(ctx, filePath)
	if err != nil {
		return nil, 0, err
	}
	if offset > 0 {
		if _, err := rs.Seek(offset, io.SeekStart); err != nil {
			_ = rs.Close()
			return nil, 0, err
		}
	}
	if length >= 0 {
		return &limitedReadCloser{r: io.LimitReader(rs, length), c: rs}, entry.Size, nil
	}
	return rs, entry.Size, nil
}

func (cb *CryptBackend) Put(ctx context.Context, filePath string, r io.Reader, size int64) error {
	cleanPath := cleanVirtualPath(filePath)
	remoteFile := cb.mapPath(cleanPath, false)
	encReader, err := NewCryptEncryptReader(cb.cipher, r)
	if err != nil {
		return err
	}
	encSize := int64(-1)
	if size >= 0 {
		encSize = EncryptedSize(size)
	}
	return cb.base.Put(ctx, remoteFile, encReader, encSize)
}

func (cb *CryptBackend) Mkdir(ctx context.Context, dirPath string) error {
	return cb.base.Mkdir(ctx, cb.mapPath(dirPath, true))
}

func (cb *CryptBackend) Rename(ctx context.Context, oldPath, newPath string) error {
	st, err := cb.Stat(ctx, oldPath)
	isDir := err == nil && st.IsDir
	return cb.base.Rename(ctx, cb.mapPath(oldPath, isDir), cb.mapPath(newPath, isDir))
}

func (cb *CryptBackend) Delete(ctx context.Context, targetPath string, isDir bool) error {
	return cb.base.Delete(ctx, cb.mapPath(targetPath, isDir), isDir)
}

func (cb *CryptBackend) Close() error {
	return cb.base.Close()
}

type limitedReadCloser struct {
	r io.Reader
	c io.Closer
}

func (l *limitedReadCloser) Read(p []byte) (int, error) { return l.r.Read(p) }
func (l *limitedReadCloser) Close() error               { return l.c.Close() }

// MARK: - Path, MIME, Sorting & Unified Routing Helpers

func cleanVirtualPath(p string) string {
	trimmed := strings.TrimSpace(p)
	trimmed = strings.ReplaceAll(trimmed, "\x00", "")
	trimmed = strings.ReplaceAll(trimmed, "\\", "/")
	if trimmed == "" || trimmed == "." {
		return "/"
	}
	cleaned := path.Clean("/" + strings.TrimPrefix(trimmed, "/"))
	if !strings.HasPrefix(cleaned, "/") {
		return "/" + cleaned
	}
	return cleaned
}

func joinVirtualPath(base, rel string) string {
	b := cleanVirtualPath(base)
	r := strings.TrimPrefix(cleanVirtualPath(rel), "/")
	if r == "" {
		return b
	}
	if b == "/" {
		return "/" + r
	}
	return b + "/" + r
}

func sortEntries(entries []FileEntry) {
	sort.Slice(entries, func(i, j int) bool {
		if entries[i].IsDir != entries[j].IsDir {
			return entries[i].IsDir
		}
		return strings.ToLower(entries[i].Name) < strings.ToLower(entries[j].Name)
	})
}

func guessMimeType(name string, isDir bool) string {
	if isDir {
		return "inode/directory"
	}
	ext := strings.ToLower(filepath.Ext(name))
	switch ext {
	case ".mp4", ".m4v":
		return "video/mp4"
	case ".mov":
		return "video/quicktime"
	case ".mkv":
		return "video/x-matroska"
	case ".ts", ".m2ts":
		return "video/mp2t"
	case ".flv":
		return "video/x-flv"
	case ".avi":
		return "video/x-msvideo"
	case ".webm":
		return "video/webm"
	case ".mp3":
		return "audio/mpeg"
	case ".m4a":
		return "audio/mp4"
	case ".flac":
		return "audio/flac"
	case ".wav":
		return "audio/wav"
	case ".ogg":
		return "audio/ogg"
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".png":
		return "image/png"
	case ".gif":
		return "image/gif"
	case ".webp":
		return "image/webp"
	case ".heic", ".heif":
		return "image/heic"
	case ".svg":
		return "image/svg+xml"
	case ".pdf":
		return "application/pdf"
	case ".md", ".markdown":
		return "text/markdown"
	case ".json":
		return "application/json"
	case ".yaml", ".yml", ".toml", ".ini", ".conf", ".log", ".txt", ".sh", ".py", ".go", ".swift", ".js", ".css", ".html", ".xml":
		return "text/plain; charset=utf-8"
	}
	if mt := mime.TypeByExtension(ext); mt != "" {
		return mt
	}
	return "application/octet-stream"
}

// MARK: - Shared Tailscale / LAN / Public Dialer

type startupWaiter interface {
	IsStarting() bool
	WaitUntilRunning(ctx context.Context) bool
}

func dialWithTransport(ctx context.Context, tsDialer tsadapter.Dialer, address string, mode TransportMode) (net.Conn, string, error) {
	directDialer := (&net.Dialer{Timeout: 12 * time.Second, KeepAlive: 30 * time.Second}).DialContext
	host, _, splitErr := net.SplitHostPort(address)
	if splitErr != nil {
		host = address
	}

	waitTS := func(maxWait time.Duration) error {
		if tsDialer == nil {
			return errors.New("tailscale dialer unavailable")
		}
		if tsDialer.IsRunning() {
			return nil
		}
		if w, ok := tsDialer.(startupWaiter); ok && w.IsStarting() {
			wCtx, cancel := context.WithTimeout(ctx, maxWait)
			defer cancel()
			if w.WaitUntilRunning(wCtx) {
				return nil
			}
		}
		if tsDialer.IsRunning() {
			return nil
		}
		return errors.New("内置 Tailscale 节点尚未连接")
	}

	switch mode {
	case TransportTailscale:
		if err := waitTS(8 * time.Second); err != nil {
			return nil, "tailscale", err
		}
		conn, err := tsDialer.DialContext(ctx, "tcp", address)
		return conn, "tailscale", err

	case TransportDirect:
		conn, err := directDialer(ctx, "tcp", address)
		return conn, "direct", err

	default: // TransportAuto
		if isTailscaleTarget(host) {
			if err := waitTS(6 * time.Second); err != nil {
				return nil, "tailscale", err
			}
			conn, err := tsDialer.DialContext(ctx, "tcp", address)
			return conn, "tailscale", err
		}
		if isPrivateLANIP(host) && tsDialer != nil && tsDialer.IsRunning() {
			fastCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
			conn, dErr := directDialer(fastCtx, "tcp", address)
			cancel()
			if dErr == nil {
				return conn, "direct", nil
			}
			tsConn, tsErr := tsDialer.DialContext(ctx, "tcp", address)
			if tsErr == nil {
				return tsConn, "tailscale", nil
			}
			return nil, "direct/tailscale", fmt.Errorf("direct: %v; tailscale: %w", dErr, tsErr)
		}
		conn, dErr := directDialer(ctx, "tcp", address)
		if dErr == nil {
			return conn, "direct", nil
		}
		if tsDialer != nil && tsDialer.IsRunning() {
			if tsConn, tsErr := tsDialer.DialContext(ctx, "tcp", address); tsErr == nil {
				return tsConn, "tailscale", nil
			}
		}
		return nil, "direct", dErr
	}
}

func isTailscaleTarget(host string) bool {
	h := strings.ToLower(strings.TrimSpace(host))
	if strings.HasSuffix(h, ".ts.net") {
		return true
	}
	ip := net.ParseIP(h)
	if ip == nil {
		return false
	}
	if ip4 := ip.To4(); ip4 != nil {
		return ip4[0] == 100 && ip4[1] >= 64 && ip4[1] <= 127
	}
	return len(ip) == net.IPv6len && ip[0] == 0xfd && ip[1] == 0x7a && ip[2] == 0x11 && ip[3] == 0x5c
}

func isPrivateLANIP(host string) bool {
	ip := net.ParseIP(strings.TrimSpace(host))
	if ip == nil {
		return false
	}
	if ip4 := ip.To4(); ip4 != nil {
		if ip4[0] == 10 {
			return true
		}
		if ip4[0] == 172 && ip4[1] >= 16 && ip4[1] <= 31 {
			return true
		}
		if ip4[0] == 192 && ip4[1] == 168 {
			return true
		}
	}
	return false
}
