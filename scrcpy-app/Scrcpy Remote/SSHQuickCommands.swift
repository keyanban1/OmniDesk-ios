//
//  SSHQuickCommands.swift
//  Scrcpy Remote
//
//  Customizable quick command snippets for the SSH terminal drawer.
//

import Foundation

struct SSHQuickCommand: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var title: String
    var command: String
    var sendEnter: Bool = true
}

final class SSHQuickCommandStore: ObservableObject {
    static let shared = SSHQuickCommandStore()

    @Published var commands: [SSHQuickCommand] = []

    private let storageKey = "scrcpy.ssh.quick_commands.v1"

    static let defaultCommands: [SSHQuickCommand] = [
        SSHQuickCommand(title: "List Files", command: "ls -la", sendEnter: true),
        SSHQuickCommand(title: "System Monitor", command: "htop || top", sendEnter: true),
        SSHQuickCommand(title: "Disk Usage", command: "df -h", sendEnter: true),
        SSHQuickCommand(title: "Memory", command: "free -h", sendEnter: true),
        SSHQuickCommand(title: "Docker PS", command: "docker ps -a", sendEnter: true),
        SSHQuickCommand(title: "Tmux Attach", command: "tmux attach || tmux", sendEnter: true),
        SSHQuickCommand(title: "Network Ports", command: "ss -tulpn", sendEnter: true),
        SSHQuickCommand(title: "Clear Screen", command: "clear", sendEnter: true)
    ]

    private init() {
        load()
    }

    func load() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([SSHQuickCommand].self, from: data),
           !decoded.isEmpty {
            commands = decoded
        } else {
            commands = Self.defaultCommands
            save()
        }
    }

    func save() {
        if let data = try? JSONEncoder().encode(commands) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    func add(_ item: SSHQuickCommand) {
        commands.append(item)
        save()
    }

    func update(_ item: SSHQuickCommand) {
        if let idx = commands.firstIndex(where: { $0.id == item.id }) {
            commands[idx] = item
            save()
        }
    }

    func delete(at offsets: IndexSet) {
        commands.remove(atOffsets: offsets)
        save()
    }

    func delete(id: UUID) {
        commands.removeAll { $0.id == id }
        save()
    }

    func resetDefaults() {
        commands = Self.defaultCommands
        save()
    }
}
