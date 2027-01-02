package vaultpilot

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"path"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"me.wsen.scrcpy-tsnet/pve/tsadapter"
)

// Pure-Go AWS S3 Signature Version 4 backend supporting AWS S3, Cloudflare R2,
// MinIO, Aliyun OSS, Tencent COS, and any S3-compatible object storage over LAN or Tailscale.
type s3Backend struct {
	cfg          SourceConfig
	endpoint     *url.URL
	region       string
	bucket       string
	client       *http.Client
	sharedClient bool
	routeMu      sync.Mutex
	lastRoute    string
}

func newS3Backend(cfg SourceConfig, tsDialer tsadapter.Dialer) (*s3Backend, error) {
	return newS3BackendWithTransport(cfg, tsDialer, nil)
}

func newS3BackendWithTransport(cfg SourceConfig, tsDialer tsadapter.Dialer, sharedTr *http.Transport) (*s3Backend, error) {
	bucket := strings.TrimSpace(cfg.Bucket)
	if bucket == "" {
		return nil, errors.New("S3 Bucket 不能为空")
	}
	region := strings.TrimSpace(cfg.Region)
	if region == "" {
		region = "us-east-1"
	}
	rawEndpoint := strings.TrimSpace(cfg.URL)
	if rawEndpoint == "" {
		rawEndpoint = fmt.Sprintf("https://s3.%s.amazonaws.com", region)
	} else if !strings.HasPrefix(rawEndpoint, "http://") && !strings.HasPrefix(rawEndpoint, "https://") {
		rawEndpoint = "https://" + rawEndpoint
	}
	u, err := url.Parse(rawEndpoint)
	if err != nil {
		return nil, fmt.Errorf("无效的 S3 Endpoint: %w", err)
	}

	b := &s3Backend{
		cfg:          cfg,
		endpoint:     u,
		region:       region,
		bucket:       bucket,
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

func (b *s3Backend) keyFor(virtualPath string) string {
	joined := joinVirtualPath(b.cfg.BasePath, virtualPath)
	return strings.TrimPrefix(joined, "/")
}

func (b *s3Backend) buildRequestURL(objectKey string, query url.Values) (*url.URL, string) {
	u := *b.endpoint
	host := u.Host
	usePathStyle := b.cfg.ForcePathStyle || isIPOrLocalHost(u.Hostname()) || strings.Contains(b.bucket, ".")
	escapedKey := escapeS3Path(objectKey)

	if usePathStyle {
		p := "/" + url.PathEscape(b.bucket)
		if escapedKey != "" {
			p += "/" + escapedKey
		}
		u.RawPath = p
		u.Path, _ = url.PathUnescape(p)
	} else {
		host = b.bucket + "." + host
		u.Host = host
		p := "/" + escapedKey
		u.RawPath = p
		u.Path, _ = url.PathUnescape(p)
	}
	if len(query) > 0 {
		u.RawQuery = canonicalQuery(query)
	}
	return &u, host
}

func (b *s3Backend) signedRequest(ctx context.Context, method, objectKey string, query url.Values, body io.Reader, contentLen int64, extraHeaders map[string]string) (*http.Request, error) {
	u, host := b.buildRequestURL(objectKey, query)
	req, err := http.NewRequestWithContext(ctx, method, u.String(), body)
	if err != nil {
		return nil, err
	}
	req.Host = host
	if contentLen >= 0 {
		req.ContentLength = contentLen
	}
	for k, v := range extraHeaders {
		req.Header.Set(k, v)
	}
	if b.cfg.AccessKey != "" && b.cfg.SecretKey != "" {
		b.signV4(req)
	}
	return req, nil
}

func (b *s3Backend) signV4(req *http.Request) {
	now := time.Now().UTC()
	amzDate := now.Format("20060102T150405Z")
	dateStamp := now.Format("20060102")
	payloadHash := "UNSIGNED-PAYLOAD"

	req.Header.Set("X-Amz-Date", amzDate)
	req.Header.Set("X-Amz-Content-Sha256", payloadHash)

	canonicalURI := req.URL.RawPath
	if canonicalURI == "" {
		canonicalURI = req.URL.EscapedPath()
	}
	if canonicalURI == "" {
		canonicalURI = "/"
	}
	canonicalQueryStr := canonicalQuery(req.URL.Query())

	headerKeys := []string{"host", "x-amz-content-sha256", "x-amz-date"}
	headersMap := map[string]string{
		"host":                 req.Host,
		"x-amz-content-sha256": payloadHash,
		"x-amz-date":           amzDate,
	}
	if cp := req.Header.Get("X-Amz-Copy-Source"); cp != "" {
		headerKeys = append(headerKeys, "x-amz-copy-source")
		headersMap["x-amz-copy-source"] = strings.TrimSpace(cp)
	}
	sort.Strings(headerKeys)

	var canonHeaders strings.Builder
	for _, k := range headerKeys {
		canonHeaders.WriteString(k)
		canonHeaders.WriteByte(':')
		canonHeaders.WriteString(headersMap[k])
		canonHeaders.WriteByte('\n')
	}
	signedHeaders := strings.Join(headerKeys, ";")

	canonicalReq := strings.Join([]string{
		req.Method,
		canonicalURI,
		canonicalQueryStr,
		canonHeaders.String(),
		signedHeaders,
		payloadHash,
	}, "\n")

	crHash := sha256.Sum256([]byte(canonicalReq))
	scope := fmt.Sprintf("%s/%s/s3/aws4_request", dateStamp, b.region)
	stringToSign := strings.Join([]string{
		"AWS4-HMAC-SHA256",
		amzDate,
		scope,
		hex.EncodeToString(crHash[:]),
	}, "\n")

	kDate := hmacSHA256([]byte("AWS4"+b.cfg.SecretKey), dateStamp)
	kRegion := hmacSHA256(kDate, b.region)
	kService := hmacSHA256(kRegion, "s3")
	kSigning := hmacSHA256(kService, "aws4_request")
	signature := hex.EncodeToString(hmacSHA256(kSigning, stringToSign))

	authHeader := fmt.Sprintf("AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s",
		b.cfg.AccessKey, scope, signedHeaders, signature)
	req.Header.Set("Authorization", authHeader)
}

func (b *s3Backend) Test(ctx context.Context) TestResult {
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
		Message:   fmt.Sprintf("S3 存储桶连接成功 (%dms · %d 项)", latency, len(entries)),
	}
}

type s3ListBucketResult struct {
	IsTruncated           bool   `xml:"IsTruncated"`
	NextContinuationToken string `xml:"NextContinuationToken"`
	Contents              []struct {
		Key          string `xml:"Key"`
		LastModified string `xml:"LastModified"`
		Size         int64  `xml:"Size"`
	} `xml:"Contents"`
	CommonPrefixes []struct {
		Prefix string `xml:"Prefix"`
	} `xml:"CommonPrefixes"`
}

func (b *s3Backend) List(ctx context.Context, dirPath string) ([]FileEntry, error) {
	cleanDir := cleanVirtualPath(dirPath)
	prefix := b.keyFor(cleanDir)
	if prefix != "" && !strings.HasSuffix(prefix, "/") {
		prefix += "/"
	}

	var out []FileEntry
	seen := make(map[string]struct{})
	continuation := ""

	for page := 0; page < 20; page++ {
		q := url.Values{}
		q.Set("list-type", "2")
		q.Set("delimiter", "/")
		q.Set("max-keys", "1000")
		if prefix != "" {
			q.Set("prefix", prefix)
		}
		if continuation != "" {
			q.Set("continuation-token", continuation)
		}

		req, err := b.signedRequest(ctx, http.MethodGet, "", q, nil, 0, nil)
		if err != nil {
			return nil, err
		}
		resp, err := b.client.Do(req)
		if err != nil {
			return nil, fmt.Errorf("S3 列目录失败: %w", err)
		}
		raw, rErr := io.ReadAll(io.LimitReader(resp.Body, 16*1024*1024))
		_ = resp.Body.Close()
		if rErr != nil {
			return nil, rErr
		}
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			return nil, fmt.Errorf("S3 ListObjectsV2 返回 HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(raw)))
		}

		var res s3ListBucketResult
		if err := xml.Unmarshal(raw, &res); err != nil {
			return nil, fmt.Errorf("解析 S3 XML 失败: %w", err)
		}

		for _, cp := range res.CommonPrefixes {
			rel := strings.TrimSuffix(strings.TrimPrefix(cp.Prefix, prefix), "/")
			if rel == "" {
				continue
			}
			if _, ok := seen["d:"+rel]; ok {
				continue
			}
			seen["d:"+rel] = struct{}{}
			out = append(out, FileEntry{
				Name:     rel,
				Path:     joinVirtualPath(cleanDir, rel),
				IsDir:    true,
				MimeType: "inode/directory",
			})
		}

		for _, obj := range res.Contents {
			if obj.Key == prefix || strings.HasSuffix(obj.Key, "/") {
				continue
			}
			rel := strings.TrimPrefix(obj.Key, prefix)
			if rel == "" || strings.Contains(rel, "/") {
				continue
			}
			if _, ok := seen["f:"+rel]; ok {
				continue
			}
			seen["f:"+rel] = struct{}{}
			modTime, _ := time.Parse(time.RFC3339, obj.LastModified)
			out = append(out, FileEntry{
				Name:     rel,
				Path:     joinVirtualPath(cleanDir, rel),
				IsDir:    false,
				Size:     obj.Size,
				ModTime:  modTime,
				MimeType: guessMimeType(rel, false),
			})
		}

		if !res.IsTruncated || res.NextContinuationToken == "" {
			break
		}
		continuation = res.NextContinuationToken
	}

	sortEntries(out)
	return out, nil
}

func (b *s3Backend) Stat(ctx context.Context, filePath string) (FileEntry, error) {
	cleanPath := cleanVirtualPath(filePath)
	if cleanPath == "/" {
		return FileEntry{Name: "/", Path: "/", IsDir: true}, nil
	}
	key := b.keyFor(cleanPath)
	req, err := b.signedRequest(ctx, http.MethodHead, key, nil, nil, 0, nil)
	if err != nil {
		return FileEntry{}, err
	}
	resp, err := b.client.Do(req)
	if err != nil {
		return FileEntry{}, err
	}
	_ = resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		// Check for empty directory marker object ("prefix/") before listing.
		if dirKey := strings.TrimSuffix(key, "/") + "/"; dirKey != "/" {
			if dReq, dErr := b.signedRequest(ctx, http.MethodHead, dirKey, nil, nil, 0, nil); dErr == nil {
				if dResp, doErr := b.client.Do(dReq); doErr == nil {
					_ = dResp.Body.Close()
					if dResp.StatusCode >= 200 && dResp.StatusCode < 300 {
						return FileEntry{Name: path.Base(cleanPath), Path: cleanPath, IsDir: true}, nil
					}
				}
			}
		}
		// Check if it is a non-empty virtual directory prefix.
		if entries, lErr := b.List(ctx, cleanPath); lErr == nil && len(entries) > 0 {
			return FileEntry{Name: path.Base(cleanPath), Path: cleanPath, IsDir: true}, nil
		}
		return FileEntry{}, errors.New("对象不存在")
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return FileEntry{}, fmt.Errorf("S3 HEAD 返回 HTTP %d", resp.StatusCode)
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

func (b *s3Backend) OpenRange(ctx context.Context, filePath string, offset, length int64) (io.ReadCloser, int64, error) {
	if offset < 0 {
		offset = 0
	}
	if length == 0 {
		return io.NopCloser(strings.NewReader("")), 0, nil
	}
	key := b.keyFor(filePath)
	extra := map[string]string{}
	if offset > 0 || length > 0 {
		if length > 0 {
			extra["Range"] = fmt.Sprintf("bytes=%d-%d", offset, offset+length-1)
		} else {
			extra["Range"] = fmt.Sprintf("bytes=%d-", offset)
		}
	}
	req, err := b.signedRequest(ctx, http.MethodGet, key, nil, nil, 0, extra)
	if err != nil {
		return nil, 0, err
	}
	resp, err := b.client.Do(req)
	if err != nil {
		return nil, 0, fmt.Errorf("S3 读取对象失败: %w", err)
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
		return nil, 0, fmt.Errorf("S3 GET 返回 HTTP %d", resp.StatusCode)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		_ = resp.Body.Close()
		return nil, 0, fmt.Errorf("S3 GET 返回 HTTP %d", resp.StatusCode)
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

func (b *s3Backend) Put(ctx context.Context, filePath string, r io.Reader, size int64) error {
	key := b.keyFor(filePath)
	req, err := b.signedRequest(ctx, http.MethodPut, key, nil, r, size, map[string]string{
		"Content-Type": "application/octet-stream",
	})
	if err != nil {
		return err
	}
	resp, err := b.client.Do(req)
	if err != nil {
		return fmt.Errorf("S3 上传失败: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return fmt.Errorf("S3 PUT 返回 HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	return nil
}

func (b *s3Backend) Mkdir(ctx context.Context, dirPath string) error {
	key := b.keyFor(dirPath)
	if key == "" {
		return nil
	}
	if !strings.HasSuffix(key, "/") {
		key += "/"
	}
	req, err := b.signedRequest(ctx, http.MethodPut, key, nil, nil, 0, nil)
	if err != nil {
		return err
	}
	resp, err := b.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("S3 创建目录失败: HTTP %d", resp.StatusCode)
	}
	return nil
}

func (b *s3Backend) Rename(ctx context.Context, oldPath, newPath string) error {
	oldKey := b.keyFor(oldPath)
	newKey := b.keyFor(newPath)
	copySource := "/" + url.PathEscape(b.bucket) + "/" + escapeS3Path(oldKey)
	req, err := b.signedRequest(ctx, http.MethodPut, newKey, nil, nil, 0, map[string]string{
		"X-Amz-Copy-Source": copySource,
	})
	if err != nil {
		return err
	}
	resp, err := b.client.Do(req)
	if err != nil {
		return err
	}
	_ = resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("S3 复制对象失败: HTTP %d", resp.StatusCode)
	}
	return b.deleteKey(ctx, oldKey)
}

func (b *s3Backend) Delete(ctx context.Context, targetPath string, isDir bool) error {
	key := b.keyFor(targetPath)
	if !isDir {
		return b.deleteKey(ctx, key)
	}
	prefix := key
	if prefix != "" && !strings.HasSuffix(prefix, "/") {
		prefix += "/"
	}
	// Recursively paginate and delete all objects under prefix.
	continuation := ""
	for {
		q := url.Values{}
		q.Set("list-type", "2")
		q.Set("prefix", prefix)
		if continuation != "" {
			q.Set("continuation-token", continuation)
		}
		req, err := b.signedRequest(ctx, http.MethodGet, "", q, nil, 0, nil)
		if err != nil {
			return err
		}
		resp, err := b.client.Do(req)
		if err != nil {
			return err
		}
		raw, rErr := io.ReadAll(io.LimitReader(resp.Body, 16*1024*1024))
		status := resp.StatusCode
		_ = resp.Body.Close()
		if rErr != nil {
			return rErr
		}
		if status < 200 || status >= 300 {
			return fmt.Errorf("S3 列出待删除对象失败: HTTP %d", status)
		}
		var res s3ListBucketResult
		if err := xml.Unmarshal(raw, &res); err != nil {
			return fmt.Errorf("解析 S3 删除列表失败: %w", err)
		}
		for _, obj := range res.Contents {
			if dErr := b.deleteKey(ctx, obj.Key); dErr != nil {
				return dErr
			}
		}
		if !res.IsTruncated || res.NextContinuationToken == "" {
			break
		}
		continuation = res.NextContinuationToken
	}
	if prefix != "" {
		_ = b.deleteKey(ctx, prefix)
	}
	return nil
}

func (b *s3Backend) deleteKey(ctx context.Context, key string) error {
	req, err := b.signedRequest(ctx, http.MethodDelete, key, nil, nil, 0, nil)
	if err != nil {
		return err
	}
	resp, err := b.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("S3 删除失败: HTTP %d", resp.StatusCode)
	}
	return nil
}

func (b *s3Backend) Close() error {
	if !b.sharedClient {
		b.client.CloseIdleConnections()
	}
	return nil
}

func hmacSHA256(key []byte, data string) []byte {
	h := hmac.New(sha256.New, key)
	h.Write([]byte(data))
	return h.Sum(nil)
}

func escapeS3Path(key string) string {
	if key == "" {
		return ""
	}
	parts := strings.Split(key, "/")
	for i, seg := range parts {
		parts[i] = awsURIEscape(seg)
	}
	return strings.Join(parts, "/")
}

func awsURIEscape(s string) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
			c == '-' || c == '_' || c == '.' || c == '~' {
			b.WriteByte(c)
		} else {
			fmt.Fprintf(&b, "%%%02X", c)
		}
	}
	return b.String()
}

func canonicalQuery(q url.Values) string {
	if len(q) == 0 {
		return ""
	}
	keys := make([]string, 0, len(q))
	for k := range q {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var parts []string
	for _, k := range keys {
		vals := append([]string{}, q[k]...)
		sort.Strings(vals)
		for _, v := range vals {
			parts = append(parts, awsURIEscape(k)+"="+awsURIEscape(v))
		}
	}
	return strings.Join(parts, "&")
}

func isIPOrLocalHost(host string) bool {
	h := strings.ToLower(strings.TrimSpace(host))
	return h == "localhost" || net.ParseIP(h) != nil || strings.HasSuffix(h, ".local") || strings.HasSuffix(h, ".ts.net")
}
