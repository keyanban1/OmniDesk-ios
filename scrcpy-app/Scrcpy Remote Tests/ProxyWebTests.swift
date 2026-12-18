import Foundation
import Testing
@testable import Scrcpy_Remote

@MainActor
struct ProxyWebTests {
    @Test func upstreamProfileRequiresSafeHostAndPort() {
        var profile = ProxyProfile(mode: .socks5, host: "", port: 0)
        #expect(profile.validationError != nil)

        profile.host = "proxy.example\ninvalid"
        profile.port = 1080
        #expect(profile.validationError != nil)

        profile.host = "proxy.tailnet.ts.net"
        profile.port = 1080
        #expect(profile.validationError == nil)
        #expect(profile.isActivatable)
    }

    @Test func builtinDirectProfileDoesNotNeedUpstreamAddress() {
        let profile = ProxyProfile(mode: .builtin, transport: .direct, host: "", port: 0)
        #expect(profile.validationError == nil)
        #expect(profile.isActivatable)
    }

    @Test func statusSanitizationRemovesSubmittedPassword() {
        let message = ProxyWebStore.sanitizedMessage(for: "proxy authentication rejected: secret", secret: "secret")
        #expect(message.contains("[REDACTED]"))
        #expect(!message.contains("secret"))
    }

    @Test func browserBlocksUpstreamNavigationWithoutRelayOrOnIOS16() {
        let profile = ProxyProfile(mode: .http, transport: .tailscale, host: "100.100.100.100", port: 3128)
        #expect(ProxyWebBrowserModel.navigationPolicy(profile: profile, relayPort: 0, iosMajorVersion: 17) == .blockedRelayUnavailable)
        #expect(ProxyWebBrowserModel.navigationPolicy(profile: profile, relayPort: 1080, iosMajorVersion: 16) == .blockedUnsupportedOS)
        #expect(ProxyWebBrowserModel.navigationPolicy(profile: profile, relayPort: 1080, iosMajorVersion: 17) == .allowed)
    }

    @Test func downloadDestinationStaysWithinStorageAndIsReserved() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = ProxyDownloadManager(storageDirectory: directory, historyKey: UUID().uuidString)

        let first = manager.begin(fileName: "../../report.pdf")
        let firstURL = manager.destination(for: first)
        let second = manager.begin(fileName: "report.pdf")
        let secondURL = manager.destination(for: second)

        #expect(firstURL.deletingLastPathComponent() == directory)
        #expect(firstURL.lastPathComponent == "report.pdf")
        #expect(secondURL.lastPathComponent != firstURL.lastPathComponent)
    }

    @Test func failedDownloadDeletesPartialFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = ProxyDownloadManager(storageDirectory: directory, historyKey: UUID().uuidString)
        let record = manager.begin(fileName: "archive.zip")
        let destination = manager.destination(for: record)
        try Data([1, 2, 3]).write(to: destination)

        manager.failed(record, destination: destination, error: URLError(.cancelled))

        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func downloadProgressTracksBytesAndClampsFraction() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = ProxyDownloadManager(storageDirectory: directory, historyKey: UUID().uuidString)
        let record = manager.begin(fileName: "movie.mp4")

        manager.updateProgress(record, completedUnitCount: 125, totalUnitCount: 100)

        let updated = try! #require(manager.downloads.first)
        #expect(updated.bytesWritten == 125)
        #expect(updated.bytesExpected == 100)
        #expect(updated.progressFraction == 1)
    }
}
