package proxyweb

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func encryptPKCS7AES128(plain, key, iv []byte) []byte {
	pad := aes.BlockSize - (len(plain) % aes.BlockSize)
	padded := append([]byte{}, plain...)
	padded = append(padded, bytes.Repeat([]byte{byte(pad)}, pad)...)
	block, err := aes.NewCipher(key)
	if err != nil {
		panic(err)
	}
	out := make([]byte, len(padded))
	cipher.NewCBCEncrypter(block, iv).CryptBlocks(out, padded)
	return out
}

func TestProbeAndDownloadDirectVideo(t *testing.T) {
	payload := bytes.Repeat([]byte("MP4VIDEO"), 4096) // 32 KB
	var gotReferer, gotCookie, gotUA string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotReferer = r.Header.Get("Referer")
		gotCookie = r.Header.Get("Cookie")
		gotUA = r.Header.Get("User-Agent")
		w.Header().Set("Content-Type", "video/mp4")
		w.Header().Set("Content-Disposition", `attachment; filename="clip.mp4"`)
		w.Header().Set("Content-Length", fmt.Sprintf("%d", len(payload)))
		if r.Method == http.MethodHead {
			w.WriteHeader(http.StatusOK)
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(payload)
	}))
	defer srv.Close()

	relay := NewRelay(nil, nil)
	defer relay.Stop()

	probe := relay.ProbeMedia(context.Background(), MediaProbeRequest{
		URL:       srv.URL + "/watch/demo.mp4",
		Referer:   "https://example.com/page",
		Cookies:   "sid=abc123",
		UserAgent: "OmniDeskTest/1.0",
	})
	if probe.Error != "" {
		t.Fatalf("unexpected probe error: %s", probe.Error)
	}
	if probe.Kind != "direct" || probe.ContentLength != int64(len(payload)) || probe.Filename != "clip.mp4" {
		t.Fatalf("unexpected probe result: %+v", probe)
	}

	dest := filepath.Join(t.TempDir(), "clip.mp4")
	var events []MediaDownloadEvent
	relay.DownloadMediaStream(context.Background(), MediaDownloadRequest{
		URL:       srv.URL + "/watch/demo.mp4",
		DestPath:  dest,
		Referer:   "https://example.com/page",
		Cookies:   "sid=abc123",
		UserAgent: "OmniDeskTest/1.0",
	}, func(ev MediaDownloadEvent) {
		events = append(events, ev)
	})

	if len(events) == 0 || events[len(events)-1].Type != "done" {
		t.Fatalf("expected done event, got: %+v", events)
	}
	if events[len(events)-1].NeedsRemux {
		t.Fatalf("direct mp4 should not require remux")
	}
	if gotReferer != "https://example.com/page" || gotCookie != "sid=abc123" || gotUA != "OmniDeskTest/1.0" {
		t.Fatalf("headers not forwarded: referer=%q cookie=%q ua=%q", gotReferer, gotCookie, gotUA)
	}
	written, err := os.ReadFile(dest)
	if err != nil {
		t.Fatalf("read output: %v", err)
	}
	if !bytes.Equal(written, payload) {
		t.Fatalf("output mismatch: got %d bytes, want %d", len(written), len(payload))
	}
}

func TestProbeAndDownloadEncryptedHLS(t *testing.T) {
	key := []byte("0123456789abcdef")
	segPlain := [][]byte{
		[]byte("TS_SEGMENT_ZERO_PAYLOAD_0000"),
		[]byte("TS_SEGMENT_ONE_PAYLOAD_11111"),
		[]byte("TS_SEGMENT_TWO_PAYLOAD_22222"),
	}
	mediaSeq := uint64(10)

	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/master.m3u8":
			w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
			fmt.Fprintln(w, "#EXTM3U")
			fmt.Fprintln(w, `#EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=1280x720`)
			fmt.Fprintln(w, "sub/720p.m3u8")
			fmt.Fprintln(w, `#EXT-X-STREAM-INF:BANDWIDTH=4500000,RESOLUTION=1920x1080`)
			fmt.Fprintln(w, "sub/1080p.m3u8")
		case "/sub/1080p.m3u8":
			w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
			fmt.Fprintln(w, "#EXTM3U")
			fmt.Fprintf(w, "#EXT-X-MEDIA-SEQUENCE:%d\n", mediaSeq)
			fmt.Fprintln(w, `#EXT-X-KEY:METHOD=AES-128,URI="/enc.key"`)
			fmt.Fprintln(w, "#EXTINF:4.0,")
			fmt.Fprintln(w, "seg0.ts")
			fmt.Fprintln(w, "#EXTINF:4.5,")
			fmt.Fprintln(w, "seg1.ts")
			fmt.Fprintln(w, "#EXTINF:3.5,")
			fmt.Fprintln(w, "seg2.ts")
			fmt.Fprintln(w, "#EXT-X-ENDLIST")
		case "/enc.key":
			_, _ = w.Write(key)
		case "/sub/seg0.ts", "/sub/seg1.ts", "/sub/seg2.ts":
			idx := int(r.URL.Path[len("/sub/seg")] - '0')
			iv := make([]byte, 16)
			binary.BigEndian.PutUint64(iv[8:], mediaSeq+uint64(idx))
			_, _ = w.Write(encryptPKCS7AES128(segPlain[idx], key, iv))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	relay := NewRelay(nil, nil)
	defer relay.Stop()

	// 1. Probe Master Playlist -> should list 1080p first, 720p second.
	masterProbe := relay.ProbeMedia(context.Background(), MediaProbeRequest{URL: srv.URL + "/master.m3u8"})
	if masterProbe.Error != "" || masterProbe.Kind != "hls" || !masterProbe.IsMaster {
		t.Fatalf("unexpected master probe: %+v", masterProbe)
	}
	if len(masterProbe.Variants) != 2 || !strings.Contains(masterProbe.Variants[0].Label, "1080p") {
		t.Fatalf("expected 1080p first in variants, got: %+v", masterProbe.Variants)
	}

	// 2. Probe Media Playlist -> should detect 3 segments, 12s duration, AES-128.
	mediaProbe := relay.ProbeMedia(context.Background(), MediaProbeRequest{URL: masterProbe.Variants[0].URL})
	if mediaProbe.Error != "" || mediaProbe.SegmentCount != 3 || !mediaProbe.IsEncrypted || mediaProbe.EncryptionMethod != "AES-128" {
		t.Fatalf("unexpected media probe: %+v", mediaProbe)
	}
	if mediaProbe.DurationSeconds < 11.9 || mediaProbe.DurationSeconds > 12.1 {
		t.Fatalf("unexpected duration: %v", mediaProbe.DurationSeconds)
	}

	// 3. Download Master Playlist directly -> auto-picks 1080p, decrypts all 3 segments, merges in order.
	dest := filepath.Join(t.TempDir(), "movie.ts")
	var events []MediaDownloadEvent
	relay.DownloadMediaStream(context.Background(), MediaDownloadRequest{
		URL:         srv.URL + "/master.m3u8",
		DestPath:    dest,
		Concurrency: 3,
	}, func(ev MediaDownloadEvent) {
		events = append(events, ev)
	})

	if len(events) == 0 || events[len(events)-1].Type != "done" {
		t.Fatalf("expected done event, got: %+v", events)
	}
	last := events[len(events)-1]
	if !last.NeedsRemux || last.CompletedSegments != 3 || last.TotalSegments != 3 {
		t.Fatalf("unexpected final event: %+v", last)
	}
	got, err := os.ReadFile(dest)
	if err != nil {
		t.Fatalf("read merged ts: %v", err)
	}
	want := bytes.Join(segPlain, nil)
	if !bytes.Equal(got, want) {
		t.Fatalf("decrypted merged content mismatch:\ngot:  %q\nwant: %q", string(got), string(want))
	}
}

func TestDownloadHLSCancellationCleansUp(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/live.m3u8" {
			fmt.Fprintln(w, "#EXTM3U")
			fmt.Fprintln(w, "#EXTINF:2.0,")
			fmt.Fprintln(w, "slow.ts")
			return
		}
		cancel()
		<-r.Context().Done()
	}))
	defer srv.Close()

	relay := NewRelay(nil, nil)
	defer relay.Stop()

	dir := t.TempDir()
	dest := filepath.Join(dir, "cancelled.ts")
	var lastEv MediaDownloadEvent
	relay.DownloadMediaStream(ctx, MediaDownloadRequest{
		URL:      srv.URL + "/live.m3u8",
		DestPath: dest,
	}, func(ev MediaDownloadEvent) {
		lastEv = ev
	})

	if lastEv.Type != "error" {
		t.Fatalf("expected error event on cancel, got: %+v", lastEv)
	}
	if _, err := os.Stat(dest); !os.IsNotExist(err) {
		t.Fatalf("dest file should not exist after cancel")
	}
}
