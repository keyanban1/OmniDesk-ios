//
//  SessionManager.swift
//  Scrcpy Remote
//
//  Created by Ethan on 12/14/24.
//

import KeychainSwift
import Foundation
import Security

// VNC压缩等级枚举
enum VNCCompressionLevel: String, Codable, CaseIterable {
    case none = "none"
    case standard = "standard"
    case maximum = "maximum"
    
    var displayName: String {
        switch self {
        case .none:
            return NSLocalizedString("VNC Compression None", comment: "VNC compression level option")
        case .standard:
            return NSLocalizedString("VNC Compression Standard", comment: "VNC compression level option")
        case .maximum:
            return NSLocalizedString("VNC Compression Maximum", comment: "VNC compression level option")
        }
    }
    
    var compressionValue: Int {
        switch self {
        case .none:
            return 0
        case .standard:
            return 6
        case .maximum:
            return 9
        }
    }
}

// VNC质量等级枚举
enum VNCQualityLevel: String, Codable, CaseIterable {
    case lowest = "lowest"      // rfbEncodingQualityLevel0
    case low = "low"           // rfbEncodingQualityLevel2
    case standard = "standard"  // rfbEncodingQualityLevel5
    case high = "high"         // rfbEncodingQualityLevel7
    case highest = "highest"    // rfbEncodingQualityLevel9
    
    var displayName: String {
        switch self {
        case .lowest:
            return NSLocalizedString("VNC Quality Lowest", comment: "VNC quality level option")
        case .low:
            return NSLocalizedString("VNC Quality Low", comment: "VNC quality level option")
        case .standard:
            return NSLocalizedString("VNC Quality Standard", comment: "VNC quality level option")
        case .high:
            return NSLocalizedString("VNC Quality High", comment: "VNC quality level option")
        case .highest:
            return NSLocalizedString("VNC Quality Highest", comment: "VNC quality level option")
        }
    }
    
    var qualityValue: Int {
        switch self {
        case .lowest:
            return 0
        case .low:
            return 2
        case .standard:
            return 5
        case .high:
            return 7
        case .highest:
            return 9
        }
    }
}

// VNC Session Model can be saved to AppStorage
struct VNCSessionOptions: Codable, Identifiable {
    var id = UUID()
    var vncUser: String = ""
    var vncPassword: String = ""
    var compressionLevel: VNCCompressionLevel = .standard
    var qualityLevel: VNCQualityLevel = .standard

    // VNC Audio Streaming Options
    var enableAudio: Bool = false
    var audioPort: String = ""  // Empty means default 4901
    var audioBufferMs: Int = 100  // Audio buffer time in milliseconds

    init() { }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.vncUser = try container.decodeIfPresent(String.self, forKey: .vncUser) ?? ""
        self.vncPassword = try container.decodeIfPresent(String.self, forKey: .vncPassword) ?? ""
        self.compressionLevel = try container.decodeIfPresent(VNCCompressionLevel.self, forKey: .compressionLevel) ?? .standard
        self.qualityLevel = try container.decodeIfPresent(VNCQualityLevel.self, forKey: .qualityLevel) ?? .standard
        self.enableAudio = try container.decodeIfPresent(Bool.self, forKey: .enableAudio) ?? false
        self.audioPort = try container.decodeIfPresent(String.self, forKey: .audioPort) ?? ""
        self.audioBufferMs = try container.decodeIfPresent(Int.self, forKey: .audioBufferMs) ?? 100
    }
}

// Video Codec Enum for ADB Session
enum ADBVideoCodec: String, Codable, CaseIterable {
    case h264 = "h264"
    case h265 = "h265"
}

// Audio Codec Enum for ADB Session
enum ADBAudioCodec: String, Codable, CaseIterable {
    case opus = "opus"
    case aac = "aac"
    case flac = "flac"
    case raw = "raw"
}

// ADB Session Model can be saved to AppStorage
struct ADBSessionOptions: Codable, Identifiable {
    var id = UUID()
    var maxScreenSize: String = ""
    var bitRate: String = ""
    var videoCodec: ADBVideoCodec = .h264
    var videoEncoder: String = ""
    var audioCodec: ADBAudioCodec = .opus
    var audioEncoder: String = ""
    var maxFPS: String = "60"
    var enableAudio: Bool = false
    var enableClipboardSync: Bool = true
    var volumeScale: Double = 1.0
    
    // 新虚拟显示器选项
    var startNewDisplay: Bool = false
    var displayWidth: String = ""
    var displayHeight: String = ""
    var displayDPI: String = "240"

    // Existing display selection (foldable / external secondary screens).
    // Empty = default (display 0). Mapped to scrcpy's --display-id, which
    // determines BOTH the captured video stream and the display that touch
    // events are injected into.
    var displayId: String = ""
    
    // 连接后关闭远程屏幕选项
    var turnScreenOff: Bool = true
    
    // 保持远程设备唤醒选项
    var stayAwake: Bool = false
    
    // 断开连接后关闭远程屏幕选项
    var powerOffOnClose: Bool = false

    // 断开连接后不清理选项（保持屏幕状态）
    var noCleanup: Bool = false

    // 强制 ADB 转发连接选项
    var forceAdbForward: Bool = false
    
    // 自定义标志字典，用于支持额外的 scrcpy 参数
    var customFlags: [String: String] = [:]
    
    // 硬件解码选项，默认启用
    var enableHardwareDecoding: Bool = true

    // 跟随远程设备方向变化选项，默认禁用
    var followRemoteOrientation: Bool = false

    init() { }
    
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        // Decode with default values for backward compatibility
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.maxScreenSize = try container.decodeIfPresent(String.self, forKey: .maxScreenSize) ?? ""
        self.bitRate = try container.decodeIfPresent(String.self, forKey: .bitRate) ?? ""
        self.videoEncoder = try container.decodeIfPresent(String.self, forKey: .videoEncoder) ?? ""
        self.audioCodec = try container.decodeIfPresent(ADBAudioCodec.self, forKey: .audioCodec) ?? .opus
        self.audioEncoder = try container.decodeIfPresent(String.self, forKey: .audioEncoder) ?? ""
        self.maxFPS = try container.decodeIfPresent(String.self, forKey: .maxFPS) ?? "60"
        self.enableAudio = try container.decodeIfPresent(Bool.self, forKey: .enableAudio) ?? false
        self.videoCodec = try container.decodeIfPresent(ADBVideoCodec.self, forKey: .videoCodec) ?? .h264
        self.enableClipboardSync = try container.decodeIfPresent(Bool.self, forKey: .enableClipboardSync) ?? true
        self.volumeScale = try container.decodeIfPresent(Double.self, forKey: .volumeScale) ?? 1.0
        
        // 解码新虚拟显示器选项
        self.startNewDisplay = try container.decodeIfPresent(Bool.self, forKey: .startNewDisplay) ?? false
        self.displayWidth = try container.decodeIfPresent(String.self, forKey: .displayWidth) ?? ""
        self.displayHeight = try container.decodeIfPresent(String.self, forKey: .displayHeight) ?? ""
        self.displayDPI = try container.decodeIfPresent(String.self, forKey: .displayDPI) ?? "240"

        // 解码已存在显示器 ID 选项（折叠屏/副屏），默认为空（主屏 0）
        self.displayId = try container.decodeIfPresent(String.self, forKey: .displayId) ?? ""
        
        // 解码连接后关闭远程屏幕选项，默认为 true
        self.turnScreenOff = try container.decodeIfPresent(Bool.self, forKey: .turnScreenOff) ?? true
        
        // 解码保持远程设备唤醒选项，默认为 false
        self.stayAwake = try container.decodeIfPresent(Bool.self, forKey: .stayAwake) ?? false
        
        // 解码断开连接后关闭远程屏幕选项，默认与属性声明一致为 false
        self.powerOffOnClose = try container.decodeIfPresent(Bool.self, forKey: .powerOffOnClose) ?? false

        // 解码断开连接后不清理选项，默认为 false
        self.noCleanup = try container.decodeIfPresent(Bool.self, forKey: .noCleanup) ?? false

        // 解码强制 ADB 转发连接选项，默认为 false
        self.forceAdbForward = try container.decodeIfPresent(Bool.self, forKey: .forceAdbForward) ?? false
        
        // 解码自定义标志，默认为空字典
        self.customFlags = try container.decodeIfPresent([String: String].self, forKey: .customFlags) ?? [:]
        
        // 解码硬件解码选项，默认为 true
        self.enableHardwareDecoding = try container.decodeIfPresent(Bool.self, forKey: .enableHardwareDecoding) ?? true

        // 解码跟随远程设备方向变化选项，默认为 false
        self.followRemoteOrientation = try container.decodeIfPresent(Bool.self, forKey: .followRemoteOrientation) ?? false
    }
}

// RDP 分辨率模式
enum RDPResolutionMode: String, Codable, CaseIterable {
    case autoFit = "autoFit"
    case hd720 = "hd720"
    case fhd1080 = "fhd1080"
    case qhd1440 = "qhd1440"
    case custom = "custom"

    var displayName: String {
        switch self {
        case .autoFit:
            return NSLocalizedString("Auto Fit Screen (Dynamic)", comment: "RDP resolution mode")
        case .hd720:
            return "1280 × 720 (HD)"
        case .fhd1080:
            return "1920 × 1080 (Full HD)"
        case .qhd1440:
            return "2560 × 1440 (2K QHD)"
        case .custom:
            return NSLocalizedString("Custom Resolution", comment: "RDP resolution mode")
        }
    }
}

// RDP Session Model can be saved to AppStorage / Keychain
struct RDPSessionOptions: Codable, Identifiable {
    var id = UUID()
    var username: String = ""
    var password: String = ""
    var domain: String = ""
    var resolutionMode: RDPResolutionMode = .autoFit
    var customWidth: String = "1920"
    var customHeight: String = "1080"
    var scaleFactor: Int = 150
    var enableAudio: Bool = true
    var enableH264: Bool = true
    var enableClipboardSync: Bool = true
    var verifyCertificate: Bool = false

    init() { }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        self.password = try container.decodeIfPresent(String.self, forKey: .password) ?? ""
        self.domain = try container.decodeIfPresent(String.self, forKey: .domain) ?? ""
        self.resolutionMode = try container.decodeIfPresent(RDPResolutionMode.self, forKey: .resolutionMode) ?? .autoFit
        self.customWidth = try container.decodeIfPresent(String.self, forKey: .customWidth) ?? "1920"
        self.customHeight = try container.decodeIfPresent(String.self, forKey: .customHeight) ?? "1080"
        self.scaleFactor = try container.decodeIfPresent(Int.self, forKey: .scaleFactor) ?? 150
        self.enableAudio = try container.decodeIfPresent(Bool.self, forKey: .enableAudio) ?? true
        self.enableH264 = try container.decodeIfPresent(Bool.self, forKey: .enableH264) ?? true
        self.enableClipboardSync = try container.decodeIfPresent(Bool.self, forKey: .enableClipboardSync) ?? true
        self.verifyCertificate = try container.decodeIfPresent(Bool.self, forKey: .verifyCertificate) ?? false
    }
}

// SSH authentication method
enum SSHAuthMethod: String, Codable, CaseIterable {
    case password = "password"
    case privateKey = "privateKey"

    var displayName: String {
        switch self {
        case .password:
            return NSLocalizedString("Password", comment: "SSH password authentication")
        case .privateKey:
            return NSLocalizedString("Private Key", comment: "SSH private key authentication")
        }
    }
}

// SSH Session Options (non-secret metadata; passwords & private keys live in SSHKeyStore Keychain)
struct SSHSessionOptions: Codable, Identifiable {
    var id = UUID()
    var username: String = "root"
    var authMethod: SSHAuthMethod = .password
    var startupCommand: String = ""
    var themeId: String = "dark"
    var fontSize: Double = 14.0

    init() { }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.username = try container.decodeIfPresent(String.self, forKey: .username) ?? "root"
        self.authMethod = try container.decodeIfPresent(SSHAuthMethod.self, forKey: .authMethod) ?? .password
        self.startupCommand = try container.decodeIfPresent(String.self, forKey: .startupCommand) ?? ""
        self.themeId = try container.decodeIfPresent(String.self, forKey: .themeId) ?? "dark"
        self.fontSize = try container.decodeIfPresent(Double.self, forKey: .fontSize) ?? 14.0
    }
}

// Web Session Options (intranet PC web browser via Tailscale SOCKS5 proxy or WLAN direct)
struct WebSessionOptions: Codable, Identifiable {
    var id = UUID()
    var urlString: String = ""
    var desktopMode: Bool = true
    var allowSelfSignedCert: Bool = true
    var defaultZoom: Double = 1.0

    init() { }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.urlString = try container.decodeIfPresent(String.self, forKey: .urlString) ?? ""
        self.desktopMode = try container.decodeIfPresent(Bool.self, forKey: .desktopMode) ?? true
        self.allowSelfSignedCert = try container.decodeIfPresent(Bool.self, forKey: .allowSelfSignedCert) ?? true
        self.defaultZoom = try container.decodeIfPresent(Double.self, forKey: .defaultZoom) ?? 1.0
    }
}

// Enum for device types
enum SessionDeviceType: String, Codable, CaseIterable {
    case vnc = "vnc"
    case adb = "adb"
    case rdp = "rdp"
    case ssh = "ssh"
    case web = "web"

    // Objective-C compatible integer representation
    var intValue: Int {
        switch self {
        case .vnc: return 0
        case .adb: return 1
        case .rdp: return 2
        case .ssh: return 3
        case .web: return 4
        }
    }

    // Create from integer value (for Objective-C bridge)
    init?(intValue: Int) {
        switch intValue {
        case 0: self = .vnc
        case 1: self = .adb
        case 2: self = .rdp
        case 3: self = .ssh
        case 4: self = .web
        default: return nil
        }
    }
}

// A ScrcpySession Model can be saved to AppStorage
@objc class ScrcpySessionModel: NSObject, Codable, Identifiable {
    @objc var id = UUID()
    @objc var deviceId = UUID()
    @objc var host: String
    @objc var port: String
    @objc var sessionName: String = ""
    @objc var useTailscale: Bool = false
    
    var hostReal: String {
        get {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("web://") {
                let normalized = lower.hasPrefix("web://")
                    ? "http://" + trimmed.dropFirst(6)
                    : trimmed
                if let comps = URLComponents(string: normalized), let parsedHost = comps.host, !parsedHost.isEmpty {
                    return parsedHost
                }
            }
            // Strip ssh://, rdp://, vnc://, adb://, and web://
            return trimmed
                .replacingOccurrences(of: "ssh://", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "rdp://", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "vnc://", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "adb://", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "web://", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "https://", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "http://", with: "", options: .caseInsensitive)
        }
    }

    /// Normalized starting URL for `.web` sessions (prefers `webOptions.urlString`, falls back to `host` + `port`).
    var webTargetURL: URL? {
        let candidate = webOptions.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidate.isEmpty {
            if let url = Self.normalizedWebURL(from: candidate) {
                return url
            }
        }
        let rawHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawHost.isEmpty else { return nil }
        let lower = rawHost.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return URL(string: rawHost)
        }
        let cleanHost = hostReal
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = (trimmedPort == "443" || trimmedPort == "8443" || trimmedPort == "8006") ? "https" : "http"
        if !trimmedPort.isEmpty && !(scheme == "http" && trimmedPort == "80") && !(scheme == "https" && trimmedPort == "443") {
            return URL(string: "\(scheme)://\(cleanHost):\(trimmedPort)")
        }
        return URL(string: "\(scheme)://\(cleanHost)")
    }

    static func normalizedWebURL(from rawInput: String) -> URL? {
        var trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("web://") {
            trimmed = "http://" + trimmed.dropFirst(6)
        } else if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") {
            trimmed = "http://" + trimmed
        }
        return URL(string: trimmed)
    }

    // Objective-C compatible accessor for hostReal
    @objc var hostRealValue: String {
        return hostReal
    }

    var deviceType: SessionDeviceType {
        get {
            let lowerHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            // If host has explicit scheme prefix, use it
            if lowerHost.hasPrefix("http://") || lowerHost.hasPrefix("https://") || lowerHost.hasPrefix("web://") {
                return .web
            }
            if lowerHost.hasPrefix("ssh://") {
                return .ssh
            }
            if lowerHost.hasPrefix("rdp://") {
                return .rdp
            }
            if lowerHost.hasPrefix("vnc://") {
                return .vnc
            }
            if lowerHost.hasPrefix("adb://") {
                return .adb
            }

            // Auto-detect based on port number
            if let portNumber = Int(port) {
                if portNumber == 80 || portNumber == 443 {
                    return .web
                }
                // Standard SSH port
                if portNumber == 22 {
                    return .ssh
                }
                // Standard Windows RDP port
                if portNumber == 3389 {
                    return .rdp
                }
                // VNC ports: < 5555, 590x (5900-5909), 1590x (15900-15909), or 2590x (25900-25909)
                if portNumber < 5555 ||
                   (portNumber >= 5900 && portNumber <= 5909) ||
                   (portNumber >= 15900 && portNumber <= 15909) ||
                   (portNumber >= 25900 && portNumber <= 25909) {
                    return .vnc
                }
                // All other ports default to ADB
                return .adb
            }

            // Default fallback to ADB (scrcpy) if port is empty or not a valid number
            return .adb
        }
    }

    // Objective-C compatible accessor for device type
    @objc var deviceTypeIntValue: Int {
        return deviceType.intValue
    }

    var vncOptions: VNCSessionOptions = VNCSessionOptions()
    var adbOptions: ADBSessionOptions = ADBSessionOptions()
    var rdpOptions: RDPSessionOptions = RDPSessionOptions()
    var sshOptions: SSHSessionOptions = SSHSessionOptions()
    var webOptions: WebSessionOptions = WebSessionOptions()
    
    override init() {
        host = ""
        port = ""
        sessionName = ""
        useTailscale = false
        vncOptions = VNCSessionOptions()
        adbOptions = ADBSessionOptions()
        rdpOptions = RDPSessionOptions()
        sshOptions = SSHSessionOptions()
        webOptions = WebSessionOptions()
        super.init()
    }
    
    init(host: String, port: String) {
        self.host = host
        self.port = port
        self.sessionName = ""
        self.useTailscale = false
        self.vncOptions = VNCSessionOptions()
        self.adbOptions = ADBSessionOptions()
        self.rdpOptions = RDPSessionOptions()
        self.sshOptions = SSHSessionOptions()
        self.webOptions = WebSessionOptions()
        super.init()
    }
    
    init(host: String, port: String, sessionName: String = "") {
        self.host = host
        self.port = port
        self.sessionName = sessionName
        self.useTailscale = false
        self.vncOptions = VNCSessionOptions()
        self.adbOptions = ADBSessionOptions()
        self.rdpOptions = RDPSessionOptions()
        self.sshOptions = SSHSessionOptions()
        self.webOptions = WebSessionOptions()
        super.init()
    }
    
    // Custom decoder for backward compatibility
    required init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        // Decode required fields
        self.id = try container.decode(UUID.self, forKey: .id)
        self.host = try container.decode(String.self, forKey: .host)
        self.port = try container.decode(String.self, forKey: .port)
        
        // Decode optional fields with default values for backward compatibility
        // For backward compatibility: if deviceId is not present, use the existing id as deviceId
        self.deviceId = try container.decodeIfPresent(UUID.self, forKey: .deviceId) ?? self.id
        self.sessionName = try container.decodeIfPresent(String.self, forKey: .sessionName) ?? ""
        self.useTailscale = try container.decodeIfPresent(Bool.self, forKey: .useTailscale) ?? false
        
        // Decode nested objects with error handling
        do {
            self.vncOptions = try container.decode(VNCSessionOptions.self, forKey: .vncOptions)
        } catch {
            self.vncOptions = VNCSessionOptions()
        }
        
        do {
            self.adbOptions = try container.decode(ADBSessionOptions.self, forKey: .adbOptions)
        } catch {
            self.adbOptions = ADBSessionOptions()
        }

        do {
            self.rdpOptions = try container.decodeIfPresent(RDPSessionOptions.self, forKey: .rdpOptions) ?? RDPSessionOptions()
        } catch {
            self.rdpOptions = RDPSessionOptions()
        }

        do {
            self.sshOptions = try container.decodeIfPresent(SSHSessionOptions.self, forKey: .sshOptions) ?? SSHSessionOptions()
        } catch {
            self.sshOptions = SSHSessionOptions()
        }

        do {
            self.webOptions = try container.decodeIfPresent(WebSessionOptions.self, forKey: .webOptions) ?? WebSessionOptions()
        } catch {
            self.webOptions = WebSessionOptions()
        }
        
        super.init()
    }
    
    func toDict() -> [String: Any] {
        do {
            let jsonData = try JSONEncoder().encode(self)
            guard var dictionary = try JSONSerialization.jsonObject(with: jsonData, options: .allowFragments) as? [String: Any] else {
                return [:]
            }
            dictionary["hostReal"] = hostReal
            dictionary["deviceType"] = deviceType.rawValue
            dictionary["deviceId"] = deviceId.uuidString
            return dictionary
        } catch {
            print("Error encoding or serializing: \(error)")
            return [:]
        }
    }
}

class SessionManager {
    static let shared = SessionManager()
    private let keychain = KeychainSwift()
    private let cacheLock = NSLock()
    private var cachedSessions: [ScrcpySessionModel]? = nil

    private let sessionKey = "scrcpy.sessions"

    private init() {
        keychain.synchronizable = true
    }

    func invalidateCache() {
        cacheLock.lock()
        cachedSessions = nil
        cacheLock.unlock()
    }

    private enum LoadResult {
        case loaded([ScrcpySessionModel])
        case empty
        case failed(Error)
    }

    private func loadSessionsResult(bypassCache: Bool = false) -> LoadResult {
        if !bypassCache {
            cacheLock.lock()
            let hit = cachedSessions
            cacheLock.unlock()
            if let hit {
                return hit.isEmpty ? .empty : .loaded(hit)
            }
        }
        guard let data = keychain.getData(sessionKey) else {
            if keychain.lastResultCode != errSecSuccess && keychain.lastResultCode != errSecItemNotFound {
                let err = NSError(domain: NSOSStatusErrorDomain, code: Int(keychain.lastResultCode))
                print("❌ [SessionManager] Keychain read error: OSStatus \(keychain.lastResultCode)")
                return .failed(err)
            }
            cacheLock.lock()
            cachedSessions = []
            cacheLock.unlock()
            return .empty
        }
        do {
            let sessions = try JSONDecoder().decode([ScrcpySessionModel].self, from: data)
            cacheLock.lock()
            cachedSessions = sessions
            cacheLock.unlock()
            return .loaded(sessions)
        } catch {
            print("❌ [SessionManager] Failed to decode sessions: \(error)")
            return .failed(error)
        }
    }

    private func persistSessions(_ sessions: [ScrcpySessionModel]) {
        do {
            let data = try JSONEncoder().encode(sessions)
            keychain.set(data, forKey: sessionKey)
            cacheLock.lock()
            cachedSessions = sessions
            cacheLock.unlock()
        } catch {
            print("❌ [SessionManager] Failed to encode sessions: \(error)")
        }
    }

    func saveSession(_ session: ScrcpySessionModel) {
        // Avoid overwriting existing Keychain sessions if reading/decoding failed transiently
        var sessions: [ScrcpySessionModel]
        switch loadSessionsResult() {
        case .loaded(let existing):
            sessions = existing
        case .empty:
            sessions = []
        case .failed:
            print("⚠️ [SessionManager] Refusing to overwrite Keychain after read/decode failure")
            return
        }

        // Check if session already exists
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            print("Updating session at index:", index)
            sessions[index] = session
            persistSessions(sessions)
            return
        }

        sessions.append(session)
        persistSessions(sessions)
    }

    func loadSessions() -> [ScrcpySessionModel] {
        switch loadSessionsResult() {
        case .loaded(let sessions):
            return sessions
        case .empty:
            print("No sessions found")
            return []
        case .failed:
            return []
        }
    }

    func getSession(at index: Int) -> ScrcpySessionModel? {
        let sessions = loadSessions()
        guard index >= 0 && index < sessions.count else {
            return nil
        }
        return sessions[index]
    }

    func getSession(id: UUID) -> ScrcpySessionModel? {
        let sessions = loadSessions()
        return sessions.first { $0.id == id }
    }

    func getSession(byName name: String) -> ScrcpySessionModel? {
        let sessions = loadSessions()
        return sessions.first { $0.sessionName.lowercased() == name.lowercased() }
    }

    func getSessions(host: String, port: String) -> [ScrcpySessionModel] {
        let sessions = loadSessions()
        return sessions.filter { $0.host == host && $0.port == port }
    }

    func deleteSession(id: UUID) {
        guard case .loaded(var sessions) = loadSessionsResult() else { return }
        sessions.removeAll { $0.id == id }
        SSHKeyStore.shared.deleteCredentials(for: id)
        persistSessions(sessions)
    }

    func deleteSession(at index: Int) {
        guard case .loaded(var sessions) = loadSessionsResult(),
              index >= 0 && index < sessions.count else { return }
        let removed = sessions.remove(at: index)
        SSHKeyStore.shared.deleteCredentials(for: removed.id)
        persistSessions(sessions)
    }

    func updateSession(at index: Int, with session: ScrcpySessionModel) {
        guard case .loaded(var sessions) = loadSessionsResult(),
              index >= 0 && index < sessions.count else { return }
        sessions[index] = session
        persistSessions(sessions)
    }

    func clearSessions() {
        let existing = loadSessions()
        for s in existing {
            SSHKeyStore.shared.deleteCredentials(for: s.id)
        }
        keychain.delete(sessionKey)
        cacheLock.lock()
        cachedSessions = []
        cacheLock.unlock()
    }

    @discardableResult
    func replaceNonSSHSessionsFromBackup(_ incoming: [ScrcpySessionModel], overwrite: Bool) -> Int {
        let current = loadSessions()
        var next: [ScrcpySessionModel]
        var addedCount = 0

        if overwrite {
            for s in current where s.deviceType == .ssh {
                SSHKeyStore.shared.deleteCredentials(for: s.id)
            }
            var seen = Set<UUID>()
            next = []
            for s in incoming where s.deviceType != .ssh && seen.insert(s.id).inserted {
                next.append(s)
            }
            addedCount = next.count
        } else {
            next = current
            var existingIds = Set(current.map { $0.id })
            for s in incoming where s.deviceType != .ssh && existingIds.insert(s.id).inserted {
                next.append(s)
                addedCount += 1
            }
        }
        persistSessions(next)
        NotificationCenter.default.post(name: NSNotification.Name("ScrcpySessionStoreChanged"), object: nil)
        return addedCount
    }
}

// MARK: - Action Manager

@objc class ActionManager: NSObject, ObservableObject {
    @objc static let shared = ActionManager()
    
    private let actionsKey = "ScrcpyActions"
    
    @Published var actions: [ScrcpyAction] = []
    
    private override init() {
        super.init()
        loadActions()
    }
    
    func loadActions() {
        if let data = UserDefaults.standard.data(forKey: actionsKey) {
            do {
                let decoder = JSONDecoder()
                actions = try decoder.decode([ScrcpyAction].self, from: data)
                print("📋 [ActionManager] Loaded \(actions.count) actions")
                
                // Debug: Print all loaded action names and IDs
                for (index, action) in actions.enumerated() {
                    print("📋 [ActionManager] Loaded Action[\(index)]: '\(action.name)' (ID: \(action.id))")
                }
                
                // Fix duplicate IDs if any exist
                fixDuplicateIds()
                
            } catch {
                print("❌ [ActionManager] Failed to decode actions: \(error)")
                actions = []
            }
        } else {
            print("📋 [ActionManager] No saved actions found, starting with empty array")
            actions = []
        }
    }
    
    private func fixDuplicateIds() {
        var seenIds = Set<UUID>()
        var needsSave = false
        
        for action in actions {
            if seenIds.contains(action.id) {
                let oldId = action.id
                action.id = UUID()
                print("🔧 [ActionManager] Fixed duplicate ID for '\(action.name)': \(oldId) -> \(action.id)")
                needsSave = true
            } else {
                seenIds.insert(action.id)
            }
        }
        
        if needsSave {
            print("🔧 [ActionManager] Saving actions after fixing duplicate IDs")
            saveActions()
        }
    }
    
    func saveAction(_ action: ScrcpyAction) {
        print("📝 [ActionManager] saveAction called with: '\(action.name)' (ID: \(action.id), deviceId: \(action.deviceId?.uuidString ?? "nil"))")

        // Ensure we're on the main thread for @Published to work properly
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            // Update existing action or add new one
            if let index = self.actions.firstIndex(where: { $0.id == action.id }) {
                print("📝 [ActionManager] Updating existing action at index \(index): '\(action.name)' (ID: \(action.id))")
                print("📝 [ActionManager] Old deviceId: \(self.actions[index].deviceId?.uuidString ?? "nil"), New deviceId: \(action.deviceId?.uuidString ?? "nil")")

                // Replace with new action object
                self.actions[index] = action
            } else {
                print("📝 [ActionManager] Adding new action: '\(action.name)' (ID: \(action.id))")
                self.actions.append(action)
            }

            // Save to persistent storage
            self.saveActions()

            // Verify the save immediately
            if let savedAction = self.actions.first(where: { $0.id == action.id }) {
                print("✅ [ActionManager] Action in memory: '\(savedAction.name)' (deviceId: \(savedAction.deviceId?.uuidString ?? "nil"))")
            } else {
                print("❌ [ActionManager] Failed to find saved action with ID: \(action.id)")
            }

            // Force SwiftUI to detect the change by triggering objectWillChange
            self.objectWillChange.send()

            print("🔄 [ActionManager] Triggered objectWillChange to force UI refresh")
        }
    }
    
    func deleteAction(id: UUID) {
        actions.removeAll { $0.id == id }
        saveActions()
        
        // Force UI refresh by creating a new array reference
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let currentActions = self.actions
            self.actions = []  // Clear first
            self.actions = currentActions  // Then reassign to trigger @Published
            print("🔄 [ActionManager] Forced UI refresh after deletion")
        }
    }

    @MainActor
    func replaceAllActionsFromBackup(_ incoming: [ScrcpyAction], overwrite: Bool) {
        if overwrite {
            var seen = Set<UUID>()
            actions = incoming.filter { seen.insert($0.id).inserted }
        } else {
            var existingIds = Set(actions.map { $0.id })
            for act in incoming where existingIds.insert(act.id).inserted {
                actions.append(act)
            }
        }
        saveActions()
        objectWillChange.send()
    }

    func duplicateAction(_ action: ScrcpyAction) {
        // Create a deep copy using JSON encoding/decoding
        do {
            let encoder = JSONEncoder()
            let data = try encoder.encode(action)
            
            let decoder = JSONDecoder()
            let newAction = try decoder.decode(ScrcpyAction.self, from: data)
            
            // Assign new unique properties
            let oldId = newAction.id
            newAction.id = UUID() // Assign a new ID
            let newId = newAction.id
            print("🆔 [ActionManager] Changing ID from \(oldId) to \(newId)")
            
            newAction.name = findNextAvailableName(for: action.name, excluding: action.id)
            newAction.createdAt = Date() // Update creation date
            
            print("📋 [ActionManager] Duplicating: '\(action.name)' -> '\(newAction.name)' (New ID: \(newAction.id))")
            
            actions.append(newAction)
            saveActions()
            
            // Force UI refresh by creating a new array reference
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let currentActions = self.actions
                self.actions = []  // Clear first
                self.actions = currentActions  // Then reassign to trigger @Published
                print("🔄 [ActionManager] Forced UI refresh after duplication")
            }
            
            print("📋 [ActionManager] Successfully duplicated action: '\(action.name)' -> '\(newAction.name)'")
        } catch {
            print("❌ [ActionManager] Failed to duplicate action: \(error)")
        }
    }

    private func findNextAvailableName(for baseName: String, excluding excludeId: UUID? = nil) -> String {
        // Filter out the action being duplicated to avoid self-reference
        let existingNames = Set(actions.compactMap { action -> String? in
            if let excludeId = excludeId, action.id == excludeId {
                return nil // Exclude the original action
            }
            return action.name
        })
        
        // Regex to find a number suffix like " (1)"
        let regex = try! NSRegularExpression(pattern: "^(.*?)(?:\\s*\\(\\d+\\))?$")
        let baseNameMatches = regex.matches(in: baseName, range: NSRange(baseName.startIndex..., in: baseName))
        
        var coreName = baseName
        if let match = baseNameMatches.first {
            if let coreRange = Range(match.range(at: 1), in: baseName) {
                coreName = String(baseName[coreRange])
            }
        }
        
        // Clean up trailing spaces from the core name
        coreName = coreName.trimmingCharacters(in: .whitespaces)
        
        // For duplication, always start with (1) suffix
        var counter = 1
        var newName: String
        
        while true {
            newName = "\(coreName) (\(counter))"
            
            if !existingNames.contains(newName) {
                return newName
            }
            counter += 1
        }
    }
    
    private func saveActions() {
        do {
            let encoder = JSONEncoder()
            let data = try encoder.encode(actions)
            UserDefaults.standard.set(data, forKey: actionsKey)
            print("💾 [ActionManager] Saved \(actions.count) actions")
            
            // Debug: Print all action names and IDs
            for (index, action) in actions.enumerated() {
                print("💾 [ActionManager] Action[\(index)]: '\(action.name)' (ID: \(action.id))")
            }
        } catch {
            print("❌ [ActionManager] Failed to encode actions: \(error)")
        }
    }
    
    @objc func getActionBy(_ id: UUID) -> ScrcpyAction? {
        return actions.first { $0.id == id }
    }

    @objc func getActionsFor(_ deviceId: UUID) -> [ScrcpyAction] {
        return actions.filter { $0.deviceId == deviceId }
    }

    /// Get actions for a specific device plus "any device" actions that match the device type
    func getActionsForDeviceAndType(_ deviceId: UUID, deviceType: SessionDeviceType) -> [ScrcpyAction] {
        return actions.filter { action in
            // Include if action is for this specific device
            if action.deviceId == deviceId {
                return true
            }
            // Include if action is an "any device" action matching this device type
            if action.deviceId == nil && action.deviceType == deviceType {
                return true
            }
            return false
        }
    }

    /// Get "any device" actions for a specific device type
    func getAnyDeviceActionsFor(deviceType: SessionDeviceType) -> [ScrcpyAction] {
        return actions.filter { $0.deviceId == nil && $0.deviceType == deviceType }
    }

    /// Get "any device" actions by device type using Int (for ObjC bridge)
    @objc func getAnyDeviceActionsForType(_ deviceTypeInt: Int) -> [ScrcpyAction] {
        guard let deviceType = SessionDeviceType(intValue: deviceTypeInt) else {
            return []
        }
        return getAnyDeviceActionsFor(deviceType: deviceType)
    }

    /// Get actions for a specific device plus "any device" actions using Int (for ObjC bridge)
    @objc func getActionsForDeviceAndTypeInt(_ deviceId: UUID, deviceTypeInt: Int) -> [ScrcpyAction] {
        guard let deviceType = SessionDeviceType(intValue: deviceTypeInt) else {
            return getActionsFor(deviceId)
        }
        return getActionsForDeviceAndType(deviceId, deviceType: deviceType)
    }
}
