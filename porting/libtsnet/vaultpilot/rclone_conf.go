package vaultpilot

import (
	"bufio"
	"fmt"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

// ParseRcloneConf parses an rclone.conf INI snippet and converts supported sections
// (webdav, sftp, smb, ftp, s3, crypt) into VaultPilot SourceConfigs & CryptConfigs.
// Obscured passwords in rclone.conf are automatically revealed cleanly.
func ParseRcloneConf(raw string) RcloneParseResult {
	sections := make(map[string]map[string]string)
	var sectionOrder []string
	var curName string

	scanner := bufio.NewScanner(strings.NewReader(raw))
	scanner.Buffer(make([]byte, 0, 64*1024), 2*1024*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			curName = strings.TrimSpace(line[1 : len(line)-1])
			if curName != "" {
				if _, exists := sections[curName]; !exists {
					sections[curName] = make(map[string]string)
					sectionOrder = append(sectionOrder, curName)
				}
			}
			continue
		}
		if curName == "" {
			continue
		}
		eq := strings.IndexByte(line, '=')
		if eq <= 0 {
			continue
		}
		k := strings.ToLower(strings.TrimSpace(line[:eq]))
		v := strings.TrimSpace(line[eq+1:])
		sections[curName][k] = v
	}

	var result RcloneParseResult
	sourceByName := make(map[string]string) // rclone remote name -> generated source ID

	// Pass 1: base storage remotes
	for _, name := range sectionOrder {
		kv := sections[name]
		typ := strings.ToLower(kv["type"])
		if typ == "crypt" {
			continue
		}

		srcID := "rclone-" + sanitizeRemoteID(name)
		switch typ {
		case "webdav":
			pwd := revealOrPlain(kv["pass"])
			src := SourceConfig{
				ID:        srcID,
				Name:      name,
				Protocol:  ProtoWebDAV,
				Transport: TransportAuto,
				URL:       kv["url"],
				Username:  kv["user"],
				Password:  pwd,
			}
			result.Sources = append(result.Sources, src)
			sourceByName[name] = srcID

		case "sftp":
			port, _ := strconv.Atoi(kv["port"])
			if port <= 0 {
				port = 22
			}
			src := SourceConfig{
				ID:             srcID,
				Name:           name,
				Protocol:       ProtoSFTP,
				Transport:      TransportAuto,
				Host:           kv["host"],
				Port:           port,
				Username:       kv["user"],
				Password:       revealOrPlain(kv["pass"]),
				PrivateKey:     kv["key_pem"],
				PrivateKeyPass: revealOrPlain(kv["key_file_pass"]),
			}
			result.Sources = append(result.Sources, src)
			sourceByName[name] = srcID

		case "smb":
			port, _ := strconv.Atoi(kv["port"])
			if port <= 0 {
				port = 445
			}
			src := SourceConfig{
				ID:        srcID,
				Name:      name,
				Protocol:  ProtoSMB,
				Transport: TransportAuto,
				Host:      kv["host"],
				Port:      port,
				Username:  kv["user"],
				Password:  revealOrPlain(kv["pass"]),
				Domain:    kv["domain"],
				Share:     kv["share"],
			}
			result.Sources = append(result.Sources, src)
			sourceByName[name] = srcID

		case "ftp":
			port, _ := strconv.Atoi(kv["port"])
			if port <= 0 {
				port = 21
			}
			tlsMode := "none"
			if strings.EqualFold(kv["tls"], "true") {
				tlsMode = "implicit"
			} else if strings.EqualFold(kv["explicit_tls"], "true") {
				tlsMode = "explicit"
			}
			src := SourceConfig{
				ID:               srcID,
				Name:             name,
				Protocol:         ProtoFTP,
				Transport:        TransportAuto,
				Host:             kv["host"],
				Port:             port,
				Username:         kv["user"],
				Password:         revealOrPlain(kv["pass"]),
				TLSMode:          tlsMode,
				AllowInsecureTLS: strings.EqualFold(kv["no_check_certificate"], "true"),
			}
			result.Sources = append(result.Sources, src)
			sourceByName[name] = srcID

		case "s3":
			region := kv["region"]
			if region == "" {
				region = "us-east-1"
			}
			endpoint := kv["endpoint"]
			if endpoint != "" && !strings.HasPrefix(endpoint, "http://") && !strings.HasPrefix(endpoint, "https://") {
				endpoint = "https://" + endpoint
			}
			src := SourceConfig{
				ID:             srcID,
				Name:           name,
				Protocol:       ProtoS3,
				Transport:      TransportAuto,
				URL:            endpoint,
				Region:         region,
				Bucket:         kv["bucket"],
				AccessKey:      kv["access_key_id"],
				SecretKey:      kv["secret_access_key"],
				ForcePathStyle: strings.EqualFold(kv["force_path_style"], "true"),
			}
			result.Sources = append(result.Sources, src)
			sourceByName[name] = srcID

		default:
			if typ != "" {
				result.Warnings = append(result.Warnings, fmt.Sprintf("跳过暂不支持的远端 [%s] (type=%s)", name, typ))
			}
		}
	}

	// Pass 2: crypt overlays pointing to base remotes
	for _, name := range sectionOrder {
		kv := sections[name]
		if !strings.EqualFold(kv["type"], "crypt") {
			continue
		}
		remoteSpec := kv["remote"]
		colon := strings.IndexByte(remoteSpec, ':')
		var targetRemote, subPath string
		if colon > 0 {
			targetRemote = strings.TrimSpace(remoteSpec[:colon])
			subPath = strings.TrimSpace(remoteSpec[colon+1:])
		} else {
			subPath = strings.TrimSpace(remoteSpec)
		}

		sourceID := sourceByName[targetRemote]
		if sourceID == "" && targetRemote != "" {
			result.Warnings = append(result.Warnings, fmt.Sprintf("加密视图 [%s] 引用的底层远端 [%s] 未在配置中定义，导入后可手动绑定", name, targetRemote))
		}

		// For S3 remotes, rclone crypt `remote = my_s3:bucket/folder` carries bucket as first segment.
		if sourceID != "" && subPath != "" {
			for idx := range result.Sources {
				if result.Sources[idx].ID == sourceID && result.Sources[idx].Protocol == ProtoS3 {
					trimmed := strings.TrimPrefix(subPath, "/")
					parts := strings.SplitN(trimmed, "/", 2)
					if result.Sources[idx].Bucket == "" {
						result.Sources[idx].Bucket = parts[0]
					}
					if parts[0] == result.Sources[idx].Bucket {
						if len(parts) == 2 {
							subPath = "/" + parts[1]
						} else {
							subPath = "/"
						}
					}
					break
				}
			}
		}
		if subPath != "" && !strings.HasPrefix(subPath, "/") {
			subPath = "/" + subPath
		}

		dirEnc := true
		if rawDirEnc, ok := kv["directory_name_encryption"]; ok && strings.EqualFold(rawDirEnc, "false") {
			dirEnc = false
		}
		fnEnc := strings.ToLower(kv["filename_encryption"])
		if fnEnc == "" {
			fnEnc = "standard"
		}
		fnEncoding := strings.ToLower(kv["filename_encoding"])
		if fnEncoding == "" {
			fnEncoding = "base32"
		}

		cryptCfg := CryptConfig{
			ID:                      "rclone-crypt-" + sanitizeRemoteID(name),
			Name:                    name,
			SourceID:                sourceID,
			BasePath:                subPath,
			Password:                revealOrPlain(kv["password"]),
			Salt:                    revealOrPlain(kv["password2"]),
			FilenameEncryption:      fnEnc,
			DirectoryNameEncryption: &dirEnc,
			FilenameEncoding:        fnEncoding,
			Suffix:                  strings.TrimSpace(kv["suffix"]),
		}
		result.Crypts = append(result.Crypts, cryptCfg)
	}

	if scanErr := scanner.Err(); scanErr != nil {
		result.Warnings = append(result.Warnings, fmt.Sprintf("解析 rclone.conf 时遇到异常行: %v", scanErr))
	}

	return result
}

func revealOrPlain(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	if rev, err := RevealPassword(trimmed); err == nil && isLikelyPlaintextPassword(rev) {
		return rev
	}
	return trimmed
}

func isLikelyPlaintextPassword(s string) bool {
	if s == "" || !utf8.ValidString(s) {
		return false
	}
	for _, r := range s {
		if r == 0 || (unicode.IsControl(r) && r != '\t') {
			return false
		}
	}
	return true
}

func sanitizeRemoteID(name string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(name)) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	if b.Len() == 0 {
		return "remote"
	}
	return b.String()
}
