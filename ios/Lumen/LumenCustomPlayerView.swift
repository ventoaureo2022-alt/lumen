import SwiftUI
import UIKit
import AVKit
import AVFoundation

// MARK: - Lightweight Host View that Reparents the Singleton AVPlayerLayer Surface (Zero Destruction!)

struct LumenVideoHostView: UIViewRepresentable {
    let engine: LumenPlaybackEngine
    let mode: LumenPlayerMode
    let isAspectFill: Bool

    func makeUIView(context: Context) -> HostContainerView {
        let container = HostContainerView(frame: .zero)
        engine.attachSurface(to: container)
        return container
    }

    func updateUIView(_ uiView: HostContainerView, context: Context) {
        engine.attachSurface(to: uiView)
    }

    final class HostContainerView: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            clipsToBounds = true
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            for sub in subviews {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                sub.frame = bounds
                CATransaction.commit()
            }
        }
    }
}

// MARK: - Fixed-Window-Space 120Hz Gesture Surface (ZERO Coordinate-Feedback Jitter!)

struct LumenGestureOverlay: UIViewRepresentable {
    var isPanEnabled: Bool
    var reserveBottomHeight: CGFloat
    var onSingleTap: () -> Void
    var onDoubleTapLeft: () -> Void
    var onDoubleTapRight: () -> Void
    var onPanChanged: (CGPoint, Bool) -> Void
    var onPanEnded: (CGPoint, CGPoint, Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = context.coordinator

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.delegate = context.coordinator
        singleTap.require(toFail: doubleTap)

        // Single clean UIPanGestureRecognizer using FIXED WINDOW coordinates (no edgePan conflict or offset oscillation!)
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator

        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(pan)

        context.coordinator.panRecognizer = pan
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.panRecognizer?.isEnabled != isPanEnabled {
            context.coordinator.panRecognizer?.isEnabled = isPanEnabled
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: LumenGestureOverlay
        weak var panRecognizer: UIPanGestureRecognizer?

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

        @objc func handlePan(_ gr: UIPanGestureRecognizer) {
            guard let view = gr.view else { return }
            // ALWAYS measure translation & velocity in the stationary window space (NEVER the animated/scaled player view!)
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
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer, let view = pan.view else {
                return true
            }
            guard parent.isPanEnabled else { return false }
            let loc = pan.location(in: view)
            // Keep bottom scrubber row & quality menu completely free of pan interference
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
            if otherGestureRecognizer.view is UISlider { return false }
            return false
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

// MARK: - Isolated High-Frequency Bottom Bar (Scrubber + Bottom-Right Quality Pill + Fullscreen Button)

private struct LumenBottomControlsBar: View {
    @ObservedObject var clock: LumenPlaybackClock
    @Binding var isScrubbing: Bool
    let isFullscreen: Bool
    let isCompact: Bool
    let activeQualityBadge: String
    let preferredQuality: LumenQuality
    let availableQualities: [LumenQuality]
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
        HStack(spacing: isCompact ? 7 : 10) {
            Text(formatTime(isScrubbing ? scrubValue : clock.currentTime))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.95))
                .frame(minWidth: 34, alignment: .leading)

            Slider(
                value: Binding(
                    get: { isScrubbing ? scrubValue : clock.currentTime },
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

            // Bottom-Right Quality Selector Pill (100% away from Control Center, clock, Dynamic Island & battery!)
            Menu {
                Section("Calidad de vídeo") {
                    ForEach(availableQualities) { quality in
                        Button {
                            onSelectQuality(quality)
                        } label: {
                            if preferredQuality == quality {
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
            .accessibilityLabel("Calidad de vídeo")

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

// MARK: - LumenCustomPlayer (100% Custom Minimalist Apple Liquid Glass Player for iPhone 18 Pro Max)

struct LumenCustomPlayer: View {
    @ObservedObject var model: LumenWebModel
    @ObservedObject var engine: LumenPlaybackEngine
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

    var body: some View {
        let isFullscreen = engine.isFullscreen
        let isMini = engine.isMini
        let isExpandedSurface = engine.showsExpandedSurface

        let miniWidth = max(260, containerSize.width - (isCompactWidth ? 24 : 32))
        let miniHeight: CGFloat = 58
        let playerW: CGFloat = isMini ? miniWidth : containerSize.width
        let playerH: CGFloat = isFullscreen ? containerSize.height : (isMini ? miniHeight : inlineHeight)

        let surfaceW: CGFloat = engine.isCompactPiPAnchor ? 160 : (isMini ? 72 : playerW)
        let surfaceH: CGFloat = engine.isCompactPiPAnchor ? 90 : (isMini ? 40 : playerH)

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

            // Layer 1: Single Immortal Hardware Video Surface (Reparented, NEVER Recreated!)
            LumenVideoHostView(engine: engine, mode: engine.mode, isAspectFill: engine.isAspectFill)
                .frame(width: surfaceW, height: surfaceH)
                .clipShape(RoundedRectangle(cornerRadius: isMini ? 10 : 0, style: .continuous))
                .offset(x: isMini ? -(miniWidth / 2) + 46 : 0)

            // Layer 2: Fixed-Window-Space 120Hz Gesture Surface
            LumenGestureOverlay(
                isPanEnabled: !isScrubbing,
                reserveBottomHeight: isExpandedSurface && controlsVisible ? 60 : 0,
                onSingleTap: {
                    if isMini {
                        haptic()
                        model.expandCurrentVideoDetail()
                    } else {
                        toggleControls()
                    }
                },
                onDoubleTapLeft: {
                    guard isExpandedSurface else { return }
                    haptic()
                    engine.seekBy(-10)
                    showSeekRipple("-10s")
                },
                onDoubleTapRight: {
                    guard isExpandedSurface else { return }
                    haptic()
                    engine.seekBy(10)
                    showSeekRipple("+10s")
                },
                onPanChanged: { translation, isEdge in
                    handlePanChanged(translation: translation, isEdge: isEdge, isFullscreen: isFullscreen, isExpandedSurface: isExpandedSurface, isMini: isMini)
                },
                onPanEnded: { translation, velocity, isEdge in
                    handlePanEnded(translation: translation, velocity: velocity, isEdge: isEdge, isFullscreen: isFullscreen, isExpandedSurface: isExpandedSurface, isMini: isMini)
                }
            )
            .frame(width: playerW, height: playerH)

            // Layer 3a: Mini-Player Controls
            if isMini {
                miniActionButtons(width: miniWidth, height: miniHeight)
            }

            // Layer 3b: Minimalist Liquid Glass HUD (Expanded & Fullscreen)
            if isExpandedSurface {
                hudOverlay(width: playerW, height: playerH, isFullscreen: isFullscreen)
            }

            // Layer 4: Subtle Non-Blocking Loading / Buffering Indicator
            if isExpandedSurface && (engine.isLoading || engine.isBuffering) {
                ZStack {
                    if engine.isLoading { Color.black.opacity(0.68) }
                    ProgressView()
                        .tint(coralStart)
                        .scaleEffect(1.15)
                }
                .frame(width: playerW, height: playerH)
                .allowsHitTesting(false)
            }
        }
        .frame(width: playerW, height: playerH)
        .background(isExpandedSurface ? Color.black : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .offset(x: isExpandedSurface ? dragX : 0, y: isExpandedSurface ? dragY : miniDragY)
        .scaleEffect(interactiveScale)
        .opacity(isMini ? max(0.18, 1.0 - (max(0, miniDragY) / 110.0)) : 1.0)
        .padding(.bottom, isMini ? dockTotalBottomOffset : 0)
        .onChange(of: engine.isPlaying) { playing in
            if playing { scheduleAutoHide() }
        }
        .onChange(of: engine.currentVideoId) { _ in
            showControlsTemporarily()
        }
        .onChange(of: engine.mode) { newMode in
            withAnimation(.interactiveSpring(response: 0.26, dampingFraction: 0.86)) {
                dragX = 0
                dragY = 0
                miniDragY = 0
            }
            if newMode == .expanded || newMode == .fullscreen {
                showControlsTemporarily()
            }
        }
    }

    // MARK: - 120Hz Finger-Tracking Gesture Logic

    private func handlePanChanged(
        translation: CGPoint,
        isEdge: Bool,
        isFullscreen: Bool,
        isExpandedSurface: Bool,
        isMini: Bool
    ) {
        let dx = translation.x
        let dy = translation.y

        if isFullscreen {
            if isEdge && dx > 0 {
                dragX = min(dx * 0.72, 190)
                dragY = 0
            } else if dy > 0 {
                dragY = min(dy * 0.76, 190)
                dragX = 0
            }
        } else if isExpandedSurface {
            if isEdge && dx > 0 {
                dragX = min(dx * 0.65, 150)
                dragY = 0
            } else if dy != 0 {
                dragY = dy > 0 ? min(dy * 0.78, 170) : max(dy * 0.45, -60)
                dragX = 0
            }
        } else if isMini {
            miniDragY = dy > 0 ? min(dy, 120) : max(dy * 0.50, -48)
        }
    }

    private func handlePanEnded(
        translation: CGPoint,
        velocity: CGPoint,
        isEdge: Bool,
        isFullscreen: Bool,
        isExpandedSurface: Bool,
        isMini: Bool
    ) {
        let dx = translation.x
        let dy = translation.y
        let vx = velocity.x
        let vy = velocity.y

        if isFullscreen {
            let exitDown = !isEdge && (dy > 58 || vy > 420)
            let exitEdge = isEdge && (dx > 52 || vx > 380)
            withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86)) {
                dragY = 0
                dragX = 0
            }
            if exitDown || exitEdge {
                haptic()
                engine.exitFullscreen()
            }
        } else if isExpandedSurface {
            let minimizeDown = !isEdge && (dy > 56 || vy > 420)
            let fullscreenUp = !isEdge && (dy < -42 || vy < -380)
            let edgeBack = isEdge && (dx > 50 || vx > 380)

            withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86)) {
                dragY = 0
                dragX = 0
            }
            if minimizeDown {
                haptic()
                model.minimizeToBrowse()
            } else if fullscreenUp {
                haptic()
                engine.enterFullscreen()
            } else if edgeBack {
                haptic()
                model.goBack()
            }
        } else if isMini {
            if dy > 44 || vy > 380 {
                haptic()
                withAnimation(.easeOut(duration: 0.16)) { miniDragY = 125 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                    miniDragY = 0
                    engine.close()
                }
            } else if dy < -28 || vy < -320 {
                haptic()
                withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86)) { miniDragY = 0 }
                model.expandCurrentVideoDetail()
            } else {
                withAnimation(.interactiveSpring(response: 0.26, dampingFraction: 0.85)) { miniDragY = 0 }
            }
        }
    }

    // MARK: - Minimalist Apple Liquid Glass HUD

    @ViewBuilder
    private func hudOverlay(width: CGFloat, height: CGFloat, isFullscreen: Bool) -> some View {
        let sideSafe = max(fullscreenSafeInsets.leading, fullscreenSafeInsets.trailing)
        let horizontalPad: CGFloat = isFullscreen ? max(sideSafe + 12, 54) : 16
        let topPad: CGFloat = isFullscreen ? max(fullscreenSafeInsets.top, 26) : 12
        let bottomPad: CGFloat = isFullscreen ? max(fullscreenSafeInsets.bottom, 22) : 10

        ZStack {
            if let ripple = seekRippleText {
                Text(ripple)
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(coralStart.opacity(0.45), lineWidth: 1))
                    .allowsHitTesting(false)
                    .transition(.scale.combined(with: .opacity))
            }

            // Kept permanently mounted via opacity/hitTesting so SwiftUI Menu never dismisses mid-selection
            Group {
                LinearGradient(
                    colors: [Color.black.opacity(0.56), Color.black.opacity(0.08), Color.black.opacity(0.72)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)

                VStack(spacing: 0) {
                    // Clean Minimalist Top Row (Minimize + PiP on left; Zoom 6.9" + AirPlay on right)
                    HStack(spacing: 10) {
                        Button {
                            haptic()
                            if isFullscreen { engine.exitFullscreen() } else { model.minimizeToBrowse() }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                        }
                        .accessibilityLabel(isFullscreen ? "Salir de pantalla completa" : "Minimizar vídeo")

                        if engine.isPiPSupported {
                            Button {
                                haptic()
                                engine.startPictureInPicture()
                            } label: {
                                Image(systemName: "pip.enter")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 34, height: 34)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                            }
                            .accessibilityLabel("Picture in Picture")
                        }

                        if isFullscreen {
                            Text(engine.currentTitle)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white.opacity(0.95))
                                .lineLimit(1)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                        }

                        Spacer(minLength: 8)

                        if isFullscreen {
                            Button {
                                haptic()
                                engine.toggleAspectFill()
                                showControlsTemporarily()
                            } label: {
                                Image(systemName: engine.isAspectFill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right.square")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundColor(engine.isAspectFill ? coralStart : .white)
                                    .frame(width: 34, height: 34)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                            }
                            .accessibilityLabel("Zoom panorámico 6.9 pulgadas")
                        }

                        LumenAirPlayButton()
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                    }
                    .padding(.horizontal, horizontalPad)
                    .padding(.top, topPad)

                    Spacer(minLength: 0)

                    // Center Liquid Glass Transport Controls
                    HStack(spacing: isFullscreen ? 48 : (isCompactWidth ? 26 : 36)) {
                        Button {
                            haptic()
                            engine.seekBy(-10)
                            showControlsTemporarily()
                        } label: {
                            Image(systemName: "gobackward.10")
                                .font(.system(size: isFullscreen ? 24 : 20, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: isFullscreen ? 52 : 44, height: isFullscreen ? 52 : 44)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                        }

                        Button {
                            haptic()
                            engine.togglePlayPause()
                            showControlsTemporarily()
                        } label: {
                            Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: isFullscreen ? 28 : 24, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: isFullscreen ? 66 : 56, height: isFullscreen ? 66 : 56)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(
                                    Circle().stroke(
                                        LinearGradient(colors: [coralStart.opacity(0.65), Color.white.opacity(0.24)], startPoint: .topLeading, endPoint: .bottomTrailing),
                                        lineWidth: 1.1
                                    )
                                )
                        }

                        Button {
                            haptic()
                            engine.seekBy(10)
                            showControlsTemporarily()
                        } label: {
                            Image(systemName: "goforward.10")
                                .font(.system(size: isFullscreen ? 24 : 20, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: isFullscreen ? 52 : 44, height: isFullscreen ? 52 : 44)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                        }
                    }

                    Spacer(minLength: 0)

                    // Bottom Scrubber + Bottom-Right Quality Selector + Fullscreen Toggle
                    LumenBottomControlsBar(
                        clock: engine.clock,
                        isScrubbing: $isScrubbing,
                        isFullscreen: isFullscreen,
                        isCompact: isCompactWidth,
                        activeQualityBadge: engine.activeQualityBadge,
                        preferredQuality: model.preferredQuality,
                        availableQualities: engine.availableQualities,
                        coralStart: coralStart,
                        coralEnd: coralEnd,
                        onSeek: { engine.seek(to: $0) },
                        onSelectQuality: { q in
                            haptic()
                            model.preferredQuality = q
                            showControlsTemporarily()
                        },
                        onOpenSettings: { model.showSettingsSheet = true },
                        onToggleFullscreen: {
                            haptic()
                            engine.toggleFullscreen()
                            showControlsTemporarily()
                        },
                        onEditingStarted: { hideControlsWork?.cancel() },
                        onEditingEnded: { scheduleAutoHide() }
                    )
                    .padding(.horizontal, horizontalPad)
                    .padding(.bottom, bottomPad)
                }
            }
            .opacity(controlsVisible ? 1 : 0)
            .allowsHitTesting(controlsVisible)
            .animation(.easeOut(duration: 0.20), value: controlsVisible)
        }
        .frame(width: width, height: height)
    }

    // MARK: - Floating Liquid Glass Mini-Player

    @ViewBuilder
    private func miniGlassBackground(width: CGFloat, height: CGFloat) -> some View {
        ZStack(alignment: .bottomLeading) {
            HStack(spacing: 10) {
                Color.clear.frame(width: 72, height: 40)

                VStack(alignment: .leading, spacing: 2) {
                    Text(engine.currentTitle.isEmpty ? "Reproduciendo..." : engine.currentTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Text(engine.currentAuthor)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.70))
                            .lineLimit(1)
                        Text("• \(engine.activeQualityBadge)")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .foregroundColor(coralStart)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Color.clear.frame(width: 74, height: 34)
            }
            .padding(.horizontal, 10)
            .frame(width: width, height: height)

            LumenMiniProgressLine(clock: engine.clock, width: width, coralStart: coralStart, coralEnd: coralEnd)
        }
        .frame(width: width, height: height)
        .background(
            ZStack {
                obsidianBg.opacity(0.68)
                RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.ultraThinMaterial)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(
                    LinearGradient(colors: [Color.white.opacity(0.30), Color.white.opacity(0.08)], startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.9
                )
        )
        .shadow(color: .black.opacity(0.55), radius: 16, y: 8)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func miniActionButtons(width: CGFloat, height: CGFloat) -> some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)

            Button {
                haptic()
                engine.togglePlayPause()
            } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.12), in: Circle())
            }
            .accessibilityLabel(engine.isPlaying ? "Pausar" : "Reproducir")

            Button {
                haptic()
                engine.close()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(.white.opacity(0.82))
                    .frame(width: 30, height: 30)
            }
            .accessibilityLabel("Cerrar reproductor")
        }
        .padding(.horizontal, 10)
        .frame(width: width, height: height)
    }

    // MARK: - HUD Helpers

    private func haptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func toggleControls() {
        controlsVisible.toggle()
        if controlsVisible { scheduleAutoHide() } else { hideControlsWork?.cancel() }
    }

    private func showControlsTemporarily() {
        controlsVisible = true
        scheduleAutoHide()
    }

    private func scheduleAutoHide() {
        hideControlsWork?.cancel()
        guard engine.isPlaying && !isScrubbing else { return }
        let work = DispatchWorkItem {
            if engine.isPlaying && !isScrubbing {
                controlsVisible = false
            }
        }
        hideControlsWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2, execute: work)
    }

    private func showSeekRipple(_ text: String) {
        withAnimation(.spring(response: 0.22, dampingFraction: 0.80)) {
            seekRippleText = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
            if seekRippleText == text {
                withAnimation(.easeOut(duration: 0.18)) { seekRippleText = nil }
            }
        }
    }
}
