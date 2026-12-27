//
//  ProxyWebStore.swift
//  OmniDesk
//
//  Persistent store & Go relay coordinator for ProxyWeb workspace.
//

import Foundation
import SwiftUI

@MainActor
final class ProxyWebStore: ObservableObject {
    static let shared = ProxyWebStore()

    @Published var customProfiles: [ProxyProfile] = []
    @Published var activeProfileId: String
    @Published var bookmarks: [ProxyBookmark] = []
    @Published var recentURLs: [String] = []

    @Published var isIncognito: Bool {
        didSet {
            UserDefaults.standard.set(isIncognito, forKey: Keys.isIncognito)
        }
    }

    @Published var allowSelfSignedWebCert: Bool {
        didSet {
            UserDefaults.standard.set(allowSelfSignedWebCert, forKey: Keys.allowSelfSignedWebCert)
        }
    }

    @Published var defaultDesktopMode: Bool {
        didSet {
            UserDefaults.standard.set(defaultDesktopMode, forKey: Keys.defaultDesktopMode)
        }
    }

    @Published var relayState: ProxyRelayState = ProxyRelayState()
    @Published var relayError: String? = nil
    @Published var isApplyingRelay: Bool = false
    @Published var testResults: [String: ProxyTestResult] = [:]
    @Published var testingProfileIds: Set<String> = []

    private enum Keys {
        static let customProfiles = "omnidesk.proxyweb.profiles_v1"
        static let activeProfileId = "omnidesk.proxyweb.active_profile_id"
        static let bookmarks = "omnidesk.proxyweb.bookmarks_v1"
        static let recentURLs = "omnidesk.proxyweb.recent_urls_v1"
        static let isIncognito = "omnidesk.proxyweb.incognito"
        static let allowSelfSignedWebCert = "omnidesk.proxyweb.allow_self_signed"
        static let defaultDesktopMode = "omnidesk.proxyweb.desktop_mode"
    }

    private init() {
        let ud = UserDefaults.standard
        let savedActive = ud.string(forKey: Keys.activeProfileId) ?? ProxyProfile.builtinAutoID
        self.activeProfileId = savedActive
        self.isIncognito = ud.bool(forKey: Keys.isIncognito)
        if ud.object(forKey: Keys.allowSelfSignedWebCert) != nil {
            self.allowSelfSignedWebCert = ud.bool(forKey: Keys.allowSelfSignedWebCert)
        } else {
            self.allowSelfSignedWebCert = true
        }
        self.defaultDesktopMode = ud.bool(forKey: Keys.defaultDesktopMode)

        loadPersistedState()
    }

    var builtinProfiles: [ProxyProfile] {
        ProxyProfile.defaultBuiltins
    }

    var allProfiles: [ProxyProfile] {
        customProfiles + builtinProfiles
    }

    var activeProfile: ProxyProfile {
        if let match = allProfiles.first(where: { $0.id == activeProfileId }) {
            return match
        }
        return ProxyProfile.defaultBuiltins[0]
    }

    var localRelayPort: Int {
        relayState.listening ? relayState.localPort : 0
    }

    // MARK: - Persistence

    private func loadPersistedState() {
        let ud = UserDefaults.standard
        if let data = ud.data(forKey: Keys.customProfiles),
           let decoded = try? JSONDecoder().decode([ProxyProfile].self, from: data) {
            customProfiles = decoded
        }

        if let data = ud.data(forKey: Keys.bookmarks),
           let decoded = try? JSONDecoder().decode([ProxyBookmark].self, from: data) {
            bookmarks = decoded
        } else {
            bookmarks = [
                ProxyBookmark(title: "IP 检测 (ip.sb)", url: "https://api.ip.sb/ip"),
                ProxyBookmark(title: "Cloudflare 测速", url: "https://speed.cloudflare.com"),
                ProxyBookmark(title: "GitHub", url: "https://github.com")
            ]
        }

        if let recents = ud.stringArray(forKey: Keys.recentURLs) {
            recentURLs = recents
        }
    }

    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(customProfiles) {
            UserDefaults.standard.set(data, forKey: Keys.customProfiles)
        }
    }

    private func persistBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: Keys.bookmarks)
        }
    }

    // MARK: - Keychain Password Helpers

    private func passwordKey(for profileId: String) -> String {
        "proxyweb_pwd_\(profileId)"
    }

    func loadPassword(for profileId: String) -> String {
        KeychainStore.load(account: passwordKey(for: profileId)) ?? ""
    }

    func savePassword(_ password: String, for profileId: String) {
        let key = passwordKey(for: profileId)
        if password.isEmpty {
            KeychainStore.delete(account: key)
        } else {
            KeychainStore.save(password, account: key)
        }
    }

    // MARK: - Profile CRUD & Selection

    func saveProfile(_ profile: ProxyProfile, password: String) async {
        var updated = profile
        updated.updatedAt = Date()
        if let idx = customProfiles.firstIndex(where: { $0.id == updated.id }) {
            customProfiles[idx] = updated
        } else {
            customProfiles.insert(updated, at: 0)
        }
        persistProfiles()
        savePassword(password, for: updated.id)

        if activeProfileId == updated.id {
            await applyActiveProfileToRelay()
        }
    }

    func deleteProfile(id: String) async {
        customProfiles.removeAll { $0.id == id }
        KeychainStore.delete(account: passwordKey(for: id))
        testResults.removeValue(forKey: id)
        persistProfiles()

        if activeProfileId == id {
            await selectProfile(id: ProxyProfile.builtinAutoID)
        }
    }

    func duplicateProfile(_ profile: ProxyProfile) async {
        guard !profile.isBuiltin else { return }
        let oldPassword = loadPassword(for: profile.id)
        var copy = profile
        copy.id = UUID().uuidString
        copy.name = "\(profile.name) 副本"
        copy.updatedAt = Date()
        await saveProfile(copy, password: oldPassword)
    }

    func selectProfile(id: String) async {
        activeProfileId = id
        UserDefaults.standard.set(id, forKey: Keys.activeProfileId)
        await applyActiveProfileToRelay()
    }

    // MARK: - Bookmarks & History

    func addBookmark(title: String, url: String) {
        let normalized = Self.normalizeInputURL(url) ?? url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = cleanTitle.isEmpty ? (URL(string: normalized)?.host ?? normalized) : cleanTitle

        if let idx = bookmarks.firstIndex(where: { $0.url.caseInsensitiveCompare(normalized) == .orderedSame }) {
            bookmarks[idx].title = finalTitle
        } else {
            bookmarks.insert(ProxyBookmark(title: finalTitle, url: normalized), at: 0)
        }
        persistBookmarks()
    }

    func deleteBookmark(id: String) {
        bookmarks.removeAll { $0.id == id }
        persistBookmarks()
    }

    func recordRecentURL(_ rawURL: String) {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") else {
            return
        }
        recentURLs.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        recentURLs.insert(trimmed, at: 0)
        if recentURLs.count > 12 {
            recentURLs = Array(recentURLs.prefix(12))
        }
        UserDefaults.standard.set(recentURLs, forKey: Keys.recentURLs)
    }

    func deleteRecentURL(_ rawURL: String) {
        recentURLs.removeAll { $0.caseInsensitiveCompare(rawURL) == .orderedSame }
        UserDefaults.standard.set(recentURLs, forKey: Keys.recentURLs)
    }

    func clearRecentURLs() {
        recentURLs.removeAll()
        UserDefaults.standard.removeObject(forKey: Keys.recentURLs)
    }

    // MARK: - Go Relay Lifecycle & Testing

    @discardableResult
    func applyActiveProfileToRelay() async -> ProxyRelayState? {
        isApplyingRelay = true
        relayError = nil
        defer { isApplyingRelay = false }

        do {
            try BridgeClient.shared.ensureRunning()
            let profile = activeProfile
            let pwd = profile.isBuiltin ? "" : loadPassword(for: profile.id)
            let state = try await BridgeClient.shared.configureProxyWebRelay(
                mode: profile.protocolType.rawValue,
                transport: profile.transportMode.rawValue,
                host: profile.host,
                port: profile.port,
                username: profile.username,
                password: pwd,
                allowInsecureTLS: profile.allowInsecureTLS
            )
            relayState = state
            relayError = state.lastError.isEmpty ? nil : state.lastError
            return state
        } catch {
            relayError = error.localizedDescription
            AppLogger.shared.error("proxyweb", "Failed to configure relay: \(error.localizedDescription)")
            return nil
        }
    }

    func handleForegroundResume() async {
        _ = await applyActiveProfileToRelay()
    }

    func testProfile(_ profile: ProxyProfile, overridePassword: String? = nil) async -> ProxyTestResult {
        testingProfileIds.insert(profile.id)
        defer { testingProfileIds.remove(profile.id) }

        do {
            try BridgeClient.shared.ensureRunning()
            let pwd = overridePassword ?? (profile.isBuiltin ? "" : loadPassword(for: profile.id))
            let result = try await BridgeClient.shared.testProxyWebUpstream(
                mode: profile.protocolType.rawValue,
                transport: profile.transportMode.rawValue,
                host: profile.host,
                port: profile.port,
                username: profile.username,
                password: pwd,
                allowInsecureTLS: profile.allowInsecureTLS
            )
            testResults[profile.id] = result
            return result
        } catch {
            var fail = ProxyTestResult()
            fail.reachable = false
            fail.error = error.localizedDescription
            testResults[profile.id] = fail
            return fail
        }
    }

    // MARK: - URL Normalization Helper

    static func normalizeInputURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://") {
            return URL(string: trimmed)?.absoluteString
        }
        // Heuristic: local/IP hosts default to http://, public domains default to https://
        let hostCandidate = trimmed.split(separator: "/").first.map(String.init) ?? trimmed
        let hostOnly = hostCandidate.split(separator: ":").first.map(String.init) ?? hostCandidate
        let isLikelyLocalOrIP = hostOnly == "localhost"
            || hostOnly.hasSuffix(".local")
            || hostOnly.hasSuffix(".lan")
            || hostOnly.hasSuffix(".ts.net")
            || hostOnly.split(separator: ".").allSatisfy({ Int($0) != nil })
        let scheme = isLikelyLocalOrIP ? "http" : "https"
        return URL(string: "\(scheme)://\(trimmed)")?.absoluteString
    }
}
