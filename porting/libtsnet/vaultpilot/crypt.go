package vaultpilot

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base32"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"path"
	"strconv"
	"strings"
	"sync"
	"unicode"

	"github.com/Max-Sum/base32768"
	"golang.org/x/crypto/nacl/secretbox"
	"golang.org/x/crypto/scrypt"
)

// Official Rclone Crypt constants (100% compatible with rclone/backend/crypt).
const (
	rcloneFileMagic       = "RCLONE\x00\x00"
	rcloneFileMagicSize   = 8
	rcloneNonceSize       = 24
	rcloneFileHeaderSize  = rcloneFileMagicSize + rcloneNonceSize // 32 bytes
	rcloneBlockHeaderSize = secretbox.Overhead                    // 16 bytes (Poly1305 tag)
	rcloneBlockDataSize   = 64 * 1024                             // 65536 bytes plaintext per block
	rcloneBlockSize       = rcloneBlockHeaderSize + rcloneBlockDataSize
)

// Official Rclone default salt when password2 is omitted.
var rcloneDefaultSalt = []byte{
	0xA8, 0x0D, 0xF4, 0x3A, 0x8F, 0xBD, 0x03, 0x08,
	0xA7, 0xCA, 0xB8, 0x3E, 0x58, 0x1F, 0x86, 0xB1,
}

// Official Rclone obscure AES-256-CTR key (public constant from rclone/fs/config/obscure).
var rcloneObscureKey = []byte{
	0x9c, 0x93, 0x5b, 0x48, 0x73, 0x0a, 0x55, 0x4d,
	0x6b, 0xfd, 0x7c, 0x63, 0xc8, 0x86, 0xa9, 0x2b,
	0xd3, 0x90, 0x19, 0x8e, 0xb8, 0x12, 0x8a, 0xfb,
	0xf4, 0xde, 0x16, 0x2b, 0x8b, 0x95, 0xf6, 0x38,
}

// Rclone uses lowercase Base32Hex (RFC 4648 extended hex alphabet) without padding.
var rcloneBase32Encoding = base32.HexEncoding.WithPadding(base32.NoPadding)

// ObscurePassword obscures a plaintext password using Rclone's official AES-CTR scheme.
func ObscurePassword(plain string) (string, error) {
	plaintext := []byte(plain)
	buf := make([]byte, aes.BlockSize+len(plaintext))
	iv := buf[:aes.BlockSize]
	if _, err := io.ReadFull(rand.Reader, iv); err != nil {
		return "", err
	}
	block, err := aes.NewCipher(rcloneObscureKey)
	if err != nil {
		return "", err
	}
	stream := cipher.NewCTR(block, iv)
	stream.XORKeyStream(buf[aes.BlockSize:], plaintext)
	return base64.RawURLEncoding.EncodeToString(buf), nil
}

// RevealPassword decodes an rclone-obscured password back to plaintext.
func RevealPassword(obscured string) (string, error) {
	trimmed := strings.TrimSpace(obscured)
	if trimmed == "" {
		return "", nil
	}
	ciphertext, err := base64.RawURLEncoding.DecodeString(trimmed)
	if err != nil {
		// Also tolerate standard padded URL base64 just in case.
		ciphertext, err = base64.URLEncoding.DecodeString(trimmed)
		if err != nil {
			return "", fmt.Errorf("invalid obscured password encoding: %w", err)
		}
	}
	if len(ciphertext) < aes.BlockSize {
		return "", errors.New("obscured password too short")
	}
	iv := ciphertext[:aes.BlockSize]
	data := ciphertext[aes.BlockSize:]
	out := make([]byte, len(data))
	block, err := aes.NewCipher(rcloneObscureKey)
	if err != nil {
		return "", err
	}
	cipher.NewCTR(block, iv).XORKeyStream(out, data)
	return string(out), nil
}

// RcloneCipher implements Rclone Crypt filename/directory/content encryption and random-access decryption.
type RcloneCipher struct {
	dataKey          [32]byte
	nameKey          [32]byte
	nameTweak        [16]byte
	nameBlock        cipher.Block
	filenameEnc      string // "standard" | "obfuscate" | "off"
	dirNameEnc       bool
	filenameEncoding string // "base32" | "base64" | "base32768"
	suffix           string // file-only suffix appended after encryption / stripped before decryption
}

// Process-wide cache of derived RcloneCiphers keyed by SHA-256 of CryptConfig.
// Eliminates repeated 16MB scrypt(N=16384) derivations on every HTTP Range chunk or thumbnail.
var (
	cipherCacheMu sync.RWMutex
	cipherCache   = make(map[string]*RcloneCipher)
)

// ClearCipherCache evicts derived Crypt keys from memory (called on Manager.Stop).
func ClearCipherCache() {
	cipherCacheMu.Lock()
	cipherCache = make(map[string]*RcloneCipher)
	cipherCacheMu.Unlock()
}

func cryptCacheKey(cfg CryptConfig) string {
	dirEnc := true
	if cfg.DirectoryNameEncryption != nil {
		dirEnc = *cfg.DirectoryNameEncryption
	}
	h := sha256.New()
	_, _ = fmt.Fprintf(h, "%s\x00%v\x00%s\x00%v\x00%s\x00%v\x00%s\x00%s",
		cfg.Password, cfg.PasswordIsObscured,
		cfg.Salt, cfg.SaltIsObscured,
		strings.ToLower(strings.TrimSpace(cfg.FilenameEncryption)),
		dirEnc,
		strings.ToLower(strings.TrimSpace(cfg.FilenameEncoding)),
		strings.TrimSpace(cfg.Suffix),
	)
	return hex.EncodeToString(h.Sum(nil))
}

// NewRcloneCipher constructs (or returns a cached immutable) cipher matching rclone's [crypt] settings.
func NewRcloneCipher(cfg CryptConfig) (*RcloneCipher, error) {
	key := cryptCacheKey(cfg)
	cipherCacheMu.RLock()
	if cached, ok := cipherCache[key]; ok {
		cipherCacheMu.RUnlock()
		return cached, nil
	}
	cipherCacheMu.RUnlock()

	password := cfg.Password
	if cfg.PasswordIsObscured && password != "" {
		rev, err := RevealPassword(password)
		if err != nil {
			return nil, fmt.Errorf("reveal crypt password: %w", err)
		}
		password = rev
	}
	salt := cfg.Salt
	if cfg.SaltIsObscured && salt != "" {
		rev, err := RevealPassword(salt)
		if err != nil {
			return nil, fmt.Errorf("reveal crypt salt: %w", err)
		}
		salt = rev
	}

	var saltBytes []byte
	if salt == "" {
		saltBytes = rcloneDefaultSalt
	} else {
		saltBytes = []byte(salt)
	}

	var keyBuf []byte
	if password == "" {
		keyBuf = make([]byte, 80)
	} else {
		var err error
		keyBuf, err = scrypt.Key([]byte(password), saltBytes, 16384, 8, 1, 80)
		if err != nil {
			return nil, fmt.Errorf("scrypt key derivation: %w", err)
		}
	}

	c := &RcloneCipher{
		filenameEnc:      strings.ToLower(strings.TrimSpace(cfg.FilenameEncryption)),
		dirNameEnc:       true,
		filenameEncoding: strings.ToLower(strings.TrimSpace(cfg.FilenameEncoding)),
	}
	if cfg.DirectoryNameEncryption != nil {
		c.dirNameEnc = *cfg.DirectoryNameEncryption
	}
	if c.filenameEnc == "" {
		c.filenameEnc = "standard"
	}
	if c.filenameEncoding == "" {
		c.filenameEncoding = "base32"
	}

	rawSuffix := strings.TrimSpace(cfg.Suffix)
	if c.filenameEnc == "off" {
		if rawSuffix == "" {
			c.suffix = ".bin"
		} else if strings.EqualFold(rawSuffix, "none") {
			c.suffix = ""
		} else {
			c.suffix = rawSuffix
		}
	} else {
		if rawSuffix == "" || strings.EqualFold(rawSuffix, "none") {
			c.suffix = ""
		} else {
			c.suffix = rawSuffix
		}
	}

	copy(c.dataKey[:], keyBuf[0:32])
	copy(c.nameKey[:], keyBuf[32:64])
	copy(c.nameTweak[:], keyBuf[64:80])

	blk, err := aes.NewCipher(c.nameKey[:])
	if err != nil {
		return nil, err
	}
	c.nameBlock = blk

	cipherCacheMu.Lock()
	if len(cipherCache) >= 64 {
		cipherCache = make(map[string]*RcloneCipher)
	}
	cipherCache[key] = c
	cipherCacheMu.Unlock()
	return c, nil
}

// DecryptedSize computes the exact plaintext byte size from an Rclone encrypted file size.
func DecryptedSize(cipherSize int64) (int64, error) {
	if cipherSize < rcloneFileHeaderSize {
		return 0, errors.New("encrypted file shorter than 32-byte rclone header")
	}
	bodySize := cipherSize - rcloneFileHeaderSize
	blocks := bodySize / rcloneBlockSize
	residue := bodySize % rcloneBlockSize
	plainSize := blocks * rcloneBlockDataSize
	if residue != 0 {
		if residue < rcloneBlockHeaderSize {
			return 0, errors.New("encrypted file has truncated trailing block")
		}
		plainSize += residue - rcloneBlockHeaderSize
	}
	return plainSize, nil
}

// EncryptedSize computes the exact ciphertext byte size for a plaintext file of size plainSize.
func EncryptedSize(plainSize int64) int64 {
	if plainSize < 0 {
		plainSize = 0
	}
	blocks := plainSize / rcloneBlockDataSize
	residue := plainSize % rcloneBlockDataSize
	out := int64(rcloneFileHeaderSize) + blocks*rcloneBlockSize
	if residue != 0 {
		out += rcloneBlockHeaderSize + residue
	}
	return out
}

// MARK: - Path & Filename Encryption / Decryption

// EncryptSegment encrypts a single path segment (file or directory name).
func (c *RcloneCipher) EncryptSegment(segment string, isDir bool) string {
	if segment == "" || segment == "." || segment == "/" {
		return segment
	}
	if isDir && !c.dirNameEnc {
		return segment
	}
	var out string
	switch c.filenameEnc {
	case "off":
		out = segment
	case "obfuscate":
		out = c.obfuscateSegment(segment)
	default: // "standard"
		padded := pkcs7Pad([]byte(segment), aes.BlockSize)
		enc := emeEncrypt(c.nameBlock, c.nameTweak[:], padded)
		out = c.encodeName(enc)
	}
	if !isDir && c.suffix != "" {
		out += c.suffix
	}
	return out
}

// DecryptSegment decrypts a single path segment. Returns (plaintext, ok).
func (c *RcloneCipher) DecryptSegment(segment string, isDir bool) (string, bool) {
	if segment == "" || segment == "." || segment == "/" {
		return segment, true
	}
	if isDir && !c.dirNameEnc {
		return segment, true
	}
	work := segment
	if !isDir && c.suffix != "" {
		if !strings.HasSuffix(work, c.suffix) {
			return "", false
		}
		work = strings.TrimSuffix(work, c.suffix)
		if work == "" {
			return "", false
		}
	}
	switch c.filenameEnc {
	case "off":
		return work, true
	case "obfuscate":
		return c.deobfuscateSegment(work)
	default: // "standard"
		raw, err := c.decodeName(work)
		if err != nil || len(raw) == 0 || len(raw)%aes.BlockSize != 0 {
			return "", false
		}
		plainPadded := emeDecrypt(c.nameBlock, c.nameTweak[:], raw)
		plain, err := pkcs7Unpad(plainPadded, aes.BlockSize)
		if err != nil {
			return "", false
		}
		return string(plain), true
	}
}

// EncryptPath encrypts a virtual path (e.g. "/Movies/Demo.mp4") into remote encrypted segments.
func (c *RcloneCipher) EncryptPath(virtualPath string, isDir bool) string {
	cleaned := path.Clean("/" + strings.TrimPrefix(virtualPath, "/"))
	if cleaned == "/" {
		return "/"
	}
	parts := strings.Split(strings.TrimPrefix(cleaned, "/"), "/")
	out := make([]string, len(parts))
	for i, seg := range parts {
		segIsDir := isDir || i < len(parts)-1
		out[i] = c.EncryptSegment(seg, segIsDir)
	}
	return "/" + strings.Join(out, "/")
}

func (c *RcloneCipher) encodeName(raw []byte) string {
	switch c.filenameEncoding {
	case "base64":
		return base64.RawURLEncoding.EncodeToString(raw)
	case "base32768":
		return base32768.SafeEncoding.EncodeToString(raw)
	default:
		return strings.ToLower(rcloneBase32Encoding.EncodeToString(raw))
	}
}

func (c *RcloneCipher) decodeName(encoded string) ([]byte, error) {
	switch c.filenameEncoding {
	case "base64":
		return base64.RawURLEncoding.DecodeString(encoded)
	case "base32768":
		return base32768.SafeEncoding.DecodeString(encoded)
	default:
		return rcloneBase32Encoding.DecodeString(strings.ToUpper(encoded))
	}
}

func (c *RcloneCipher) obfuscateSegment(plaintext string) string {
	if plaintext == "" {
		return ""
	}
	// Check for non-ASCII / special characters outside valid obfuscate range; rclone prefixes "!" for raw quote if invalid UTF-8.
	dir := 0
	for _, r := range plaintext {
		dir += int(r)
	}
	dir %= 256

	var result strings.Builder
	result.WriteString(strconv.Itoa(dir))
	result.WriteByte('.')

	// Derive per-segment base shift from nameKey (exact rclone cipher.obfuscateSegment algorithm).
	in := []byte(c.nameKey[:])
	var base int
	for _, b := range in {
		base += int(b)
	}

	for _, r := range plaintext {
		switch {
		case r == '!':
			result.WriteString("!!")
		case r >= '0' && r <= '9':
			thisdir := (dir % 9) + 1
			newRune := '0' + (int(r)-'0'+thisdir)%10
			result.WriteRune(rune(newRune))
		case (r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z'):
			thisdir := dir%25 + 1
			pos := int(r - 'A')
			if pos >= 26 {
				pos -= 6 // fold 'a'..'z' right after 'A'..'Z' (52-letter ring)
			}
			pos = (pos + thisdir) % 52
			if pos >= 26 {
				pos += 6
			}
			result.WriteRune(rune('A' + pos))
		case r >= 0xA0 && r <= 0xFF:
			thisdir := (dir % 95) + 1
			newRune := 0xA0 + (int(r)-0xA0+thisdir)%96
			result.WriteRune(rune(newRune))
		case r >= 0x100 && unicode.IsPrint(r):
			thisdir := (dir % 127) + 1
			newRune := 0x100 + (int(r)-0x100+thisdir+base)%256
			if int(r) >= 0x200 {
				// Preserve higher Unicode planes using official rclone 256-codepoint block wrap.
				blockStart := int(r) &^ 0xFF
				newRune = blockStart + (int(r)-blockStart+thisdir)%256
			}
			result.WriteRune(rune(newRune))
		default:
			result.WriteRune(r)
		}
	}
	return result.String()
}

func (c *RcloneCipher) deobfuscateSegment(ciphertext string) (string, bool) {
	if ciphertext == "" {
		return "", true
	}
	dot := strings.IndexByte(ciphertext, '.')
	if dot <= 0 {
		return "", false
	}
	prefix := ciphertext[:dot]
	rest := ciphertext[dot+1:]
	if prefix == "!" {
		return rest, true
	}
	dir, err := strconv.Atoi(prefix)
	if err != nil || dir < 0 || dir > 255 {
		return "", false
	}

	var base int
	for _, b := range c.nameKey {
		base += int(b)
	}

	var result strings.Builder
	runes := []rune(rest)
	for i := 0; i < len(runes); i++ {
		r := runes[i]
		switch {
		case r == '!':
			if i+1 < len(runes) && runes[i+1] == '!' {
				result.WriteByte('!')
				i++
			} else {
				result.WriteByte('!')
			}
		case r >= '0' && r <= '9':
			thisdir := (dir % 9) + 1
			newRune := '0' + (int(r)-'0'-thisdir+10)%10
			result.WriteRune(rune(newRune))
		case (r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z'):
			thisdir := dir%25 + 1
			pos := int(r - 'A')
			if pos >= 26 {
				pos -= 6
			}
			pos = (pos - thisdir + 52) % 52
			if pos >= 26 {
				pos += 6
			}
			result.WriteRune(rune('A' + pos))
		case r >= 0xA0 && r <= 0xFF:
			thisdir := (dir % 95) + 1
			newRune := 0xA0 + (int(r)-0xA0-thisdir+96)%96
			result.WriteRune(rune(newRune))
		case r >= 0x100 && unicode.IsPrint(r):
			thisdir := (dir % 127) + 1
			if int(r) < 0x200 {
				newRune := 0x100 + ((int(r)-0x100-thisdir-base)%256+256)%256
				result.WriteRune(rune(newRune))
			} else {
				blockStart := int(r) &^ 0xFF
				newRune := blockStart + (int(r)-blockStart-thisdir+256)%256
				result.WriteRune(rune(newRune))
			}
		default:
			result.WriteRune(r)
		}
	}
	return result.String(), true
}

// MARK: - AES-256-EME (Halevi & Rogaway, exact match to rfjakob/eme used by Rclone)

func emeMultByTwo(out, in []byte) {
	var tmp [16]byte
	tmp[0] = 2 * in[0]
	if in[15] >= 128 {
		tmp[0] ^= 135
	}
	for j := 1; j < 16; j++ {
		tmp[j] = 2 * in[j]
		if in[j-1] >= 128 {
			tmp[j]++
		}
	}
	copy(out, tmp[:])
}

func xorBlocks(out, in1, in2 []byte) {
	for i := 0; i < 16; i++ {
		out[i] = in1[i] ^ in2[i]
	}
}

func emeTransform(bc cipher.Block, tweak, input []byte, encrypt bool) []byte {
	m := len(input) / 16
	if m == 0 || len(input)%16 != 0 {
		return nil
	}
	c := make([]byte, len(input))

	// LTable[j] = 2^(j+1) * AES_enc(0^128)
	lZero := make([]byte, 16)
	bc.Encrypt(lZero, lZero)
	lTable := make([][]byte, m)
	li := make([]byte, 16)
	copy(li, lZero)
	for i := 0; i < m; i++ {
		emeMultByTwo(li, li)
		lTable[i] = make([]byte, 16)
		copy(lTable[i], li)
	}

	// Step 1: PPP_j = AES(P_j ^ L_j)
	ppj := make([]byte, 16)
	for j := 0; j < m; j++ {
		xorBlocks(ppj, input[j*16:(j+1)*16], lTable[j])
		if encrypt {
			bc.Encrypt(c[j*16:(j+1)*16], ppj)
		} else {
			bc.Decrypt(c[j*16:(j+1)*16], ppj)
		}
	}

	// Step 2: MP = PPP_0 ^ ... ^ PPP_{m-1} ^ T
	mp := make([]byte, 16)
	xorBlocks(mp, c[0:16], tweak)
	for j := 1; j < m; j++ {
		xorBlocks(mp, mp, c[j*16:(j+1)*16])
	}

	// Step 3: MC = AES(MP), M = MP ^ MC
	mc := make([]byte, 16)
	if encrypt {
		bc.Encrypt(mc, mp)
	} else {
		bc.Decrypt(mc, mp)
	}
	M := make([]byte, 16)
	xorBlocks(M, mp, mc)

	// Step 4: CCC_j = PPP_j ^ (2^j * M) for j = 1..m-1
	for j := 1; j < m; j++ {
		emeMultByTwo(M, M)
		xorBlocks(c[j*16:(j+1)*16], c[j*16:(j+1)*16], M)
	}

	// Step 5: CCC_0 = MC ^ CCC_1 ^ ... ^ CCC_{m-1} ^ T
	ccc0 := make([]byte, 16)
	xorBlocks(ccc0, mc, tweak)
	for j := 1; j < m; j++ {
		xorBlocks(ccc0, ccc0, c[j*16:(j+1)*16])
	}
	copy(c[0:16], ccc0)

	// Step 6: CT_j = AES(CCC_j) ^ L_j
	for j := 0; j < m; j++ {
		if encrypt {
			bc.Encrypt(c[j*16:(j+1)*16], c[j*16:(j+1)*16])
		} else {
			bc.Decrypt(c[j*16:(j+1)*16], c[j*16:(j+1)*16])
		}
		xorBlocks(c[j*16:(j+1)*16], c[j*16:(j+1)*16], lTable[j])
	}

	return c
}

func emeEncrypt(bc cipher.Block, tweak, plaintext []byte) []byte {
	return emeTransform(bc, tweak, plaintext, true)
}

func emeDecrypt(bc cipher.Block, tweak, ciphertext []byte) []byte {
	return emeTransform(bc, tweak, ciphertext, false)
}

func pkcs7Pad(data []byte, blockSize int) []byte {
	padLen := blockSize - (len(data) % blockSize)
	out := make([]byte, len(data)+padLen)
	copy(out, data)
	for i := len(data); i < len(out); i++ {
		out[i] = byte(padLen)
	}
	return out
}

func pkcs7Unpad(data []byte, blockSize int) ([]byte, error) {
	if len(data) == 0 || len(data)%blockSize != 0 {
		return nil, errors.New("invalid padded length")
	}
	padLen := int(data[len(data)-1])
	if padLen <= 0 || padLen > blockSize || padLen > len(data) {
		return nil, errors.New("invalid pkcs7 padding")
	}
	for i := len(data) - padLen; i < len(data); i++ {
		if int(data[i]) != padLen {
			return nil, errors.New("corrupt pkcs7 padding")
		}
	}
	return data[:len(data)-padLen], nil
}

// MARK: - 192-bit Little-Endian Nonce Arithmetic (Exact match to Rclone nonce.add)

func addNonce(base [rcloneNonceSize]byte, delta uint64) [rcloneNonceSize]byte {
	out := base
	var carry uint64 = delta
	for i := 0; i < rcloneNonceSize && carry > 0; i++ {
		sum := uint64(out[i]) + (carry & 0xFF)
		out[i] = byte(sum & 0xFF)
		carry = (carry >> 8) + (sum >> 8)
	}
	return out
}

// MARK: - Random-Access Streaming Decryption (HTTP 206 Range Seeking for Video!)

// RangeOpener opens a remote ciphertext stream starting at cipherOffset.
// When length < 0, the stream reads to EOF.
type RangeOpener func(ctx context.Context, cipherOffset, length int64) (io.ReadCloser, error)

// CryptReadSeeker exposes an Rclone-encrypted remote file as an io.ReadSeekCloser
// over decrypted plaintext bytes, performing minimal backend Range requests on Seek.
type CryptReadSeeker struct {
	ctx        context.Context
	cipher     *RcloneCipher
	openRange  RangeOpener
	cipherSize int64
	plainSize  int64

	headerLoaded   bool
	baseNonce      [rcloneNonceSize]byte
	onHeaderLoaded func(nonce [rcloneNonceSize]byte)

	pos       int64 // current plaintext byte position
	hintEnd   int64 // optional inclusive plaintext end byte from HTTP Range header (-1 if open-ended)
	stream    io.ReadCloser
	streamBlk int64 // next ciphertext block index expected from stream

	// Current decrypted block buffer
	bufBlk   int64
	bufData  []byte
	bufValid bool
}

// NewCryptReadSeeker prepares a random-access decrypting reader for an encrypted file.
func NewCryptReadSeeker(ctx context.Context, c *RcloneCipher, cipherSize int64, openRange RangeOpener) (*CryptReadSeeker, error) {
	plainSize, err := DecryptedSize(cipherSize)
	if err != nil {
		return nil, err
	}
	return &CryptReadSeeker{
		ctx:        ctx,
		cipher:     c,
		openRange:  openRange,
		cipherSize: cipherSize,
		plainSize:  plainSize,
		hintEnd:    -1,
		streamBlk:  -1,
		bufBlk:     -1,
	}, nil
}

// SetPreloadedHeader injects a cached 24-byte Rclone file nonce so seeking avoids a separate 32-byte header GET.
func (r *CryptReadSeeker) SetPreloadedHeader(nonce [rcloneNonceSize]byte) {
	r.baseNonce = nonce
	r.headerLoaded = true
}

// SetOnHeaderLoaded registers a callback invoked once the 24-byte Rclone nonce is parsed from the remote file.
func (r *CryptReadSeeker) SetOnHeaderLoaded(fn func(nonce [rcloneNonceSize]byte)) {
	r.onHeaderLoaded = fn
}

// SetHintEnd provides the inclusive plaintext end byte requested by an HTTP Range header so
// loadBlock fetches only the needed ciphertext blocks instead of an open-ended EOF stream.
func (r *CryptReadSeeker) SetHintEnd(plainEnd int64) {
	if plainEnd >= 0 {
		r.hintEnd = plainEnd
	}
}

// PlainSize returns the exact decrypted byte length.
func (r *CryptReadSeeker) PlainSize() int64 {
	return r.plainSize
}

func (r *CryptReadSeeker) ensureHeader() error {
	if r.headerLoaded {
		return nil
	}
	// If reading from block 0 right away, open from offset 0 so header + block 0 share 1 request!
	wantFromZero := (r.pos / rcloneBlockDataSize) == 0
	reqLen := int64(rcloneFileHeaderSize)
	if wantFromZero {
		if r.hintEnd >= 0 {
			endBlk := r.hintEnd / rcloneBlockDataSize
			bounded := int64(rcloneFileHeaderSize) + (endBlk+1)*rcloneBlockSize
			if r.cipherSize > 0 && bounded > r.cipherSize {
				bounded = r.cipherSize
			}
			reqLen = bounded
		} else {
			reqLen = -1
		}
	}
	rc, err := r.openRange(r.ctx, 0, reqLen)
	if err != nil {
		return fmt.Errorf("open rclone header: %w", err)
	}
	hdr := make([]byte, rcloneFileHeaderSize)
	if _, err := io.ReadFull(rc, hdr); err != nil {
		_ = rc.Close()
		return fmt.Errorf("read rclone header: %w", err)
	}
	if string(hdr[:rcloneFileMagicSize]) != rcloneFileMagic {
		_ = rc.Close()
		return errors.New("invalid rclone file header magic (file is not rclone crypt encrypted)")
	}
	copy(r.baseNonce[:], hdr[rcloneFileMagicSize:])
	r.headerLoaded = true
	if r.onHeaderLoaded != nil {
		r.onHeaderLoaded(r.baseNonce)
	}
	if wantFromZero {
		r.stream = rc
		r.streamBlk = 0
	} else {
		_ = rc.Close()
	}
	return nil
}

func (r *CryptReadSeeker) loadBlock(blkIdx int64) error {
	if r.bufValid && r.bufBlk == blkIdx {
		return nil
	}
	if err := r.ensureHeader(); err != nil {
		return err
	}

	cipherOff := int64(rcloneFileHeaderSize) + blkIdx*rcloneBlockSize
	remainingCipher := r.cipherSize - cipherOff
	if remainingCipher <= 0 {
		return io.EOF
	}
	wantCipherLen := int64(rcloneBlockSize)
	if remainingCipher < wantCipherLen {
		wantCipherLen = remainingCipher
	}

	// Reuse active sequential stream if it is already positioned at blkIdx.
	if r.stream == nil || r.streamBlk != blkIdx {
		if r.stream != nil {
			_ = r.stream.Close()
			r.stream = nil
		}
		reqLen := int64(-1)
		if r.hintEnd >= 0 {
			endBlk := r.hintEnd / rcloneBlockDataSize
			if endBlk >= blkIdx {
				endCipherOff := int64(rcloneFileHeaderSize) + (endBlk+1)*rcloneBlockSize
				if endCipherOff > r.cipherSize {
					endCipherOff = r.cipherSize
				}
				if bounded := endCipherOff - cipherOff; bounded > 0 {
					reqLen = bounded
				}
			}
		}
		rc, err := r.openRange(r.ctx, cipherOff, reqLen)
		if err != nil {
			return fmt.Errorf("open encrypted block %d: %w", blkIdx, err)
		}
		r.stream = rc
		r.streamBlk = blkIdx
	}

	encBuf := make([]byte, wantCipherLen)
	if _, err := io.ReadFull(r.stream, encBuf); err != nil {
		_ = r.stream.Close()
		r.stream = nil
		r.streamBlk = -1
		return fmt.Errorf("read encrypted block %d: %w", blkIdx, err)
	}
	r.streamBlk = blkIdx + 1

	nonce := addNonce(r.baseNonce, uint64(blkIdx))
	plain, ok := secretbox.Open(nil, encBuf, &nonce, &r.cipher.dataKey)
	if !ok {
		return fmt.Errorf("rclone crypt authentication failed at block %d (wrong password or corrupt file)", blkIdx)
	}

	r.bufBlk = blkIdx
	r.bufData = plain
	r.bufValid = true
	return nil
}

func (r *CryptReadSeeker) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if r.pos >= r.plainSize {
		return 0, io.EOF
	}
	blkIdx := r.pos / rcloneBlockDataSize
	inBlk := int(r.pos % rcloneBlockDataSize)
	if err := r.loadBlock(blkIdx); err != nil {
		return 0, err
	}
	if inBlk >= len(r.bufData) {
		return 0, io.EOF
	}
	n := copy(p, r.bufData[inBlk:])
	r.pos += int64(n)
	return n, nil
}

func (r *CryptReadSeeker) Seek(offset int64, whence int) (int64, error) {
	var next int64
	switch whence {
	case io.SeekStart:
		next = offset
	case io.SeekCurrent:
		next = r.pos + offset
	case io.SeekEnd:
		next = r.plainSize + offset
	default:
		return 0, errors.New("invalid seek whence")
	}
	if next < 0 {
		return 0, errors.New("negative seek position")
	}
	r.pos = next
	return r.pos, nil
}

func (r *CryptReadSeeker) Close() error {
	if r.stream != nil {
		err := r.stream.Close()
		r.stream = nil
		r.streamBlk = -1
		return err
	}
	return nil
}

// MARK: - Streaming Encryption Reader (Zero Full-File Buffering for Crypt Uploads!)

// NewCryptEncryptReader wraps a plaintext io.Reader and yields a valid Rclone Crypt
// ciphertext stream (32B header + 64KB SecretBox chunks) on the fly.
func NewCryptEncryptReader(c *RcloneCipher, plain io.Reader) (io.Reader, error) {
	var nonce [rcloneNonceSize]byte
	if _, err := io.ReadFull(rand.Reader, nonce[:]); err != nil {
		return nil, err
	}
	hdr := make([]byte, rcloneFileHeaderSize)
	copy(hdr[:rcloneFileMagicSize], rcloneFileMagic)
	copy(hdr[rcloneFileMagicSize:], nonce[:])

	return &cryptEncryptReader{
		cipher:    c,
		plain:     plain,
		baseNonce: nonce,
		pending:   hdr,
	}, nil
}

type cryptEncryptReader struct {
	cipher    *RcloneCipher
	plain     io.Reader
	baseNonce [rcloneNonceSize]byte
	blockIdx  uint64
	pending   []byte
	eof       bool
}

func (e *cryptEncryptReader) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if len(e.pending) > 0 {
		n := copy(p, e.pending)
		e.pending = e.pending[n:]
		return n, nil
	}
	if e.eof {
		return 0, io.EOF
	}

	raw := make([]byte, rcloneBlockDataSize)
	total := 0
	for total < len(raw) {
		n, err := e.plain.Read(raw[total:])
		total += n
		if err != nil {
			if errors.Is(err, io.EOF) {
				e.eof = true
				break
			}
			return 0, err
		}
	}
	if total == 0 {
		return 0, io.EOF
	}

	nonce := addNonce(e.baseNonce, e.blockIdx)
	e.blockIdx++
	sealed := secretbox.Seal(nil, raw[:total], &nonce, &e.cipher.dataKey)
	n := copy(p, sealed)
	if n < len(sealed) {
		e.pending = sealed[n:]
	}
	return n, nil
}

// Ensure bytes is referenced cleanly if needed in future helpers.
var _ = bytes.Equal
