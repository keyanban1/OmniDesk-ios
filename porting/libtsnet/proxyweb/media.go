package proxyweb

import (
	"bufio"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/tls"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const defaultMediaUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

// MediaProbeRequest asks the ProxyWeb relay to inspect a sniffed media URL
// (direct video or HLS .m3u8 playlist) through the currently active proxy/Tailscale route.
type MediaProbeRequest struct {
	URL              string `json:"url"`
	Referer          string `json:"referer,omitempty"`
	UserAgent        string `json:"userAgent,omitempty"`
	Cookies          string `json:"cookies,omitempty"`
	AllowInsecureTLS bool   `json:"allowInsecureTls,omitempty"`
}

// HLSVariant represents one stream variant inside an HLS Master Playlist.
type HLSVariant struct {
	URL        string `json:"url"`
	Bandwidth  int64  `json:"bandwidth"`
	Resolution string `json:"resolution,omitempty"`
	Label      string `json:"label"`
	Codecs     string `json:"codecs,omitempty"`
}

// MediaProbeResult summarizes what was discovered about a sniffed URL.
type MediaProbeResult struct {
	URL              string       `json:"url"`
	Kind             string       `json:"kind"` // "hls" | "direct"
	ContentType      string       `json:"contentType,omitempty"`
	ContentLength    int64        `json:"contentLength"`
	Filename         string       `json:"filename,omitempty"`
	IsMaster         bool         `json:"isMaster,omitempty"`
	Variants         []HLSVariant `json:"variants,omitempty"`
	SegmentCount     int          `json:"segmentCount,omitempty"`
	DurationSeconds  float64      `json:"durationSeconds,omitempty"`
	IsEncrypted      bool         `json:"isEncrypted,omitempty"`
	EncryptionMethod string       `json:"encryptionMethod,omitempty"`
	IsFMP4           bool         `json:"isFmp4,omitempty"`
	Error            string       `json:"error,omitempty"`
}

// MediaDownloadRequest asks the ProxyWeb relay to download a direct video or HLS stream
// to destPath while streaming NDJSON progress events.
type MediaDownloadRequest struct {
	URL              string `json:"url"`
	DestPath         string `json:"destPath"`
	Kind             string `json:"kind,omitempty"` // optional hint: "hls" | "direct"
	Referer          string `json:"referer,omitempty"`
	UserAgent        string `json:"userAgent,omitempty"`
	Cookies          string `json:"cookies,omitempty"`
	AllowInsecureTLS bool   `json:"allowInsecureTls,omitempty"`
	Concurrency      int    `json:"concurrency,omitempty"`
}

// MediaDownloadEvent is emitted as NDJSON lines during media download.
type MediaDownloadEvent struct {
	Type              string `json:"type"` // "progress" | "done" | "error"
	Stage             string `json:"stage,omitempty"`
	ReceivedBytes     int64  `json:"receivedBytes,omitempty"`
	TotalBytes        int64  `json:"totalBytes,omitempty"`
	CompletedSegments int    `json:"completedSegments,omitempty"`
	TotalSegments     int    `json:"totalSegments,omitempty"`
	SpeedBytesPerSec  int64  `json:"speedBytesPerSec,omitempty"`
	Path              string `json:"path,omitempty"`
	NeedsRemux        bool   `json:"needsRemux,omitempty"`
	IsFMP4            bool   `json:"isFmp4,omitempty"`
	ContentType       string `json:"contentType,omitempty"`
	Error             string `json:"error,omitempty"`
}

type hlsKeyInfo struct {
	Method string
	URI    string
	IV     []byte // nil means use media sequence number
}

type hlsByteRange struct {
	Length int64
	Offset int64 // -1 means contiguous after previous
}

type hlsSegment struct {
	Index     int
	Seq       uint64
	URL       string
	Duration  float64
	Key       *hlsKeyInfo
	ByteRange *hlsByteRange
}

type parsedHLS struct {
	IsMaster         bool
	Variants         []HLSVariant
	MediaSequence    uint64
	InitMapURL       string
	InitMapRange     *hlsByteRange
	Segments         []hlsSegment
	DurationSeconds  float64
	IsEncrypted      bool
	EncryptionMethod string
	IsFMP4           bool
}

func (r *Relay) newMediaHTTPClient(allowInsecureTLS bool, headerTimeout time.Duration, origHost string, origCookies string) *http.Client {
	r.mu.RLock()
	cfg := r.cfg
	r.mu.RUnlock()

	tr := &http.Transport{
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			host, portStr, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, err
			}
			port, err := strconv.Atoi(portStr)
			if err != nil {
				return nil, err
			}
			return r.dialTargetViaConfig(ctx, cfg, host, port)
		},
		TLSClientConfig: &tls.Config{
			InsecureSkipVerify: allowInsecureTLS,
			MinVersion:         tls.VersionTLS12,
		},
		MaxIdleConns:          24,
		MaxIdleConnsPerHost:   12,
		IdleConnTimeout:       30 * time.Second,
		ResponseHeaderTimeout: headerTimeout,
		ForceAttemptHTTP2:     true,
	}

	return &http.Client{
		Transport: tr,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 10 {
				return errors.New("too many redirects")
			}
			if len(via) > 0 {
				prev := via[0]
				if ua := prev.Header.Get("User-Agent"); ua != "" {
					req.Header.Set("User-Agent", ua)
				}
				if ref := prev.Header.Get("Referer"); ref != "" {
					req.Header.Set("Referer", ref)
				}
				if origCookies != "" && hostMatchesCookieOrigin(req.URL.Hostname(), origHost) {
					req.Header.Set("Cookie", origCookies)
				} else {
					req.Header.Del("Cookie")
				}
			}
			return nil
		},
	}
}

func hostMatchesCookieOrigin(targetHost, originHost string) bool {
	th := strings.ToLower(strings.TrimSpace(targetHost))
	oh := strings.ToLower(strings.TrimSpace(originHost))
	if th == "" || oh == "" {
		return false
	}
	return th == oh || strings.HasSuffix(th, "."+oh)
}

func applyMediaHeaders(req *http.Request, referer, userAgent, cookies, originHost string) {
	ua := strings.TrimSpace(userAgent)
	if ua == "" {
		ua = defaultMediaUserAgent
	}
	req.Header.Set("User-Agent", ua)
	req.Header.Set("Accept", "*/*")
	if ref := strings.TrimSpace(referer); ref != "" {
		req.Header.Set("Referer", ref)
	}
	if c := strings.TrimSpace(cookies); c != "" && hostMatchesCookieOrigin(req.URL.Hostname(), originHost) {
		req.Header.Set("Cookie", c)
	}
}

func looksLikeHLSURL(rawURL string) bool {
	u, err := url.Parse(rawURL)
	if err != nil {
		return strings.Contains(strings.ToLower(rawURL), ".m3u8")
	}
	p := strings.ToLower(u.Path)
	return strings.HasSuffix(p, ".m3u8") || strings.HasSuffix(p, ".m3u")
}

func looksLikeHLSContentType(ct string) bool {
	low := strings.ToLower(ct)
	return strings.Contains(low, "mpegurl") || strings.Contains(low, "x-mpegurl")
}

func looksLikeDirectTSURL(rawURL string) bool {
	u, err := url.Parse(rawURL)
	if err != nil {
		return false
	}
	p := strings.ToLower(u.Path)
	return strings.HasSuffix(p, ".ts") || strings.HasSuffix(p, ".m2ts")
}

func filenameFromResponse(rawURL string, resp *http.Response) string {
	if resp != nil {
		if cd := resp.Header.Get("Content-Disposition"); cd != "" {
			if _, params, err := mime.ParseMediaType(cd); err == nil {
				if fn := strings.TrimSpace(params["filename"]); fn != "" {
					return filepath.Base(fn)
				}
			}
		}
	}
	if u, err := url.Parse(rawURL); err == nil {
		base := path.Base(u.Path)
		if base != "" && base != "/" && base != "." {
			return base
		}
	}
	return "video.mp4"
}

// ProbeMedia inspects a sniffed URL via the active ProxyWeb route and returns
// either HLS playlist metadata (variants / segment count / duration / encryption)
// or direct media metadata (content-type / content-length / filename).
func (r *Relay) ProbeMedia(ctx context.Context, req MediaProbeRequest) MediaProbeResult {
	rawURL := strings.TrimSpace(req.URL)
	res := MediaProbeResult{
		URL:           rawURL,
		ContentLength: -1,
	}
	parsedURL, err := url.Parse(rawURL)
	if err != nil || (parsedURL.Scheme != "http" && parsedURL.Scheme != "https") {
		res.Error = "无效的媒体 URL"
		return res
	}

	probeCtx, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()

	originHost := parsedURL.Hostname()
	client := r.newMediaHTTPClient(req.AllowInsecureTLS, 18*time.Second, originHost, req.Cookies)
	defer client.CloseIdleConnections()

	// If URL looks like HLS, fetch and parse the playlist directly.
	if looksLikeHLSURL(rawURL) {
		body, finalURL, ct, err := fetchPlaylistText(probeCtx, client, rawURL, req.Referer, req.UserAgent, req.Cookies, originHost)
		if err != nil {
			res.Kind = "hls"
			res.Error = err.Error()
			return res
		}
		res.URL = finalURL
		res.ContentType = ct
		if strings.Contains(body, "#EXTM3U") {
			return populateHLSProbeResult(res, finalURL, body)
		}
	}

	// Otherwise try HEAD first; fallback to GET Range: bytes=0-65535 if HEAD is rejected.
	httpReq, err := http.NewRequestWithContext(probeCtx, http.MethodHead, rawURL, nil)
	if err != nil {
		res.Error = err.Error()
		return res
	}
	applyMediaHeaders(httpReq, req.Referer, req.UserAgent, req.Cookies, originHost)

	resp, err := client.Do(httpReq)
	needRangeFallback := err != nil || resp.StatusCode == http.StatusMethodNotAllowed || resp.StatusCode == http.StatusForbidden || resp.StatusCode == http.StatusNotImplemented
	if resp != nil {
		if !needRangeFallback && resp.StatusCode >= 200 && resp.StatusCode < 300 {
			ct := resp.Header.Get("Content-Type")
			res.ContentType = ct
			res.ContentLength = resp.ContentLength
			res.Filename = filenameFromResponse(resp.Request.URL.String(), resp)
			finalURL := resp.Request.URL.String()
			_ = resp.Body.Close()

			if looksLikeHLSContentType(ct) {
				body, resolvedURL, playlistCT, pErr := fetchPlaylistText(probeCtx, client, finalURL, req.Referer, req.UserAgent, req.Cookies, originHost)
				if pErr != nil {
					res.Kind = "hls"
					res.Error = pErr.Error()
					return res
				}
				res.URL = resolvedURL
				res.ContentType = playlistCT
				return populateHLSProbeResult(res, resolvedURL, body)
			}
			res.Kind = "direct"
			res.URL = finalURL
			return res
		}
		_ = resp.Body.Close()
	}

	// Range GET fallback (also sniffs HLS playlists served under extensionless URLs).
	getReq, err := http.NewRequestWithContext(probeCtx, http.MethodGet, rawURL, nil)
	if err != nil {
		res.Error = err.Error()
		return res
	}
	applyMediaHeaders(getReq, req.Referer, req.UserAgent, req.Cookies, originHost)
	getReq.Header.Set("Range", "bytes=0-65535")

	getResp, err := client.Do(getReq)
	if err != nil {
		res.Error = fmt.Sprintf("探测请求失败: %v", err)
		return res
	}
	defer getResp.Body.Close()

	if getResp.StatusCode < 200 || getResp.StatusCode >= 400 {
		res.Error = fmt.Sprintf("服务器返回 HTTP %d", getResp.StatusCode)
		return res
	}

	ct := getResp.Header.Get("Content-Type")
	res.ContentType = ct
	res.Filename = filenameFromResponse(getResp.Request.URL.String(), getResp)
	res.URL = getResp.Request.URL.String()

	// Parse total length from Content-Range if 206 Partial Content.
	if cr := getResp.Header.Get("Content-Range"); cr != "" {
		if idx := strings.LastIndex(cr, "/"); idx != -1 {
			if total, parseErr := strconv.ParseInt(strings.TrimSpace(cr[idx+1:]), 10, 64); parseErr == nil {
				res.ContentLength = total
			}
		}
	} else if getResp.ContentLength > 0 {
		res.ContentLength = getResp.ContentLength
	}

	peekBuf, _ := io.ReadAll(io.LimitReader(getResp.Body, 512*1024))
	peekText := string(peekBuf)
	if looksLikeHLSContentType(ct) || strings.HasPrefix(strings.TrimSpace(peekText), "#EXTM3U") {
		// If partial content truncated the playlist, fetch full text.
		if getResp.StatusCode == http.StatusPartialContent && res.ContentLength > int64(len(peekBuf)) {
			fullBody, resolvedURL, playlistCT, pErr := fetchPlaylistText(probeCtx, client, res.URL, req.Referer, req.UserAgent, req.Cookies, originHost)
			if pErr == nil {
				res.URL = resolvedURL
				res.ContentType = playlistCT
				return populateHLSProbeResult(res, resolvedURL, fullBody)
			}
		}
		return populateHLSProbeResult(res, res.URL, peekText)
	}

	res.Kind = "direct"
	return res
}

func populateHLSProbeResult(res MediaProbeResult, baseURL, body string) MediaProbeResult {
	res.Kind = "hls"
	parsed, err := parseHLSPlaylist(baseURL, body)
	if err != nil {
		res.Error = err.Error()
		return res
	}
	res.IsMaster = parsed.IsMaster
	res.Variants = parsed.Variants
	res.SegmentCount = len(parsed.Segments)
	res.DurationSeconds = parsed.DurationSeconds
	res.IsEncrypted = parsed.IsEncrypted
	res.EncryptionMethod = parsed.EncryptionMethod
	res.IsFMP4 = parsed.IsFMP4
	return res
}

func fetchPlaylistText(ctx context.Context, client *http.Client, rawURL, referer, userAgent, cookies, originHost string) (string, string, string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return "", rawURL, "", err
	}
	applyMediaHeaders(req, referer, userAgent, cookies, originHost)

	resp, err := client.Do(req)
	if err != nil {
		return "", rawURL, "", fmt.Errorf("获取 m3u8 失败: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", resp.Request.URL.String(), resp.Header.Get("Content-Type"), fmt.Errorf("m3u8 返回 HTTP %d", resp.StatusCode)
	}

	// Playlists are text files; cap at 8 MB to prevent runaway memory usage.
	data, err := io.ReadAll(io.LimitReader(resp.Body, 8*1024*1024))
	if err != nil {
		return "", resp.Request.URL.String(), resp.Header.Get("Content-Type"), fmt.Errorf("读取 m3u8 失败: %w", err)
	}
	return string(data), resp.Request.URL.String(), resp.Header.Get("Content-Type"), nil
}

// DownloadMediaStream downloads either a direct media URL or an HLS (.m3u8) playlist
// to req.DestPath via the active ProxyWeb route, calling emit for every progress/completion event.
func (r *Relay) DownloadMediaStream(ctx context.Context, req MediaDownloadRequest, emit func(MediaDownloadEvent)) {
	rawURL := strings.TrimSpace(req.URL)
	destPath := strings.TrimSpace(req.DestPath)
	if rawURL == "" {
		emit(MediaDownloadEvent{Type: "error", Error: "媒体 URL 不能为空"})
		return
	}
	if destPath == "" || !filepath.IsAbs(destPath) {
		emit(MediaDownloadEvent{Type: "error", Error: "目标保存路径无效"})
		return
	}
	parsedURL, err := url.Parse(rawURL)
	if err != nil || (parsedURL.Scheme != "http" && parsedURL.Scheme != "https") {
		emit(MediaDownloadEvent{Type: "error", Error: "仅支持 http / https 媒体链接"})
		return
	}
	if err := os.MkdirAll(filepath.Dir(destPath), 0o755); err != nil {
		emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("创建下载目录失败: %v", err)})
		return
	}

	originHost := parsedURL.Hostname()
	client := r.newMediaHTTPClient(req.AllowInsecureTLS, 30*time.Second, originHost, req.Cookies)
	defer client.CloseIdleConnections()

	isHLS := strings.EqualFold(req.Kind, "hls") || looksLikeHLSURL(rawURL)
	if isHLS {
		r.downloadHLS(ctx, client, req, originHost, emit)
		return
	}
	r.downloadDirect(ctx, client, req, originHost, emit)
}

func (r *Relay) downloadDirect(ctx context.Context, client *http.Client, req MediaDownloadRequest, originHost string, emit func(MediaDownloadEvent)) {
	emit(MediaDownloadEvent{Type: "progress", Stage: "resolving"})

	httpReq, err := http.NewRequestWithContext(ctx, http.MethodGet, req.URL, nil)
	if err != nil {
		emit(MediaDownloadEvent{Type: "error", Error: err.Error()})
		return
	}
	applyMediaHeaders(httpReq, req.Referer, req.UserAgent, req.Cookies, originHost)

	resp, err := client.Do(httpReq)
	if err != nil {
		emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("连接视频源失败: %v", err)})
		return
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("服务器返回 HTTP %d", resp.StatusCode)})
		return
	}

	ct := resp.Header.Get("Content-Type")
	// If an extensionless URL actually returned an HLS playlist, transparently switch to HLS engine!
	if looksLikeHLSContentType(ct) {
		bodyData, readErr := io.ReadAll(io.LimitReader(resp.Body, 8*1024*1024))
		if readErr != nil {
			emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("读取 m3u8 失败: %v", readErr)})
			return
		}
		if strings.Contains(string(bodyData), "#EXTM3U") {
			r.downloadHLSFromBody(ctx, client, req, resp.Request.URL.String(), string(bodyData), originHost, emit)
			return
		}
	}

	partPath := req.DestPath + ".part"
	outFile, err := os.Create(partPath)
	if err != nil {
		emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("创建文件失败: %v", err)})
		return
	}
	cleanupPart := true
	defer func() {
		_ = outFile.Close()
		if cleanupPart {
			_ = os.Remove(partPath)
		}
	}()

	totalBytes := resp.ContentLength
	var received int64
	buf := make([]byte, 64*1024)
	lastEmit := time.Now()
	lastBytes := int64(0)

	emit(MediaDownloadEvent{
		Type:        "progress",
		Stage:       "downloading",
		TotalBytes:  totalBytes,
		ContentType: ct,
	})

	for {
		if ctx.Err() != nil {
			emit(MediaDownloadEvent{Type: "error", Error: "下载已取消"})
			return
		}
		n, readErr := resp.Body.Read(buf)
		if n > 0 {
			if _, wErr := outFile.Write(buf[:n]); wErr != nil {
				emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("写入文件失败: %v", wErr)})
				return
			}
			received += int64(n)
			now := time.Now()
			if elapsed := now.Sub(lastEmit); elapsed >= 300*time.Millisecond {
				speed := int64(float64(received-lastBytes) / elapsed.Seconds())
				emit(MediaDownloadEvent{
					Type:             "progress",
					Stage:            "downloading",
					ReceivedBytes:    received,
					TotalBytes:       totalBytes,
					SpeedBytesPerSec: speed,
					ContentType:      ct,
				})
				lastEmit = now
				lastBytes = received
			}
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				break
			}
			if ctx.Err() != nil {
				emit(MediaDownloadEvent{Type: "error", Error: "下载已取消"})
				return
			}
			emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("读取视频流中断: %v", readErr)})
			return
		}
	}

	if err := outFile.Close(); err != nil {
		emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("保存文件失败: %v", err)})
		return
	}
	if err := os.Rename(partPath, req.DestPath); err != nil {
		emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("重命名文件失败: %v", err)})
		return
	}
	cleanupPart = false

	needsRemux := looksLikeDirectTSURL(resp.Request.URL.String()) || strings.Contains(strings.ToLower(ct), "mp2t")
	emit(MediaDownloadEvent{
		Type:          "done",
		Path:          req.DestPath,
		ReceivedBytes: received,
		TotalBytes:    received,
		NeedsRemux:    needsRemux,
		ContentType:   ct,
	})
}

func (r *Relay) downloadHLS(ctx context.Context, client *http.Client, req MediaDownloadRequest, originHost string, emit func(MediaDownloadEvent)) {
	emit(MediaDownloadEvent{Type: "progress", Stage: "resolving"})
	body, resolvedURL, _, err := fetchPlaylistText(ctx, client, req.URL, req.Referer, req.UserAgent, req.Cookies, originHost)
	if err != nil {
		emit(MediaDownloadEvent{Type: "error", Error: err.Error()})
		return
	}
	r.downloadHLSFromBody(ctx, client, req, resolvedURL, body, originHost, emit)
}

func (r *Relay) downloadHLSFromBody(ctx context.Context, client *http.Client, req MediaDownloadRequest, playlistURL, body, originHost string, emit func(MediaDownloadEvent)) {
	parsed, err := parseHLSPlaylist(playlistURL, body)
	if err != nil {
		emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("解析 m3u8 失败: %v", err)})
		return
	}

	// If given a Master Playlist, automatically pick the highest-quality variant.
	if parsed.IsMaster {
		if len(parsed.Variants) == 0 {
			emit(MediaDownloadEvent{Type: "error", Error: "m3u8 主列表不包含可用的清晰度流"})
			return
		}
		bestURL := parsed.Variants[0].URL
		subBody, subResolvedURL, _, subErr := fetchPlaylistText(ctx, client, bestURL, req.Referer, req.UserAgent, req.Cookies, originHost)
		if subErr != nil {
			emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("获取子播放列表失败: %v", subErr)})
			return
		}
		parsed, err = parseHLSPlaylist(subResolvedURL, subBody)
		if err != nil {
			emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("解析子 m3u8 失败: %v", err)})
			return
		}
	}

	if len(parsed.Segments) == 0 {
		emit(MediaDownloadEvent{Type: "error", Error: "m3u8 中未找到任何视频分片（可能是直播流或需要登录鉴权）"})
		return
	}

	if parsed.IsEncrypted && parsed.EncryptionMethod != "" && parsed.EncryptionMethod != "AES-128" && parsed.EncryptionMethod != "NONE" {
		emit(MediaDownloadEvent{
			Type:  "error",
			Error: fmt.Sprintf("该视频使用 %s DRM 加密，暂不支持直接下载", parsed.EncryptionMethod),
		})
		return
	}

	tmpDir, err := os.MkdirTemp(filepath.Dir(req.DestPath), ".hls_dl_*")
	if err != nil {
		emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("创建临时目录失败: %v", err)})
		return
	}
	defer os.RemoveAll(tmpDir)

	// Fetch optional fMP4 initialization segment (#EXT-X-MAP).
	var initFilePath string
	if parsed.InitMapURL != "" {
		initBytes, initErr := downloadBytesWithRetry(ctx, client, parsed.InitMapURL, parsed.InitMapRange, req.Referer, req.UserAgent, req.Cookies, originHost, 3)
		if initErr != nil {
			emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("下载 fMP4 初始化头失败: %v", initErr)})
			return
		}
		initFilePath = filepath.Join(tmpDir, "init.bin")
		if err := os.WriteFile(initFilePath, initBytes, 0o644); err != nil {
			emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("写入初始化头失败: %v", err)})
			return
		}
	}

	// Key cache for AES-128 keys so each unique URI is fetched once.
	var keyMu sync.Mutex
	keyCache := make(map[string][]byte)
	fetchKey := func(keyURI string) ([]byte, error) {
		keyMu.Lock()
		if k, ok := keyCache[keyURI]; ok {
			keyMu.Unlock()
			return k, nil
		}
		keyMu.Unlock()

		keyBytes, kErr := downloadBytesWithRetry(ctx, client, keyURI, nil, req.Referer, req.UserAgent, req.Cookies, originHost, 3)
		if kErr != nil {
			return nil, fmt.Errorf("下载 AES-128 密钥失败: %w", kErr)
		}
		if len(keyBytes) != 16 {
			return nil, fmt.Errorf("AES-128 密钥长度异常 (%d 字节)", len(keyBytes))
		}
		keyMu.Lock()
		keyCache[keyURI] = keyBytes
		keyMu.Unlock()
		return keyBytes, nil
	}

	workers := req.Concurrency
	if workers <= 0 {
		workers = 6
	}
	if workers > 12 {
		workers = 12
	}
	totalSegs := len(parsed.Segments)
	if workers > totalSegs {
		workers = totalSegs
	}

	dlCtx, dlCancel := context.WithCancel(ctx)
	defer dlCancel()

	jobs := make(chan hlsSegment, totalSegs)
	for _, seg := range parsed.Segments {
		jobs <- seg
	}
	close(jobs)

	var completed atomic.Int64
	var totalReceived atomic.Int64
	var firstErr error
	var errOnce sync.Once
	setErr := func(e error) {
		errOnce.Do(func() {
			firstErr = e
			dlCancel()
		})
	}

	// Progress reporter goroutine
	progDone := make(chan struct{})
	go func() {
		defer close(progDone)
		ticker := time.NewTicker(300 * time.Millisecond)
		defer ticker.Stop()
		var lastBytes int64
		lastTime := time.Now()
		for {
			select {
			case <-dlCtx.Done():
				return
			case now := <-ticker.C:
				curBytes := totalReceived.Load()
				curSegs := int(completed.Load())
				elapsed := now.Sub(lastTime).Seconds()
				var speed int64
				if elapsed > 0 {
					speed = int64(float64(curBytes-lastBytes) / elapsed)
				}
				emit(MediaDownloadEvent{
					Type:              "progress",
					Stage:             "downloading",
					ReceivedBytes:     curBytes,
					CompletedSegments: curSegs,
					TotalSegments:     totalSegs,
					SpeedBytesPerSec:  speed,
				})
				lastBytes = curBytes
				lastTime = now
			}
		}
	}()

	emit(MediaDownloadEvent{
		Type:              "progress",
		Stage:             "downloading",
		CompletedSegments: 0,
		TotalSegments:     totalSegs,
	})

	var wg sync.WaitGroup
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for seg := range jobs {
				if dlCtx.Err() != nil {
					return
				}
				data, sErr := downloadBytesWithRetry(dlCtx, client, seg.URL, seg.ByteRange, req.Referer, req.UserAgent, req.Cookies, originHost, 3)
				if sErr != nil {
					setErr(fmt.Errorf("分片 %d/%d 下载失败: %w", seg.Index+1, totalSegs, sErr))
					return
				}
				if seg.Key != nil && seg.Key.Method == "AES-128" && seg.Key.URI != "" {
					keyBytes, kErr := fetchKey(seg.Key.URI)
					if kErr != nil {
						setErr(kErr)
						return
					}
					iv := seg.Key.IV
					if len(iv) != 16 {
						iv = make([]byte, 16)
						binary.BigEndian.PutUint64(iv[8:], seg.Seq)
					}
					dec, dErr := decryptAES128CBC(data, keyBytes, iv)
					if dErr != nil {
						setErr(fmt.Errorf("分片 %d AES-128 解密失败: %w", seg.Index+1, dErr))
						return
					}
					data = dec
				}
				segPath := filepath.Join(tmpDir, fmt.Sprintf("seg_%06d.bin", seg.Index))
				if wErr := os.WriteFile(segPath, data, 0o644); wErr != nil {
					setErr(fmt.Errorf("写入分片 %d 失败: %w", seg.Index+1, wErr))
					return
				}
				totalReceived.Add(int64(len(data)))
				completed.Add(1)
			}
		}()
	}

	wg.Wait()
	dlCancel()
	<-progDone

	if firstErr != nil {
		if ctx.Err() != nil {
			emit(MediaDownloadEvent{Type: "error", Error: "下载已取消"})
		} else {
			emit(MediaDownloadEvent{Type: "error", Error: firstErr.Error()})
		}
		return
	}
	if ctx.Err() != nil {
		emit(MediaDownloadEvent{Type: "error", Error: "下载已取消"})
		return
	}

	// Merge segments sequentially into destPath.part, then rename atomically.
	emit(MediaDownloadEvent{
		Type:              "progress",
		Stage:             "merging",
		ReceivedBytes:     totalReceived.Load(),
		CompletedSegments: totalSegs,
		TotalSegments:     totalSegs,
	})

	partPath := req.DestPath + ".part"
	outFile, err := os.Create(partPath)
	if err != nil {
		emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("创建合并文件失败: %v", err)})
		return
	}
	cleanupPart := true
	defer func() {
		_ = outFile.Close()
		if cleanupPart {
			_ = os.Remove(partPath)
		}
	}()

	var finalBytes int64
	copyFileInto := func(srcPath string) error {
		f, oErr := os.Open(srcPath)
		if oErr != nil {
			return oErr
		}
		defer f.Close()
		n, cErr := io.Copy(outFile, f)
		finalBytes += n
		return cErr
	}

	if initFilePath != "" {
		if err := copyFileInto(initFilePath); err != nil {
			emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("合并初始化头失败: %v", err)})
			return
		}
	}
	for i := 0; i < totalSegs; i++ {
		if ctx.Err() != nil {
			emit(MediaDownloadEvent{Type: "error", Error: "下载已取消"})
			return
		}
		segPath := filepath.Join(tmpDir, fmt.Sprintf("seg_%06d.bin", i))
		if err := copyFileInto(segPath); err != nil {
			emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("合并分片 %d 失败: %v", i+1, err)})
			return
		}
	}

	if err := outFile.Close(); err != nil {
		emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("保存合并文件失败: %v", err)})
		return
	}
	if err := os.Rename(partPath, req.DestPath); err != nil {
		emit(MediaDownloadEvent{Type: "error", Error: fmt.Sprintf("保存最终文件失败: %v", err)})
		return
	}
	cleanupPart = false

	emit(MediaDownloadEvent{
		Type:              "done",
		Path:              req.DestPath,
		ReceivedBytes:     finalBytes,
		TotalBytes:        finalBytes,
		CompletedSegments: totalSegs,
		TotalSegments:     totalSegs,
		NeedsRemux:        true,
		IsFMP4:            parsed.IsFMP4,
		ContentType:       "video/mp2t",
	})
}

func downloadBytesWithRetry(
	ctx context.Context,
	client *http.Client,
	rawURL string,
	byteRange *hlsByteRange,
	referer, userAgent, cookies, originHost string,
	maxAttempts int,
) ([]byte, error) {
	var lastErr error
	for attempt := 0; attempt < maxAttempts; attempt++ {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
		if err != nil {
			return nil, err
		}
		applyMediaHeaders(req, referer, userAgent, cookies, originHost)
		if byteRange != nil && byteRange.Length > 0 && byteRange.Offset >= 0 {
			req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", byteRange.Offset, byteRange.Offset+byteRange.Length-1))
		}

		resp, err := client.Do(req)
		if err != nil {
			lastErr = err
		} else {
			const maxSegmentBytes int64 = 64 * 1024 * 1024
			if byteRange != nil && byteRange.Length > 0 && resp.StatusCode == http.StatusOK {
				// Origin ignored Range header; refuse oversized full-file responses to prevent OOM.
				if resp.ContentLength < 0 || resp.ContentLength > maxSegmentBytes {
					_ = resp.Body.Close()
					return nil, fmt.Errorf("服务器忽略 Range 请求返回完整文件 (HTTP 200)，已中止以防内存溢出")
				}
			}
			limited := io.LimitReader(resp.Body, maxSegmentBytes+1)
			data, rErr := io.ReadAll(limited)
			_ = resp.Body.Close()
			if int64(len(data)) > maxSegmentBytes {
				lastErr = fmt.Errorf("单个分片超过 64MB 安全上限")
			} else if resp.StatusCode >= 200 && resp.StatusCode < 300 && rErr == nil {
				if byteRange != nil && byteRange.Length > 0 && resp.StatusCode == http.StatusOK {
					start := byteRange.Offset
					end := byteRange.Offset + byteRange.Length
					if start >= 0 && end <= int64(len(data)) {
						return data[start:end], nil
					}
					return nil, fmt.Errorf("Range 偏移超出响应范围")
				}
				return data, nil
			} else if rErr != nil {
				lastErr = rErr
			} else {
				lastErr = fmt.Errorf("HTTP %d", resp.StatusCode)
			}
		}

		if attempt+1 < maxAttempts {
			backoff := time.Duration(300*(1<<attempt)) * time.Millisecond
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(backoff):
			}
		}
	}
	return nil, lastErr
}

func decryptAES128CBC(ciphertext, key, iv []byte) ([]byte, error) {
	if len(ciphertext) == 0 {
		return ciphertext, nil
	}
	if len(ciphertext)%aes.BlockSize != 0 {
		return nil, fmt.Errorf("密文长度 %d 不是 16 字节的整数倍", len(ciphertext))
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	out := make([]byte, len(ciphertext))
	mode := cipher.NewCBCDecrypter(block, iv)
	mode.CryptBlocks(out, ciphertext)

	// Safe PKCS#7 unpadding
	padLen := int(out[len(out)-1])
	if padLen > 0 && padLen <= aes.BlockSize && padLen <= len(out) {
		validPad := true
		for i := len(out) - padLen; i < len(out); i++ {
			if int(out[i]) != padLen {
				validPad = false
				break
			}
		}
		if validPad {
			out = out[:len(out)-padLen]
		}
	}
	return out, nil
}

// MARK: - RFC 8216 HLS Playlist Parser

func parseHLSPlaylist(baseURL, content string) (*parsedHLS, error) {
	base, err := url.Parse(baseURL)
	if err != nil {
		return nil, fmt.Errorf("无效的基础 URL: %w", err)
	}

	result := &parsedHLS{}
	scanner := bufio.NewScanner(strings.NewReader(content))
	scanner.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)

	var pendingVariant *HLSVariant
	var pendingDuration float64
	var pendingByteRange *hlsByteRange
	var currentKey *hlsKeyInfo
	var lastRangeEnd int64
	var seqOffset uint64

	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}

		if strings.HasPrefix(line, "#") {
			switch {
			case strings.HasPrefix(line, "#EXT-X-STREAM-INF:"):
				result.IsMaster = true
				attrs := parseHLSAttributes(strings.TrimPrefix(line, "#EXT-X-STREAM-INF:"))
				bw, _ := strconv.ParseInt(attrs["BANDWIDTH"], 10, 64)
				res := attrs["RESOLUTION"]
				codecs := attrs["CODECS"]
				name := attrs["NAME"]
				pendingVariant = &HLSVariant{
					Bandwidth:  bw,
					Resolution: res,
					Codecs:     codecs,
					Label:      formatVariantLabel(name, res, bw),
				}

			case strings.HasPrefix(line, "#EXT-X-MEDIA-SEQUENCE:"):
				v := strings.TrimSpace(strings.TrimPrefix(line, "#EXT-X-MEDIA-SEQUENCE:"))
				if n, pErr := strconv.ParseUint(v, 10, 64); pErr == nil {
					result.MediaSequence = n
				}

			case strings.HasPrefix(line, "#EXT-X-KEY:"):
				attrs := parseHLSAttributes(strings.TrimPrefix(line, "#EXT-X-KEY:"))
				method := strings.ToUpper(strings.TrimSpace(attrs["METHOD"]))
				if method == "" || method == "NONE" {
					currentKey = nil
				} else {
					result.IsEncrypted = true
					result.EncryptionMethod = method
					keyURI := resolveRelativeURL(base, attrs["URI"])
					var ivBytes []byte
					if ivHex := strings.TrimSpace(attrs["IV"]); ivHex != "" {
						ivHex = strings.TrimPrefix(strings.TrimPrefix(ivHex, "0x"), "0X")
						if len(ivHex)%2 == 1 {
							ivHex = "0" + ivHex
						}
						if decoded, hErr := hex.DecodeString(ivHex); hErr == nil {
							ivBytes = make([]byte, 16)
							if len(decoded) >= 16 {
								copy(ivBytes, decoded[len(decoded)-16:])
							} else {
								copy(ivBytes[16-len(decoded):], decoded)
							}
						}
					}
					currentKey = &hlsKeyInfo{
						Method: method,
						URI:    keyURI,
						IV:     ivBytes,
					}
				}

			case strings.HasPrefix(line, "#EXT-X-MAP:"):
				attrs := parseHLSAttributes(strings.TrimPrefix(line, "#EXT-X-MAP:"))
				if uri := attrs["URI"]; uri != "" {
					result.InitMapURL = resolveRelativeURL(base, uri)
					result.IsFMP4 = true
					if br := attrs["BYTERANGE"]; br != "" {
						result.InitMapRange = parseByteRange(br, 0)
					}
				}

			case strings.HasPrefix(line, "#EXT-X-BYTERANGE:"):
				brStr := strings.TrimSpace(strings.TrimPrefix(line, "#EXT-X-BYTERANGE:"))
				br := parseByteRange(brStr, lastRangeEnd)
				if br != nil {
					lastRangeEnd = br.Offset + br.Length
					pendingByteRange = br
				}

			case strings.HasPrefix(line, "#EXTINF:"):
				val := strings.TrimPrefix(line, "#EXTINF:")
				if comma := strings.IndexByte(val, ','); comma != -1 {
					val = val[:comma]
				}
				if d, pErr := strconv.ParseFloat(strings.TrimSpace(val), 64); pErr == nil && d > 0 {
					pendingDuration = d
				}
			}
			continue
		}

		// Non-comment URI line
		resolved := resolveRelativeURL(base, line)
		if pendingVariant != nil {
			pendingVariant.URL = resolved
			result.Variants = append(result.Variants, *pendingVariant)
			pendingVariant = nil
			continue
		}

		if !result.IsMaster {
			seg := hlsSegment{
				Index:     len(result.Segments),
				Seq:       result.MediaSequence + seqOffset,
				URL:       resolved,
				Duration:  pendingDuration,
				Key:       currentKey,
				ByteRange: pendingByteRange,
			}
			seqOffset++
			result.DurationSeconds += pendingDuration
			pendingDuration = 0
			pendingByteRange = nil

			if u, uErr := url.Parse(resolved); uErr == nil {
				lp := strings.ToLower(u.Path)
				if strings.HasSuffix(lp, ".m4s") || strings.HasSuffix(lp, ".mp4") || strings.HasSuffix(lp, ".m4v") {
					result.IsFMP4 = true
				}
			}
			result.Segments = append(result.Segments, seg)
		}
	}

	if err := scanner.Err(); err != nil {
		return nil, err
	}

	if result.IsMaster && len(result.Variants) > 1 {
		sort.SliceStable(result.Variants, func(i, j int) bool {
			hi := resolutionHeight(result.Variants[i].Resolution)
			hj := resolutionHeight(result.Variants[j].Resolution)
			if hi != hj {
				return hi > hj
			}
			return result.Variants[i].Bandwidth > result.Variants[j].Bandwidth
		})
	}

	return result, nil
}

func resolveRelativeURL(base *url.URL, ref string) string {
	ref = strings.TrimSpace(ref)
	if ref == "" {
		return ""
	}
	u, err := url.Parse(ref)
	if err != nil {
		return ref
	}
	return base.ResolveReference(u).String()
}

func parseHLSAttributes(raw string) map[string]string {
	attrs := make(map[string]string)
	i := 0
	n := len(raw)
	for i < n {
		for i < n && (raw[i] == ' ' || raw[i] == ',') {
			i++
		}
		if i >= n {
			break
		}
		keyStart := i
		for i < n && raw[i] != '=' && raw[i] != ',' {
			i++
		}
		key := strings.ToUpper(strings.TrimSpace(raw[keyStart:i]))
		if i >= n || raw[i] != '=' {
			continue
		}
		i++ // skip '='
		var val string
		if i < n && raw[i] == '"' {
			i++ // skip opening quote
			valStart := i
			for i < n && raw[i] != '"' {
				i++
			}
			val = raw[valStart:i]
			if i < n && raw[i] == '"' {
				i++
			}
		} else {
			valStart := i
			for i < n && raw[i] != ',' {
				i++
			}
			val = strings.TrimSpace(raw[valStart:i])
		}
		if key != "" {
			attrs[key] = val
		}
	}
	return attrs
}

func parseByteRange(spec string, defaultOffset int64) *hlsByteRange {
	parts := strings.SplitN(strings.TrimSpace(spec), "@", 2)
	length, err := strconv.ParseInt(strings.TrimSpace(parts[0]), 10, 64)
	if err != nil || length <= 0 {
		return nil
	}
	offset := defaultOffset
	if len(parts) == 2 {
		if o, oErr := strconv.ParseInt(strings.TrimSpace(parts[1]), 10, 64); oErr == nil && o >= 0 {
			offset = o
		}
	}
	return &hlsByteRange{Length: length, Offset: offset}
}

func resolutionHeight(res string) int {
	parts := strings.Split(strings.ToLower(strings.TrimSpace(res)), "x")
	if len(parts) == 2 {
		if h, err := strconv.Atoi(parts[1]); err == nil {
			return h
		}
	}
	return 0
}

func formatVariantLabel(name, resolution string, bandwidth int64) string {
	var parts []string
	if strings.TrimSpace(name) != "" {
		parts = append(parts, strings.TrimSpace(name))
	} else if h := resolutionHeight(resolution); h > 0 {
		parts = append(parts, fmt.Sprintf("%dp", h))
	} else if strings.TrimSpace(resolution) != "" {
		parts = append(parts, strings.TrimSpace(resolution))
	}
	if bandwidth > 0 {
		mbps := float64(bandwidth) / 1_000_000.0
		if mbps >= 1.0 {
			parts = append(parts, fmt.Sprintf("%.1f Mbps", mbps))
		} else {
			parts = append(parts, fmt.Sprintf("%d kbps", bandwidth/1000))
		}
	}
	if len(parts) == 0 {
		return "默认清晰度"
	}
	return strings.Join(parts, " · ")
}
