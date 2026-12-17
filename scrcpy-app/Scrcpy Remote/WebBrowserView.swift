//
//  WebBrowserView.swift
//  Scrcpy Remote
//
//  Full-screen multi-tab intranet browser with editable address bar,
//  Tailscale SOCKS5 / WLAN routing toggle, PC desktop mode, pinch zoom,
//  quick zoom presets, self-signed HTTPS support, and Liquid Glass tab switcher.
//

import SwiftUI
import WebKit
import UIKit

// MARK: - Live WKWebView Host (zero reload when switching tabs)

private struct LiveWebViewHost: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: .zero)
        container.backgroundColor = .systemBackground
        attach(webView, to: container)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if uiView.subviews.first !== webView {
            for sub in uiView.subviews {
                sub.removeFromSuperview()
            }
            attach(webView, to: uiView)
        }
    }

    private func attach(_ wv: WKWebView, to container: UIView) {
        wv.removeFromSuperview()
        wv.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: container.topAnchor),
            wv.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])
    }
}

// MARK: - Main Multi-Tab Web Browser View

struct WebBrowserView: View {
    @StateObject private var tabManager: WebBrowserTabManager
    @Environment(\.dismiss) private var dismiss

    @State private var addressText: String = ""
    @FocusState private var isAddressFocused: Bool
    @State private var showingTabSwitcher: Bool = false
    @State private var isLandscape: Bool = false
    @State private var didManuallyLockOrientation: Bool = false

    init(sessionModel: ScrcpySessionModel) {
        _tabManager = StateObject(wrappedValue: WebBrowserTabManager(sessionModel: sessionModel))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(UIColor.systemBackground).ignoresSafeArea()

                VStack(spacing: 0) {
                    topAddressBar

                    ZStack {
                        if let tab = tabManager.activeTab {
                            ActiveWebTabContent(
                                tab: tab,
                                useTailscale: tabManager.useTailscale,
                                onRetry: { tabManager.reloadOrStop() },
                                onToggleScheme: { tabManager.toggleProtocolSchemeOnActiveTab() },
                                onToggleRoute: { tabManager.toggleRouteMode() }
                            )
                        } else {
                            Color(UIColor.systemBackground)
                        }

                        if tabManager.isPreparingRoute {
                            routeLoadingOverlay
                        } else if let routeErr = tabManager.routeErrorMessage {
                            routeErrorOverlay(message: routeErr)
                        }

                        if let toast = tabManager.toastMessage {
                            VStack {
                                Text(toast)
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(Capsule().fill(Color.black.opacity(0.76)))
                                    .padding(.top, 12)
                                Spacer()
                            }
                            .allowsHitTesting(false)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    bottomToolbar
                }
            }
            .onAppear {
                isLandscape = currentSceneIsLandscape()
                addressText = tabManager.sessionModel.webTargetURL?.absoluteString ?? ""
                tabManager.start()
            }
            .onChange(of: geo.size) { _ in
                isLandscape = currentSceneIsLandscape()
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .onDisappear {
            restoreOrientationIfNeeded()
            tabManager.teardown()
        }
        .onChange(of: tabManager.activeTabId) { _ in
            if !isAddressFocused, let url = tabManager.activeTab?.urlString {
                addressText = url
            }
        }
        .sheet(isPresented: $showingTabSwitcher) {
            WebTabSwitcherSheet(
                tabManager: tabManager,
                onSelectTab: { tab in
                    tabManager.selectTab(tab)
                    addressText = tab.urlString
                    showingTabSwitcher = false
                },
                onNewTab: {
                    let newTab = tabManager.openNewTab(url: tabManager.sessionModel.webTargetURL, switchToTab: true)
                    addressText = newTab.urlString
                    showingTabSwitcher = false
                }
            )
        }
    }

    // MARK: - Top Address Bar

    private var topAddressBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                // Tailscale / WLAN route indicator pill (tap to toggle)
                Button(action: {
                    isAddressFocused = false
                    tabManager.toggleRouteMode()
                }) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(tabManager.useTailscale ? Color.cyan : Color.green)
                            .frame(width: 6.5, height: 6.5)
                        Text(tabManager.useTailscale ? "TS" : "WLAN")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .foregroundColor(tabManager.useTailscale ? .cyan : .green)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill((tabManager.useTailscale ? Color.cyan : Color.green).opacity(0.14))
                    )
                }
                .disabled(tabManager.isPreparingRoute)

                // Editable URL field
                HStack(spacing: 6) {
                    Image(systemName: (tabManager.activeTab?.isSecure == true) ? "lock.fill" : "globe")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor((tabManager.activeTab?.isSecure == true) ? .green : .secondary)

                    TextField(
                        LocalizedStringKey("Enter intranet URL or IP"),
                        text: $addressText
                    )
                    .font(.system(size: 13.5, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($isAddressFocused)
                    .onSubmit {
                        isAddressFocused = false
                        tabManager.loadURLString(addressText)
                    }

                    if isAddressFocused && !addressText.isEmpty {
                        Button(action: { addressText = "" }) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundColor(.secondary)
                        }
                    } else if let tab = tabManager.activeTab {
                        ActiveTabInlineBadge(tab: tab)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color(UIColor.secondarySystemFill))
                )

                // Manual Portrait / Landscape rotation toggle button
                Button(action: {
                    isAddressFocused = false
                    toggleScreenOrientation()
                }) {
                    Image(systemName: isLandscape ? "rotate.left" : "rotate.right")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(isLandscape ? .orange : .primary)
                        .frame(width: 28, height: 28)
                        .background(
                            Circle()
                                .fill(isLandscape ? Color.orange.opacity(0.16) : Color(UIColor.secondarySystemFill))
                        )
                }
                .accessibilityLabel(NSLocalizedString("Rotate Screen", comment: ""))

                // Close browser button
                Button(action: {
                    isAddressFocused = false
                    restoreOrientationIfNeeded()
                    tabManager.teardown()
                    dismiss()
                }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.red.opacity(0.80)))
                }
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, isLandscape ? 4 : 7)

            if let tab = tabManager.activeTab {
                ActiveTabProgressBar(tab: tab, syncedAddress: $addressText, isAddressFocused: isAddressFocused)
            } else {
                Divider()
            }
        }
        .background(.ultraThinMaterial)
    }

    // MARK: - Bottom Toolbar

    private var bottomToolbar: some View {
        VStack(spacing: 0) {
            Divider()
            if let tab = tabManager.activeTab {
                ActiveTabBottomControls(
                    tab: tab,
                    tabCount: tabManager.tabs.count,
                    useTailscale: tabManager.useTailscale,
                    isLandscape: isLandscape,
                    onBack: { tabManager.goBack() },
                    onForward: { tabManager.goForward() },
                    onReloadOrStop: { tabManager.reloadOrStop() },
                    onNewTab: {
                        let newTab = tabManager.openNewTab(url: tabManager.sessionModel.webTargetURL, switchToTab: true)
                        addressText = newTab.urlString
                    },
                    onShowTabs: { showingTabSwitcher = true },
                    onToggleDesktop: { tabManager.toggleDesktopMode() },
                    onToggleOrientation: { toggleScreenOrientation() },
                    onSetZoom: { tabManager.setPageZoom($0) },
                    onCopyURL: { tabManager.copyCurrentURL() },
                    onToggleRoute: { tabManager.toggleRouteMode() },
                    onClearData: { tabManager.clearCookiesAndCache() }
                )
            }
        }
        .background(.ultraThinMaterial)
    }

    // MARK: - Route Overlays

    private var routeLoadingOverlay: some View {
        VStack(spacing: 12) {
            ProgressView()
                .scaleEffect(1.1)
                .tint(.orange)
            Text(tabManager.routeStatusMessage.isEmpty ? NSLocalizedString("Connecting to Tailscale...", comment: "") : tabManager.routeStatusMessage)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.primary)
            Text(tabManager.sessionModel.webTargetURL?.absoluteString ?? tabManager.sessionModel.hostReal)
                .font(.caption.monospaced())
                .foregroundColor(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            Button(NSLocalizedString("Cancel", comment: "")) {
                tabManager.teardown()
                dismiss()
            }
            .font(.footnote.weight(.medium))
            .foregroundColor(.red)
            .padding(.top, 4)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .liquidGlassCard(cornerRadius: 20, tint: .orange, tintOpacity: 0.10)
        .padding(24)
    }

    private func routeErrorOverlay(message: String) -> some View {
        VStack(spacing: 12) {
            LiquidGlassIconBadge(systemName: "exclamationmark.triangle.fill", color: .red, size: 46, iconSize: 20, cornerRadius: 14)
            Text(NSLocalizedString("Connection Failed", comment: ""))
                .font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(5)

            HStack(spacing: 10) {
                Button(action: {
                    tabManager.toggleRouteMode()
                }) {
                    Text(tabManager.useTailscale ? "WLAN" : "Tailscale")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Color.secondary.opacity(0.18)))
                }

                Button(action: {
                    tabManager.retryRouteSetup()
                }) {
                    Text(NSLocalizedString("Retry", comment: ""))
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Color.orange))
                }
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
        .liquidGlassCard(cornerRadius: 22, tint: .red, tintOpacity: 0.10)
        .padding(24)
    }

    // MARK: - Orientation Control

    private func currentSceneIsLandscape() -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let active = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first {
            return active.interfaceOrientation.isLandscape
        }
        return UIScreen.main.bounds.width > UIScreen.main.bounds.height
    }

    private func toggleScreenOrientation() {
        let targetLandscape = !isLandscape
        didManuallyLockOrientation = true
        let targetMask: UIInterfaceOrientationMask = targetLandscape ? .landscape : .portrait
        let requestMask: UIInterfaceOrientationMask = targetLandscape ? .landscapeRight : .portrait

        AppOrientationDelegate.orientationLock = targetMask
        applyOrientationUpdate(requestedMask: requestMask)
        isLandscape = targetLandscape
        tabManager.showToast(
            targetLandscape
                ? NSLocalizedString("Switched to Landscape", comment: "")
                : NSLocalizedString("Switched to Portrait", comment: "")
        )
    }

    private func restoreOrientationIfNeeded() {
        let wasLocked = didManuallyLockOrientation || AppOrientationDelegate.orientationLock != nil
        didManuallyLockOrientation = false
        AppOrientationDelegate.orientationLock = nil
        guard wasLocked else { return }
        applyOrientationUpdate(requestedMask: .portrait)
    }

    private func applyOrientationUpdate(requestedMask: UIInterfaceOrientationMask) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows {
                var vc = window.rootViewController
                while let current = vc {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    vc = current.presentedViewController
                }
            }
            if scene.activationState == .foregroundActive || scenes.count == 1 {
                let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: requestedMask)
                scene.requestGeometryUpdate(prefs) { error in
                    print("⚠️ [WebBrowserView] Orientation update error: \(error.localizedDescription)")
                }
            }
        }
    }
}

// MARK: - Reactive Active Tab Subviews

private struct ActiveWebTabContent: View {
    @ObservedObject var tab: WebBrowserTab
    let useTailscale: Bool
    let onRetry: () -> Void
    let onToggleScheme: () -> Void
    let onToggleRoute: () -> Void

    var body: some View {
        ZStack {
            LiveWebViewHost(webView: tab.webView)

            if let err = tab.lastError, !tab.isLoading {
                VStack(spacing: 12) {
                    LiquidGlassIconBadge(systemName: "wifi.exclamationmark", color: .orange, size: 44, iconSize: 20, cornerRadius: 14)
                    Text(NSLocalizedString("Page Load Failed", comment: ""))
                        .font(.headline)
                    Text(err)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)

                    HStack(spacing: 10) {
                        Button(action: onToggleScheme) {
                            Text(tab.isSecure ? "HTTP" : "HTTPS")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(Color.secondary.opacity(0.18)))
                        }

                        Button(action: onToggleRoute) {
                            Text(useTailscale ? "WLAN" : "Tailscale")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(Color.secondary.opacity(0.18)))
                        }

                        Button(action: onRetry) {
                            Text(NSLocalizedString("Retry", comment: ""))
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(Color.orange))
                        }
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .liquidGlassCard(cornerRadius: 20, tint: .orange, tintOpacity: 0.10)
                .padding(24)
            }
        }
    }
}

private struct ActiveTabInlineBadge: View {
    @ObservedObject var tab: WebBrowserTab

    var body: some View {
        Text(tab.isDesktopMode ? "PC" : "M")
            .font(.system(size: 9.5, weight: .bold, design: .rounded))
            .foregroundColor(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
    }
}

private struct ActiveTabProgressBar: View {
    @ObservedObject var tab: WebBrowserTab
    @Binding var syncedAddress: String
    let isAddressFocused: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            Divider()
            if tab.isLoading {
                GeometryReader { geo in
                    Rectangle()
                        .fill(Color.orange)
                        .frame(width: max(12, geo.size.width * CGFloat(tab.estimatedProgress)), height: 2)
                        .animation(.easeOut(duration: 0.15), value: tab.estimatedProgress)
                }
                .frame(height: 2)
            }
        }
        .frame(height: 2)
        .onChange(of: tab.urlString) { newURL in
            if !isAddressFocused && !newURL.isEmpty {
                syncedAddress = newURL
            }
        }
    }
}

private struct ActiveTabBottomControls: View {
    @ObservedObject var tab: WebBrowserTab
    let tabCount: Int
    let useTailscale: Bool
    let isLandscape: Bool
    let onBack: () -> Void
    let onForward: () -> Void
    let onReloadOrStop: () -> Void
    let onNewTab: () -> Void
    let onShowTabs: () -> Void
    let onToggleDesktop: () -> Void
    let onToggleOrientation: () -> Void
    let onSetZoom: (Double) -> Void
    let onCopyURL: () -> Void
    let onToggleRoute: () -> Void
    let onClearData: () -> Void

    var body: some View {
        HStack {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 40, height: 38)
            }
            .disabled(!tab.canGoBack)
            .opacity(tab.canGoBack ? 1.0 : 0.35)

            Spacer()

            Button(action: onForward) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 40, height: 38)
            }
            .disabled(!tab.canGoForward)
            .opacity(tab.canGoForward ? 1.0 : 0.35)

            Spacer()

            Button(action: onReloadOrStop) {
                Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 40, height: 38)
            }

            Spacer()

            Button(action: onNewTab) {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 40, height: 38)
            }

            Spacer()

            Button(action: onShowTabs) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.primary.opacity(0.85), lineWidth: 1.6)
                        .frame(width: 22, height: 22)
                    Text("\(tabCount)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundColor(.primary)
                }
                .frame(width: 40, height: 38)
            }
            .accessibilityLabel("Tabs")

            Spacer()

            Menu {
                Button(action: onToggleDesktop) {
                    Label(
                        tab.isDesktopMode
                            ? NSLocalizedString("Switch to Mobile Site", comment: "")
                            : NSLocalizedString("Switch to PC Desktop Site", comment: ""),
                        systemImage: tab.isDesktopMode ? "iphone" : "desktopcomputer"
                    )
                }

                Button(action: onToggleOrientation) {
                    Label(
                        isLandscape
                            ? NSLocalizedString("Switch to Portrait", comment: "")
                            : NSLocalizedString("Switch to Landscape", comment: ""),
                        systemImage: isLandscape ? "rotate.left" : "rotate.right"
                    )
                }

                Menu {
                    ForEach([0.75, 1.0, 1.25, 1.5], id: \.self) { level in
                        Button(action: { onSetZoom(level) }) {
                            HStack {
                                Text("\(Int(round(level * 100)))%")
                                if abs(tab.pageZoom - level) < 0.01 {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label(
                        String(format: NSLocalizedString("Page Zoom (%d%%)", comment: ""), Int(round(tab.pageZoom * 100))),
                        systemImage: "magnifyingglass"
                    )
                }

                Button(action: onToggleRoute) {
                    Label(
                        useTailscale
                            ? NSLocalizedString("Switch to WLAN Direct", comment: "")
                            : NSLocalizedString("Switch to Tailscale Proxy", comment: ""),
                        systemImage: useTailscale ? "wifi" : "network"
                    )
                }

                Button(action: onCopyURL) {
                    Label(NSLocalizedString("Copy URL", comment: ""), systemImage: "doc.on.doc")
                }

                Divider()

                Button(role: .destructive, action: onClearData) {
                    Label(NSLocalizedString("Clear Cache & Cookies", comment: ""), systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 40, height: 38)
            }
        }
        .foregroundColor(.primary)
        .padding(.horizontal, 12)
        .padding(.vertical, isLandscape ? 1 : 4)
    }
}

// MARK: - Multi-Tab Switcher Sheet

private struct WebTabSwitcherSheet: View {
    @ObservedObject var tabManager: WebBrowserTabManager
    let onSelectTab: (WebBrowserTab) -> Void
    let onNewTab: () -> Void
    @Environment(\.dismiss) private var dismiss

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        NavigationView {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(tabManager.tabs) { tab in
                        WebTabCardView(
                            tab: tab,
                            isActive: tab.id == tabManager.activeTabId,
                            onSelect: { onSelectTab(tab) },
                            onClose: { tabManager.closeTab(tab) }
                        )
                    }
                }
                .padding(16)
            }
            .navigationTitle(String(format: NSLocalizedString("Tabs (%d)", comment: ""), tabManager.tabs.count))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(NSLocalizedString("Close All", comment: ""), role: .destructive) {
                        tabManager.closeAllTabs()
                    }
                    .disabled(tabManager.tabs.count <= 1)
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button(action: onNewTab) {
                        Image(systemName: "plus")
                    }
                    Button(NSLocalizedString("Done", comment: "")) {
                        dismiss()
                    }
                }
            }
        }
    }
}

private struct WebTabCardView: View {
    @ObservedObject var tab: WebBrowserTab
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: onSelect) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: tab.isSecure ? "lock.fill" : "globe")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(tab.isSecure ? .green : .orange)
                        Text(tab.isDesktopMode ? "PC" : "Mobile")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundColor(.secondary)
                        if tab.isLoading {
                            ProgressView()
                                .scaleEffect(0.65)
                        }
                        Spacer()
                    }
                    .padding(.trailing, 22)

                    Text(tab.title.isEmpty ? NSLocalizedString("New Tab", comment: "") : tab.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    Spacer(minLength: 4)

                    Text(tab.urlString.isEmpty ? "about:blank" : tab.urlString)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
                .padding(12)
                .liquidGlassCard(
                    cornerRadius: 16,
                    tint: isActive ? .orange : .secondary,
                    tintOpacity: isActive ? 0.16 : 0.06
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(isActive ? Color.orange : Color.clear, lineWidth: 1.8)
                )
            }
            .buttonStyle(.plain)

            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundColor(.secondary)
                    .padding(8)
            }
        }
    }
}
