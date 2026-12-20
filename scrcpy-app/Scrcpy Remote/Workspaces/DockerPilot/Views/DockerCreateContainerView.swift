//
//  DockerCreateContainerView.swift
//  OmniDesk
//
//  Visual form for creating (and optionally auto-pulling & starting) a Docker container.
//

import SwiftUI

struct DockerCreateContainerView: View {
    @EnvironmentObject var store: DockerPilotStore
    @Environment(\.dismiss) private var dismiss

    var initialImage: String = ""

    private struct EnvItem: Identifiable, Equatable {
        let id = UUID()
        var key: String = ""
        var value: String = ""
    }

    @State private var image: String = ""
    @State private var name: String = ""
    @State private var autoPull: Bool = true
    @State private var startImmediately: Bool = true
    @State private var network: String = ""
    @State private var restartPolicy: String = "unless-stopped"
    @State private var cmdText: String = ""
    @State private var tty: Bool = false
    @State private var privileged: Bool = false

    @State private var ports: [DockerCreatePortBinding] = []
    @State private var mounts: [DockerCreateMountBinding] = []
    @State private var envItems: [EnvItem] = []

    @State private var isCreating: Bool = false
    @State private var createError: String? = nil

    private let restartPolicies: [(id: String, label: String)] = [
        ("no", "不自动重启 (no)"),
        ("unless-stopped", "除非手动停止 (unless-stopped)"),
        ("always", "始终重启 (always)"),
        ("on-failure", "异常退出时重启 (on-failure)")
    ]

    private var availableLocalImageTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for img in store.images {
            for tag in img.repoTags where tag != "<none>:<none>" {
                if !seen.contains(tag) {
                    seen.insert(tag)
                    result.append(tag)
                }
            }
        }
        return result.sorted()
    }

    private var availableNetworks: [String] {
        var list = ["", "bridge", "host", "none"]
        for n in store.networks {
            if !list.contains(n.name) {
                list.append(n.name)
            }
        }
        return list
    }

    private var canCreate: Bool {
        !image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isCreating
    }

    var body: some View {
        NavigationStack {
            Form {
                // 1. Image & Basic Identity
                Section {
                    HStack(spacing: 8) {
                        TextField("镜像名（如 nginx:alpine）", text: $image)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline.monospaced())

                        if !availableLocalImageTags.isEmpty {
                            Menu {
                                ForEach(availableLocalImageTags, id: \.self) { tag in
                                    Button(tag) { image = tag }
                                }
                            } label: {
                                Label("选本地", systemImage: "square.stack.3d.up")
                                    .font(.caption.weight(.semibold))
                            }
                        }
                    }

                    TextField("容器名称（留空则自动生成）", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Toggle("本机无镜像时自动拉取", isOn: $autoPull)
                    Toggle("创建后立即启动", isOn: $startImmediately)
                } header: {
                    Text("基础配置")
                }

                // 2. Network & Restart Policy
                Section("网络与重启策略") {
                    Picker("网络", selection: $network) {
                        ForEach(availableNetworks, id: \.self) { netName in
                            Text(netName.isEmpty ? "默认 (bridge)" : netName).tag(netName)
                        }
                    }

                    Picker("重启策略", selection: $restartPolicy) {
                        ForEach(restartPolicies, id: \.id) { item in
                            Text(item.label).tag(item.id)
                        }
                    }
                }

                // 3. Port Mappings
                Section {
                    ForEach($ports) { $p in
                        HStack(spacing: 6) {
                            TextField("宿主机", text: $p.hostPort)
                                .keyboardType(.numberPad)
                                .frame(maxWidth: .infinity)
                            Text("→")
                                .foregroundStyle(Color.secondary)
                            TextField("容器端口", text: $p.containerPort)
                                .keyboardType(.numberPad)
                                .frame(maxWidth: .infinity)
                            Picker("", selection: $p.protocolType) {
                                Text("TCP").tag("tcp")
                                Text("UDP").tag("udp")
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .frame(width: 68)
                        }
                        .font(.caption.monospaced())
                    }
                    .onDelete { offsets in
                        ports.remove(atOffsets: offsets)
                    }

                    Button {
                        ports.append(DockerCreatePortBinding())
                    } label: {
                        Label("添加端口映射", systemImage: "plus.circle")
                    }
                } header: {
                    Text("端口映射 (\(ports.count))")
                }

                // 4. Mounts / Volumes
                Section {
                    ForEach($mounts) { $m in
                        VStack(alignment: .leading, spacing: 6) {
                            TextField("宿主机目录或卷名（如 /data/app）", text: $m.source)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.caption.monospaced())
                            HStack(spacing: 8) {
                                TextField("容器内路径（如 /app/data）", text: $m.target)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.caption.monospaced())
                                Toggle("RO", isOn: $m.readOnly)
                                    .labelsHidden()
                                Text(m.readOnly ? "只读" : "读写")
                                    .font(.caption2.bold())
                                    .foregroundStyle(m.readOnly ? Color.orange : Color.green)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .onDelete { offsets in
                        mounts.remove(atOffsets: offsets)
                    }

                    Button {
                        mounts.append(DockerCreateMountBinding())
                    } label: {
                        Label("添加卷 / 目录挂载", systemImage: "plus.circle")
                    }
                } header: {
                    Text("存储挂载 (\(mounts.count))")
                }

                // 5. Environment Variables
                Section {
                    ForEach($envItems) { $item in
                        HStack(spacing: 6) {
                            TextField("KEY", text: $item.key)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Text("=")
                                .foregroundStyle(Color.secondary)
                            TextField("VALUE", text: $item.value)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        .font(.caption.monospaced())
                    }
                    .onDelete { offsets in
                        envItems.remove(atOffsets: offsets)
                    }

                    Button {
                        envItems.append(EnvItem())
                    } label: {
                        Label("添加环境变量", systemImage: "plus.circle")
                    }
                } header: {
                    Text("环境变量 (\(envItems.count))")
                }

                // 6. Advanced
                Section("高级选项") {
                    TextField("自定义启动命令（可选，如 /bin/sh -c ...）", text: $cmdText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption.monospaced())
                    Toggle("分配交互终端 (TTY / Stdin)", isOn: $tty)
                    Toggle("特权模式 (Privileged)", isOn: $privileged)
                }

                if let err = createError {
                    Section {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(Color.red)
                    }
                }
            }
            .navigationTitle("创建容器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                        .disabled(isCreating)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await submitCreate() }
                    } label: {
                        if isCreating {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("创建").fontWeight(.semibold)
                        }
                    }
                    .disabled(!canCreate)
                }
            }
            .onAppear {
                if image.isEmpty && !initialImage.isEmpty && initialImage != "<none>:<none>" {
                    image = initialImage
                }
            }
            .task {
                if store.images.isEmpty || store.networks.isEmpty {
                    await store.refreshResources()
                }
            }
        }
    }

    private func submitCreate() async {
        isCreating = true
        createError = nil

        let validPorts = ports.filter { !$0.containerPort.trimmingCharacters(in: .whitespaces).isEmpty }
        let validMounts = mounts.filter {
            !$0.source.trimmingCharacters(in: .whitespaces).isEmpty
                && !$0.target.trimmingCharacters(in: .whitespaces).isEmpty
        }
        let validEnvs = envItems.compactMap { item -> String? in
            let k = item.key.trimmingCharacters(in: .whitespaces)
            guard !k.isEmpty else { return nil }
            return "\(k)=\(item.value)"
        }
        let cmdParts = cmdText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)

        let req = DockerCreateContainerRequest(
            name: name.trimmingCharacters(in: .whitespaces),
            image: image.trimmingCharacters(in: .whitespaces),
            autoPull: autoPull,
            ports: validPorts,
            mounts: validMounts,
            env: validEnvs,
            network: network,
            restartPolicy: restartPolicy,
            cmd: cmdParts,
            privileged: privileged,
            tty: tty,
            startImmediately: startImmediately
        )

        do {
            _ = try await store.createContainer(req)
            dismiss()
        } catch {
            createError = error.localizedDescription
        }
        isCreating = false
    }
}
