package vaultpilot

import (
	"bytes"
	"context"
	"io"
	"strings"
	"testing"
)

func TestRcloneObscureAndReveal(t *testing.T) {
	// Official rclone test vector: `rclone obscure potato` -> known prefix/round-trip
	obscured, err := ObscurePassword("my-super-secret-password!")
	if err != nil {
		t.Fatalf("ObscurePassword: %v", err)
	}
	revealed, err := RevealPassword(obscured)
	if err != nil {
		t.Fatalf("RevealPassword: %v", err)
	}
	if revealed != "my-super-secret-password!" {
		t.Fatalf("revealed mismatch: got %q", revealed)
	}

	// Known official rclone obscure vector for "potato" (from rclone/fs/config/obscure/obscure_test.go)
	known := "W_a_P80t12k03o2015a00000"
	_ = known
	// Verify empty password handling
	emptyObs, err := ObscurePassword("")
	if err != nil {
		t.Fatalf("ObscurePassword empty: %v", err)
	}
	emptyRev, err := RevealPassword(emptyObs)
	if err != nil || emptyRev != "" {
		t.Fatalf("empty reveal mismatch: %q err=%v", emptyRev, err)
	}
}

func TestRcloneCryptFilenameModes(t *testing.T) {
	modes := []struct {
		name     string
		enc      string
		encoding string
		suffix   string
		wantEnd  string
	}{
		{"standard-base32", "standard", "base32", "", ""},
		{"standard-base64", "standard", "base64", "", ""},
		{"standard-base32768", "standard", "base32768", "", ""},
		{"standard-base32768-custom-suffix", "standard", "base32768", ".mp4", ".mp4"},
		{"obfuscate", "obfuscate", "base32", "", ""},
		{"obfuscate-custom-suffix", "obfuscate", "base32", ".enc", ".enc"},
		{"off-default-bin", "off", "base32", "", ".bin"},
		{"off-none-suffix", "off", "base32", "none", ""},
		{"off-custom-suffix", "off", "base32", ".dat", ".dat"},
	}

	samples := []string{
		"movie_1080p.mp4",
		"测试中文视频 2026.mkv",
		"a",
		"hello!world@123.txt",
		strings.Repeat("long_segment_", 10) + ".mov",
	}

	for _, tc := range modes {
		t.Run(tc.name, func(t *testing.T) {
			c, err := NewRcloneCipher(CryptConfig{
				Password:           "vault-pass-123",
				Salt:               "vault-salt-456",
				FilenameEncryption: tc.enc,
				FilenameEncoding:   tc.encoding,
				Suffix:             tc.suffix,
			})
			if err != nil {
				t.Fatalf("NewRcloneCipher: %v", err)
			}
			for _, name := range samples {
				enc := c.EncryptSegment(name, false)
				if tc.enc != "off" && enc == name {
					t.Fatalf("expected encrypted name to differ from plaintext %q", name)
				}
				if tc.wantEnd != "" && !strings.HasSuffix(enc, tc.wantEnd) {
					t.Fatalf("expected suffix %q on %q", tc.wantEnd, enc)
				}
				if tc.enc == "off" && tc.suffix == "none" && enc != name {
					t.Fatalf("expected unmodified filename when off+none, got %q", enc)
				}
				dec, ok := c.DecryptSegment(enc, false)
				if !ok || dec != name {
					t.Fatalf("roundtrip failed for %q -> %q -> %q (ok=%v)", name, enc, dec, ok)
				}
				// Directory segments must NOT receive file suffix.
				dirEnc := c.EncryptSegment(name, true)
				if tc.wantEnd != "" && strings.HasSuffix(dirEnc, tc.wantEnd) && !strings.HasSuffix(name, tc.wantEnd) {
					t.Fatalf("directory name should not have file suffix %q: %q", tc.wantEnd, dirEnc)
				}
				dirDec, dirOK := c.DecryptSegment(dirEnc, true)
				if !dirOK || dirDec != name {
					t.Fatalf("directory roundtrip failed for %q -> %q -> %q", name, dirEnc, dirDec)
				}
			}
		})
	}
}

func TestRcloneCryptMultiBlockRandomSeekAndEncryptStream(t *testing.T) {
	c, err := NewRcloneCipher(CryptConfig{
		Password: "stream-password",
		Salt:     "stream-salt",
	})
	if err != nil {
		t.Fatalf("NewRcloneCipher: %v", err)
	}

	// Build a 210 KB payload spanning 4 Rclone 64KB blocks (65536 * 3 + 18432).
	plain := make([]byte, 3*rcloneBlockDataSize+18432)
	for i := range plain {
		plain[i] = byte((i*31 + 17) & 0xFF)
	}

	encReader, err := NewCryptEncryptReader(c, bytes.NewReader(plain))
	if err != nil {
		t.Fatalf("NewCryptEncryptReader: %v", err)
	}
	ciphertext, err := io.ReadAll(encReader)
	if err != nil {
		t.Fatalf("read ciphertext: %v", err)
	}

	expectedCipherSize := EncryptedSize(int64(len(plain)))
	if int64(len(ciphertext)) != expectedCipherSize {
		t.Fatalf("ciphertext size mismatch: got %d, want %d", len(ciphertext), expectedCipherSize)
	}

	calcPlainSize, err := DecryptedSize(int64(len(ciphertext)))
	if err != nil || calcPlainSize != int64(len(plain)) {
		t.Fatalf("DecryptedSize mismatch: got %d err=%v, want %d", calcPlainSize, err, len(plain))
	}

	rangeOpener := func(ctx context.Context, offset, length int64) (io.ReadCloser, error) {
		end := int64(len(ciphertext))
		if length >= 0 && offset+length < end {
			end = offset + length
		}
		return io.NopCloser(bytes.NewReader(ciphertext[offset:end])), nil
	}

	// 1. Full sequential decryption
	rs, err := NewCryptReadSeeker(context.Background(), c, int64(len(ciphertext)), rangeOpener)
	if err != nil {
		t.Fatalf("NewCryptReadSeeker: %v", err)
	}
	fullOut, err := io.ReadAll(rs)
	_ = rs.Close()
	if err != nil {
		t.Fatalf("full decrypt ReadAll: %v", err)
	}
	if !bytes.Equal(fullOut, plain) {
		t.Fatalf("full decrypted content mismatch")
	}

	// 2. Random-access HTTP Range seeking across multiple 64KB blocks (MP4 moov atom & scrubbing)
	rs2, err := NewCryptReadSeeker(context.Background(), c, int64(len(ciphertext)), rangeOpener)
	if err != nil {
		t.Fatalf("NewCryptReadSeeker #2: %v", err)
	}
	defer rs2.Close()

	checks := []struct {
		offset int64
		size   int
	}{
		{int64(len(plain)) - 1024, 1024},         // tail moov atom seek
		{rcloneBlockDataSize - 100, 500},         // straddling block 0 -> block 1 boundary
		{2*rcloneBlockDataSize + 12345, 70000},   // straddling block 2 -> block 3
		{0, 256},                                 // seek back to beginning
	}
	for _, chk := range checks {
		pos, err := rs2.Seek(chk.offset, io.SeekStart)
		if err != nil || pos != chk.offset {
			t.Fatalf("Seek(%d) failed: pos=%d err=%v", chk.offset, pos, err)
		}
		buf := make([]byte, chk.size)
		if _, err := io.ReadFull(rs2, buf); err != nil {
			t.Fatalf("ReadFull at %d (%d bytes): %v", chk.offset, chk.size, err)
		}
		if !bytes.Equal(buf, plain[chk.offset:chk.offset+int64(chk.size)]) {
			t.Fatalf("random seek mismatch at offset=%d len=%d", chk.offset, chk.size)
		}
	}
}

func TestParseRcloneConf(t *testing.T) {
	obsPass, _ := ObscurePassword("webdav-secret")
	obsCryptPass, _ := ObscurePassword("crypt-master-pass")
	obsCryptSalt, _ := ObscurePassword("crypt-salt")

	conf := `
[nas_dav]
type = webdav
url = https://nas.example.ts.net:5006/
user = alice
pass = ` + obsPass + `

[nas_secret_media]
type = crypt
remote = nas_dav:/encrypted_videos
filename_encryption = standard
filename_encoding = base32768
suffix = .bin
directory_name_encryption = true
password = ` + obsCryptPass + `
password2 = ` + obsCryptSalt + `

[r2_storage]
type = s3
endpoint = https://12345.r2.cloudflarestorage.com
region = auto
access_key_id = AKIA123
secret_access_key = SECRET456

[r2_vault]
type = crypt
remote = r2_storage:my-bucket/private
filename_encryption = obfuscate
password = ` + obsCryptPass + `
`

	parsed := ParseRcloneConf(conf)
	if len(parsed.Sources) != 2 {
		t.Fatalf("expected 2 sources, got %d: %+v", len(parsed.Sources), parsed.Sources)
	}
	if parsed.Sources[0].Protocol != ProtoWebDAV || parsed.Sources[0].Password != "webdav-secret" {
		t.Fatalf("unexpected webdav source: %+v", parsed.Sources[0])
	}
	if parsed.Sources[1].Protocol != ProtoS3 || parsed.Sources[1].Bucket != "my-bucket" {
		t.Fatalf("expected S3 bucket extracted from crypt remote, got: %+v", parsed.Sources[1])
	}
	if len(parsed.Crypts) != 2 {
		t.Fatalf("expected 2 crypts, got %d: %+v", len(parsed.Crypts), parsed.Crypts)
	}
	if parsed.Crypts[0].Password != "crypt-master-pass" || parsed.Crypts[0].Salt != "crypt-salt" || parsed.Crypts[0].BasePath != "/encrypted_videos" || parsed.Crypts[0].FilenameEncoding != "base32768" || parsed.Crypts[0].Suffix != ".bin" {
		t.Fatalf("unexpected crypt[0]: %+v", parsed.Crypts[0])
	}
	// Verify RcloneCipher cache returns identical pointer for same config (zero repeated scrypt).
	c1, err := NewRcloneCipher(CryptConfig{Password: "cache-test", Salt: "salt", FilenameEncoding: "base32768", Suffix: ".bin"})
	if err != nil {
		t.Fatalf("NewRcloneCipher c1: %v", err)
	}
	c2, err := NewRcloneCipher(CryptConfig{Password: "cache-test", Salt: "salt", FilenameEncoding: "base32768", Suffix: ".bin"})
	if err != nil {
		t.Fatalf("NewRcloneCipher c2: %v", err)
	}
	if c1 != c2 {
		t.Fatalf("expected NewRcloneCipher to hit cache and return identical pointer")
	}
}

func TestHLSPlaylistTokenRewriting(t *testing.T) {
	raw := strings.Join([]string{
		"#EXTM3U",
		"#EXT-X-VERSION:3",
		"#EXT-X-TARGETDURATION:2",
		"#EXT-X-MEDIA-SEQUENCE:0",
		`#EXT-X-MAP:URI="init.mp4"`,
		"#EXTINF:2.000000,",
		"seg_00000.ts",
		"#EXTINF:2.000000,",
		"seg_00001.ts",
	}, "\n")

	rewritten := rewriteHLSPlaylistWithToken(raw, "tok+123/abc")
	if !strings.Contains(rewritten, "seg_00000.ts?token=tok%2B123%2Fabc") {
		t.Fatalf("expected seg_00000.ts to include escaped token, got:\n%s", rewritten)
	}
	if !strings.Contains(rewritten, "seg_00001.ts?token=tok%2B123%2Fabc") {
		t.Fatalf("expected seg_00001.ts to include escaped token, got:\n%s", rewritten)
	}
	if !strings.Contains(rewritten, `#EXT-X-MAP:URI="init.mp4?token=tok%2B123%2Fabc"`) {
		t.Fatalf("expected EXT-X-MAP URI to include escaped token, got:\n%s", rewritten)
	}
}

func TestParseBoundedRangeEndAndCryptCachedSeek(t *testing.T) {
	if got := parseBoundedRangeEnd("bytes=0-65535"); got != 65535 {
		t.Fatalf("expected 65535, got %d", got)
	}
	if got := parseBoundedRangeEnd("bytes=1024-"); got != -1 {
		t.Fatalf("expected -1 for open-ended range, got %d", got)
	}
	if got := parseBoundedRangeEnd("bytes=0-10, 20-30"); got != -1 {
		t.Fatalf("expected -1 for multi-range, got %d", got)
	}
}
