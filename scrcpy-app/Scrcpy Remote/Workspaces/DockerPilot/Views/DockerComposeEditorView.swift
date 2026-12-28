//
//  DockerComposeEditorView.swift
//  OmniDesk
//
//  Online editor for host docker-compose.yml / compose.yaml and sibling .env files.
//  Supports host-side `docker compose config -q` validation, automatic .bak backup,
//  save-only, and save-and-update (`up -d --remove-orphans` + optional `pull`).
//

import SwiftUI

struct DockerComposeEditorView: View {
    @EnvironmentObject var store: DockerPilotStore
    @Environment(\.dismiss) private var dismiss

    let project: DockerComposeProjectSummary

    private enum ActiveFileTab: String, CaseIterable, Identifiable {
        case yaml = "yaml"
        case env = "env"
        var id: String { rawValue }
    }

    @State private var activeTab: ActiveFileTab = .yaml
    @State private var originalYaml: String = ""
    @State private var draftYaml: String = ""
    @State private var originalEnv: String = ""
    @State private var draftEnv: String = ""
    @State private var envExistsOnHost: Bool = false
    @State private var resolvedEnvPath: String = ""

    @State private var isLoading: Bool = true
    @State private var loadError: String? = nil

    @State private var isValidating: Bool = false
    @State private var validationResult: DockerComposeValidateResult? = nil

    @State private var isSaving: Bool = false
    @State private var pullBeforeUp: Bool = false
    @State private var removeOrphans: Bool = true
    @State private var saveBannerSuccess: Bool = false
    @State private var saveBannerMessage: String? = nil
    @State private var commandOutput: String = ""

    @State private var showDiscardConfirm: Bool = false

    private var yamlFileName: String {
        let base = URL(fileURLWithPath: project.composeFile).lastPathComponent
        return base.isEmpty ? "docker-compose.yml" : base
    }

    private var isYamlDirty: Bool { draftYaml != originalYaml }
    private var isEnvDirty: Bool { draftEnv != originalEnv }
    private var hasUnsavedChanges: Bool { isYamlDirty || isEnvDirty }
    private var isBusy: Bool { isLoading || isValidating || isSaving }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在从宿主机读取 \(yamlFileName)…")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let err = loadError {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.largeTitle)
                            .foregroundStyle(Color.red)
                        Text("读取文件失败")
                            .font(.headline)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Button("重试") {
                            Task { await loadFile() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    topFileBar
                    statusBanners
                    editorArea
                    bottomActionBar
                }
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("\(project.projectName) · Compose")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(hasUnsavedChanges ? "取消" : "关闭") {
                        if hasUnsavedChanges && !isSaving {
                            showDiscardConfirm = true
                        } else {
                            dismiss()
                        }
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await runValidation() }
                    } label: {
                        if isValidating {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("检测", systemImage: "checkmark.shield")
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                    .disabled(isBusy)
                }
            }
            .task {
                await loadFile()
            }
            .interactiveDismissDisabled(hasUnsavedChanges || isSaving)
            .confirmationDialog("放弃未保存的修改？", isPresented: $showDiscardConfirm, titleVisibility: .visible) {
                Button("放弃修改并关闭", role: .destructive) { dismiss() }
                Button("继续编辑", role: .cancel) {}
            }
        }
    }

    // MARK: - Top File Switcher Bar

    private var topFileBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("编辑文件", selection: $activeTab) {
                Text(isYamlDirty ? "\(yamlFileName) *" : yamlFileName)
                    .tag(ActiveFileTab.yaml)
                Text(envTabTitle)
                    .tag(ActiveFileTab.env)
            }
            .pickerStyle(.segmented)

            HStack(spacing: 8) {
                Text(activeTab == .yaml ? project.composeFile : (resolvedEnvPath.isEmpty ? ".env" : resolvedEnvPath))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if hasUnsavedChanges {
                    Button("还原") {
                        draftYaml = originalYaml
                        draftEnv = originalEnv
                        validationResult = nil
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.orange)
                    .disabled(isBusy)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(AppTheme.card)
    }

    private var envTabTitle: String {
        if isEnvDirty { return ".env *" }
        return envExistsOnHost ? ".env" : ".env (新建)"
    }

    // MARK: - Validation & Execution Result Banners

    @ViewBuilder
    private var statusBanners: some View {
        if let val = validationResult {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: val.valid ? "checkmark.shield.fill" : "xmark.shield.fill")
                    .foregroundStyle(val.valid ? Color.green : Color.red)
                Text(val.message)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(val.valid ? Color.green : Color.red)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    validationResult = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background((val.valid ? Color.green : Color.red).opacity(0.12))
        }

        if let msg = saveBannerMessage {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: saveBannerSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(saveBannerSuccess ? Color.green : Color.red)
                    Text(msg)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(saveBannerSuccess ? Color.green : Color.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        saveBannerMessage = nil
                        commandOutput = ""
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                }
                if !commandOutput.isEmpty {
                    ScrollView {
                        Text(commandOutput)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Color(red: 0.90, green: 0.93, blue: 0.96))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 110)
                    .padding(8)
                    .background(Color(red: 0.055, green: 0.067, blue: 0.090), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background((saveBannerSuccess ? Color.green : Color.red).opacity(0.1))
        }
    }

    // MARK: - Monospaced Editor Area

    private var editorArea: some View {
        ZStack(alignment: .topLeading) {
            Color(red: 0.06, green: 0.072, blue: 0.095)

            if activeTab == .yaml {
                TextEditor(text: $draftYaml)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(Color(red: 0.92, green: 0.95, blue: 0.98))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .onChange(of: draftYaml) { _ in
                        if validationResult != nil {
                            validationResult = nil
                        }
                    }
            } else {
                TextEditor(text: $draftEnv)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(Color(red: 0.92, green: 0.95, blue: 0.98))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .onChange(of: draftEnv) { _ in
                        if validationResult != nil {
                            validationResult = nil
                        }
                    }

                if draftEnv.isEmpty {
                    Text("# 示例：\nTZ=Asia/Shanghai\nPORT=8080")
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.32))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 14)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Bottom Options & Save Actions Bar

    private var bottomActionBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 14) {
                Toggle(isOn: $pullBeforeUp) {
                    Text("先拉取镜像 (pull)")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)

                Toggle(isOn: $removeOrphans) {
                    Text("清理孤立容器")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
            }

            HStack(spacing: 10) {
                Button {
                    Task { await save(applyUpdate: false) }
                } label: {
                    HStack(spacing: 5) {
                        if isSaving {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "square.and.arrow.down")
                        }
                        Text("仅保存")
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .disabled(isBusy)

                Button {
                    Task { await save(applyUpdate: true) }
                } label: {
                    HStack(spacing: 5) {
                        if isSaving {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        }
                        Text("保存并更新")
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .disabled(isBusy)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(AppTheme.card)
    }

    // MARK: - Actions

    private func loadFile() async {
        isLoading = true
        loadError = nil
        do {
            let res = try await store.readComposeFile(project: project)
            originalYaml = res.content
            draftYaml = res.content
            originalEnv = res.envContent
            draftEnv = res.envContent
            envExistsOnHost = res.envExists
            resolvedEnvPath = res.envPath
        } catch {
            loadError = error.localizedDescription
        }
        isLoading = false
    }

    private func runValidation() async {
        isValidating = true
        saveBannerMessage = nil
        do {
            let shouldIncludeEnv = isEnvDirty || envExistsOnHost
            let res = try await store.validateComposeFile(
                project: project,
                content: draftYaml,
                envContent: draftEnv,
                includeEnv: shouldIncludeEnv
            )
            validationResult = res
        } catch {
            validationResult = DockerComposeValidateResult()
            validationResult?.valid = false
            validationResult?.message = error.localizedDescription
        }
        isValidating = false
    }

    private func save(applyUpdate: Bool) async {
        isSaving = true
        saveBannerMessage = nil
        commandOutput = ""

        // Save .env whenever user edited it (even creating a new one).
        let shouldSaveEnv = isEnvDirty

        do {
            let res = try await store.saveComposeFile(
                project: project,
                content: draftYaml,
                envContent: draftEnv,
                saveEnv: shouldSaveEnv,
                applyUpdate: applyUpdate,
                pullBeforeUp: pullBeforeUp,
                removeOrphans: removeOrphans
            )
            if res.saved {
                originalYaml = draftYaml
                if shouldSaveEnv {
                    originalEnv = draftEnv
                    envExistsOnHost = true
                }
                validationResult = DockerComposeValidateResult()
                validationResult?.valid = true
                validationResult?.message = "检测通过并已备份原文件为 .bak"
            }

            saveBannerSuccess = res.ok
            saveBannerMessage = res.message
            commandOutput = res.output
        } catch {
            saveBannerSuccess = false
            saveBannerMessage = error.localizedDescription
        }
        isSaving = false
    }
}
