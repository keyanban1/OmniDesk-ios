package vaultpilot

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"path"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"
	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

// Pure-Go SFTP v3 backend supporting password + PEM private key authentication,
// random-access offset reading for instant video Range streaming, and full CRUD.
type sftpBackend struct {
	cfg      SourceConfig
	tsDialer tsadapter.Dialer

	mu        sync.Mutex
	sshClient *ssh.Client
	sftpSess  *ssh.Session
	sftpIn    io.WriteCloser
	sftpOut   io.Reader
	reqSeq    atomic.Uint32
	lastRoute string
	baseRoot  string
}

const (
	fxpInit     byte = 1
	fxpVersion  byte = 2
	fxpOpen     byte = 3
	fxpClose    byte = 4
	fxpRead     byte = 5
	fxpWrite    byte = 6
	fxpStat     byte = 17
	fxpOpendir  byte = 11
	fxpReaddir  byte = 12
	fxpRemove   byte = 13
	fxpMkdir    byte = 14
	fxpRmdir    byte = 15
	fxpRealpath byte = 16
	fxpRename   byte = 18

	fxpStatus byte = 101
	fxpHandle byte = 102
	fxpData   byte = 103
	fxpName   byte = 104
	fxpAttrs  byte = 105

	fxOk  uint32 = 0
	fxEOF uint32 = 1

	fxfRead   uint32 = 0x00000001
	fxfWrite  uint32 = 0x00000002
	fxfCreat  uint32 = 0x00000008
	fxfTrunc  uint32 = 0x00000010
	attrSize  uint32 = 0x00000001
	attrPerms uint32 = 0x00000004
	attrTime  uint32 = 0x00000008
)

func newSFTPBackend(cfg SourceConfig, tsDialer tsadapter.Dialer) (*sftpBackend, error) {
	if strings.TrimSpace(cfg.Host) == "" {
		return nil, errors.New("SFTP 主机地址不能为空")
	}
	if strings.TrimSpace(cfg.Username) == "" {
		return nil, errors.New("SFTP 用户名不能为空")
	}
	return &sftpBackend{
		cfg:      cfg,
		tsDialer: tsDialer,
	}, nil
}

func (b *sftpBackend) ensureConnectedLocked(ctx context.Context) error {
	if b.sshClient != nil && b.sftpIn != nil && b.sftpOut != nil {
		return nil
	}
	b.closeLocked()

	port := b.cfg.Port
	if port <= 0 {
		port = 22
	}
	addr := net.JoinHostPort(strings.TrimSpace(b.cfg.Host), strconv.Itoa(port))
	conn, route, err := dialWithTransport(ctx, b.tsDialer, addr, b.cfg.Transport)
	if err != nil {
		return fmt.Errorf("SFTP 连接失败: %w", err)
	}
	b.lastRoute = route

	var authMethods []ssh.AuthMethod
	if keyPEM := strings.TrimSpace(b.cfg.PrivateKey); keyPEM != "" {
		var signer ssh.Signer
		var kErr error
		if b.cfg.PrivateKeyPass != "" {
			signer, kErr = ssh.ParsePrivateKeyWithPassphrase([]byte(keyPEM), []byte(b.cfg.PrivateKeyPass))
		} else {
			signer, kErr = ssh.ParsePrivateKey([]byte(keyPEM))
		}
		if kErr != nil {
			_ = conn.Close()
			return fmt.Errorf("解析 SSH 私钥失败: %w", kErr)
		}
		authMethods = append(authMethods, ssh.PublicKeys(signer))
	}
	if b.cfg.Password != "" {
		authMethods = append(authMethods,
			ssh.Password(b.cfg.Password),
			ssh.KeyboardInteractive(func(user, instruction string, questions []string, echos []bool) ([]string, error) {
				ans := make([]string, len(questions))
				for i := range questions {
					ans[i] = b.cfg.Password
				}
				return ans, nil
			}),
		)
	}

	sshCfg := &ssh.ClientConfig{
		User:            strings.TrimSpace(b.cfg.Username),
		Auth:            authMethods,
		HostKeyCallback: ssh.InsecureIgnoreHostKey(),
		Timeout:         15 * time.Second,
	}

	cConn, chans, reqs, err := ssh.NewClientConn(conn, addr, sshCfg)
	if err != nil {
		_ = conn.Close()
		return fmt.Errorf("SSH 握手/认证失败: %w", err)
	}
	client := ssh.NewClient(cConn, chans, reqs)

	sess, err := client.NewSession()
	if err != nil {
		_ = client.Close()
		return fmt.Errorf("创建 SFTP 会话失败: %w", err)
	}
	stdin, err := sess.StdinPipe()
	if err != nil {
		_ = sess.Close()
		_ = client.Close()
		return err
	}
	stdout, err := sess.StdoutPipe()
	if err != nil {
		_ = sess.Close()
		_ = client.Close()
		return err
	}
	if err := sess.RequestSubsystem("sftp"); err != nil {
		_ = sess.Close()
		_ = client.Close()
		return fmt.Errorf("启动 SFTP 子系统失败: %w", err)
	}

	b.sshClient = client
	b.sftpSess = sess
	b.sftpIn = stdin
	b.sftpOut = stdout

	// Send SFTP v3 INIT
	var initPayload bytes.Buffer
	_ = binary.Write(&initPayload, binary.BigEndian, uint32(3))
	if err := b.writePacketLocked(fxpInit, initPayload.Bytes()); err != nil {
		b.closeLocked()
		return err
	}
	pType, _, err := b.readPacketLocked()
	if err != nil || pType != fxpVersion {
		b.closeLocked()
		return fmt.Errorf("SFTP 初始化失败: %v", err)
	}

	b.baseRoot = cleanVirtualPath(b.cfg.BasePath)
	return nil
}

func (b *sftpBackend) closeLocked() {
	if b.sftpIn != nil {
		_ = b.sftpIn.Close()
		b.sftpIn = nil
	}
	if b.sftpSess != nil {
		_ = b.sftpSess.Close()
		b.sftpSess = nil
	}
	if b.sshClient != nil {
		_ = b.sshClient.Close()
		b.sshClient = nil
	}
	b.sftpOut = nil
}

func (b *sftpBackend) remotePath(virtualPath string) string {
	return joinVirtualPath(b.baseRoot, virtualPath)
}

func (b *sftpBackend) writePacketLocked(pType byte, payload []byte) error {
	var hdr [5]byte
	binary.BigEndian.PutUint32(hdr[0:4], uint32(1+len(payload)))
	hdr[4] = pType
	if _, err := b.sftpIn.Write(hdr[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		if _, err := b.sftpIn.Write(payload); err != nil {
			return err
		}
	}
	return nil
}

func (b *sftpBackend) readPacketLocked() (byte, []byte, error) {
	var lenBuf [4]byte
	if _, err := io.ReadFull(b.sftpOut, lenBuf[:]); err != nil {
		return 0, nil, err
	}
	pktLen := binary.BigEndian.Uint32(lenBuf[:])
	if pktLen == 0 || pktLen > 32*1024*1024 {
		return 0, nil, fmt.Errorf("invalid SFTP packet size %d", pktLen)
	}
	buf := make([]byte, pktLen)
	if _, err := io.ReadFull(b.sftpOut, buf); err != nil {
		return 0, nil, err
	}
	return buf[0], buf[1:], nil
}

func (b *sftpBackend) nextID() uint32 {
	return b.reqSeq.Add(1)
}

func (b *sftpBackend) Test(ctx context.Context) TestResult {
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
		Message:   fmt.Sprintf("SFTP 连接成功 (%dms · 根目录 %d 项)", latency, len(entries)),
	}
}

func (b *sftpBackend) List(ctx context.Context, dirPath string) ([]FileEntry, error) {
	b.mu.Lock()
	defer b.mu.Unlock()

	if err := b.ensureConnectedLocked(ctx); err != nil {
		return nil, err
	}
	cleanDir := cleanVirtualPath(dirPath)
	rDir := b.remotePath(cleanDir)

	var buf bytes.Buffer
	putU32(&buf, b.nextID())
	putStr(&buf, rDir)
	if err := b.writePacketLocked(fxpOpendir, buf.Bytes()); err != nil {
		b.closeLocked()
		return nil, err
	}
	pType, body, err := b.readPacketLocked()
	if err != nil {
		b.closeLocked()
		return nil, err
	}
	if pType == fxpStatus {
		return nil, parseSFTPStatusErr(body)
	}
	if pType != fxpHandle {
		return nil, fmt.Errorf("unexpected SFTP response %d", pType)
	}
	handle, err := readHandle(body)
	if err != nil {
		return nil, err
	}
	defer b.closeHandleLocked(handle)

	var out []FileEntry
	for {
		var rbuf bytes.Buffer
		putU32(&rbuf, b.nextID())
		putBytes(&rbuf, handle)
		if err := b.writePacketLocked(fxpReaddir, rbuf.Bytes()); err != nil {
			b.closeLocked()
			return nil, err
		}
		rt, rb, err := b.readPacketLocked()
		if err != nil {
			b.closeLocked()
			return nil, err
		}
		if rt == fxpStatus {
			code, msg := parseSFTPStatus(rb)
			if code == fxEOF {
				break
			}
			return nil, fmt.Errorf("SFTP readdir error (%d): %s", code, msg)
		}
		if rt != fxpName {
			return nil, fmt.Errorf("unexpected readdir response %d", rt)
		}
		entries, err := parseSFTPNameEntries(rb, cleanDir)
		if err != nil {
			return nil, err
		}
		out = append(out, entries...)
	}

	sortEntries(out)
	return out, nil
}

func (b *sftpBackend) Stat(ctx context.Context, filePath string) (FileEntry, error) {
	b.mu.Lock()
	defer b.mu.Unlock()

	if err := b.ensureConnectedLocked(ctx); err != nil {
		return FileEntry{}, err
	}
	cleanPath := cleanVirtualPath(filePath)
	rPath := b.remotePath(cleanPath)

	var buf bytes.Buffer
	putU32(&buf, b.nextID())
	putStr(&buf, rPath)
	if err := b.writePacketLocked(fxpStat, buf.Bytes()); err != nil {
		b.closeLocked()
		return FileEntry{}, err
	}
	pt, body, err := b.readPacketLocked()
	if err != nil {
		b.closeLocked()
		return FileEntry{}, err
	}
	if pt == fxpStatus {
		return FileEntry{}, parseSFTPStatusErr(body)
	}
	if pt != fxpAttrs || len(body) < 4 {
		return FileEntry{}, fmt.Errorf("unexpected SFTP stat response %d", pt)
	}
	size, isDir, modTime, _ := parseSFTPAttrs(body[4:])
	name := path.Base(cleanPath)
	return FileEntry{
		Name:     name,
		Path:     cleanPath,
		IsDir:    isDir,
		Size:     size,
		ModTime:  modTime,
		MimeType: guessMimeType(name, isDir),
	}, nil
}

func (b *sftpBackend) OpenRange(ctx context.Context, filePath string, offset, length int64) (io.ReadCloser, int64, error) {
	if offset < 0 {
		offset = 0
	}
	if length == 0 {
		return io.NopCloser(bytes.NewReader(nil)), 0, nil
	}
	st, err := b.Stat(ctx, filePath)
	if err != nil {
		return nil, 0, err
	}
	if st.IsDir {
		return nil, 0, errors.New("cannot stream a directory")
	}

	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.ensureConnectedLocked(ctx); err != nil {
		return nil, 0, err
	}
	rPath := b.remotePath(filePath)
	var buf bytes.Buffer
	putU32(&buf, b.nextID())
	putStr(&buf, rPath)
	putU32(&buf, fxfRead)
	putU32(&buf, 0) // empty attrs
	if err := b.writePacketLocked(fxpOpen, buf.Bytes()); err != nil {
		b.closeLocked()
		return nil, 0, err
	}
	pt, body, err := b.readPacketLocked()
	if err != nil {
		b.closeLocked()
		return nil, 0, err
	}
	if pt == fxpStatus {
		return nil, 0, parseSFTPStatusErr(body)
	}
	handle, err := readHandle(body)
	if err != nil {
		return nil, 0, err
	}

	end := st.Size
	if offset > end {
		offset = end
	}
	if length >= 0 && length < end-offset {
		end = offset + length
	}
	return &sftpRangeReader{
		backend: b,
		handle:  handle,
		pos:     offset,
		end:     end,
	}, st.Size, nil
}

type sftpRangeReader struct {
	backend *sftpBackend
	handle  []byte
	pos     int64
	end     int64
	closed  bool
}

func (r *sftpRangeReader) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if r.closed || r.pos >= r.end {
		return 0, io.EOF
	}
	chunk := len(p)
	if chunk > 64*1024 {
		chunk = 64 * 1024
	}
	if rem := r.end - r.pos; int64(chunk) > rem {
		chunk = int(rem)
	}

	r.backend.mu.Lock()
	defer r.backend.mu.Unlock()
	if r.backend.sftpIn == nil {
		return 0, io.ErrUnexpectedEOF
	}

	var buf bytes.Buffer
	putU32(&buf, r.backend.nextID())
	putBytes(&buf, r.handle)
	_ = binary.Write(&buf, binary.BigEndian, uint64(r.pos))
	putU32(&buf, uint32(chunk))
	if err := r.backend.writePacketLocked(fxpRead, buf.Bytes()); err != nil {
		r.backend.closeLocked()
		return 0, err
	}
	pt, body, err := r.backend.readPacketLocked()
	if err != nil {
		r.backend.closeLocked()
		return 0, err
	}
	if pt == fxpStatus {
		code, msg := parseSFTPStatus(body)
		if code == fxEOF {
			return 0, io.EOF
		}
		return 0, fmt.Errorf("SFTP read error (%d): %s", code, msg)
	}
	if pt != fxpData || len(body) < 8 {
		return 0, fmt.Errorf("unexpected SFTP read response %d", pt)
	}
	dataLen := binary.BigEndian.Uint32(body[4:8])
	if int(8+dataLen) > len(body) {
		return 0, io.ErrUnexpectedEOF
	}
	n := copy(p, body[8:8+dataLen])
	r.pos += int64(n)
	return n, nil
}

func (r *sftpRangeReader) Close() error {
	if r.closed {
		return nil
	}
	r.closed = true
	r.backend.mu.Lock()
	defer r.backend.mu.Unlock()
	if r.backend.sftpIn != nil {
		r.backend.closeHandleLocked(r.handle)
	}
	return nil
}

func (b *sftpBackend) Put(ctx context.Context, filePath string, r io.Reader, size int64) error {
	b.mu.Lock()
	defer b.mu.Unlock()

	if err := b.ensureConnectedLocked(ctx); err != nil {
		return err
	}
	rPath := b.remotePath(filePath)
	var buf bytes.Buffer
	putU32(&buf, b.nextID())
	putStr(&buf, rPath)
	putU32(&buf, fxfWrite|fxfCreat|fxfTrunc)
	putU32(&buf, 0)
	if err := b.writePacketLocked(fxpOpen, buf.Bytes()); err != nil {
		b.closeLocked()
		return err
	}
	pt, body, err := b.readPacketLocked()
	if err != nil {
		b.closeLocked()
		return err
	}
	if pt == fxpStatus {
		return parseSFTPStatusErr(body)
	}
	handle, err := readHandle(body)
	if err != nil {
		return err
	}
	defer b.closeHandleLocked(handle)

	chunkBuf := make([]byte, 32*1024)
	var offset uint64
	for {
		n, rErr := r.Read(chunkBuf)
		if n > 0 {
			var wbuf bytes.Buffer
			putU32(&wbuf, b.nextID())
			putBytes(&wbuf, handle)
			_ = binary.Write(&wbuf, binary.BigEndian, offset)
			putBytes(&wbuf, chunkBuf[:n])
			if err := b.writePacketLocked(fxpWrite, wbuf.Bytes()); err != nil {
				b.closeLocked()
				return err
			}
			wt, wb, err := b.readPacketLocked()
			if err != nil {
				b.closeLocked()
				return err
			}
			if wt != fxpStatus {
				return fmt.Errorf("unexpected SFTP write response %d", wt)
			}
			if code, msg := parseSFTPStatus(wb); code != fxOk {
				return fmt.Errorf("SFTP write failed (%d): %s", code, msg)
			}
			offset += uint64(n)
		}
		if rErr != nil {
			if errors.Is(rErr, io.EOF) {
				break
			}
			return rErr
		}
	}
	return nil
}

func (b *sftpBackend) Mkdir(ctx context.Context, dirPath string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.ensureConnectedLocked(ctx); err != nil {
		return err
	}
	var buf bytes.Buffer
	putU32(&buf, b.nextID())
	putStr(&buf, b.remotePath(dirPath))
	putU32(&buf, 0)
	if err := b.writePacketLocked(fxpMkdir, buf.Bytes()); err != nil {
		b.closeLocked()
		return err
	}
	_, body, err := b.readPacketLocked()
	if err != nil {
		b.closeLocked()
		return err
	}
	if code, msg := parseSFTPStatus(body); code != fxOk {
		return fmt.Errorf("SFTP mkdir failed (%d): %s", code, msg)
	}
	return nil
}

func (b *sftpBackend) Rename(ctx context.Context, oldPath, newPath string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.ensureConnectedLocked(ctx); err != nil {
		return err
	}
	var buf bytes.Buffer
	putU32(&buf, b.nextID())
	putStr(&buf, b.remotePath(oldPath))
	putStr(&buf, b.remotePath(newPath))
	if err := b.writePacketLocked(fxpRename, buf.Bytes()); err != nil {
		b.closeLocked()
		return err
	}
	_, body, err := b.readPacketLocked()
	if err != nil {
		b.closeLocked()
		return err
	}
	if code, msg := parseSFTPStatus(body); code != fxOk {
		return fmt.Errorf("SFTP rename failed (%d): %s", code, msg)
	}
	return nil
}

func (b *sftpBackend) Delete(ctx context.Context, targetPath string, isDir bool) error {
	if isDir {
		entries, err := b.List(ctx, targetPath)
		if err == nil {
			for _, e := range entries {
				if dErr := b.Delete(ctx, e.Path, e.IsDir); dErr != nil {
					return dErr
				}
			}
		}
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.ensureConnectedLocked(ctx); err != nil {
		return err
	}
	op := fxpRemove
	if isDir {
		op = fxpRmdir
	}
	var buf bytes.Buffer
	putU32(&buf, b.nextID())
	putStr(&buf, b.remotePath(targetPath))
	if err := b.writePacketLocked(op, buf.Bytes()); err != nil {
		b.closeLocked()
		return err
	}
	_, body, err := b.readPacketLocked()
	if err != nil {
		b.closeLocked()
		return err
	}
	if code, msg := parseSFTPStatus(body); code != fxOk {
		return fmt.Errorf("SFTP delete failed (%d): %s", code, msg)
	}
	return nil
}

func (b *sftpBackend) Close() error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.closeLocked()
	return nil
}

func (b *sftpBackend) closeHandleLocked(handle []byte) {
	var buf bytes.Buffer
	putU32(&buf, b.nextID())
	putBytes(&buf, handle)
	if err := b.writePacketLocked(fxpClose, buf.Bytes()); err != nil {
		b.closeLocked()
		return
	}
	if _, _, err := b.readPacketLocked(); err != nil {
		b.closeLocked()
	}
}

// MARK: - SFTP Binary Helpers

func putU32(b *bytes.Buffer, v uint32) {
	_ = binary.Write(b, binary.BigEndian, v)
}

func putStr(b *bytes.Buffer, s string) {
	putU32(b, uint32(len(s)))
	b.WriteString(s)
}

func putBytes(b *bytes.Buffer, raw []byte) {
	putU32(b, uint32(len(raw)))
	b.Write(raw)
}

func readStr(data []byte) (string, []byte, error) {
	if len(data) < 4 {
		return "", nil, io.ErrUnexpectedEOF
	}
	n := binary.BigEndian.Uint32(data[:4])
	if int(4+n) > len(data) {
		return "", nil, io.ErrUnexpectedEOF
	}
	return string(data[4 : 4+n]), data[4+n:], nil
}

func readHandle(body []byte) ([]byte, error) {
	if len(body) < 8 {
		return nil, io.ErrUnexpectedEOF
	}
	n := binary.BigEndian.Uint32(body[4:8])
	if int(8+n) > len(body) {
		return nil, io.ErrUnexpectedEOF
	}
	out := make([]byte, n)
	copy(out, body[8:8+n])
	return out, nil
}

func parseSFTPStatus(body []byte) (uint32, string) {
	if len(body) < 8 {
		return 4, "malformed SFTP status"
	}
	code := binary.BigEndian.Uint32(body[4:8])
	msg, _, _ := readStr(body[8:])
	return code, msg
}

func parseSFTPStatusErr(body []byte) error {
	code, msg := parseSFTPStatus(body)
	if msg == "" {
		msg = fmt.Sprintf("status code %d", code)
	}
	return fmt.Errorf("SFTP error (%d): %s", code, msg)
}

func parseSFTPAttrs(data []byte) (size int64, isDir bool, modTime time.Time, rest []byte) {
	if len(data) < 4 {
		return 0, false, time.Time{}, nil
	}
	flags := binary.BigEndian.Uint32(data[:4])
	cur := data[4:]
	if flags&attrSize != 0 && len(cur) >= 8 {
		size = int64(binary.BigEndian.Uint64(cur[:8]))
		cur = cur[8:]
	}
	if flags&0x00000002 != 0 && len(cur) >= 8 { // uid/gid
		cur = cur[8:]
	}
	if flags&attrPerms != 0 && len(cur) >= 4 {
		mode := binary.BigEndian.Uint32(cur[:4])
		isDir = (mode & 0o170000) == 0o040000
		cur = cur[4:]
	}
	if flags&attrTime != 0 && len(cur) >= 8 {
		mtime := binary.BigEndian.Uint32(cur[4:8])
		modTime = time.Unix(int64(mtime), 0)
		cur = cur[8:]
	}
	if flags&0x80000000 != 0 && len(cur) >= 4 { // extended
		count := binary.BigEndian.Uint32(cur[:4])
		cur = cur[4:]
		for i := uint32(0); i < count; i++ {
			_, cur, _ = readStr(cur)
			_, cur, _ = readStr(cur)
		}
	}
	return size, isDir, modTime, cur
}

func parseSFTPNameEntries(body []byte, parentDir string) ([]FileEntry, error) {
	if len(body) < 8 {
		return nil, io.ErrUnexpectedEOF
	}
	count := binary.BigEndian.Uint32(body[4:8])
	cur := body[8:]
	capHint := len(cur) / 16
	if capHint < 16 {
		capHint = 16
	}
	if capHint > 4096 {
		capHint = 4096
	}
	if uint64(count) < uint64(capHint) {
		capHint = int(count)
	}
	out := make([]FileEntry, 0, capHint)
	for i := uint32(0); i < count; i++ {
		name, next, err := readStr(cur)
		if err != nil {
			return out, err
		}
		longName, next2, err := readStr(next)
		if err != nil {
			return out, err
		}
		size, isDir, modTime, next3 := parseSFTPAttrs(next2)
		cur = next3
		if !isDir && strings.HasPrefix(longName, "d") {
			isDir = true
		}
		if name == "." || name == ".." || name == "" {
			continue
		}
		out = append(out, FileEntry{
			Name:     name,
			Path:     joinVirtualPath(parentDir, name),
			IsDir:    isDir,
			Size:     size,
			ModTime:  modTime,
			MimeType: guessMimeType(name, isDir),
		})
	}
	return out, nil
}
