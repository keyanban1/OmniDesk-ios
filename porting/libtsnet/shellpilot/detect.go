package shellpilot

import (
	"context"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

// OSInfo identifies the remote server's OS / hardware / cloud vendor for host list branding.
type OSInfo struct {
	VendorID    string `json:"vendorId"`
	DisplayName string `json:"displayName"`
}

const detectOSProbeCmd = `sh -c 'uname -s 2>/dev/null; echo "---OS---"; cat /etc/os-release 2>/dev/null || cat /etc/openwrt_release 2>/dev/null || cat /etc/redhat-release 2>/dev/null || sw_vers 2>/dev/null; echo "---EXTRA---"; [ -d /etc/pve ] && echo "PROXMOX"; [ -f /etc/synoinfo.conf ] && echo "SYNOLOGY"; [ -f /etc/unraid-version ] && echo "UNRAID"; [ -f /etc/truenas-version ] || [ -f /etc/version ] && grep -qi truenas /etc/version 2>/dev/null && echo "TRUENAS"; [ -f /etc/trim_version ] && echo "FNOS"; [ -d /etc/config/qnap ] || [ -f /etc/config/uLinux.conf ] && echo "QNAP"; cat /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name /proc/device-tree/model 2>/dev/null | head -c 256' 2>/dev/null || uname -a 2>/dev/null || ver 2>/dev/null`

// detectHostOS opens a lightweight short-lived exec session on an already-connected
// ssh.Client to inspect /etc/os-release, platform markers, and DMI vendor strings.
func detectHostOS(ctx context.Context, client *ssh.Client) OSInfo {
	if client == nil {
		return OSInfo{}
	}
	sess, err := client.NewSession()
	if err != nil {
		return OSInfo{}
	}
	defer sess.Close()

	type probeRes struct {
		out []byte
		err error
	}
	ch := make(chan probeRes, 1)
	go func() {
		out, runErr := sess.CombinedOutput(detectOSProbeCmd)
		ch <- probeRes{out: out, err: runErr}
	}()

	probeCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()

	select {
	case res := <-ch:
		return parseOSProbeOutput(string(res.out))
	case <-probeCtx.Done():
		_ = sess.Close()
		return OSInfo{}
	}
}

func parseOSProbeOutput(raw string) OSInfo {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return OSInfo{}
	}

	lower := strings.ToLower(trimmed)

	// Extract /etc/os-release key-value pairs if present.
	osKV := map[string]string{}
	for _, line := range strings.Split(trimmed, "\n") {
		line = strings.TrimSpace(line)
		if eq := strings.IndexByte(line, '='); eq > 0 {
			k := strings.ToUpper(strings.TrimSpace(line[:eq]))
			v := strings.Trim(strings.TrimSpace(line[eq+1:]), `"'`)
			osKV[k] = v
		}
	}

	pretty := strings.TrimSpace(osKV["PRETTY_NAME"])
	if pretty == "" {
		name := strings.TrimSpace(osKV["NAME"])
		ver := strings.TrimSpace(osKV["VERSION_ID"])
		if name != "" && ver != "" {
			pretty = name + " " + ver
		} else {
			pretty = name
		}
	}
	osID := strings.ToLower(strings.TrimSpace(osKV["ID"]))
	idLike := strings.ToLower(strings.TrimSpace(osKV["ID_LIKE"]))

	// 1. Specialized appliances / hypervisors / NAS / routers (highest visual specificity).
	switch {
	case strings.Contains(trimmed, "PROXMOX") || strings.Contains(lower, "proxmox"):
		return OSInfo{VendorID: "proxmox", DisplayName: "Proxmox VE"}
	case strings.Contains(trimmed, "SYNOLOGY") || strings.Contains(lower, "synology"):
		return OSInfo{VendorID: "synology", DisplayName: "Synology DSM"}
	case strings.Contains(trimmed, "FNOS") || strings.Contains(lower, "fnos") || strings.Contains(lower, "trim") && strings.Contains(lower, "fn"):
		return OSInfo{VendorID: "fnos", DisplayName: "飞牛 fnOS"}
	case strings.Contains(trimmed, "UNRAID") || strings.Contains(lower, "unraid"):
		return OSInfo{VendorID: "unraid", DisplayName: "Unraid"}
	case strings.Contains(trimmed, "TRUENAS") || strings.Contains(lower, "truenas"):
		return OSInfo{VendorID: "truenas", DisplayName: "TrueNAS"}
	case strings.Contains(trimmed, "QNAP") || strings.Contains(lower, "qnap"):
		return OSInfo{VendorID: "qnap", DisplayName: "QNAP QTS"}
	case strings.Contains(lower, "istoreos") || osID == "openwrt" || strings.Contains(lower, "openwrt") || strings.Contains(lower, "immortalwrt"):
		if strings.Contains(lower, "istoreos") {
			return OSInfo{VendorID: "openwrt", DisplayName: "iStoreOS"}
		}
		if pretty != "" {
			return OSInfo{VendorID: "openwrt", DisplayName: pretty}
		}
		return OSInfo{VendorID: "openwrt", DisplayName: "OpenWrt"}
	case strings.Contains(lower, "raspberry pi") || osID == "raspbian":
		return OSInfo{VendorID: "raspberrypi", DisplayName: fallbackStr(pretty, "Raspberry Pi OS")}
	case strings.Contains(lower, "armbian") || osID == "armbian":
		return OSInfo{VendorID: "armbian", DisplayName: fallbackStr(pretty, "Armbian")}
	case strings.Contains(lower, "darwin") || strings.Contains(lower, "macos") || strings.Contains(lower, "mac os x"):
		return OSInfo{VendorID: "macos", DisplayName: "macOS"}
	case strings.Contains(lower, "microsoft windows") || strings.Contains(lower, "cygwin") || strings.Contains(lower, "mingw"):
		return OSInfo{VendorID: "windows", DisplayName: "Windows"}
	case strings.Contains(lower, "freebsd") || osID == "freebsd":
		return OSInfo{VendorID: "freebsd", DisplayName: fallbackStr(pretty, "FreeBSD")}
	}

	// 2. Major Linux distributions via /etc/os-release ID / PRETTY_NAME.
	switch {
	case osID == "ubuntu" || strings.Contains(lower, "ubuntu"):
		return OSInfo{VendorID: "ubuntu", DisplayName: fallbackStr(pretty, "Ubuntu")}
	case osID == "kali" || strings.Contains(lower, "kali"):
		return OSInfo{VendorID: "kali", DisplayName: fallbackStr(pretty, "Kali Linux")}
	case osID == "debian":
		return OSInfo{VendorID: "debian", DisplayName: fallbackStr(pretty, "Debian")}
	case osID == "rocky" || strings.Contains(lower, "rocky linux"):
		return OSInfo{VendorID: "rocky", DisplayName: fallbackStr(pretty, "Rocky Linux")}
	case osID == "almalinux" || strings.Contains(lower, "almalinux"):
		return OSInfo{VendorID: "alma", DisplayName: fallbackStr(pretty, "AlmaLinux")}
	case osID == "centos" || strings.Contains(lower, "centos"):
		return OSInfo{VendorID: "centos", DisplayName: fallbackStr(pretty, "CentOS")}
	case osID == "rhel" || strings.Contains(lower, "red hat enterprise"):
		return OSInfo{VendorID: "rhel", DisplayName: fallbackStr(pretty, "Red Hat")}
	case osID == "fedora" || strings.Contains(lower, "fedora"):
		return OSInfo{VendorID: "fedora", DisplayName: fallbackStr(pretty, "Fedora")}
	case osID == "alpine" || strings.Contains(lower, "alpine"):
		return OSInfo{VendorID: "alpine", DisplayName: fallbackStr(pretty, "Alpine Linux")}
	case osID == "arch" || osID == "manjaro" || strings.Contains(lower, "arch linux"):
		return OSInfo{VendorID: "arch", DisplayName: fallbackStr(pretty, "Arch Linux")}
	case strings.HasPrefix(osID, "opensuse") || osID == "sles" || strings.Contains(lower, "suse"):
		return OSInfo{VendorID: "opensuse", DisplayName: fallbackStr(pretty, "openSUSE")}
	case osID == "openeuler" || strings.Contains(lower, "openeuler"):
		return OSInfo{VendorID: "openeuler", DisplayName: fallbackStr(pretty, "openEuler")}
	case osID == "alinux" || strings.Contains(lower, "alibaba cloud linux"):
		return OSInfo{VendorID: "aliyun", DisplayName: fallbackStr(pretty, "Alibaba Cloud Linux")}
	case osID == "tencentos" || strings.Contains(lower, "tencentos"):
		return OSInfo{VendorID: "tencent", DisplayName: fallbackStr(pretty, "TencentOS")}
	case osID == "amzn" || strings.Contains(lower, "amazon linux"):
		return OSInfo{VendorID: "aws", DisplayName: fallbackStr(pretty, "Amazon Linux")}
	case osID == "nixos" || strings.Contains(lower, "nixos"):
		return OSInfo{VendorID: "nixos", DisplayName: fallbackStr(pretty, "NixOS")}
	case osID == "deepin" || strings.Contains(lower, "deepin"):
		return OSInfo{VendorID: "deepin", DisplayName: fallbackStr(pretty, "deepin")}
	case strings.Contains(idLike, "debian"):
		return OSInfo{VendorID: "debian", DisplayName: fallbackStr(pretty, "Debian Linux")}
	case strings.Contains(idLike, "rhel") || strings.Contains(idLike, "fedora"):
		return OSInfo{VendorID: "rhel", DisplayName: fallbackStr(pretty, "Enterprise Linux")}
	}

	// 3. Cloud / hardware vendor DMI fallback when OS distro wasn't recognized.
	switch {
	case strings.Contains(lower, "alibaba"):
		return OSInfo{VendorID: "aliyun", DisplayName: fallbackStr(pretty, "阿里云")}
	case strings.Contains(lower, "tencent"):
		return OSInfo{VendorID: "tencent", DisplayName: fallbackStr(pretty, "腾讯云")}
	case strings.Contains(lower, "huawei"):
		return OSInfo{VendorID: "huawei", DisplayName: fallbackStr(pretty, "华为云")}
	case strings.Contains(lower, "amazon ec2") || strings.Contains(lower, "aws"):
		return OSInfo{VendorID: "aws", DisplayName: fallbackStr(pretty, "AWS")}
	case strings.Contains(lower, "linux"):
		return OSInfo{VendorID: "linux", DisplayName: fallbackStr(pretty, "Linux")}
	}

	return OSInfo{VendorID: "linux", DisplayName: fallbackStr(pretty, "Server")}
}

func fallbackStr(primary, fallback string) string {
	if strings.TrimSpace(primary) != "" {
		return strings.TrimSpace(primary)
	}
	return fallback
}
