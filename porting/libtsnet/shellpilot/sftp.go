package shellpilot

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"path"
	"sort"
	"strings"
	"sync/atomic"

	"golang.org/x/crypto/ssh"
)

// Pure-Go SFTP v3 protocol (draft-ietf-secsh-filexfer-02) packet types & status codes.
const (
	sshFXPInit     byte = 1
	sshFXPVersion  byte = 2
	sshFXPOpen     byte = 3
	sshFXPClose    byte = 4
	sshFXPRead     byte = 5
	sshFXPWrite    byte = 6
	sshFXPSetstat  byte = 9
	sshFXPOpendir  byte = 11
	sshFXPReaddir  byte = 12
	sshFXPRemove   byte = 13
	sshFXPMkdir    byte = 14
	sshFXPRmdir    byte = 15
	sshFXPRealpath byte = 16
	sshFXPStat     byte = 17
	sshFXPRename   byte = 18

	sshFXPStatus byte = 101
	sshFXPHandle byte = 102
	sshFXPData   byte = 103
	sshFXPName   byte = 104
	sshFXPAttrs  byte = 105

	sshFXOk        uint32 = 0
	sshFXEOF       uint32 = 1
	sshFXNoSuch    uint32 = 2
	sshFXPermDeny  uint32 = 3
	sshFXFailure   uint32 = 4

	sshFXFRead  uint32 = 0x00000001
	sshFXFWrite uint32 = 0x00000002
	sshFXFCreat uint32 = 0x00000008
	sshFXFTrunc uint32 = 0x00000010

	sshFileXferAttrSize        uint32 = 0x00000001
	sshFileXferAttrUIDGID      uint32 = 0x00000002
	sshFileXferAttrPermissions uint32 = 0x00000004
	sshFileXferAttrACModTime   uint32 = 0x00000008
	sshFileXferAttrExtended    uint32 = 0x80000000
)

type sftpClient struct {
	session *ssh.Session
	stdin   io.WriteCloser
	stdout  io.Reader
	reqID   atomic.Uint32
}

func newSFTPClient(sshClient *ssh.Client) (*sftpClient, error) {
	sess, err := sshClient.NewSession()
	if err != nil {
		return nil, fmt.Errorf("打开 SFTP 会话失败: %w", err)
	}
	stdin, err := sess.StdinPipe()
	if err != nil {
		_ = sess.Close()
		return nil, err
	}
	stdout, err := sess.StdoutPipe()
	if err != nil {
		_ = sess.Close()
		return nil, err
	}
	if err := sess.RequestSubsystem("sftp"); err != nil {
		_ = sess.Close()
		return nil, fmt.Errorf("启动远端 sftp 子系统失败: %w", err)
	}

	c := &sftpClient{
		session: sess,
		stdin:   stdin,
		stdout:  stdout,
	}

	// Send SSH_FXP_INIT (version 3)
	var initPayload bytes.Buffer
	_ = binary.Write(&initPayload, binary.BigEndian, uint32(3))
	if err := c.writePacket(sshFXPInit, initPayload.Bytes()); err != nil {
		c.Close()
		return nil, fmt.Errorf("SFTP 握手发送失败: %w", err)
	}
	pktType, _, err := c.readPacket()
	if err != nil {
		c.Close()
		return nil, fmt.Errorf("SFTP 握手读取失败: %w", err)
	}
	if pktType != sshFXPVersion {
		c.Close()
		return nil, fmt.Errorf("SFTP 握手响应异常 (type=%d)", pktType)
	}
	return c, nil
}

func (c *sftpClient) Close() {
	if c.stdin != nil {
		_ = c.stdin.Close()
	}
	if c.session != nil {
		_ = c.session.Close()
	}
}

func (c *sftpClient) nextID() uint32 {
	return c.reqID.Add(1)
}

func (c *sftpClient) writePacket(pktType byte, payload []byte) error {
	pktLen := uint32(1 + len(payload))
	hdr := make([]byte, 5)
	binary.BigEndian.PutUint32(hdr[0:4], pktLen)
	hdr[4] = pktType
	if _, err := c.stdin.Write(hdr); err != nil {
		return err
	}
	if len(payload) > 0 {
		if _, err := c.stdin.Write(payload); err != nil {
			return err
		}
	}
	return nil
}

func (c *sftpClient) readPacket() (byte, []byte, error) {
	hdr := make([]byte, 4)
	if _, err := io.ReadFull(c.stdout, hdr); err != nil {
		return 0, nil, err
	}
	pktLen := binary.BigEndian.Uint32(hdr)
	if pktLen < 1 || pktLen > 16*1024*1024 {
		return 0, nil, fmt.Errorf("SFTP 数据包长度异常: %d", pktLen)
	}
	buf := make([]byte, pktLen)
	if _, err := io.ReadFull(c.stdout, buf); err != nil {
		return 0, nil, err
	}
	return buf[0], buf[1:], nil
}

func appendSFTPString(buf *bytes.Buffer, s string) {
	_ = binary.Write(buf, binary.BigEndian, uint32(len(s)))
	buf.WriteString(s)
}

func appendSFTPBytes(buf *bytes.Buffer, b []byte) {
	_ = binary.Write(buf, binary.BigEndian, uint32(len(b)))
	buf.Write(b)
}

func readSFTPString(r *bytes.Reader) (string, error) {
	var n uint32
	if err := binary.Read(r, binary.BigEndian, &n); err != nil {
		return "", err
	}
	if n > 4*1024*1024 {
		return "", errors.New("SFTP string too large")
	}
	b := make([]byte, n)
	if _, err := io.ReadFull(r, b); err != nil {
		return "", err
	}
	return string(b), nil
}

func parseSFTPStatus(payload []byte) (uint32, string) {
	r := bytes.NewReader(payload)
	var reqID, code uint32
	_ = binary.Read(r, binary.BigEndian, &reqID)
	_ = binary.Read(r, binary.BigEndian, &code)
	msg, _ := readSFTPString(r)
	if msg == "" {
		switch code {
		case sshFXOk:
			msg = "OK"
		case sshFXEOF:
			msg = "EOF"
		case sshFXNoSuch:
			msg = "文件或目录不存在"
		case sshFXPermDeny:
			msg = "权限不足"
		default:
			msg = fmt.Sprintf("SFTP 错误码 %d", code)
		}
	}
	return code, msg
}

type sftpAttrs struct {
	size    uint64
	mode    uint32
	modTime int64
}

func readSFTPAttrs(r *bytes.Reader) (sftpAttrs, error) {
	var flags uint32
	if err := binary.Read(r, binary.BigEndian, &flags); err != nil {
		return sftpAttrs{}, err
	}
	var a sftpAttrs
	if flags&sshFileXferAttrSize != 0 {
		if err := binary.Read(r, binary.BigEndian, &a.size); err != nil {
			return a, err
		}
	}
	if flags&sshFileXferAttrUIDGID != 0 {
		var uid, gid uint32
		if err := binary.Read(r, binary.BigEndian, &uid); err != nil {
			return a, err
		}
		if err := binary.Read(r, binary.BigEndian, &gid); err != nil {
			return a, err
		}
	}
	if flags&sshFileXferAttrPermissions != 0 {
		if err := binary.Read(r, binary.BigEndian, &a.mode); err != nil {
			return a, err
		}
	}
	if flags&sshFileXferAttrACModTime != 0 {
		var atime, mtime uint32
		if err := binary.Read(r, binary.BigEndian, &atime); err != nil {
			return a, err
		}
		if err := binary.Read(r, binary.BigEndian, &mtime); err != nil {
			return a, err
		}
		a.modTime = int64(mtime)
	}
	if flags&sshFileXferAttrExtended != 0 {
		var count uint32
		if err := binary.Read(r, binary.BigEndian, &count); err != nil {
			return a, err
		}
		for i := uint32(0); i < count; i++ {
			if _, err := readSFTPString(r); err != nil {
				return a, err
			}
			if _, err := readSFTPString(r); err != nil {
				return a, err
			}
		}
	}
	return a, nil
}

func formatPOSIXMode(mode uint32) (modeStr string, isDir bool, isSymlink bool) {
	ft := mode & 0o170000
	var typeChar byte = '-'
	switch ft {
	case 0o040000:
		typeChar = 'd'
		isDir = true
	case 0o120000:
		typeChar = 'l'
		isSymlink = true
	}
	const rwx = "rwxrwxrwx"
	out := make([]byte, 10)
	out[0] = typeChar
	for i := 0; i < 9; i++ {
		if mode&(1<<uint(8-i)) != 0 {
			out[i+1] = rwx[i]
		} else {
			out[i+1] = '-'
		}
	}
	return string(out), isDir, isSymlink
}

func (c *sftpClient) Realpath(p string) (string, error) {
	if strings.TrimSpace(p) == "" {
		p = "."
	}
	var req bytes.Buffer
	_ = binary.Write(&req, binary.BigEndian, c.nextID())
	appendSFTPString(&req, p)
	if err := c.writePacket(sshFXPRealpath, req.Bytes()); err != nil {
		return "", err
	}
	pktType, payload, err := c.readPacket()
	if err != nil {
		return "", err
	}
	if pktType == sshFXPStatus {
		_, msg := parseSFTPStatus(payload)
		return "", errors.New(msg)
	}
	if pktType != sshFXPName {
		return "", fmt.Errorf("unexpected SFTP response %d for realpath", pktType)
	}
	r := bytes.NewReader(payload)
	var reqID, count uint32
	_ = binary.Read(r, binary.BigEndian, &reqID)
	_ = binary.Read(r, binary.BigEndian, &count)
	if count == 0 {
		return "/", nil
	}
	name, err := readSFTPString(r)
	if err != nil {
		return "", err
	}
	return name, nil
}

func (c *sftpClient) closeHandle(handle string) {
	var req bytes.Buffer
	_ = binary.Write(&req, binary.BigEndian, c.nextID())
	appendSFTPString(&req, handle)
	if c.writePacket(sshFXPClose, req.Bytes()) == nil {
		_, _, _ = c.readPacket()
	}
}

func (c *sftpClient) statTarget(remotePath string) (sftpAttrs, bool) {
	var req bytes.Buffer
	_ = binary.Write(&req, binary.BigEndian, c.nextID())
	appendSFTPString(&req, remotePath)
	if err := c.writePacket(sshFXPStat, req.Bytes()); err != nil {
		return sftpAttrs{}, false
	}
	pktType, payload, err := c.readPacket()
	if err != nil || pktType != sshFXPAttrs {
		return sftpAttrs{}, false
	}
	r := bytes.NewReader(payload)
	var reqID uint32
	if err := binary.Read(r, binary.BigEndian, &reqID); err != nil {
		return sftpAttrs{}, false
	}
	attrs, err := readSFTPAttrs(r)
	if err != nil {
		return sftpAttrs{}, false
	}
	return attrs, true
}

func (c *sftpClient) ListDir(dirPath string) (string, []SFTPFileEntry, error) {
	resolved, err := c.Realpath(dirPath)
	if err != nil {
		return "", nil, err
	}

	var openReq bytes.Buffer
	_ = binary.Write(&openReq, binary.BigEndian, c.nextID())
	appendSFTPString(&openReq, resolved)
	if err := c.writePacket(sshFXPOpendir, openReq.Bytes()); err != nil {
		return resolved, nil, err
	}
	pktType, payload, err := c.readPacket()
	if err != nil {
		return resolved, nil, err
	}
	if pktType == sshFXPStatus {
		_, msg := parseSFTPStatus(payload)
		return resolved, nil, errors.New(msg)
	}
	if pktType != sshFXPHandle {
		return resolved, nil, fmt.Errorf("unexpected SFTP opendir response %d", pktType)
	}
	hr := bytes.NewReader(payload)
	var reqID uint32
	_ = binary.Read(hr, binary.BigEndian, &reqID)
	handle, err := readSFTPString(hr)
	if err != nil {
		return resolved, nil, err
	}
	defer c.closeHandle(handle)

	var entries []SFTPFileEntry
	for {
		var rdReq bytes.Buffer
		_ = binary.Write(&rdReq, binary.BigEndian, c.nextID())
		appendSFTPString(&rdReq, handle)
		if err := c.writePacket(sshFXPReaddir, rdReq.Bytes()); err != nil {
			return resolved, nil, err
		}
		rt, rp, err := c.readPacket()
		if err != nil {
			return resolved, nil, err
		}
		if rt == sshFXPStatus {
			code, msg := parseSFTPStatus(rp)
			if code == sshFXEOF {
				break
			}
			return resolved, nil, errors.New(msg)
		}
		if rt != sshFXPName {
			break
		}
		nr := bytes.NewReader(rp)
		var rid, count uint32
		_ = binary.Read(nr, binary.BigEndian, &rid)
		_ = binary.Read(nr, binary.BigEndian, &count)
		for i := uint32(0); i < count; i++ {
			name, err := readSFTPString(nr)
			if err != nil {
				break
			}
			longName, err := readSFTPString(nr)
			if err != nil {
				break
			}
			attrs, err := readSFTPAttrs(nr)
			if err != nil {
				break
			}
			if name == "." || name == ".." {
				continue
			}
			modeStr, isDir, isSym := formatPOSIXMode(attrs.mode)
			if attrs.mode == 0 && len(longName) > 0 {
				if longName[0] == 'd' {
					isDir = true
					modeStr = "drwxr-xr-x"
				} else if longName[0] == 'l' {
					isSym = true
				}
			}
			fullPath := path.Join(resolved, name)
			entries = append(entries, SFTPFileEntry{
				Name:       name,
				Path:       fullPath,
				Size:       attrs.size,
				IsDir:      isDir,
				IsSymlink:  isSym,
				ModeString: modeStr,
				ModTime:    attrs.modTime,
			})
		}
	}

	// Resolve symlink targets (capped at 64 per directory) so symlinked directories
	// like /bin or /var/www/current open as folders instead of triggering file download.
	symResolved := 0
	for i := range entries {
		if entries[i].IsSymlink && !entries[i].IsDir && symResolved < 64 {
			symResolved++
			if attrs, ok := c.statTarget(entries[i].Path); ok {
				_, targetIsDir, _ := formatPOSIXMode(attrs.mode)
				if targetIsDir {
					entries[i].IsDir = true
				} else if attrs.size > 0 {
					entries[i].Size = attrs.size
				}
			}
		}
	}

	sort.Slice(entries, func(i, j int) bool {
		if entries[i].IsDir != entries[j].IsDir {
			return entries[i].IsDir
		}
		return strings.ToLower(entries[i].Name) < strings.ToLower(entries[j].Name)
	})
	if entries == nil {
		entries = []SFTPFileEntry{}
	}
	return resolved, entries, nil
}

func (c *sftpClient) simpleStatusOp(pktType byte, build func(*bytes.Buffer)) error {
	var req bytes.Buffer
	_ = binary.Write(&req, binary.BigEndian, c.nextID())
	build(&req)
	if err := c.writePacket(pktType, req.Bytes()); err != nil {
		return err
	}
	rt, rp, err := c.readPacket()
	if err != nil {
		return err
	}
	if rt == sshFXPStatus {
		code, msg := parseSFTPStatus(rp)
		if code != sshFXOk {
			return errors.New(msg)
		}
		return nil
	}
	return fmt.Errorf("unexpected SFTP response %d", rt)
}

func (c *sftpClient) Mkdir(p string) error {
	return c.simpleStatusOp(sshFXPMkdir, func(buf *bytes.Buffer) {
		appendSFTPString(buf, p)
		_ = binary.Write(buf, binary.BigEndian, uint32(0)) // empty attrs
	})
}

func (c *sftpClient) Rename(oldPath, newPath string) error {
	return c.simpleStatusOp(sshFXPRename, func(buf *bytes.Buffer) {
		appendSFTPString(buf, oldPath)
		appendSFTPString(buf, newPath)
	})
}

func (c *sftpClient) Remove(p string, isDir bool) error {
	op := sshFXPRemove
	if isDir {
		op = sshFXPRmdir
	}
	return c.simpleStatusOp(op, func(buf *bytes.Buffer) {
		appendSFTPString(buf, p)
	})
}

func (c *sftpClient) openFile(p string, flags uint32) (string, error) {
	var req bytes.Buffer
	_ = binary.Write(&req, binary.BigEndian, c.nextID())
	appendSFTPString(&req, p)
	_ = binary.Write(&req, binary.BigEndian, flags)
	_ = binary.Write(&req, binary.BigEndian, uint32(0)) // empty attrs
	if err := c.writePacket(sshFXPOpen, req.Bytes()); err != nil {
		return "", err
	}
	rt, rp, err := c.readPacket()
	if err != nil {
		return "", err
	}
	if rt == sshFXPStatus {
		_, msg := parseSFTPStatus(rp)
		return "", errors.New(msg)
	}
	if rt != sshFXPHandle {
		return "", fmt.Errorf("unexpected SFTP open response %d", rt)
	}
	hr := bytes.NewReader(rp)
	var rid uint32
	_ = binary.Read(hr, binary.BigEndian, &rid)
	return readSFTPString(hr)
}

func (c *sftpClient) Download(remotePath string, w io.Writer, maxBytes int64) (int64, error) {
	handle, err := c.openFile(remotePath, sshFXFRead)
	if err != nil {
		return 0, err
	}
	defer c.closeHandle(handle)

	const (
		chunkSize     uint32 = 32768
		pipelineDepth int    = 16
	)

	type readReqMeta struct {
		id     uint32
		offset uint64
		size   uint32
	}
	type readResp struct {
		pktType byte
		payload []byte
	}

	var nextOffset uint64
	var total int64
	var queue []readReqMeta
	outOfOrder := make(map[uint32]readResp)

	sendOne := func() error {
		id := c.nextID()
		var req bytes.Buffer
		_ = binary.Write(&req, binary.BigEndian, id)
		appendSFTPString(&req, handle)
		_ = binary.Write(&req, binary.BigEndian, nextOffset)
		_ = binary.Write(&req, binary.BigEndian, chunkSize)
		if err := c.writePacket(sshFXPRead, req.Bytes()); err != nil {
			return err
		}
		queue = append(queue, readReqMeta{id: id, offset: nextOffset, size: chunkSize})
		nextOffset += uint64(chunkSize)
		return nil
	}

	readForID := func(wantID uint32) (byte, []byte, error) {
		if cached, ok := outOfOrder[wantID]; ok {
			delete(outOfOrder, wantID)
			return cached.pktType, cached.payload, nil
		}
		for {
			rt, rp, err := c.readPacket()
			if err != nil {
				return 0, nil, err
			}
			if len(rp) < 4 {
				return rt, rp, nil
			}
			gotID := binary.BigEndian.Uint32(rp[:4])
			if gotID == wantID {
				return rt, rp, nil
			}
			outOfOrder[gotID] = readResp{pktType: rt, payload: rp}
		}
	}

	drainRemaining := func() {
		for len(queue) > 0 {
			m := queue[0]
			queue = queue[1:]
			_, _, _ = readForID(m.id)
		}
	}

	for {
		// Fill sliding window (when maxBytes is small, avoid over-issuing far past cap).
		for len(queue) < pipelineDepth {
			if maxBytes > 0 && int64(nextOffset) > maxBytes+int64(chunkSize) {
				break
			}
			if err := sendOne(); err != nil {
				return total, err
			}
		}
		if len(queue) == 0 {
			return total, nil
		}

		meta := queue[0]
		queue = queue[1:]
		rt, rp, err := readForID(meta.id)
		if err != nil {
			return total, err
		}
		if rt == sshFXPStatus {
			code, msg := parseSFTPStatus(rp)
			drainRemaining()
			if code == sshFXEOF {
				return total, nil
			}
			return total, errors.New(msg)
		}
		if rt != sshFXPData {
			drainRemaining()
			return total, fmt.Errorf("unexpected SFTP read response %d", rt)
		}
		dr := bytes.NewReader(rp)
		var rid, dataLen uint32
		_ = binary.Read(dr, binary.BigEndian, &rid)
		_ = binary.Read(dr, binary.BigEndian, &dataLen)
		if dataLen == 0 {
			drainRemaining()
			return total, nil
		}
		data := make([]byte, dataLen)
		if _, err := io.ReadFull(dr, data); err != nil {
			drainRemaining()
			return total, err
		}
		if maxBytes > 0 && total+int64(len(data)) > maxBytes {
			drainRemaining()
			return total, fmt.Errorf("文件大小超过在线预览上限 (%d 字节)，请使用下载功能", maxBytes)
		}
		if _, err := w.Write(data); err != nil {
			drainRemaining()
			return total, err
		}
		total += int64(len(data))

		// Handle short read cleanly: drain pipelined requests past the gap and resume from exact offset.
		if dataLen < meta.size {
			drainRemaining()
			nextOffset = uint64(total)
		}
	}
}

func (c *sftpClient) Upload(remotePath string, r io.Reader) (int64, error) {
	handle, err := c.openFile(remotePath, sshFXFWrite|sshFXFCreat|sshFXFTrunc)
	if err != nil {
		return 0, err
	}
	defer c.closeHandle(handle)

	const pipelineDepth = 16
	buf := make([]byte, 32768)
	var offset uint64
	var total int64
	inFlight := 0

	waitOneAck := func() error {
		rt, rp, err := c.readPacket()
		if err != nil {
			return err
		}
		inFlight--
		if rt == sshFXPStatus {
			code, msg := parseSFTPStatus(rp)
			if code != sshFXOk {
				return errors.New(msg)
			}
		}
		return nil
	}

	for {
		n, readErr := r.Read(buf)
		if n > 0 {
			var req bytes.Buffer
			_ = binary.Write(&req, binary.BigEndian, c.nextID())
			appendSFTPString(&req, handle)
			_ = binary.Write(&req, binary.BigEndian, offset)
			appendSFTPBytes(&req, buf[:n])
			if err := c.writePacket(sshFXPWrite, req.Bytes()); err != nil {
				return total, err
			}
			inFlight++
			offset += uint64(n)
			total += int64(n)

			if inFlight >= pipelineDepth {
				if err := waitOneAck(); err != nil {
					for inFlight > 0 {
						if _, _, rErr := c.readPacket(); rErr != nil {
							break
						}
						inFlight--
					}
					return total, err
				}
			}
		}
		if readErr == io.EOF {
			for inFlight > 0 {
				if err := waitOneAck(); err != nil {
					return total, err
				}
			}
			return total, nil
		}
		if readErr != nil {
			for inFlight > 0 {
				if _, _, rErr := c.readPacket(); rErr != nil {
					break
				}
				inFlight--
			}
			return total, readErr
		}
	}
}

func (c *sftpClient) Chmod(remotePath string, mode uint32) error {
	var req bytes.Buffer
	_ = binary.Write(&req, binary.BigEndian, c.nextID())
	appendSFTPString(&req, remotePath)
	_ = binary.Write(&req, binary.BigEndian, sshFileXferAttrPermissions)
	_ = binary.Write(&req, binary.BigEndian, mode&0o7777)
	if err := c.writePacket(sshFXPSetstat, req.Bytes()); err != nil {
		return err
	}
	rt, rp, err := c.readPacket()
	if err != nil {
		return err
	}
	if rt != sshFXPStatus {
		return fmt.Errorf("unexpected SFTP chmod response %d", rt)
	}
	code, msg := parseSFTPStatus(rp)
	if code != sshFXOk {
		return errors.New(msg)
	}
	return nil
}
