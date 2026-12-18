import Foundation
import SwiftUI

@MainActor
final class ProxyWebStore: ObservableObject {
    static let shared = ProxyWebStore()

    @Published private(set) var profiles: [ProxyProfile] = []
    @Published var selectedProfileID: UUID?
    @Published private(set) var relayState: ProxyRelayState?
    @Published var statusMessage: String = "代理中继未连接"
    @Published var testResult: ProxyTestResult?

    private let profilesKey = "omnidesk.proxyweb.profiles.v1"
    private let selectedKey = "omnidesk.proxyweb.selected.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: profilesKey),
           let saved = try? JSONDecoder().decode([ProxyProfile].self, from: data) {
            profiles = saved
        } else {
            profiles = [
                ProxyProfile(name: "内置自动", mode: .builtin, transport: .auto, host: "", port: 0),
                ProxyProfile(name: "内置直连", mode: .builtin, transport: .direct, host: "", port: 0),
                ProxyProfile(name: "内置 Tailscale", mode: .builtin, transport: .tailscale, host: "", port: 0)
            ]
            persist()
        }
        if let raw = UserDefaults.standard.string(forKey: selectedKey), let id = UUID(uuidString: raw) {
            selectedProfileID = id
        }
        if selectedProfileID == nil { selectedProfileID = profiles.first?.id }
    }

    var selectedProfile: ProxyProfile? { profiles.first(where: { $0.id == selectedProfileID }) }

    static func sanitizedMessage(for message: String, secret: String) -> String {
        guard !secret.isEmpty else { return message }
        return message.replacingOccurrences(of: secret, with: "[REDACTED]")
    }

    func persist() {
        if let data = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(data, forKey: profilesKey) }
        if let id = selectedProfileID { UserDefaults.standard.set(id.uuidString, forKey: selectedKey) }
        else { UserDefaults.standard.removeObject(forKey: selectedKey) }
    }

    func savePassword(_ password: String, for profile: ProxyProfile) { KeychainStore.save(password, account: "proxyweb.password.\(profile.id.uuidString)") }
    func loadPassword(for profile: ProxyProfile) -> String { KeychainStore.load(account: "proxyweb.password.\(profile.id.uuidString)") ?? "" }

    @discardableResult
    func upsert(_ profile: ProxyProfile) -> Bool {
        guard profile.isActivatable else {
            statusMessage = profile.validationError ?? "配置无效"
            return false
        }
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) { profiles[index] = profile } else { profiles.append(profile) }
        persist()
        return true
    }

    func delete(_ profile: ProxyProfile) {
        profiles.removeAll(where: { $0.id == profile.id })
        KeychainStore.delete(account: "proxyweb.password.\(profile.id.uuidString)")
        if selectedProfileID == profile.id { selectedProfileID = profiles.first?.id }
        persist()
    }

    func restoreBuiltins() {
        let builtins = [
            ProxyProfile(name: "内置自动", mode: .builtin, transport: .auto, host: "", port: 0),
            ProxyProfile(name: "内置直连", mode: .builtin, transport: .direct, host: "", port: 0),
            ProxyProfile(name: "内置 Tailscale", mode: .builtin, transport: .tailscale, host: "", port: 0)
        ]
        for profile in builtins where !profiles.contains(where: { $0.mode == profile.mode && $0.transport == profile.transport }) {
            profiles.append(profile)
        }
        selectedProfileID = profiles.first?.id
        persist()
    }

    @discardableResult
    func activate(_ profile: ProxyProfile, password: String? = nil) async -> Bool {
        guard profile.isActivatable else {
            statusMessage = profile.validationError ?? "Invalid proxy profile"
            return false
        }
        statusMessage = "代理中继正在连接…"
        let secret = password ?? loadPassword(for: profile)
        let bodyProfile = [
            "mode": profile.mode.rawValue,
            "transport": profile.transport.rawValue,
            "host": profile.host,
            "port": profile.port,
            "username": profile.username,
            "password": secret,
            "allowInsecureTls": profile.allowInsecureTls
        ] as [String : Any]
        do {
            let state = try await BridgeClient.shared.configureProxyWeb(bodyProfile)
            guard state.listening else {
                statusMessage = Self.sanitizedMessage(for: state.lastError ?? "代理中继不可用", secret: secret)
                return false
            }
            relayState = state
            statusMessage = "代理中继已连接"
            selectedProfileID = profile.id
            persist()
            return true
        } catch {
            statusMessage = "代理中继连接失败: \(Self.sanitizedMessage(for: error.localizedDescription, secret: secret))"
            return false
        }
    }

    @discardableResult
    func configure(_ profile: ProxyProfile) async -> Bool {
        await activate(profile)
    }

    func refresh() async {
        do { relayState = try await BridgeClient.shared.fetchProxyWebState(); statusMessage = relayState?.listening == true ? "代理中继已连接" : "代理中继不可用" }
        catch { relayState = nil; statusMessage = "代理中继未连接" }
    }

    func test(_ profile: ProxyProfile, password: String? = nil) async {
        guard profile.isActivatable else {
            testResult = ProxyTestResult(reachable: false, latencyMs: 0, usedRoute: nil, message: nil, error: profile.validationError, sites: nil)
            return
        }
        let secret = password ?? loadPassword(for: profile)
        let body = [
            "mode": profile.mode.rawValue, "transport": profile.transport.rawValue,
            "host": profile.host, "port": profile.port, "username": profile.username,
            "password": secret, "allowInsecureTls": profile.allowInsecureTls
        ] as [String : Any]
        do {
            testResult = try await BridgeClient.shared.testProxyWeb(body)
        } catch {
            testResult = ProxyTestResult(reachable: false, latencyMs: 0, usedRoute: nil, message: nil, error: Self.sanitizedMessage(for: error.localizedDescription, secret: secret), sites: nil)
        }
    }
}
