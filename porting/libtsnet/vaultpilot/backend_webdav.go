package vaultpilot

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"path"
	"strconv"
	"strings"
	"sync"
	"time"

	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

type webdavBackend struct {
	cfg           SourceConfig
	baseURL       *url.URL
	client        *http.Client
	sharedClient  bool
	routeMu       sync.Mutex
	lastRoute     string
}

func newWebDAVBackend(cfg SourceConfig, tsDialer tsadapter.Dialer) (*webdavBackend, error) {
	return newWebDAVBackendWithTransport(cfg, tsDialer, nil)
}

func newWebDAVBackendWithTransport(cfg SourceConfig, tsDialer tsadapter.Dialer, sharedTr *http.Transport) (*webdavBackend, error) {
	rawURL := strings.TrimSpace(cfg.URL)
	if rawURL == "" {
		return nil, errors.New("WebDAV URL 不能为空")
	}
	if !strings.HasPrefix(rawURL, "http://") && !strings.HasPrefix(rawURL, "https://") {
		rawURL = "https://" + rawURL
	}
	u, err := url.Parse(rawURL)
	if err != nil {
		return nil, fmt.Errorf("无效的 WebDAV URL: %w", err)
	}
	if u.Path == "" {
		u.Path = "/"
	}
	b := &webdavBackend{
		cfg:          cfg,
		baseURL:      u,
		sharedClient: sharedTr != nil,
	}
	tr := sharedTr
	if tr == nil {
		tr = &http.Transport{
			DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
				conn, route, dErr := dialWithTransport(ctx, tsDialer, addr, cfg.Transport)
				if dErr == nil {
					b.routeMu.Lock()
					b.lastRoute = route
					b.routeMu.Unlock()
				}
				return conn, dErr
			},
			TLSClientConfig: &tls.Config{
				InsecureSkipVerify: cfg.AllowInsecureTLS,
				MinVersion:         tls.VersionTLS12,
			},
			MaxIdleConns:          24,
			MaxIdleConnsPerHost:   12,
			IdleConnTimeout:       60 * time.Second,
			ResponseHeaderTimeout: 25 * time.Second,
		}
	}
	b.client = &http.Client{Transport: tr}
	return b, nil
}

func (b *webdavBackend) resolveURL(virtualPath string, trailingSlash bool) string {
	combined := joinVirtualPath(b.baseURL.Path, joinVirtualPath(b.cfg.BasePath, virtualPath))
	u := *b.baseURL
	if trailingSlash && !strings.HasSuffix(combined, "/") {
		combined += "/"
	}
	u.Path = combined
	u.RawPath = ""
	return u.String()
}

func (b *webdavBackend) newReq(ctx context.Context, method, targetURL string, body io.Reader) (*http.Request, error) {
	req, err := http.NewRequestWithContext(ctx, method, targetURL, body)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "OmniDesk-VaultPilot/1.0")
	if b.cfg.Username != "" || b.cfg.Password != "" {
		req.SetBasicAuth(b.cfg.Username, b.cfg.Password)
	}
	return req, nil
}

func (b *webdavBackend) Test(ctx context.Context) TestResult {
	start := time.Now()
	tCtx, cancel := context.WithTimeout(ctx, 18*time.Second)
	defer cancel()

	entries, err := b.List(tCtx, "/")
	latency := time.Since(start).Milliseconds()
	b.routeMu.Lock()
	route := b.lastRoute
	b.routeMu.Unlock()
	if err != nil {
		return TestResult{Reachable: false, LatencyMs: latency, UsedRoute: route, Error: err.Error()}
	}
	return TestResult{
		Reachable: true,
		LatencyMs: latency,
		UsedRoute: route,
		Message:   fmt.Sprintf("连接成功 (%dms · 根目录 %d 项)", latency, len(entries)),
	}
}

const propfindBody = `<?xml version="1.0" encoding="utf-8" ?>
<D:propfind xmlns:D="DAV:">
  <D:prop>
    <D:resourcetype/>
    <D:getcontentlength/>
    <D:getlastmodified/>
    <D:getcontenttype/>
  </D:prop>
</D:propfind>`

type davMultistatus struct {
	Responses []davResponse `xml:"response"`
}

type davResponse struct {
	Href      string        `xml:"href"`
	Propstats []davPropstat `xml:"propstat"`
}

type davPropstat struct {
	Status string  `xml:"status"`
	Prop   davProp `xml:"prop"`
}

type davProp struct {
	ResourceType  davResourceType `xml:"resourcetype"`
	ContentLength string          `xml:"getcontentlength"`
	LastModified  string          `xml:"getlastmodified"`
	ContentType   string          `xml:"getcontenttype"`
}

type davResourceType struct {
	Collection *struct{} `xml:"collection"`
}

func (b *webdavBackend) propfind(ctx context.Context, virtualPath string, depth string, trailingSlash bool) ([]davResponse, error) {
	req, err := b.newReq(ctx, "PROPFIND", b.resolveURL(virtualPath, trailingSlash), bytes.NewBufferString(propfindBody))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Depth", depth)
	req.Header.Set("Content-Type", "application/xml; charset=utf-8")

	resp, err := b.client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("WebDAV 请求失败: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
		return nil, fmt.Errorf("WebDAV 认证失败 (HTTP %d)", resp.StatusCode)
	}
	if resp.StatusCode != http.StatusMultiStatus && (resp.StatusCode < 200 || resp.StatusCode >= 300) {
		return nil, fmt.Errorf("WebDAV PROPFIND 返回 HTTP %d", resp.StatusCode)
	}

	raw, err := io.ReadAll(io.LimitReader(resp.Body, 16*1024*1024))
	if err != nil {
		return nil, err
	}
	var ms davMultistatus
	if err := xml.Unmarshal(raw, &ms); err != nil {
		return nil, fmt.Errorf("解析 WebDAV XML 失败: %w", err)
	}
	return ms.Responses, nil
}

func parseWebDAVModTime(raw string) time.Time {
	s := strings.TrimSpace(raw)
	if s == "" {
		return time.Time{}
	}
	for _, layout := range []string{time.RFC1123, time.RFC1123Z, http.TimeFormat, time.RFC3339} {
		if t, err := time.Parse(layout, s); err == nil {
			return t
		}
	}
	return time.Time{}
}

func (b *webdavBackend) List(ctx context.Context, dirPath string) ([]FileEntry, error) {
	cleanDir := cleanVirtualPath(dirPath)
	responses, err := b.propfind(ctx, cleanDir, "1", true)
	if err != nil {
		return nil, err
	}

	rootPrefix := strings.TrimRight(joinVirtualPath(b.baseURL.Path, joinVirtualPath(b.cfg.BasePath, "/")), "/")
	reqFullDir := strings.TrimRight(joinVirtualPath(rootPrefix, cleanDir), "/")

	out := make([]FileEntry, 0, len(responses))
	for _, r := range responses {
		hrefPath := decodeDAVHrefPath(r.Href)
		trimmedHref := strings.TrimRight(hrefPath, "/")
		if trimmedHref == reqFullDir || (reqFullDir == "" && trimmedHref == "") {
			continue // skip self directory entry
		}

		prop := pickOKProp(r.Propstats)
		isDir := prop.ResourceType.Collection != nil || strings.HasSuffix(r.Href, "/")
		name := path.Base(trimmedHref)
		if name == "" || name == "." || name == "/" {
			continue
		}
		rawLen := strings.TrimSpace(prop.ContentLength)
		size := int64(-1)
		if isDir {
			size = 0
		} else if rawLen != "" {
			if parsed, pErr := strconv.ParseInt(rawLen, 10, 64); pErr == nil && parsed >= 0 {
				size = parsed
			}
		}
		mimeType := strings.TrimSpace(prop.ContentType)
		if mimeType == "" || isDir {
			mimeType = guessMimeType(name, isDir)
		}
		out = append(out, FileEntry{
			Name:     name,
			Path:     joinVirtualPath(cleanDir, name),
			IsDir:    isDir,
			Size:     size,
			ModTime:  parseWebDAVModTime(prop.LastModified),
			MimeType: mimeType,
		})
	}
	sortEntries(out)
	return out, nil
}

func (b *webdavBackend) Stat(ctx context.Context, filePath string) (FileEntry, error) {
	cleanPath := cleanVirtualPath(filePath)
	if cleanPath == "/" {
		return FileEntry{Name: "/", Path: "/", IsDir: true}, nil
	}
	responses, err := b.propfind(ctx, cleanPath, "0", false)
	if err != nil {
		// Fallback to HEAD when server disallows Depth:0 PROPFIND on files
		req, hErr := b.newReq(ctx, http.MethodHead, b.resolveURL(cleanPath, false), nil)
		if hErr != nil {
			return FileEntry{}, err
		}
		resp, dErr := b.client.Do(req)
		if dErr != nil {
			return FileEntry{}, err
		}
		_ = resp.Body.Close()
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			return FileEntry{}, err
		}
		name := path.Base(cleanPath)
		return FileEntry{
			Name:     name,
			Path:     cleanPath,
			IsDir:    false,
			Size:     resp.ContentLength,
			ModTime:  parseWebDAVModTime(resp.Header.Get("Last-Modified")),
			MimeType: guessMimeType(name, false),
		}, nil
	}
	if len(responses) == 0 {
		return FileEntry{}, errors.New("文件不存在")
	}
	prop := pickOKProp(responses[0].Propstats)
	isDir := prop.ResourceType.Collection != nil
	rawSize := strings.TrimSpace(prop.ContentLength)
	size, parseErr := strconv.ParseInt(rawSize, 10, 64)
	if !isDir && (rawSize == "" || parseErr != nil) {
		// Some WebDAV servers omit getcontentlength on PROPFIND Depth:0; probe via HEAD so streaming doesn't see 0 bytes.
		if hReq, hErr := b.newReq(ctx, http.MethodHead, b.resolveURL(cleanPath, false), nil); hErr == nil {
			if hResp, dErr := b.client.Do(hReq); dErr == nil {
				_ = hResp.Body.Close()
				if hResp.StatusCode >= 200 && hResp.StatusCode < 300 && hResp.ContentLength >= 0 {
					size = hResp.ContentLength
				} else {
					size = -1
				}
			} else {
				size = -1
			}
		} else {
			size = -1
		}
	}
	name := path.Base(cleanPath)
	return FileEntry{
		Name:     name,
		Path:     cleanPath,
		IsDir:    isDir,
		Size:     size,
		ModTime:  parseWebDAVModTime(prop.LastModified),
		MimeType: guessMimeType(name, isDir),
	}, nil
}

func (b *webdavBackend) OpenRange(ctx context.Context, filePath string, offset, length int64) (io.ReadCloser, int64, error) {
	if offset < 0 {
		offset = 0
	}
	if length == 0 {
		return io.NopCloser(strings.NewReader("")), 0, nil
	}
	req, err := b.newReq(ctx, http.MethodGet, b.resolveURL(filePath, false), nil)
	if err != nil {
		return nil, 0, err
	}
	if offset > 0 || length > 0 {
		if length > 0 {
			req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", offset, offset+length-1))
		} else {
			req.Header.Set("Range", fmt.Sprintf("bytes=%d-", offset))
		}
	}
	resp, err := b.client.Do(req)
	if err != nil {
		return nil, 0, fmt.Errorf("WebDAV 读取失败: %w", err)
	}
	if resp.StatusCode == http.StatusRequestedRangeNotSatisfiable && offset == 0 {
		cr := strings.TrimSpace(resp.Header.Get("Content-Range"))
		_ = resp.Body.Close()
		if strings.HasSuffix(cr, "/0") {
			return io.NopCloser(strings.NewReader("")), 0, nil
		}
		if st, sErr := b.Stat(ctx, filePath); sErr == nil && !st.IsDir && st.Size == 0 {
			return io.NopCloser(strings.NewReader("")), 0, nil
		}
		return nil, 0, fmt.Errorf("WebDAV GET 返回 HTTP %d", resp.StatusCode)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		_ = resp.Body.Close()
		return nil, 0, fmt.Errorf("WebDAV GET 返回 HTTP %d", resp.StatusCode)
	}

	totalSize := resp.ContentLength
	body := resp.Body
	if cr := resp.Header.Get("Content-Range"); cr != "" {
		if slash := strings.LastIndexByte(cr, '/'); slash != -1 {
			if tot, pErr := strconv.ParseInt(strings.TrimSpace(cr[slash+1:]), 10, 64); pErr == nil {
				totalSize = tot
			}
		}
	} else if resp.StatusCode == http.StatusOK {
		if offset > 0 {
			if _, err := io.CopyN(io.Discard, body, offset); err != nil {
				_ = body.Close()
				return nil, 0, err
			}
		}
		if length > 0 {
			body = &limitedReadCloser{r: io.LimitReader(body, length), c: body}
		}
	}
	return body, totalSize, nil
}

func (b *webdavBackend) Put(ctx context.Context, filePath string, r io.Reader, size int64) error {
	req, err := b.newReq(ctx, http.MethodPut, b.resolveURL(filePath, false), r)
	if err != nil {
		return err
	}
	if size >= 0 {
		req.ContentLength = size
	}
	req.Header.Set("Content-Type", "application/octet-stream")
	resp, err := b.client.Do(req)
	if err != nil {
		return fmt.Errorf("WebDAV 上传失败: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("WebDAV PUT 返回 HTTP %d", resp.StatusCode)
	}
	return nil
}

func (b *webdavBackend) Mkdir(ctx context.Context, dirPath string) error {
	req, err := b.newReq(ctx, "MKCOL", b.resolveURL(dirPath, true), nil)
	if err != nil {
		return err
	}
	resp, err := b.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("WebDAV MKCOL 返回 HTTP %d", resp.StatusCode)
	}
	return nil
}

func (b *webdavBackend) Rename(ctx context.Context, oldPath, newPath string) error {
	req, err := b.newReq(ctx, "MOVE", b.resolveURL(oldPath, false), nil)
	if err != nil {
		return err
	}
	req.Header.Set("Destination", b.resolveURL(newPath, false))
	req.Header.Set("Overwrite", "T")
	resp, err := b.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("WebDAV MOVE 返回 HTTP %d", resp.StatusCode)
	}
	return nil
}

func (b *webdavBackend) Delete(ctx context.Context, targetPath string, isDir bool) error {
	req, err := b.newReq(ctx, http.MethodDelete, b.resolveURL(targetPath, isDir), nil)
	if err != nil {
		return err
	}
	resp, err := b.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("WebDAV DELETE 返回 HTTP %d", resp.StatusCode)
	}
	return nil
}

func (b *webdavBackend) Close() error {
	if !b.sharedClient {
		b.client.CloseIdleConnections()
	}
	return nil
}

func pickOKProp(stats []davPropstat) davProp {
	for _, ps := range stats {
		if strings.Contains(ps.Status, "200") {
			return ps.Prop
		}
	}
	if len(stats) > 0 {
		return stats[0].Prop
	}
	return davProp{}
}

func decodeDAVHrefPath(href string) string {
	trimmed := strings.TrimSpace(href)
	if strings.HasPrefix(trimmed, "http://") || strings.HasPrefix(trimmed, "https://") {
		if u, err := url.Parse(trimmed); err == nil {
			trimmed = u.Path
		}
	}
	if unesc, err := url.PathUnescape(trimmed); err == nil {
		return unesc
	}
	return trimmed
}
