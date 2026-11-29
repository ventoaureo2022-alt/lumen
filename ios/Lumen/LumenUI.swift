import SwiftUI
import UIKit
import AVKit

// MARK: - Lightweight Host View that Reparents the Singleton Embed Surface (ZERO Destruction!)

struct LumenVideoHostView: UIViewRepresentable {
    let engine: LumenPlaybackEngine
    let mode: LumenPlayerMode

    func makeUIView(context: Context) -> HostContainerView {
        let container = HostContainerView(frame: .zero)
        container.engine = engine
        engine.attachSurface(to: container)
        return container
    }

    func updateUIView(_ uiView: HostContainerView, context: Context) {
        uiView.engine = engine
        engine.attachSurface(to: uiView)
    }

    final class HostContainerView: UIView {
        // Weak: the engine outlives every host and owns the immortal surface.
        weak var engine: LumenPlaybackEngine?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            clipsToBounds = true
            // Interactive so every touch reaches the WKWebView: the in-page gesture shield owns the
            // video-area gestures now, and no native recognizer may compete with it (a stray PiP
            // request from every tap is what crashed the app on duplicate presentation-mode changes).
            isUserInteractionEnabled = true
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let engine = engine else { return }
            if window != nil {
                engine.surfaceClaimDidMoveToWindow(self)
            } else {
                engine.releaseSurfaceClaim(self)
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // A transient 0x0 layout pass must never collapse the video surface.
            guard bounds.width > 1, bounds.height > 1 else { return }
            for sub in subviews {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                sub.frame = bounds
                CATransaction.commit()
            }
        }
    }
}

// MARK: - Fixed-Window-Space 120Hz Interactive Gesture Surface (ZERO Coordinate-Feedback Jitter!)

struct LumenGestureOverlay: UIViewRepresentable {
    var isPanEnabled: Bool
    var passthroughRect: CGRect = .null
    var reserveBottomHeight: CGFloat
    var onSingleTap: () -> Void
    var onDoubleTapLeft: () -> Void
    var onDoubleTapRight: () -> Void
    var onPanChanged: (CGPoint, Bool) -> Void
    var onPanEnded: (CGPoint, CGPoint, Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> LumenPassthroughView {
        let view = LumenPassthroughView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true
        view.passthroughRect = passthroughRect

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = context.coordinator

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.delegate = context.coordinator
        singleTap.require(toFail: doubleTap)

        let edgePan = UIScreenEdgePanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleEdgePan(_:)))
        edgePan.edges = .left
        edgePan.delegate = context.coordinator

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        pan.require(toFail: edgePan)

        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(edgePan)
        view.addGestureRecognizer(pan)

        context.coordinator.panRecognizer = pan
        context.coordinator.edgeRecognizer = edgePan
        return view
    }

    func updateUIView(_ uiView: LumenPassthroughView, context: Context) {
        context.coordinator.parent = self
        if uiView.passthroughRect != passthroughRect {
            uiView.passthroughRect = passthroughRect
        }
        if context.coordinator.panRecognizer?.isEnabled != isPanEnabled {
            context.coordinator.panRecognizer?.isEnabled = isPanEnabled
        }
        if context.coordinator.edgeRecognizer?.isEnabled != isPanEnabled {
            context.coordinator.edgeRecognizer?.isEnabled = isPanEnabled
        }
    }

    /// Hit-test-transparent surface: the hole over the PiP button is skipped so the touch
    /// lands on the WKWebView underneath (WebKit needs that in-page user activation for PiP).
    final class LumenPassthroughView: UIView {
        var passthroughRect: CGRect = .null

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            if !passthroughRect.isNull && passthroughRect.contains(point) {
                return false
            }
            return super.point(inside: point, with: event)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: LumenGestureOverlay
        weak var panRecognizer: UIPanGestureRecognizer?
        weak var edgeRecognizer: UIScreenEdgePanGestureRecognizer?

        private var panStartedFromLeftEdge = false
        private var lockedHorizontalEdge = false
        private var lockedVertical = false

        init(parent: LumenGestureOverlay) {
            self.parent = parent
        }

        @objc func handleSingleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended else { return }
            parent.onSingleTap()
        }

        @objc func handleDoubleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended, let view = gr.view else { return }
            let loc = gr.location(in: view)
            if loc.x < view.bounds.width * 0.5 {
                parent.onDoubleTapLeft()
            } else {
                parent.onDoubleTapRight()
            }
        }

        @objc func handleEdgePan(_ gr: UIScreenEdgePanGestureRecognizer) {
            guard let view = gr.view else { return }
            let refView = view.window ?? view.superview ?? view
            let translation = gr.translation(in: refView)
            let velocity = gr.velocity(in: refView)

            switch gr.state {
            case .began, .changed:
                parent.onPanChanged(CGPoint(x: max(0, translation.x), y: 0), true)
            case .ended, .cancelled, .failed:
                parent.onPanEnded(CGPoint(x: max(0, translation.x), y: 0), CGPoint(x: velocity.x, y: 0), true)
            default:
                break
            }
        }

        @objc func handlePan(_ gr: UIPanGestureRecognizer) {
            guard let view = gr.view else { return }
            // ALWAYS measure translation & velocity in stationary window space (prevents spring oscillation!)
            let refView = view.window ?? view.superview ?? view
            let translation = gr.translation(in: refView)
            let velocity = gr.velocity(in: refView)

            switch gr.state {
            case .began:
                let startInWindow = gr.location(in: refView)
                panStartedFromLeftEdge = startInWindow.x < 36
                lockedHorizontalEdge = false
                lockedVertical = false

            case .changed:
                if !lockedHorizontalEdge && !lockedVertical {
                    if abs(translation.x) > 8 || abs(translation.y) > 8 {
                        if panStartedFromLeftEdge && translation.x > 0 && abs(translation.x) >= abs(translation.y) * 0.85 {
                            lockedHorizontalEdge = true
                        } else if abs(translation.y) >= abs(translation.x) * 0.85 {
                            lockedVertical = true
                        }
                    }
                }
                if lockedHorizontalEdge {
                    parent.onPanChanged(CGPoint(x: max(0, translation.x), y: 0), true)
                } else if lockedVertical {
                    parent.onPanChanged(CGPoint(x: 0, y: translation.y), false)
                }

            case .ended, .cancelled, .failed:
                let isEdge = lockedHorizontalEdge
                let finalTranslation = isEdge
                    ? CGPoint(x: max(0, translation.x), y: 0)
                    : (lockedVertical ? CGPoint(x: 0, y: translation.y) : .zero)
                let finalVelocity = isEdge
                    ? CGPoint(x: velocity.x, y: 0)
                    : (lockedVertical ? CGPoint(x: 0, y: velocity.y) : .zero)
                lockedHorizontalEdge = false
                lockedVertical = false
                panStartedFromLeftEdge = false
                parent.onPanEnded(finalTranslation, finalVelocity, isEdge)

            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === edgeRecognizer {
                return parent.isPanEnabled
            }
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer, let view = pan.view else {
                return true
            }
            guard parent.isPanEnabled else { return false }
            let loc = pan.location(in: view)
            // Keep bottom scrubber & quality menu 100% clear of pan interception
            if parent.reserveBottomHeight > 0 && view.bounds.height > 120 && loc.y > view.bounds.height - parent.reserveBottomHeight {
                return false
            }
            let refView = view.window ?? view
            let startInWin = pan.location(in: refView)
            let vel = pan.velocity(in: refView)
            let isLeftEdge = startInWin.x < 36 && vel.x > 0
            let isVertical = abs(vel.y) >= abs(vel.x) * 0.75
            return isVertical || isLeftEdge
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }
}

// MARK: - Global Left-Edge Swipe Back Catcher (Works on Any Screen in Lumen)

struct LumenEdgeBackDetector: UIViewRepresentable {
    var onEdgeBack: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onEdgeBack: onEdgeBack) }

    func makeUIView(context: Context) -> UIView {
        let v = EdgeHostView(frame: .zero)
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        let edge = UIScreenEdgePanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleEdge(_:)))
        edge.edges = .left
        // Observe only: never cancel or delay the touches that content underneath receives.
        edge.cancelsTouchesInView = false
        edge.delaysTouchesBegan = false
        edge.delaysTouchesEnded = false
        v.edgeRecognizer = edge
        return v
    }

    /// Invisible marker view that hosts the edge recognizer on its WINDOW, so the view itself
    /// never intercepts a touch (it is hit-test transparent) and covers no content.
    final class EdgeHostView: UIView {
        var edgeRecognizer: UIScreenEdgePanGestureRecognizer?
        private weak var attachedWindow: UIWindow?

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let gr = edgeRecognizer {
                attachedWindow?.removeGestureRecognizer(gr)
                window?.addGestureRecognizer(gr)
            }
            attachedWindow = window
        }
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onEdgeBack = onEdgeBack
    }

    final class Coordinator: NSObject {
        var onEdgeBack: () -> Void
        init(onEdgeBack: @escaping () -> Void) { self.onEdgeBack = onEdgeBack }

        @objc func handleEdge(_ gr: UIScreenEdgePanGestureRecognizer) {
            guard gr.state == .ended, let view = gr.view else { return }
            let ref = view.window ?? view
            let tx = gr.translation(in: ref).x
            let vx = gr.velocity(in: ref).x
            if tx > 48 || vx > 380 {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onEdgeBack()
            }
        }
    }
}

// MARK: - Native AirPlay Picker

struct LumenAirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView(frame: .zero)
        picker.tintColor = .white
        picker.activeTintColor = UIColor(red: 1.0, green: 0.37, blue: 0.23, alpha: 1.0)
        picker.prioritizesVideoDevices = true
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - Isolated High-Frequency Bottom Bar (Scrubber + Bottom-Right Safe Quality Selector + Fullscreen)

private struct LumenBottomControlsBar: View {
    @ObservedObject var clock: LumenPlaybackClock
    @Binding var isScrubbing: Bool
    let isFullscreen: Bool
    let isCompact: Bool
    let activeQualityBadge: String
    let selectedQuality: LumenQuality
    let availableQualities: [LumenQuality]
    let chapters: [LumenChapter]
    let coralStart: Color
    let coralEnd: Color
    let onSeek: (Double) -> Void
    let onSelectQuality: (LumenQuality) -> Void
    let onOpenSettings: () -> Void
    let onToggleFullscreen: () -> Void
    let onEditingStarted: () -> Void
    let onEditingEnded: () -> Void

    @State private var scrubValue: Double = 0

    var body: some View {
        VStack(spacing: 4) {
            if chapters.count > 1 {
                VStack(spacing: 3) {
                    HStack(spacing: 0) {
                        Text(currentChapterTitle)
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundColor(.white.opacity(0.85))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    chapterStrip
                }
            }
            HStack(spacing: isCompact ? 7 : 10) {
            Text(formatTime(isScrubbing ? scrubValue : clock.currentTime))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.95))
                .frame(minWidth: 34, alignment: .leading)

            Slider(
                value: Binding(
                    get: { isScrubbing ? scrubValue : min(clock.currentTime, max(clock.duration, 1)) },
                    set: { scrubValue = $0 }
                ),
                in: 0...max(clock.duration, 1),
                onEditingChanged: { editing in
                    isScrubbing = editing
                    if editing {
                        scrubValue = clock.currentTime
                        onEditingStarted()
                    } else {
                        onSeek(scrubValue)
                        onEditingEnded()
                    }
                }
            )
            .tint(coralStart)

            Text(formatTime(clock.duration))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.76))
                .frame(minWidth: 34, alignment: .trailing)

            // Bottom-Right Quality Selector Pill (100% inside safe touch area, away from Control Center & Dynamic Island!)
            Menu {
                // Honest header: the pill shows the VERIFIED resolution, not the requested token.
                Section("Calidad solicitada · real: \(activeQualityBadge)") {
                    if activeQualityBadge == "Auto" {
                        Text("iOS decide el bitrate. La píldora muestra la resolución real.")
                            .font(.caption2)
                    }
                    ForEach(availableQualities) { quality in
                        Button {
                            onSelectQuality(quality)
                        } label: {
                            if selectedQuality == quality {
                                Label(quality.displayName, systemImage: "checkmark")
                            } else {
                                Text(quality.displayName)
                            }
                        }
                    }
                }
                Divider()
                Button {
                    onOpenSettings()
                } label: {
                    Label("Ajustes de Lumen", systemImage: "slider.horizontal.3")
                }
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(LinearGradient(colors: [coralStart, coralEnd], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 6, height: 6)
                    Text(activeQualityBadge)
                        .font(.system(size: 11.5, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(.white.opacity(0.75))
                }
                .padding(.horizontal, isCompact ? 9 : 11)
                .frame(height: 32)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.24), lineWidth: 0.85))
                .contentShape(Capsule())
            }
            .menuOrder(.fixed)
            .accessibilityLabel("Selector de calidad")

            Button {
                onToggleFullscreen()
            } label: {
                Image(systemName: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.85))
            }
            .accessibilityLabel(isFullscreen ? "Salir de pantalla completa" : "Pantalla completa")
            }
        }
    }

    private var currentChapterTitle: String {
        guard !chapters.isEmpty else { return "" }
        let t = max(clock.currentTime, 0)
        var title = chapters.first?.title ?? ""
        for ch in chapters where t >= ch.start { title = ch.title }
        return title
    }

    private var chapterStrip: some View {
        GeometryReader { g in
            let w = g.size.width
            let dur = max(clock.duration, 1)
            let t = max(clock.currentTime, 0)
            // The 1 pt spacing between segments must be subtracted or the strip overflows.
            let usableW = max(0, w - CGFloat(max(0, chapters.count - 1)))
            HStack(spacing: 1) {
                ForEach(0..<chapters.count, id: \.self) { idx in
                    let ch = chapters[idx]
                    let next = (idx + 1 < chapters.count) ? chapters[idx + 1].start : dur
                    let segStart = min(max(0, ch.start), dur)
                    let segEnd = min(max(next, segStart + 0.01), dur)
                    let segW = max(0, usableW * CGFloat((segEnd - segStart) / dur))
                    let isActive = t >= ch.start && t < next
                    Capsule()
                        .fill(isActive ? coralStart : Color.white.opacity(0.18))
                        .frame(width: segW, height: 3)
                }
            }
        }
        .frame(height: 3)
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}

private struct LumenMiniProgressLine: View {
    @ObservedObject var clock: LumenPlaybackClock
    let width: CGFloat
    let coralStart: Color
    let coralEnd: Color

    var body: some View {
        let ratio: CGFloat = clock.duration > 0 ? CGFloat(min(1, max(0, clock.currentTime / clock.duration))) : 0
        Rectangle()
            .fill(LinearGradient(colors: [coralStart, coralEnd], startPoint: .leading, endPoint: .trailing))
            .frame(width: max(0, width * ratio), height: 2.5)
    }
}

// MARK: - LumenPlayerView (100% Custom Decoupled Apple Liquid Glass Player)

struct LumenPlayerView: View {
    @ObservedObject var model: LumenWebModel
    @ObservedObject var engine: LumenPlaybackEngine
    @ObservedObject var localStore: LumenLocalStore
    let containerSize: CGSize
    let fullscreenSafeInsets: EdgeInsets
    let inlineHeight: CGFloat
    let dockTotalBottomOffset: CGFloat
    let isCompactWidth: Bool

    @State private var dragY: CGFloat = 0
    @State private var dragX: CGFloat = 0
    @State private var miniDragY: CGFloat = 0
    @State private var controlsVisible = true
    @State private var hideControlsWork: DispatchWorkItem?
    @State private var isScrubbing = false
    @State private var seekRippleText: String?

    private let obsidianBg = Color(red: 0.031, green: 0.035, blue: 0.055)
    private let coralStart = Color(red: 1.0, green: 0.37, blue: 0.23)
    private let coralEnd = Color(red: 1.0, green: 0.16, blue: 0.41)

    // MARK: - Shared HUD geometry (single source of truth for HUD + PiP hotspot)

    private var hudSidePad: CGFloat {
        engine.isFullscreen
            ? max(max(fullscreenSafeInsets.leading, fullscreenSafeInsets.trailing) + 12, 48)
            : (isCompactWidth ? 12 : 14)
    }

    private var hudTopPad: CGFloat {
        engine.isFullscreen ? max(fullscreenSafeInsets.top + 8, 22) : 10
    }

    private let pipButtonSide: CGFloat = 34

    /// PiP hotspot rect in player/surface coordinates, anchored on the HUD PiP button.
    private func hudPiPRect(for size: CGSize) -> CGRect {
        let width: CGFloat = engine.isMini ? max(260, size.width - (isCompactWidth ? 24 : 32)) : size.width
        return CGRect(
            x: max(0, width - hudSidePad - pipButtonSide),
            y: max(0, hudTopPad),
            width: pipButtonSide,
            height: pipButtonSide
        )
    }

    var body: some View {
        let isFullscreen = engine.isFullscreen
        let isMini = engine.isMini
        let isExpandedSurface = engine.showsExpandedSurface

        let miniWidth = max(260, containerSize.width - (isCompactWidth ? 24 : 32))
        let miniHeight: CGFloat = 58
        let playerW: CGFloat = isMini ? miniWidth : containerSize.width
        let playerH: CGFloat = isFullscreen ? containerSize.height : (isMini ? miniHeight : inlineHeight)

        let surfaceW: CGFloat = isMini ? 72 : playerW
        let surfaceH: CGFloat = isMini ? 40 : playerH

        // The PiP hotspot must sit EXACTLY under the HUD PiP button (same pads, same size).
        // The surface fills the player, so player points == surfaceView points.
        let pipRect = hudPiPRect(for: containerSize)
        let pipHotspotRect: CGRect = (isExpandedSurface && controlsVisible)
            ? pipRect.insetBy(dx: -4, dy: -4)
            : .null

        let dragMagnitude = max(max(0, dragY), max(0, dragX))
        let interactiveScale: CGFloat = {
            guard isExpandedSurface else { return 1.0 }
            if dragMagnitude > 0 { return max(0.84, 1.0 - (dragMagnitude / 940.0)) }
            if dragY < 0 { return min(1.03, 1.0 + (abs(dragY) / 1400.0)) }
            return 1.0
        }()
        let cornerRadius: CGFloat = isMini ? 20 : min(26, dragMagnitude * 0.18)

        ZStack {
            if isMini {
                miniGlassBackground(width: miniWidth, height: miniHeight)
            }

            // Layer 1: Immortal Reparented Video Surface (NEVER recreated on mode changes!)
            LumenVideoHostView(
                engine: engine,
                mode: engine.mode
            )
            .frame(width: surfaceW, height: surfaceH)
            .clipShape(RoundedRectangle(cornerRadius: isMini ? 10 : 0, style: .continuous))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isMini ? .leading : .center)
            .padding(.leading, isMini ? 10 : 0)
            // Interactive ONLY on the expanded surface: the passthrough hole must reach the
            // WKWebView, while the mini player keeps its own buttons on top.
            .allowsHitTesting(isExpandedSurface)

            if isExpandedSurface {
                // Layer 2: Fixed-Window 120Hz Interactive Gestures
                LumenGestureOverlay(
                    isPanEnabled: !isScrubbing,
                    passthroughRect: pipHotspotRect,
                    reserveBottomHeight: isFullscreen ? 68 : 54,
                    onSingleTap: { toggleControls() },
                    onDoubleTapLeft: {
                        haptic(.light)
                        engine.skip(by: -10)
                        showSeekRipple("-10s")
                    },
                    onDoubleTapRight: {
                        haptic(.light)
                        engine.skip(by: 10)
                        showSeekRipple("+10s")
                    },
                    onPanChanged: { translation, isEdge in
                        if isEdge {
                            dragX = max(0, translation.x)
                            dragY = 0
                        } else {
                            dragX = 0
                            if isFullscreen {
                                dragY = max(0, translation.y)
                            } else {
                                dragY = translation.y
                            }
                        }
                    },
                    onPanEnded: { translation, velocity, isEdge in
                        handlePanEnded(translation: translation, velocity: velocity, isEdge: isEdge, isFullscreen: isFullscreen)
                    }
                )
                // Every touch in the video area must reach the WKWebView: the in-page gesture shield is
                // the only path with real user activation for WebKit PiP.
                .allowsHitTesting(false)

                // Layer 3: Subtle Coral Loading Indicator
                if (engine.isLoading || engine.isBuffering) && !controlsVisible {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: coralStart))
                        .scaleEffect(1.2)
                        .allowsHitTesting(false)
                }

                // Layer 4: Double-Tap Seek Ripple Pill
                if let ripple = seekRippleText {
                    Text(ripple)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.24), lineWidth: 0.9))
                        .transition(.scale.combined(with: .opacity))
                        .allowsHitTesting(false)
                }

                // Layer 4B: Native "Tap to play" (WebKit rejected autoplay — never a dead black frame)
                if engine.needsUserPlayTap {
                    Button {
                        haptic(.medium)
                        engine.resume()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(.ultraThinMaterial)
                                .frame(width: 78, height: 78)
                                .overlay(Circle().stroke(Color.white.opacity(0.30), lineWidth: 1))
                            Image(systemName: "play.fill")
                                .font(.system(size: 30, weight: .bold))
                                .foregroundColor(.white)
                                .offset(x: 2)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Reproducir")
                    .zIndex(48)
                }

                // Layer 5: Minimalist Apple Liquid Glass HUD (permanently mounted so Quality Menu stays rock-solid!)
                expandedHUD(isFullscreen: isFullscreen)
                    .opacity(controlsVisible ? 1 : 0)
                    .allowsHitTesting(controlsVisible)
                    .animation(.easeInOut(duration: 0.18), value: controlsVisible)
            } else if isMini {
                miniPlayerOverlay(width: miniWidth, height: miniHeight)
            }

            // Layer 6: Native Playback Notice (embed 101/150/LOGIN_REQUIRED, etc.)
            if isExpandedSurface, let notice = engine.playbackNotice {
                VStack(spacing: 10) {
                    Text(notice)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white.opacity(0.92))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 10) {
                        Button("Reintentar") {
                            haptic(.light)
                            engine.retryBlockedVideo()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(coralStart)

                        Button("Abrir en Safari") {
                            haptic(.light)
                            if let url = engine.safariURL {
                                UIApplication.shared.open(url)
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                }
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(.ultraThinMaterial)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color.white.opacity(0.18), lineWidth: 0.9)
                )
                .padding(.horizontal, 24)
                .zIndex(60)
            }
        }
        .frame(width: playerW, height: playerH)
        .background(isMini ? Color.clear : Color.black)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .scaleEffect(interactiveScale)
        .offset(x: isExpandedSurface ? dragX * 0.45 : 0, y: isMini ? miniDragY : dragY * 0.65)
        .padding(.bottom, isMini ? dockTotalBottomOffset : 0)
        .shadow(color: .black.opacity(isMini ? 0.55 : 0.25), radius: isMini ? 18 : 10, y: isMini ? 8 : 4)
        .onAppear {
            scheduleHideControls()
        }
        .onChange(of: engine.mode) { _ in
            dragX = 0
            dragY = 0
            miniDragY = 0
            controlsVisible = true
            scheduleHideControls()
        }
        .onChange(of: engine.hudToggleNonce) { _ in
            toggleControls()
        }
        .onChange(of: engine.seekRippleRequest) { text in
            guard let text = text else { return }
            showSeekRipple(text)
            engine.seekRippleRequest = nil
        }
        .onChange(of: engine.pageGesturesAlive) { _ in
            scheduleHideControls()
        }
        .onChange(of: engine.isPlaying) { playing in
            if playing { scheduleHideControls() }
        }
    }

    // MARK: - Expanded / Fullscreen Minimalist Apple Liquid Glass HUD

    @ViewBuilder
    private func expandedHUD(isFullscreen: Bool) -> some View {
        let bottomPad: CGFloat = isFullscreen ? max(fullscreenSafeInsets.bottom + 8, 20) : 10
        let isSub = localStore.isSubscribed(channelId: engine.currentChannelId, channelName: engine.currentAuthor)

        ZStack {
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.68), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: isFullscreen ? 84 : 60)
                Spacer(minLength: 0)
                LinearGradient(colors: [.clear, .black.opacity(0.76)], startPoint: .top, endPoint: .bottom)
                    .frame(height: isFullscreen ? 98 : 74)
            }
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                // TOP BAR (Strictly below Safe Area in portrait, clear of Dynamic Island in landscape)
                HStack(spacing: 8) {
                    Button {
                        haptic(.light)
                        if isFullscreen {
                            engine.exitFullscreen()
                        } else {
                            model.minimizeToBrowse()
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                    }
                    .accessibilityLabel(isFullscreen ? "Salir de pantalla completa" : "Minimizar")

                    VStack(alignment: .leading, spacing: 1) {
                        Text(engine.currentTitle.isEmpty ? "Lumen" : engine.currentTitle)
                            .font(.system(size: isFullscreen ? 14 : 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        if !engine.currentAuthor.isEmpty {
                            Text(engine.currentAuthor)
                                .font(.system(size: isFullscreen ? 11.5 : 10.5, weight: .medium))
                                .foregroundColor(.white.opacity(0.72))
                                .lineLimit(1)
                        }
                    }

                    // 1-Tap Local Subscribe Pill (Works 100% without Google Login!)
                    if !engine.currentAuthor.isEmpty && engine.currentAuthor != "Lumen" {
                        Button {
                            haptic(.medium)
                            let added = localStore.toggleSubscription(
                                channelId: engine.currentChannelId,
                                channelName: engine.currentAuthor,
                                channelHandle: engine.currentChannelHandle,
                                avatarURLString: engine.currentChannelAvatar
                            )
                            model.showToast(added ? "Suscrito a \(engine.currentAuthor)" : "Suscripción eliminada")
                            scheduleHideControls()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: isSub ? "checkmark" : "plus")
                                    .font(.system(size: 10, weight: .bold))
                                Text(isSub ? "Suscrito" : "Suscribirse")
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                            }
                            .foregroundColor(isSub ? .white.opacity(0.92) : .white)
                            .padding(.horizontal, 9)
                            .frame(height: 28)
                            .background {
                                if isSub {
                                    Capsule().fill(.ultraThinMaterial)
                                } else {
                                    Capsule().fill(LinearGradient(colors: [coralStart, coralEnd], startPoint: .leading, endPoint: .trailing))
                                }
                            }
                            .overlay(Capsule().stroke(Color.white.opacity(isSub ? 0.25 : 0.15), lineWidth: 0.8))
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer(minLength: 4)

                    if isFullscreen {
                        Button {
                            haptic(.light)
                            engine.toggleAspectFill()
                            scheduleHideControls()
                        } label: {
                            Image(systemName: engine.isAspectFill ? "arrow.down.right.and.arrow.up.left" : "rectangle.arrowtriangle.2.outward")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(engine.isAspectFill ? coralStart : .white)
                                .frame(width: 34, height: 34)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                        }
                        .accessibilityLabel("Zoom 6.9 pulgadas")
                    }

                    LumenAirPlayButton()
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                }
                .padding(.top, hudTopPad)
                .padding(.horizontal, hudSidePad)

                Spacer(minLength: 0)

                // CENTER TRANSPORT CONTROLS
                HStack(spacing: isFullscreen ? 44 : 28) {
                    Button {
                        haptic(.light)
                        engine.skip(by: -10)
                        scheduleHideControls()
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: isFullscreen ? 24 : 20, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.20), lineWidth: 0.8))
                    }

                    Button {
                        haptic(.medium)
                        engine.togglePlayPause()
                        scheduleHideControls()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(.ultraThinMaterial)
                                .frame(width: isFullscreen ? 64 : 54, height: isFullscreen ? 64 : 54)
                                .overlay(
                                    Circle().stroke(
                                        LinearGradient(colors: [coralStart.opacity(0.85), Color.white.opacity(0.25)], startPoint: .topLeading, endPoint: .bottomTrailing),
                                        lineWidth: 1.3
                                    )
                                )
                            if engine.isLoading || engine.isBuffering {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                    .scaleEffect(1.1)
                            } else {
                                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: isFullscreen ? 26 : 22, weight: .bold))
                                    .foregroundColor(.white)
                                    .offset(x: engine.isPlaying ? 0 : 2)
                            }
                        }
                    }

                    Button {
                        haptic(.light)
                        engine.skip(by: 10)
                        scheduleHideControls()
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.system(size: isFullscreen ? 24 : 20, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.20), lineWidth: 0.8))
                    }
                }

                Spacer(minLength: 0)

                // BOTTOM SCRUBBER + BOTTOM-RIGHT SAFE QUALITY SELECTOR + FULLSCREEN TOGGLE
                LumenBottomControlsBar(
                    clock: engine.clock,
                    isScrubbing: $isScrubbing,
                    isFullscreen: isFullscreen,
                    isCompact: isCompactWidth,
                    activeQualityBadge: engine.activeQualityBadge,
                    selectedQuality: engine.selectedQuality,
                    availableQualities: engine.availableQualities,
                    chapters: engine.chapters,
                    coralStart: coralStart,
                    coralEnd: coralEnd,
                    onSeek: { sec in
                        engine.seek(to: sec)
                    },
                    onSelectQuality: { q in
                        cancelHideControls()
                        haptic(.light)
                        model.preferredQuality = q
                        scheduleHideControls()
                    },
                    onOpenSettings: {
                        cancelHideControls()
                        haptic(.light)
                        if isFullscreen { engine.exitFullscreen() }
                        model.showSettingsSheet = true
                    },
                    onToggleFullscreen: {
                        haptic(.light)
                        if isFullscreen { engine.exitFullscreen() } else { engine.enterFullscreen() }
                    },
                    onEditingStarted: { cancelHideControls() },
                    onEditingEnded: { scheduleHideControls() }
                )
                .padding(.horizontal, hudSidePad)
                .padding(.bottom, bottomPad)
            }
        }
    }

    // MARK: - Floating Liquid Glass Mini-Player

    @ViewBuilder
    private func miniGlassBackground(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            obsidianBg.opacity(0.72)
            RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.ultraThinMaterial)
        }
        .frame(width: width, height: height)
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(
                    LinearGradient(colors: [Color.white.opacity(0.30), Color.white.opacity(0.08)], startPoint: .top, endPoint: .bottom),
                    lineWidth: 1
                )
        )
    }

    @ViewBuilder
    private func miniPlayerOverlay(width: CGFloat, height: CGFloat) -> some View {
        ZStack(alignment: .bottomLeading) {
            HStack(spacing: 10) {
                Color.clear
                    .frame(width: 78, height: 42)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        haptic(.light)
                        model.expandCurrentVideoDetail()
                    }

                VStack(alignment: .leading, spacing: 2) {
                    Text(engine.currentTitle.isEmpty ? "Reproduciendo..." : engine.currentTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    Text(engine.currentAuthor.isEmpty ? "Lumen • \(engine.activeQualityBadge)" : "\(engine.currentAuthor) • \(engine.activeQualityBadge)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.66))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    haptic(.light)
                    model.expandCurrentVideoDetail()
                }

                Button {
                    haptic(.light)
                    engine.togglePlayPause()
                } label: {
                    Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)

                Button {
                    haptic(.light)
                    engine.close()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white.opacity(0.76))
                        .frame(width: 30, height: 30)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .frame(width: width, height: height)

            LumenMiniProgressLine(clock: engine.clock, width: width, coralStart: coralStart, coralEnd: coralEnd)
        }
        .gesture(
            DragGesture(minimumDistance: 12)
                .onChanged { val in
                    miniDragY = max(-64, min(88, val.translation.height))
                }
                .onEnded { val in
                    let dy = val.translation.height
                    let vy = val.predictedEndTranslation.height - dy
                    if dy < -32 || vy < -85 {
                        haptic(.light)
                        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.84)) { miniDragY = 0 }
                        model.expandCurrentVideoDetail()
                    } else if dy > 44 || vy > 110 {
                        haptic(.medium)
                        withAnimation(.interactiveSpring(response: 0.26, dampingFraction: 0.86)) { miniDragY = 0 }
                        engine.close()
                    } else {
                        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.84)) { miniDragY = 0 }
                    }
                }
        )
    }

    // MARK: - 120Hz Interactive Spring Gesture Transitions

    private func handlePanEnded(translation: CGPoint, velocity: CGPoint, isEdge: Bool, isFullscreen: Bool) {
        if isEdge {
            if translation.x > 52 || velocity.x > 400 {
                haptic(.light)
                withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86)) {
                    dragX = 0
                    dragY = 0
                }
                if isFullscreen {
                    engine.exitFullscreen()
                } else {
                    model.minimizeToBrowse()
                }
                return
            }
        } else if isFullscreen {
            if translation.y > 54 || velocity.y > 420 {
                haptic(.light)
                withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86)) {
                    dragX = 0
                    dragY = 0
                }
                engine.exitFullscreen()
                return
            }
        } else {
            if translation.y > 62 || velocity.y > 460 {
                haptic(.light)
                withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86)) {
                    dragX = 0
                    dragY = 0
                }
                model.minimizeToBrowse()
                return
            }
            if translation.y < -52 || velocity.y < -420 {
                haptic(.light)
                withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86)) {
                    dragX = 0
                    dragY = 0
                }
                engine.enterFullscreen()
                return
            }
        }

        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.82)) {
            dragX = 0
            dragY = 0
        }
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.18)) {
            controlsVisible.toggle()
        }
        if controlsVisible { scheduleHideControls() } else { cancelHideControls() }
    }

    private func cancelHideControls() {
        hideControlsWork?.cancel()
        hideControlsWork = nil
    }

    private func scheduleHideControls() {
        // No proven in-page gestures yet: keep the HUD pinned so the app stays 100% usable with buttons.
        guard engine.pageGesturesAlive else {
            cancelHideControls()
            withAnimation(.easeInOut(duration: 0.18)) { controlsVisible = true }
            return
        }
        cancelHideControls()
        guard engine.isPlaying && !isScrubbing else { return }
        let delay: TimeInterval = engine.isFullscreen ? 8.0 : 3.2
        let work = DispatchWorkItem {
            if !isScrubbing && engine.isPlaying {
                withAnimation(.easeInOut(duration: 0.22)) {
                    controlsVisible = false
                }
            }
        }
        hideControlsWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func showSeekRipple(_ text: String) {
        withAnimation(.spring(response: 0.20, dampingFraction: 0.82)) {
            seekRippleText = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
            withAnimation(.easeOut(duration: 0.20)) {
                seekRippleText = nil
            }
        }
    }

    private func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}

// MARK: - Native Local Subscriptions Tab (Zero Google OAuth Login Needed!)

struct LumenSubscriptionsView: View {
    @ObservedObject var store: LumenLocalStore
    @ObservedObject var model: LumenWebModel
    let bottomInset: CGFloat

    @State private var selectedChannelId: String? = nil

    private let obsidianBg = Color(red: 0.031, green: 0.035, blue: 0.055)
    private let cardBg = Color(red: 0.068, green: 0.076, blue: 0.115)
    private let coralStart = Color(red: 1.0, green: 0.37, blue: 0.23)
    private let coralEnd = Color(red: 1.0, green: 0.16, blue: 0.41)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Header + Refresh
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Suscripciones")
                            .font(.system(size: 22, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                        Text("\(store.subscriptions.count) canales guardados localmente sin login")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(.white.opacity(0.62))
                    }
                    Spacer()
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        store.refreshSubscriptionFeed()
                    } label: {
                        Image(systemName: store.isRefreshingFeed ? "arrow.triangle.2.circlepath" : "arrow.clockwise")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.8))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                if store.subscriptions.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "rectangle.stack.badge.play")
                            .font(.system(size: 38))
                            .foregroundStyle(LinearGradient(colors: [coralStart, coralEnd], startPoint: .topLeading, endPoint: .bottomTrailing))
                        Text("Tus canales sin depender de Google")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                        Text("Pulsa «Suscribirse» en cualquier vídeo o canal y Lumen guardará tus suscripciones en tu iPhone y cargará sus últimos vídeos automáticamente.")
                            .font(.system(size: 13.5))
                            .foregroundColor(.white.opacity(0.68))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 20)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 44)
                    .background(cardBg, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 0.8))
                    .padding(.horizontal, 16)
                } else {
                    // Horizontal Channel Chips
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            channelChip(id: nil, name: "Todos")
                            ForEach(store.subscriptions) { sub in
                                channelChip(id: sub.channelId, name: sub.channelName)
                                    .contextMenu {
                                        Button(role: .destructive) {
                                            store.unsubscribe(channelId: sub.channelId)
                                        } label: {
                                            Label("Cancelar suscripción", systemImage: "trash")
                                        }
                                    }
                            }
                        }
                        .padding(.horizontal, 16)
                    }

                    // Filtered RSS Video Feed
                    let filtered = store.subscriptionFeed.filter { v in
                        selectedChannelId == nil || v.channelId == selectedChannelId
                    }

                    if filtered.isEmpty {
                        VStack(spacing: 8) {
                            if store.isRefreshingFeed {
                                ProgressView().tint(coralStart)
                                Text("Actualizando vídeos de tus canales...")
                                    .font(.system(size: 13))
                                    .foregroundColor(.white.opacity(0.68))
                            } else {
                                Text("No hay vídeos recientes en caché aún")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.white.opacity(0.82))
                                Button("Actualizar ahora") {
                                    store.refreshSubscriptionFeed()
                                }
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(coralStart)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                    } else {
                        LazyVStack(spacing: 14) {
                            ForEach(filtered) { video in
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    model.openLocalVideo(
                                        videoId: video.videoId,
                                        title: video.title,
                                        channelName: video.channelName,
                                        channelId: video.channelId
                                    )
                                } label: {
                                    rssVideoCard(video)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
            }
            .padding(.bottom, bottomInset + 24)
        }
        .background(obsidianBg)
        .refreshable {
            store.refreshSubscriptionFeed()
        }
        .onAppear {
            if store.subscriptionFeed.isEmpty && !store.subscriptions.isEmpty {
                store.refreshSubscriptionFeed()
            }
        }
    }

    @ViewBuilder
    private func channelChip(id: String?, name: String) -> some View {
        let active = (selectedChannelId == id)
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                selectedChannelId = id
            }
        } label: {
            Text(name)
                .font(.system(size: 13, weight: active ? .bold : .medium, design: .rounded))
                .foregroundColor(active ? .white : .white.opacity(0.78))
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background {
                    if active {
                        Capsule().fill(LinearGradient(colors: [coralStart, coralEnd], startPoint: .leading, endPoint: .trailing))
                    } else {
                        Capsule().fill(cardBg)
                    }
                }
                .overlay(Capsule().stroke(Color.white.opacity(active ? 0.22 : 0.10), lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func rssVideoCard(_ video: LumenRSSVideo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            AsyncImage(url: video.thumbnailURL) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().aspectRatio(16 / 9, contentMode: .fill)
                default:
                    Rectangle().fill(cardBg).aspectRatio(16 / 9, contentMode: .fill)
                }
            }
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(video.title)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(2)
                Text(video.channelName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.62))
            }
            .padding(.horizontal, 2)
        }
    }
}

// MARK: - Native Local Library & Watch History Tab (Exact Resume Position, Zero OAuth!)

struct LumenLibraryView: View {
    @ObservedObject var store: LumenLocalStore
    @ObservedObject var model: LumenWebModel
    let bottomInset: CGFloat

    private let obsidianBg = Color(red: 0.031, green: 0.035, blue: 0.055)
    private let cardBg = Color(red: 0.068, green: 0.076, blue: 0.115)
    private let coralStart = Color(red: 1.0, green: 0.37, blue: 0.23)
    private let coralEnd = Color(red: 1.0, green: 0.16, blue: 0.41)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Tu Biblioteca")
                            .font(.system(size: 22, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                        Text("Historial y posición exacta guardados en tu iPhone")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(.white.opacity(0.62))
                    }
                    Spacer()
                    if !store.history.isEmpty {
                        Button("Limpiar") {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            store.clearHistory()
                            model.showToast("Historial local borrado")
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(coralStart)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                // Stats Pill Row
                HStack(spacing: 10) {
                    statCard(icon: "clock.arrow.circlepath", value: "\(store.history.count)", label: "En historial")
                    statCard(icon: "rectangle.stack.badge.play.fill", value: "\(store.subscriptions.count)", label: "Suscripciones")
                }
                .padding(.horizontal, 16)

                Text("Historial reciente")
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)

                if store.history.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "play.circle")
                            .font(.system(size: 36))
                            .foregroundColor(.white.opacity(0.42))
                        Text("Aún no has reproducido vídeos")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white.opacity(0.84))
                        Text("Lumen guarda automáticamente el segundo exacto de cada vídeo para que puedas retomarlo cuando quieras.")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.60))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 18)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                    .background(cardBg, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .padding(.horizontal, 16)
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(store.history) { item in
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                model.openLocalVideo(
                                    videoId: item.videoId,
                                    title: item.title,
                                    channelName: item.channelName,
                                    channelId: item.channelId,
                                    startAt: item.lastPosition >= 5 ? item.lastPosition : 0
                                )
                            } label: {
                                historyRow(item)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    store.removeHistoryItem(videoId: item.videoId)
                                } label: {
                                    Label("Quitar del historial", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            .padding(.bottom, bottomInset + 24)
        }
        .background(obsidianBg)
    }

    @ViewBuilder
    private func statCard(icon: String, value: String, label: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(LinearGradient(colors: [coralStart, coralEnd], startPoint: .topLeading, endPoint: .bottomTrailing))
            VStack(alignment: .leading, spacing: 1) {
                Text(value)
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.62))
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 0.8))
    }

    @ViewBuilder
    private func historyRow(_ item: LumenHistoryItem) -> some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomLeading) {
                AsyncImage(url: item.thumbnailURL) { phase in
                    switch phase {
                    case .success(let img):
                        img.resizable().aspectRatio(contentMode: .fill)
                    default:
                        Rectangle().fill(Color.white.opacity(0.08))
                    }
                }
                .frame(width: 124, height: 70)
                .clipped()

                // Coral exact-resume progress bar
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.black.opacity(0.45))
                        Rectangle()
                            .fill(LinearGradient(colors: [coralStart, coralEnd], startPoint: .leading, endPoint: .trailing))
                            .frame(width: g.size.width * CGFloat(item.progressRatio))
                    }
                }
                .frame(height: 3.5)
            }
            .frame(width: 124, height: 70)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(2)
                Text(item.channelName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white.opacity(0.62))
                    .lineLimit(1)
                if item.lastPosition >= 1 {
                    Text(resumeLabel(pos: item.lastPosition, dur: item.duration))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(coralStart)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 0.7))
    }

    private func resumeLabel(pos: Double, dur: Double) -> String {
        if dur > 1 {
            return "\(formatTime(pos)) / \(formatTime(dur))"
        }
        return "Retomar en \(formatTime(pos))"
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}
