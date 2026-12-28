//
//  SSHTerminalView.swift
//  Scrcpy Remote
//
//  Full-screen interactive SSH terminal built on SwiftTerm with Liquid Glass chrome,
//  theme switcher, pinch font zoom, mobile extra-keys bar, quick commands drawer,
//  TOFU host-key mismatch confirmation, and one-tap reconnect.
//

import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import ObjectiveC
import SwiftTerm

// MARK: - SwiftTerm UIViewRepresentable Wrapper

/// Subclass of SwiftTerm's `TerminalView` that keeps iOS continuous Backspace
/// working smoothly (both repeated taps and press-and-hold auto-repeat).
///
/// SwiftTerm 1.21.0 backs `UITextInput` with a small local `textInputStorage`
/// shadow buffer and declares `hasText` as `public` (`!textInputStorage.isEmpty`).
/// Once deleting drains that buffer to `offset == 0` (`beginningOfDocument`),
/// iOS 16/17/18 `UIKeyboardImpl` sees an empty document inside `textDidChange`
/// and immediately halts Backspace auto-repeat — even when `hasText` is forced
/// to `true`.
///
/// Solution (matching `ScrcpyBackspaceTextField` in VNC/RDP):
/// 1) Inject ObjC `hasText` getter -> `true` on this subclass.
/// 2) Before `super.deleteBackward()` when `cursorOffset <= 1` (and no IME
///    `markedTextRange` or Ctrl/Alt modifier is active), silently pre-arm
///    invisible zero-width space sentinels (`\u{200B}`) into `UITextInput`
///    while suppressing `terminalDelegate.send` so `offset` drops `2 -> 1`
///    and NEVER hits `0` (`beginningOfDocument`) during `textDidChange`.
fileprivate final class SSHTerminalViewControl: TerminalView {
    private static let backspaceSentinel = "\u{200B}"

    /// True while silently inserting an invisible UITextInput sentinel character
    /// so `Coordinator.send(source:data:)` drops it instead of sending it over SSH.
    var isSuppressingSentinelSend: Bool = false

    private static let installHasTextOverrideOnce: Void = {
        let selector = NSSelectorFromString("hasText")
        let block: @convention(block) (AnyObject) -> Bool = { _ in true }
        let imp = imp_implementationWithBlock(block)
        if let superMethod = class_getInstanceMethod(TerminalView.self, selector),
           let typeEncoding = method_getTypeEncoding(superMethod) {
            class_addMethod(SSHTerminalViewControl.self, selector, imp, typeEncoding)
        } else {
            class_addMethod(SSHTerminalViewControl.self, selector, imp, "B@:")
        }
    }()

    static func installWorkarounds() {
        _ = installHasTextOverrideOnce
    }

    private var currentCursorOffset: Int {
        guard let start = selectedTextRange?.start else { return 0 }
        return offset(from: beginningOfDocument, to: start)
    }

    func ensureBackspaceSentinel(minOffset: Int = 1) {
        guard markedTextRange == nil,
              !controlModifier,
              !metaModifier,
              selectedTextRange?.isEmpty != false else {
            return
        }
        let cur = currentCursorOffset
        guard cur < minOffset else { return }

        let needed = minOffset - cur
        let padding = String(repeating: Self.backspaceSentinel, count: needed)
        isSuppressingSentinelSend = true
        defer { isSuppressingSentinelSend = false }
        insertText(padding)
    }

    override func deleteBackward() {
        if markedTextRange == nil,
           !controlModifier,
           !metaModifier,
           selectedTextRange?.isEmpty != false,
           currentCursorOffset <= 1 {
            ensureBackspaceSentinel(minOffset: 2)
        }
        super.deleteBackward()
    }

    private var hasLoggedSelectionMirror: Bool = false

    private static func unwrapOptional(_ value: Any) -> Any? {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .optional else { return value }
        return mirror.children.first?.value
    }

    private static func inspectSelectionObjectForActive(_ raw: Any) -> Bool {
        guard let service = unwrapOptional(raw) else { return false }
        var sm: Mirror? = Mirror(reflecting: service)
        while let current = sm {
            for child in current.children {
                guard let label = child.label else { continue }
                let lower = label.lowercased()
                if lower == "active" || lower == "_active" ||
                   lower == "isactive" || lower == "_isactive" ||
                   lower == "hasselectionrange" || lower == "_hasselectionrange" {
                    if let flag = unwrapOptional(child.value) as? Bool {
                        return flag
                    }
                }
            }
            sm = current.superclassMirror
        }
        return false
    }

    /// Detects whether SwiftTerm currently has an active text selection (handles visible).
    /// Checks `SelectionService` backing properties (`_active` / `active`), handle subviews/layers,
    /// and active handle/long-press gestures across all SwiftTerm 1.x versions.
    var isTerminalSelectionActive: Bool {
        if let selRange = selectedTextRange, !selRange.isEmpty {
            return true
        }

        // 1. Inspect SwiftTerm's `selection` (SelectionService) via Mirror
        var mirror: Mirror? = Mirror(reflecting: self)
        var selectionObj: Any? = nil
        while let current = mirror {
            for child in current.children {
                guard let label = child.label else { continue }
                let lower = label.lowercased()

                if lower == "selection" || lower == "_selection" {
                    selectionObj = Self.unwrapOptional(child.value)
                    if Self.inspectSelectionObjectForActive(child.value) {
                        return true
                    }
                } else if (lower.contains("selection") || lower.contains("handle")) &&
                          (lower.contains("drag") || lower.contains("active")) {
                    if let flag = Self.unwrapOptional(child.value) as? Bool, flag {
                        return true
                    }
                    if lower.contains("drag"), Self.unwrapOptional(child.value) != nil {
                        return true
                    }
                }
            }
            mirror = current.superclassMirror
        }

        // 2. Check visible selection/handle subviews or sublayers added by SwiftTerm
        for subview in subviews where !subview.isHidden && subview.alpha > 0.01 {
            let typeName = String(describing: type(of: subview)).lowercased()
            if typeName.contains("selection") || typeName.contains("handle") {
                return true
            }
        }
        if let sublayers = layer.sublayers {
            for sublayer in sublayers where !sublayer.isHidden && sublayer.opacity > 0.01 {
                let name = (sublayer.name ?? "").lowercased()
                let typeName = String(describing: type(of: sublayer)).lowercased()
                if name.contains("selection") || name.contains("handle") ||
                   typeName.contains("selection") || typeName.contains("handle") {
                    return true
                }
            }
        }

        // 3. Check active long-press gesture or handle-subview pan gesture
        for subview in subviews {
            for gr in subview.gestureRecognizers ?? [] {
                if (gr is UIPanGestureRecognizer || gr is UILongPressGestureRecognizer) &&
                   (gr.state == .began || gr.state == .changed) {
                    return true
                }
            }
        }
        for gr in gestureRecognizers ?? [] {
            if gr is UILongPressGestureRecognizer && (gr.state == .began || gr.state == .changed) {
                return true
            }
        }

        if !hasLoggedSelectionMirror, let svc = selectionObj {
            hasLoggedSelectionMirror = true
            let fields = Mirror(reflecting: svc).children.compactMap { child -> String? in
                guard let label = child.label else { return nil }
                return "\(label)=\(child.value)"
            }.joined(separator: ", ")
            let subNames = subviews.map { "\(type(of: $0))(hidden=\($0.isHidden))" }.joined(separator: ", ")
            print("[SSHLoupe] SelectionService fields: [\(fields)] | subviews: [\(subNames)]")
        }

        return false
    }
}

/// Passive non-interfering touch observer attached to the terminal container so we can
/// drive the magnifying loupe while the user drags SwiftTerm's left/right selection handles.
fileprivate final class SSHLoupeTouchObserverGestureRecognizer: UIGestureRecognizer {
    var onTouchEvent: ((UITouch, UIGestureRecognizer.State, Int) -> Void)?
    private weak var trackedTouch: UITouch?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        let totalTouches = event.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
        if totalTouches > 1 {
            if let existing = trackedTouch {
                onTouchEvent?(existing, .cancelled, totalTouches)
            }
            trackedTouch = nil
            state = .failed
            return
        }
        guard trackedTouch == nil, let touch = touches.first else { return }
        trackedTouch = touch
        state = .began
        onTouchEvent?(touch, .began, totalTouches)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        let totalTouches = event.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
        guard let tracked = trackedTouch else { return }
        if totalTouches > 1 {
            onTouchEvent?(tracked, .cancelled, totalTouches)
            trackedTouch = nil
            state = .cancelled
            return
        }
        guard touches.contains(tracked) else { return }
        state = .changed
        onTouchEvent?(tracked, .changed, totalTouches)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        onTouchEvent?(tracked, .ended, 0)
        trackedTouch = nil
        state = .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        onTouchEvent?(tracked, .cancelled, 0)
        trackedTouch = nil
        state = .cancelled
    }

    override func reset() {
        super.reset()
        trackedTouch = nil
    }
}

/// Native iOS-style magnifying loupe overlay shown above the user's finger when
/// dragging SwiftTerm's left/right text selection handles.
fileprivate final class SSHSelectionLoupeView: UIView {
    private let loupeSize = CGSize(width: 152, height: 64)
    private let zoomScale: CGFloat = 1.85
    private let imageView = UIImageView()
    private let borderLayer = CAShapeLayer()
    private let topTick = UIView()
    private let bottomTick = UIView()
    private var isLoupeVisible = false
    private var lastRenderTime: CFAbsoluteTime = 0
    private var pendingRenderWorkItem: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: CGRect(origin: .zero, size: CGSize(width: 152, height: 64)))
        isUserInteractionEnabled = false
        isHidden = true
        alpha = 0

        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.32
        layer.shadowRadius = 11
        layer.shadowOffset = CGSize(width: 0, height: 5)

        let cornerRadius = loupeSize.height * 0.5
        imageView.frame = bounds
        imageView.contentMode = .scaleToFill
        imageView.layer.cornerRadius = cornerRadius
        imageView.layer.masksToBounds = true
        addSubview(imageView)

        borderLayer.frame = bounds
        borderLayer.path = UIBezierPath(roundedRect: bounds.insetBy(dx: 0.6, dy: 0.6), cornerRadius: cornerRadius - 0.6).cgPath
        borderLayer.fillColor = UIColor.clear.cgColor
        borderLayer.lineWidth = 1.25
        layer.addSublayer(borderLayer)

        // Subtle center alignment ticks (top & bottom edges) to mark exact finger X without obscuring glyphs
        let tickColor = UIColor.systemTeal.withAlphaComponent(0.9)
        topTick.frame = CGRect(x: loupeSize.width * 0.5 - 1.0, y: 2, width: 2.0, height: 6.5)
        topTick.layer.cornerRadius = 1.0
        topTick.backgroundColor = tickColor
        addSubview(topTick)

        bottomTick.frame = CGRect(x: loupeSize.width * 0.5 - 1.0, y: loupeSize.height - 8.5, width: 2.0, height: 6.5)
        bottomTick.layer.cornerRadius = 1.0
        bottomTick.backgroundColor = tickColor
        addSubview(bottomTick)

        applyTheme(isDark: true)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyTheme(isDark: Bool) {
        borderLayer.strokeColor = isDark
            ? UIColor.white.withAlphaComponent(0.32).cgColor
            : UIColor.black.withAlphaComponent(0.18).cgColor
        layer.shadowOpacity = isDark ? 0.42 : 0.24
    }

    func update(atHostPoint hostPoint: CGPoint, terminalView: TerminalView, hostView: UIView, backgroundColor: UIColor) {
        guard hostView.bounds.width > 0, hostView.bounds.height > 0 else { return }
        hostView.bringSubviewToFront(self)

        // Position loupe cleanly above the finger (flip below only near the very top edge)
        let halfW = loupeSize.width * 0.5
        let halfH = loupeSize.height * 0.5
        let marginX: CGFloat = 10
        let clampedX = min(max(hostPoint.x, halfW + marginX), max(halfW + marginX, hostView.bounds.width - halfW - marginX))
        let preferredY = hostPoint.y - 70
        let finalY: CGFloat = (preferredY - halfH < -16) ? min(hostView.bounds.height - halfH - 8, hostPoint.y + 66) : preferredY
        center = CGPoint(x: clampedX, y: finalY)

        if !isLoupeVisible {
            isLoupeVisible = true
            isHidden = false
            transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
            UIView.animate(withDuration: 0.14, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.6, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.alpha = 1.0
                self.transform = .identity
            }
        }

        let targetInVisibleTerminal = CGPoint(
            x: hostPoint.x - terminalView.frame.origin.x,
            y: hostPoint.y - terminalView.frame.origin.y
        )

        let now = CFAbsoluteTimeGetCurrent()
        let minInterval: CFAbsoluteTime = 0.025
        pendingRenderWorkItem?.cancel()

        let renderBlock = { [weak self, weak terminalView] in
            guard let self = self, let terminalView = terminalView, self.isLoupeVisible else { return }
            self.lastRenderTime = CFAbsoluteTimeGetCurrent()
            self.renderSnapshot(from: terminalView, visiblePoint: targetInVisibleTerminal, fillColor: backgroundColor)
        }

        if now - lastRenderTime >= minInterval {
            // Defer to next runloop tick so SwiftTerm finishes painting the updated selection highlight first
            let work = DispatchWorkItem(block: renderBlock)
            pendingRenderWorkItem = work
            DispatchQueue.main.async(execute: work)
        } else {
            let delay = minInterval - (now - lastRenderTime)
            let work = DispatchWorkItem(block: renderBlock)
            pendingRenderWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func hide() {
        pendingRenderWorkItem?.cancel()
        pendingRenderWorkItem = nil
        guard isLoupeVisible else { return }
        isLoupeVisible = false
        UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.alpha = 0
            self.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)
        } completion: { _ in
            if !self.isLoupeVisible {
                self.isHidden = true
                self.imageView.image = nil
            }
        }
    }

    private func renderSnapshot(from terminalView: TerminalView, visiblePoint: CGPoint, fillColor: UIColor) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: loupeSize, format: format)
        let snapshot = renderer.image { ctx in
            fillColor.setFill()
            ctx.fill(CGRect(origin: .zero, size: loupeSize))

            let cg = ctx.cgContext
            cg.interpolationQuality = .high
            cg.translateBy(x: loupeSize.width * 0.5, y: loupeSize.height * 0.5)
            cg.scaleBy(x: zoomScale, y: zoomScale)
            cg.translateBy(x: -visiblePoint.x, y: -visiblePoint.y)

            // Clip to just the small source area needed for the loupe for fast Core Animation rendering
            let srcW = loupeSize.width / zoomScale + 4
            let srcH = loupeSize.height / zoomScale + 4
            let clipRect = CGRect(
                x: visiblePoint.x - srcW * 0.5,
                y: visiblePoint.y - srcH * 0.5,
                width: srcW,
                height: srcH
            )
            cg.clip(to: clipRect)
            terminalView.layer.render(in: cg)
        }
        imageView.image = snapshot
    }
}

/// Lightweight container hosting `SSHTerminalViewControl` and the sibling `SSHSelectionLoupeView`
/// so snapshotting `terminalView.layer` never self-captures the floating loupe.
fileprivate final class SSHTerminalContainerView: UIView {
    let terminalView: SSHTerminalViewControl
    let loupeView = SSHSelectionLoupeView()

    init(terminalView: SSHTerminalViewControl) {
        self.terminalView = terminalView
        super.init(frame: .zero)
        clipsToBounds = false

        terminalView.frame = bounds
        terminalView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(terminalView)
        addSubview(loupeView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class SSHTerminalBridge {
    weak var terminalView: TerminalView?
}

struct SwiftTermViewRepresentable: UIViewRepresentable {
    let bridge: SSHTerminalBridge
    let theme: SSHTerminalTheme
    @Binding var fontSize: Double
    let onSend: (ArraySlice<UInt8>) -> Void
    let onResize: (Int, Int) -> Void
    let onTitleChanged: (String) -> Void
    let onCtrlModifierReset: () -> Void
    let onMetaModifierReset: () -> Void
    let onDoubleTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UIView {
        SSHTerminalViewControl.installWorkarounds()
        let tv = SSHTerminalViewControl(frame: .zero)
        // Disable SwiftTerm's built-in TerminalAccessory so it doesn't stack a
        // duplicate row above our SwiftUI extraKeysBar (and doesn't shadow tv.controlModifier).
        tv.inputAccessoryView = nil
        tv.terminalDelegate = context.coordinator
        tv.optionAsMetaKey = true
        tv.allowMouseReporting = true
        tv.keyboardAppearance = theme.isDark ? .dark : .light
        tv.autocorrectionType = .no
        tv.autocapitalizationType = .none
        tv.spellCheckingType = .no
        tv.smartQuotesType = .no
        tv.smartDashesType = .no
        tv.smartInsertDeleteType = .no

        applyAppearance(to: tv)

        let container = SSHTerminalContainerView(terminalView: tv)
        container.loupeView.applyTheme(isDark: theme.isDark)

        // Pinch-to-zoom font size gesture
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        pinch.cancelsTouchesInView = false
        tv.addGestureRecognizer(pinch)

        // Double-tap gesture to send Tab key (0x09) for shell auto-completion
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.numberOfTouchesRequired = 1
        doubleTap.cancelsTouchesInView = false
        doubleTap.delegate = context.coordinator
        for existing in tv.gestureRecognizers ?? [] {
            if let existingTap = existing as? UITapGestureRecognizer,
               existingTap.numberOfTapsRequired == 2,
               existingTap.numberOfTouchesRequired == 1 {
                existingTap.require(toFail: doubleTap)
            }
        }
        tv.addGestureRecognizer(doubleTap)
        context.coordinator.doubleTapGesture = doubleTap

        // Passive touch observer driving the magnifying loupe while dragging selection handles
        let loupeObserver = SSHLoupeTouchObserverGestureRecognizer()
        loupeObserver.cancelsTouchesInView = false
        loupeObserver.delaysTouchesBegan = false
        loupeObserver.delaysTouchesEnded = false
        loupeObserver.delegate = context.coordinator
        loupeObserver.onTouchEvent = { [weak coordinator = context.coordinator, weak container] touch, state, touchCount in
            guard let coordinator = coordinator, let container = container else { return }
            coordinator.handleSelectionLoupeTouch(touch, state: state, touchCount: touchCount, in: container)
        }
        container.addGestureRecognizer(loupeObserver)
        context.coordinator.loupeObserverGesture = loupeObserver

        bridge.terminalView = tv
        context.coordinator.observeModifierResets()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            let term = tv.getTerminal()
            context.coordinator.parent.onResize(term.cols, term.rows)
            _ = tv.becomeFirstResponder()
            tv.ensureBackspaceSentinel(minOffset: 1)
        }

        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let container = uiView as? SSHTerminalContainerView else { return }
        let tv = container.terminalView
        context.coordinator.parent = self
        bridge.terminalView = tv

        if context.coordinator.lastThemeId != theme.id || abs(context.coordinator.lastFontSize - fontSize) > 0.1 {
            applyAppearance(to: tv)
            container.loupeView.applyTheme(isDark: theme.isDark)
            context.coordinator.lastThemeId = theme.id
            context.coordinator.lastFontSize = fontSize
        }
    }

    private func applyAppearance(to tv: TerminalView) {
        let clampedFont = CGFloat(min(max(fontSize, 10.0), 24.0))
        tv.font = UIFont.monospacedSystemFont(ofSize: clampedFont, weight: .regular)
        tv.nativeForegroundColor = theme.foregroundUIColor
        tv.nativeBackgroundColor = theme.backgroundUIColor
        tv.backgroundColor = theme.backgroundUIColor
        tv.caretColor = theme.cursorUIColor
        tv.installColors(theme.swiftTermAnsiColors)
        tv.keyboardAppearance = theme.isDark ? .dark : .light
    }

    final class Coordinator: NSObject, TerminalViewDelegate, UIGestureRecognizerDelegate {
        var parent: SwiftTermViewRepresentable
        var lastThemeId: String = ""
        var lastFontSize: Double = 0
        weak var doubleTapGesture: UITapGestureRecognizer?
        weak var loupeObserverGesture: UIGestureRecognizer?
        private var pinchStartFontSize: Double = 14.0
        private var observers: [NSObjectProtocol] = []
        private var loupeTouchStartOffset: CGPoint = .zero
        private var loupeTouchStartPoint: CGPoint = .zero
        private var loupeWasSelectionActiveAtStart: Bool = false
        private var loupeActiveForCurrentTouch: Bool = false
        private var loupeLongPressArmWorkItem: DispatchWorkItem?

        init(_ parent: SwiftTermViewRepresentable) {
            self.parent = parent
            self.lastThemeId = parent.theme.id
            self.lastFontSize = parent.fontSize
        }

        deinit {
            loupeLongPressArmWorkItem?.cancel()
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        func observeModifierResets() {
            let nc = NotificationCenter.default
            let ctrlObs = nc.addObserver(forName: .terminalViewControlModifierReset, object: nil, queue: .main) { [weak self] _ in
                self?.parent.onCtrlModifierReset()
            }
            let metaObs = nc.addObserver(forName: .terminalViewMetaModifierReset, object: nil, queue: .main) { [weak self] _ in
                self?.parent.onMetaModifierReset()
            }
            observers = [ctrlObs, metaObs]
        }

        @objc func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
            switch recognizer.state {
            case .began:
                pinchStartFontSize = parent.fontSize
            case .changed:
                let scaled = (pinchStartFontSize * Double(recognizer.scale)).rounded()
                let clamped = min(max(scaled, 10.0), 24.0)
                if abs(clamped - parent.fontSize) >= 1.0 {
                    DispatchQueue.main.async {
                        self.parent.fontSize = clamped
                    }
                }
            default:
                break
            }
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            if let tv = recognizer.view as? SSHTerminalViewControl, tv.isTerminalSelectionActive {
                return
            }
            parent.onDoubleTap()
        }

        fileprivate func handleSelectionLoupeTouch(
            _ touch: UITouch,
            state: UIGestureRecognizer.State,
            touchCount: Int,
            in container: SSHTerminalContainerView
        ) {
            let tv = container.terminalView
            let loupe = container.loupeView
            let pointInHost = touch.location(in: container)
            let bgColor = parent.theme.backgroundUIColor

            switch state {
            case .began:
                loupeLongPressArmWorkItem?.cancel()
                loupeTouchStartOffset = tv.contentOffset
                loupeTouchStartPoint = pointInHost
                loupeWasSelectionActiveAtStart = tv.isTerminalSelectionActive
                loupeActiveForCurrentTouch = false

                // If selection is already active and the user holds a handle briefly (0.14s) without scrolling,
                // surface the loupe immediately so they can see the handle tip even before dragging.
                if loupeWasSelectionActiveAtStart {
                    let work = DispatchWorkItem { [weak self, weak container, weak touch] in
                        guard let self = self, let container = container, let touch = touch else { return }
                        guard touch.phase != .ended, touch.phase != .cancelled else { return }
                        let tv = container.terminalView
                        let scrolled = abs(tv.contentOffset.y - self.loupeTouchStartOffset.y) > 2.0
                            || abs(tv.contentOffset.x - self.loupeTouchStartOffset.x) > 2.0
                        guard !scrolled, tv.isTerminalSelectionActive else { return }
                        self.loupeActiveForCurrentTouch = true
                        container.loupeView.update(
                            atHostPoint: touch.location(in: container),
                            terminalView: tv,
                            hostView: container,
                            backgroundColor: self.parent.theme.backgroundUIColor
                        )
                    }
                    loupeLongPressArmWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
                }

            case .changed:
                if touchCount > 1 {
                    loupeLongPressArmWorkItem?.cancel()
                    loupeActiveForCurrentTouch = false
                    loupe.hide()
                    return
                }

                // If the scroll view actually scrolled, this is a scroll gesture — never show loupe.
                let scrolled = abs(tv.contentOffset.y - loupeTouchStartOffset.y) > 2.0
                    || abs(tv.contentOffset.x - loupeTouchStartOffset.x) > 2.0
                if scrolled {
                    loupeLongPressArmWorkItem?.cancel()
                    if loupeActiveForCurrentTouch {
                        loupeActiveForCurrentTouch = false
                        loupe.hide()
                    }
                    return
                }

                let selectionActive = tv.isTerminalSelectionActive
                let dx = pointInHost.x - loupeTouchStartPoint.x
                let dy = pointInHost.y - loupeTouchStartPoint.y
                let movedDistance = hypot(dx, dy)

                if selectionActive && (loupeActiveForCurrentTouch || movedDistance >= 2.0) {
                    loupeLongPressArmWorkItem?.cancel()
                    loupeActiveForCurrentTouch = true
                    loupe.update(
                        atHostPoint: pointInHost,
                        terminalView: tv,
                        hostView: container,
                        backgroundColor: bgColor
                    )
                } else if !selectionActive && loupeActiveForCurrentTouch {
                    loupeActiveForCurrentTouch = false
                    loupe.hide()
                }

            case .ended, .cancelled, .failed:
                loupeLongPressArmWorkItem?.cancel()
                loupeLongPressArmWorkItem = nil
                loupeActiveForCurrentTouch = false
                loupeWasSelectionActiveAtStart = false
                loupe.hide()

            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if gestureRecognizer === loupeObserverGesture || otherGestureRecognizer === loupeObserverGesture {
                return true
            }
            if gestureRecognizer === doubleTapGesture,
               let otherTap = otherGestureRecognizer as? UITapGestureRecognizer,
               otherTap.numberOfTapsRequired == 1 {
                return true
            }
            return false
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if gestureRecognizer === loupeObserverGesture {
                return false
            }
            return false
        }

        // MARK: - TerminalViewDelegate

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            parent.onResize(newCols, newRows)
        }

        func setTerminalTitle(source: TerminalView, title: String) {
            DispatchQueue.main.async {
                self.parent.onTitleChanged(title)
            }
        }

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) { }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            if let control = source as? SSHTerminalViewControl {
                if control.isSuppressingSentinelSend {
                    return
                }
                if data.count == 1, let first = data.first, first == 0x7F || first == 0x08 {
                    DispatchQueue.main.async {
                        control.ensureBackspaceSentinel(minOffset: 1)
                    }
                }
            }
            parent.onSend(data)
        }

        func scrolled(source: TerminalView, position: Double) { }

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            guard let url = URL(string: link),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                return
            }
            DispatchQueue.main.async {
                UIApplication.shared.open(url)
            }
        }

        func bell(source: TerminalView) {
            let generator = UINotificationFeedbackGenerator()
            generator.notificationOccurred(.warning)
        }

        func clipboardCopy(source: TerminalView, content: Data) {
            if let str = String(data: content, encoding: .utf8) {
                UIPasteboard.general.string = str
            }
        }

        func clipboardRead(source: TerminalView) -> Data? {
            return nil
        }

        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) { }

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) { }
    }
}

// MARK: - Main SSH Terminal Fullscreen View

struct SSHTerminalView: View {
    @StateObject private var clientManager: SSHClientManager
    @ObservedObject private var quickCommands = SSHQuickCommandStore.shared
    @ObservedObject private var extraKeyStore = SSHExtraKeyStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var selectedThemeId: String
    @State private var fontSize: Double
    @State private var ctrlActive: Bool = false
    @State private var ctrlLocked: Bool = false
    @State private var altActive: Bool = false
    @State private var lastCtrlTap: Date = .distantPast
    @State private var showingQuickCommands: Bool = false
    @State private var showingAppearancePopover: Bool = false
    @State private var showingHostKeyAlert: Bool = false
    @State private var hostKeyAlertDetails: (expected: String, actual: String, keyType: String)? = nil
    @State private var isKeyboardVisible: Bool = true
    @State private var toastMessage: String? = nil

    private let bridge = SSHTerminalBridge()

    init(sessionModel: ScrcpySessionModel) {
        _clientManager = StateObject(wrappedValue: SSHClientManager(sessionModel: sessionModel))
        _selectedThemeId = State(initialValue: sessionModel.sshOptions.themeId)
        _fontSize = State(initialValue: min(max(sessionModel.sshOptions.fontSize, 10.0), 24.0))
    }

    private var activeTheme: SSHTerminalTheme {
        SSHTerminalTheme.theme(for: selectedThemeId)
    }

    private var displayTitle: String {
        if !clientManager.terminalTitle.isEmpty {
            return clientManager.terminalTitle
        }
        let name = clientManager.sessionModel.sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? clientManager.activeEndpointLabel : name
    }

    var body: some View {
        ZStack {
            activeTheme.backgroundColor.ignoresSafeArea()

            VStack(spacing: 0) {
                topStatusBar

                ZStack {
                    SwiftTermViewRepresentable(
                        bridge: bridge,
                        theme: activeTheme,
                        fontSize: $fontSize,
                        onSend: { slice in
                            clientManager.sendBytes(slice)
                            if ctrlLocked {
                                DispatchQueue.main.async {
                                    bridge.terminalView?.controlModifier = true
                                }
                            }
                        },
                        onResize: { cols, rows in
                            clientManager.resize(cols: cols, rows: rows)
                        },
                        onTitleChanged: { title in
                            clientManager.terminalTitle = title
                        },
                        onCtrlModifierReset: {
                            if ctrlLocked {
                                bridge.terminalView?.controlModifier = true
                            } else {
                                ctrlActive = false
                            }
                        },
                        onMetaModifierReset: {
                            altActive = false
                        },
                        onDoubleTap: {
                            guard clientManager.state.isActive else { return }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            clientManager.sendBytes([0x09])
                        }
                    )
                    .padding(.horizontal, 4)

                    statusOverlayIfNeeded

                    if let toast = toastMessage {
                        VStack {
                            Text(toast)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(SwiftUI.Color.black.opacity(0.72)))
                                .padding(.top, 12)
                            Spacer()
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }

                extraKeysBar
            }
        }
        .preferredColorScheme(activeTheme.isDark ? .dark : .light)
        .onAppear {
            clientManager.onOutputData = { bytes in
                bridge.terminalView?.feed(byteArray: bytes[...])
            }
            let term = bridge.terminalView?.getTerminal()
            let cols = term?.cols ?? 80
            let rows = term?.rows ?? 24
            clientManager.connect(cols: cols, rows: rows)
        }
        .onDisappear {
            persistDisplayPreferences()
            clientManager.disconnect()
        }
        .onChange(of: selectedThemeId) { _ in
            persistDisplayPreferences()
        }
        .onChange(of: fontSize) { _ in
            persistDisplayPreferences()
        }
        .onChange(of: clientManager.state) { newState in
            if case .hostKeyMismatch(let expected, let actual, let keyType) = newState {
                hostKeyAlertDetails = (expected: expected, actual: actual, keyType: keyType)
                showingHostKeyAlert = true
            } else {
                showingHostKeyAlert = false
            }
        }
        .sheet(isPresented: $showingQuickCommands) {
            SSHQuickCommandsSheet(store: quickCommands) { cmd in
                let payload = cmd.sendEnter ? (cmd.command + "\n") : cmd.command
                clientManager.sendText(payload)
                showingQuickCommands = false
                _ = bridge.terminalView?.becomeFirstResponder()
            }
        }
        .sheet(isPresented: $showingAppearancePopover) {
            SSHAppearanceSheet(
                selectedThemeId: $selectedThemeId,
                fontSize: $fontSize
            )
        }
        .alert(
            Text("SSH Host Key Changed"),
            isPresented: $showingHostKeyAlert
        ) {
            Button(NSLocalizedString("Cancel", comment: ""), role: .cancel) {
                clientManager.disconnect()
                dismiss()
            }
            Button(NSLocalizedString("Trust & Connect", comment: ""), role: .destructive) {
                clientManager.reconnect(trustChangedHostKey: true)
            }
        } message: {
            if let details = hostKeyAlertDetails {
                Text("Host \(clientManager.activeEndpointLabel) presented a different \(details.keyType) key.\n\nPrevious:\n\(details.expected)\n\nNew:\n\(details.actual)\n\nOnly continue if you reinstalled or reconfigured this server.")
            } else {
                Text("Host key fingerprint changed.")
            }
        }
    }

    // MARK: - Top Status Bar

    private var topStatusBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 1) {
                    Text(displayTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(activeTheme.foregroundColor)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Text("\(clientManager.sessionModel.sshOptions.username)@\(clientManager.activeEndpointLabel)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundColor(activeTheme.foregroundColor.opacity(0.65))
                            .lineLimit(1)

                        if clientManager.isUsingTailscale {
                            Text("TS")
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .foregroundColor(.cyan)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(SwiftUI.Color.cyan.opacity(0.18)))
                        }
                    }
                }
            }

            Spacer(minLength: 6)

            Button(action: { showingQuickCommands = true }) {
                Image(systemName: "text.badge.star")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(activeTheme.foregroundColor.opacity(0.88))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(activeTheme.foregroundColor.opacity(0.10)))
            }
            .accessibilityLabel("Quick Commands")

            Button(action: { showingAppearancePopover = true }) {
                Image(systemName: "textformat.size")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(activeTheme.foregroundColor.opacity(0.88))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(activeTheme.foregroundColor.opacity(0.10)))
            }
            .accessibilityLabel("Appearance")

            Button(action: {
                clientManager.disconnect()
                dismiss()
            }) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(SwiftUI.Color.red.opacity(0.78)))
            }
            .accessibilityLabel("Disconnect")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(activeTheme.backgroundColor.opacity(0.96))
        .overlay(
            Rectangle()
                .fill(activeTheme.foregroundColor.opacity(0.12))
                .frame(height: 0.5),
            alignment: .bottom
        )
    }

    private var statusDotColor: SwiftUI.Color {
        switch clientManager.state {
        case .connected: return .green
        case .resolvingNetwork, .connecting: return .orange
        case .hostKeyMismatch: return .yellow
        case .disconnected, .failed, .idle: return .red
        }
    }

    // MARK: - Status / Reconnect Overlay

    @ViewBuilder
    private var statusOverlayIfNeeded: some View {
        switch clientManager.state {
        case .resolvingNetwork(let message):
            loadingCard(title: message, subtitle: clientManager.activeEndpointLabel)

        case .connecting:
            loadingCard(
                title: NSLocalizedString("Connecting via SSH...", comment: ""),
                subtitle: "\(clientManager.sessionModel.sshOptions.username)@\(clientManager.activeEndpointLabel)"
            )

        case .hostKeyMismatch:
            reconnectCard(
                icon: "key.fill",
                tint: .yellow,
                title: NSLocalizedString("SSH Host Key Changed", comment: ""),
                message: NSLocalizedString("The remote host key fingerprint has changed. Confirm to trust the new key and reconnect.", comment: ""),
                actionTitle: NSLocalizedString("Trust & Connect", comment: ""),
                action: {
                    clientManager.reconnect(trustChangedHostKey: true)
                }
            )

        case .disconnected(let reason):
            reconnectCard(
                icon: "bolt.slash.fill",
                tint: .orange,
                title: NSLocalizedString("Session Disconnected", comment: ""),
                message: reason ?? NSLocalizedString("The SSH connection was closed.", comment: "")
            )

        case .failed(let message):
            reconnectCard(
                icon: "exclamationmark.triangle.fill",
                tint: .red,
                title: NSLocalizedString("Connection Failed", comment: ""),
                message: message
            )

        default:
            EmptyView()
        }
    }

    private func loadingCard(title: String, subtitle: String) -> some View {
        VStack(spacing: 12) {
            ProgressView()
                .scaleEffect(1.1)
                .tint(.teal)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.primary)
            Text(subtitle)
                .font(.caption.monospaced())
                .foregroundColor(.secondary)
            Button(NSLocalizedString("Cancel", comment: "")) {
                clientManager.disconnect()
                dismiss()
            }
            .font(.footnote.weight(.medium))
            .foregroundColor(.red)
            .padding(.top, 4)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .liquidGlassCard(cornerRadius: 20, tint: .teal, tintOpacity: 0.10)
        .padding(24)
    }

    private func reconnectCard(
        icon: String,
        tint: SwiftUI.Color,
        title: String,
        message: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        VStack(spacing: 12) {
            LiquidGlassIconBadge(systemName: icon, color: tint, size: 46, iconSize: 20, cornerRadius: 14)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(5)

            HStack(spacing: 12) {
                Button(action: {
                    clientManager.disconnect()
                    dismiss()
                }) {
                    Text(NSLocalizedString("Close", comment: ""))
                        .font(.subheadline.weight(.medium))
                        .frame(minWidth: 84)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(SwiftUI.Color.secondary.opacity(0.18)))
                }

                Button(action: {
                    if let action = action {
                        action()
                    } else {
                        // Clear stale output before starting a fresh SSH session
                        let clearSeq = Array("\u{1B}[2J\u{1B}[3J\u{1B}[H".utf8)
                        bridge.terminalView?.feed(byteArray: clearSeq[...])
                        let term = bridge.terminalView?.getTerminal()
                        let cols = term?.cols ?? 80
                        let rows = term?.rows ?? 24
                        clientManager.connect(cols: cols, rows: rows)
                    }
                }) {
                    Text(actionTitle ?? NSLocalizedString("Reconnect", comment: ""))
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .frame(minWidth: 108)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(SwiftUI.Color.teal))
                }
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
        .liquidGlassCard(cornerRadius: 22, tint: tint, tintOpacity: 0.12)
        .padding(24)
    }

    // MARK: - Mobile Extra Keys Bar

    private var extraKeysBar: some View {
        HStack(spacing: 0) {
            if extraKeyStore.keys.isEmpty {
                Spacer(minLength: 0)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(extraKeyStore.keys) { key in
                            extraKeyButtonView(for: key)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
            }

            Divider()
                .frame(height: 22)
                .background(activeTheme.foregroundColor.opacity(0.18))

            Button(action: toggleKeyboard) {
                Image(systemName: isKeyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(activeTheme.foregroundColor.opacity(0.85))
                    .frame(width: 40, height: 34)
            }
        }
        .background(activeTheme.backgroundColor.opacity(0.96))
        .overlay(
            Rectangle()
                .fill(activeTheme.foregroundColor.opacity(0.14))
                .frame(height: 0.5),
            alignment: .top
        )
    }

    @ViewBuilder
    private func extraKeyButtonView(for key: SSHExtraKeyItem) -> some View {
        switch key.kind {
        case .ctrlModifier:
            extraKeyButton(
                ctrlLocked ? "\(key.label)*" : key.label,
                highlighted: ctrlActive || ctrlLocked
            ) {
                toggleCtrlModifier()
            }
        case .altModifier:
            extraKeyButton(key.label, highlighted: altActive) {
                altActive.toggle()
                bridge.terminalView?.metaModifier = altActive
            }
        case .paste:
            extraKeyButton(key.label) {
                if let text = UIPasteboard.general.string, !text.isEmpty {
                    clientManager.sendText(text)
                    showToast(NSLocalizedString("Pasted", comment: ""))
                }
            }
        case .rawBytes(let bytes):
            extraKeyButton(key.label) {
                sendRawBytes(bytes)
            }
        case .text(let str):
            extraKeyButton(key.label) {
                clientManager.sendText(str)
            }
        }
    }

    private func extraKeyButton(_ label: String, highlighted: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        }) {
            Text(label)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundColor(highlighted ? .white : activeTheme.foregroundColor)
                .padding(.horizontal, 10)
                .frame(minWidth: 36, minHeight: 32)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(highlighted ? SwiftUI.Color.teal : activeTheme.foregroundColor.opacity(0.12))
                )
        }
    }

    // MARK: - Actions & Helpers

    private func sendRawBytes(_ bytes: [UInt8]) {
        clientManager.sendBytes(bytes)
    }

    private func sendArrow(_ seq: String) {
        clientManager.sendText(seq)
    }

    private func toggleCtrlModifier() {
        let now = Date()
        let isDoubleTap = now.timeIntervalSince(lastCtrlTap) < 0.35
        lastCtrlTap = now

        if isDoubleTap {
            ctrlLocked.toggle()
            ctrlActive = ctrlLocked
        } else if ctrlLocked {
            ctrlLocked = false
            ctrlActive = false
        } else {
            ctrlActive.toggle()
        }
        bridge.terminalView?.controlModifier = ctrlActive || ctrlLocked
    }

    private func toggleKeyboard() {
        guard let tv = bridge.terminalView else { return }
        if tv.isFirstResponder {
            _ = tv.resignFirstResponder()
            isKeyboardVisible = false
        } else {
            _ = tv.becomeFirstResponder()
            isKeyboardVisible = true
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            toastMessage = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation(.easeInOut(duration: 0.2)) {
                if toastMessage == text {
                    toastMessage = nil
                }
            }
        }
    }

    private func persistDisplayPreferences() {
        clientManager.sessionModel.sshOptions.themeId = selectedThemeId
        clientManager.sessionModel.sshOptions.fontSize = fontSize
        SessionManager.shared.saveSession(clientManager.sessionModel)
    }
}

// MARK: - Theme & Font Size Sheet

private struct SSHAppearanceSheet: View {
    @Binding var selectedThemeId: String
    @Binding var fontSize: Double
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Font Size")) {
                    HStack {
                        Text("A")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.secondary)
                        Slider(value: $fontSize, in: 10...24, step: 1)
                        Text("A")
                            .font(.system(size: 20, design: .monospaced))
                            .foregroundColor(.secondary)
                        Text("\(Int(fontSize)) pt")
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .frame(width: 44, alignment: .trailing)
                    }
                }

                Section(header: Text("Color Theme")) {
                    ForEach(SSHTerminalTheme.all) { theme in
                        Button(action: {
                            selectedThemeId = theme.id
                        }) {
                            HStack(spacing: 12) {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(theme.backgroundColor)
                                    .frame(width: 44, height: 28)
                                    .overlay(
                                        Text(">_")
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundColor(theme.foregroundColor)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(SwiftUI.Color.secondary.opacity(0.25), lineWidth: 1)
                                    )

                                Text(theme.name)
                                    .foregroundColor(.primary)

                                Spacer()

                                if selectedThemeId == theme.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.teal)
                                }
                            }
                        }
                    }
                }

                Section(header: Text(LocalizedStringKey("SSH Settings Section"))) {
                    NavigationLink(destination: SSHExtraKeysSettingsView()) {
                        HStack(spacing: 12) {
                            Image(systemName: "keyboard")
                                .foregroundColor(.teal)
                            Text(LocalizedStringKey("SSH Extra Keys Setting"))
                        }
                    }
                }
            }
            .navigationTitle("Terminal Appearance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Quick Commands Drawer Sheet

private struct SSHQuickCommandsSheet: View {
    @ObservedObject var store: SSHQuickCommandStore
    let onRun: (SSHQuickCommand) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showingAddForm = false
    @State private var newTitle = ""
    @State private var newCommand = ""
    @State private var newSendEnter = true

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("Tap a command to send")) {
                    ForEach(store.commands) { item in
                        Button(action: { onRun(item) }) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(.primary)
                                    Spacer()
                                    if item.sendEnter {
                                        Text("↵")
                                            .font(.caption.monospaced())
                                            .foregroundColor(.teal)
                                    }
                                }
                                Text(item.command)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .lineLimit(2)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .onDelete { offsets in
                        store.delete(at: offsets)
                    }
                }

                if showingAddForm {
                    Section(header: Text("New Quick Command")) {
                        TextField("Title (e.g. Restart Nginx)", text: $newTitle)
                        TextField("Command (e.g. sudo systemctl restart nginx)", text: $newCommand)
                            .font(.system(.body, design: .monospaced))
                            .autocorrectionDisabled()
                            .autocapitalization(.none)
                        Toggle("Send Enter automatically", isOn: $newSendEnter)

                        HStack {
                            Button("Cancel", role: .cancel) {
                                showingAddForm = false
                                newTitle = ""
                                newCommand = ""
                            }
                            Spacer()
                            Button("Add") {
                                let trimmedCmd = newCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !trimmedCmd.isEmpty else { return }
                                let trimmedTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                                store.add(SSHQuickCommand(
                                    title: trimmedTitle.isEmpty ? trimmedCmd : trimmedTitle,
                                    command: trimmedCmd,
                                    sendEnter: newSendEnter
                                ))
                                showingAddForm = false
                                newTitle = ""
                                newCommand = ""
                            }
                            .disabled(newCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .font(.body.weight(.semibold))
                        }
                    }
                }
            }
            .navigationTitle("Quick Commands")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: { showingAddForm.toggle() }) {
                        Image(systemName: "plus")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
