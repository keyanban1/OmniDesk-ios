import SwiftUI

struct ProxyProfileEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: ProxyWebStore
    @State var draft: ProxyProfile
    @State private var password: String

    init(store: ProxyWebStore, profile: ProxyProfile?) {
        self.store = store
        let initial = profile ?? ProxyProfile(name: "新代理", mode: .socks5, transport: .auto, host: "", port: 1080)
        _draft = State(initialValue: initial)
        _password = State(initialValue: profile.map { store.loadPassword(for: $0) } ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("配置") {
                    TextField("名称", text: $draft.name)
                    Picker("协议", selection: $draft.mode) { ForEach(ProxyWebMode.allCases) { mode in Text(mode.label).tag(mode) } }
                    Picker("路由", selection: $draft.transport) { ForEach(ProxyWebTransport.allCases) { route in Text(route.label).tag(route) } }
                    if draft.mode != .builtin {
                        TextField("代理地址", text: $draft.host).textInputAutocapitalization(.never).keyboardType(.URL)
                        Stepper("端口：\(draft.port)", value: $draft.port, in: 1...65535)
                        TextField("用户名（可选）", text: $draft.username).textInputAutocapitalization(.never)
                        SecureField("密码（可选）", text: $password)
                        Toggle("允许不安全上游 TLS", isOn: $draft.allowInsecureTls)
                    }
                }

                if let result = store.testResult {
                    Section("连接测试") {
                        Label(result.reachable ? "可连接" : "不可连接", systemImage: result.reachable ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(result.reachable ? .green : .red)
                        if let message = result.message { Text(message).font(.caption) }
                        if let error = result.error { Text(error).font(.caption).foregroundStyle(.red) }
                    }
                }

                Section {
                    Button("保存并应用") { save(); dismiss() }
                    Button("测试连接") { Task { await test() } }
                        .disabled(draft.mode != .builtin && draft.host.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .navigationTitle("代理配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }

    private func save() {
        draft.updatedAt = Date()
        store.upsert(draft)
        store.savePassword(password, for: draft)
        Task { await store.configure(draft) }
    }

    private func test() async {
        var copy = draft
        copy.updatedAt = Date()
        store.savePassword(password, for: copy)
        await store.test(copy)
    }
}
