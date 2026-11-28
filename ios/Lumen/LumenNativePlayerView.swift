import SwiftUI
import UIKit
import AVKit
import AVFoundation

// MARK: - Clipped Native AVPlayerLayer Host View

final class LumenPlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        playerLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

struct LumenAVPlayerSurface: UIViewRepresentable {
    @ObservedObject var manager: LumenPlayerManager
    var autoPiP: Bool

    func makeUIView(context: Context) -> LumenPlayerLayerView {
        let view = LumenPlayerLayerView(frame: .zero)
        manager.attachPlayerLayerView(view)
        return view
    }

    func updateUIView(_ uiView: LumenPlayerLayerView, context: Context) {
        manager.attachPlayerLayerView(uiView)
        manager.pipController?.canStartPictureInPictureAutomaticallyFromInline = autoPiP
        uiView.setNeedsLayout()
    }
}

// MARK: - Interactive UIKit Gesture Surface (120Hz Direct Finger Tracking + Left-Edge Pan + Double Tap)

struct LumenGestureSurface: UIViewRepresentable {
    var isEnabled: Bool
    var reserveBottomHeight: CGFloat
    var onSingleTap: () -> Void
    var onDoubleTapLeft: () -> Void
    var onDoubleTapRight: () -> Void
    var onPanChanged: (CGPoint, Bool) -> Void          // (translation, isEdgeSwipe)
    var onPanEnded: (CGPoint, CGPoint, Bool) -> Void   // (translation, velocity, isEdgeSwipe)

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

        let edgePan = UIScreenEdgePanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleEdgePan(_:)))
        edgePan.edges = .left
        edgePan.delegate = context.coordinator

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = context.coordinator
        pan.cancelsTouchesInView = false
        pan.require(toFail: edgePan)

        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(edgePan)
        view.addGestureRecognizer(pan)

        context.coordinator.panRecognizer = pan
        context.coordinator.edgePanRecognizer = edgePan
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.panRecognizer?.isEnabled = isEnabled
        context.coordinator.edgePanRecognizer?.isEnabled = isEnabled
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: LumenGestureSurface
        weak var panRecognizer: UIPanGestureRecognizer?
        weak var edgePanRecognizer: UIScreenEdgePanGestureRecognizer?

        init(parent: LumenGestureSurface) {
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
            switch gr.state {
            case .changed:
                parent.onPanChanged(gr.translation(in: view), true)
            case .ended, .cancelled, .failed:
                parent.onPanEnded(gr.translation(in: view), gr.velocity(in: view), true)
            default:
                break
            }
        }

        @objc func handlePan(_ gr: UIPanGestureRecognizer) {
            guard let view = gr.view else { return }
            switch gr.state {
            case .changed:
                parent.onPanChanged(gr.translation(in: view), false)
            case .ended, .cancelled, .failed:
                parent.onPanEnded(gr.translation(in: view), gr.velocity(in: view), false)
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if otherGestureRecognizer.view is UISlider { return false }
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard parent.isEnabled else { return false }
            if let pan = gestureRecognizer as? UIPanGestureRecognizer,
               !(gestureRecognizer is UIScreenEdgePanGestureRecognizer),
               let view = pan.view {
                let loc = pan.location(in: view)
                if parent.reserveBottomHeight > 0 && view.bounds.height > 120 && loc.y > view.bounds.height - parent.reserveBottomHeight {
                    return false
                }
                let vel = pan.velocity(in: view)
                return abs(vel.y) > abs(vel.x) * 0.65 || loc.x < 34
            }
            return true
        }
    }
}

// MARK: - Native AirPlay Route Picker Button

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView(frame: .zero)
        picker.tintColor = .white
        picker.activeTintColor = UIColor(red: 1.0, green: 0.37, blue: 0.23, alpha: 1.0)
        picker.prioritizesVideoDevices = true
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - LumenNativePlayer (100% Custom Native Player View for Expanded, Fullscreen & Mini)

struct LumenNativePlayer: View {
    @ObservedObject var model: LumenWebModel
    let screenSize: CGSize
    let safeInsets: EdgeInsets
    let inlineHeight: CGFloat
    let dockTotalBottomOffset: CGFloat
    let isCompactWidth: Bool

    @State private var dragY: CGFloat = 0
    @State private var dragX: CGFloat = 0
    @State private var miniDragY: CGFloat = 0
    @State private var controlsVisible = true
    @State private var controlsHideWork: DispatchWorkItem?
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var seekRippleText: String?

    private let obsidianBg = Color(red: 0.031, green: 0.035, blue: 0.055)
    private let coralStart = Color(red: 1.0, green: 0.37, blue: 0.23)
    private let coralEnd = Color(red: 1.0, green: 0.16, blue: 0.41)

    private var manager: LumenPlayerManager { model.playerManager }

    var body: some View {
        let isFullscreen = manager.isFullscreen
        let isMini = manager.isMini
        let isExpandedLike = manager.showsExpandedSurface

        let miniWidth = screenSize.width - (isCompactWidth ? 24 : 32)
        let miniHeight: CGFloat = 58
        let containerWidth: CGFloat = isMini ? miniWidth : screenSize.width
        let containerHeight: CGFloat = isFullscreen ? screenSize.height : (isMini ? miniHeight : inlineHeight)

        let surfaceW: CGFloat = manager.isCompactPiPAnchor ? 160 : (isMini ? 70 : containerWidth)
        let surfaceH: CGFloat = manager.isCompactPiPAnchor ? 90 : (isMini ? 40 : containerHeight)

        let dragMagnitude = max(max(0, dragY), max(0, dragX))
        let interactiveScale: CGFloat = {
            guard isExpandedLike else { return 1.0 }
            if dragMagnitude > 0 {
                return max(0.84, 1.0 - (dragMagnitude / 920.0))
            }
            if dragY < 0 {
                return min(1.04, 1.0 + (abs(dragY) / 1200.0))
            }
            return 1.0
        }()
        let interactiveCornerRadius: CGFloat = isMini ? 20 : min(24, dragMagnitude * 0.18)

        ZStack {
            if isMini {
                miniBackground(width: miniWidth, height: miniHeight)
            }

            // Layer 1: Single persistent native AVPlayerLayer
            LumenAVPlayerSurface(manager: manager, autoPiP: model.autoPiPEnabled)
                .frame(width: surfaceW, height: surfaceH)
                .clipShape(RoundedRectangle(cornerRadius: isMini ? 10 : 0, style: .continuous))
                .offset(x: isMini ? -(miniWidth / 2) + 45 : 0)

            // Layer 2: Interactive 120Hz UIKit Gesture Surface (behind HUD buttons so Menu & buttons never drop touches)
            LumenGestureSurface(
                isEnabled: !isScrubbing,
                reserveBottomHeight: isExpandedLike && controlsVisible ? 56 : 0,
                onSingleTap: {
                    if isMini {
                        haptic()
                        model.expandCurrentVideoDetail()
                    } else {
                        toggleControls()
                    }
                },
                onDoubleTapLeft: {
                    guard isExpandedLike else { return }
                    haptic()
                    manager.seekBy(-10)
                    showSeekRipple("-10s")
                },
                onDoubleTapRight: {
                    guard isExpandedLike else { return }
                    haptic()
                    manager.seekBy(10)
                    showSeekRipple("+10s")
                },
                onPanChanged: { translation, isEdge in
                    handlePanChanged(translation: translation, isEdge: isEdge, isFullscreen: isFullscreen, isExpandedLike: isExpandedLike, isMini: isMini)
                },
                onPanEnded: { translation, velocity, isEdge in
                    handlePanEnded(translation: translation, velocity: velocity, isEdge: isEdge, isFullscreen: isFullscreen, isExpandedLike: isExpandedLike, isMini: isMini)
                }
            )
            .frame(width: containerWidth, height: containerHeight)

            // Layer 3a: Mini-player interactive Play/Pause & Close buttons strictly above gesture layer
            if isMini {
                miniControls(width: miniWidth, height: miniHeight)
            }

            // Layer 3b: Expanded / Fullscreen HUD (Safe Area + >20pt edge insets on all controls)
            if isExpandedLike {
                playerHUD(
                    width: containerWidth,
                    height: containerHeight,
                    isFullscreen: isFullscreen
                )
            }

            // Layer 4: Non-blocking loading / buffering indicator
            if isExpandedLike && (manager.isLoading || manager.isBuffering) {
                ZStack {
                    if manager.isLoading { Color.black.opacity(0.65) }
                    ProgressView()
                        .tint(coralStart)
                        .scaleEffect(1.15)
                }
                .frame(width: containerWidth, height: containerHeight)
                .allowsHitTesting(false)
            }
        }
        .frame(width: containerWidth, height: containerHeight)
        .background(isExpandedLike ? Color.black : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: interactiveCornerRadius, style: .continuous))
        .offset(
            x: isExpandedLike ? dragX : 0,
            y: isExpandedLike ? dragY : miniDragY
        )
        .scaleEffect(interactiveScale)
        .opacity(isMini ? max(0.18, 1.0 - (max(0, miniDragY) / 110.0)) : 1.0)
        .padding(.bottom, isMini ? dockTotalBottomOffset : 0)
        .onChange(of: manager.isPlaying) { playing in
            if playing { scheduleAutoHide() }
        }
        .onChange(of: manager.currentVideoId) { _ in
            showControlsTemporarily()
        }
        .onChange(of: manager.state) { newState in
            if newState == .expanded || newState == .fullscreen {
                showControlsTemporarily()
            }
        }
    }

    // MARK: - Gesture Handling (ProMotion Interactive Springs)

    private func handlePanChanged(
        translation: CGPoint,
        isEdge: Bool,
        isFullscreen: Bool,
        isExpandedLike: Bool,
        isMini: Bool
    ) {
        let dx = translation.x
        let dy = translation.y

        if isFullscreen {
            if isEdge && dx > 0 {
                dragX = min(dx * 0.72, 180)
                dragY = 0
            } else if dy > 0 && abs(dy) > abs(dx) * 0.65 {
                dragY = min(dy * 0.78, 190)
                dragX = 0
            }
        } else if isExpandedLike {
            if isEdge && dx > 0 {
                dragX = min(dx * 0.65, 150)
                dragY = 0
            } else if abs(dy) > abs(dx) * 0.65 {
                dragY = dy > 0 ? min(dy * 0.80, 175) : max(dy * 0.48, -64)
                dragX = 0
            }
        } else if isMini {
            if abs(dy) > abs(dx) {
                miniDragY = dy > 0 ? min(dy, 120) : max(dy * 0.50, -48)
            }
        }
    }

    private func handlePanEnded(
        translation: CGPoint,
        velocity: CGPoint,
        isEdge: Bool,
        isFullscreen: Bool,
        isExpandedLike: Bool,
        isMini: Bool
    ) {
        let dx = translation.x
        let dy = translation.y
        let vx = velocity.x
        let vy = velocity.y

        if isFullscreen {
            let exitDown = (dy > 62 || vy > 460) && abs(dy) > abs(dx) * 0.65
            let exitEdge = isEdge && (dx > 54 || vx > 420)
            withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86)) {
                dragY = 0
                dragX = 0
            }
            if exitDown || exitEdge {
                haptic()
                manager.exitFullscreen()
            }
        } else if isExpandedLike {
            let swipeDownMini = (dy > 58 || vy > 450) && abs(dy) > abs(dx) * 0.65
            let swipeUpFS = (dy < -44 || vy < -400) && abs(dy) > abs(dx) * 0.65
            let edgeBack = isEdge && (dx > 52 || vx > 420)

            withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86)) {
                dragY = 0
                dragX = 0
            }
            if swipeDownMini {
                haptic()
                model.minimizeToBrowse()
            } else if swipeUpFS {
                haptic()
                manager.enterFullscreen()
            } else if edgeBack {
                haptic()
                model.goBack()
            }
        } else if isMini {
            if (dy > 44 || vy > 400) && abs(dy) > abs(dx) {
                haptic()
                withAnimation(.easeOut(duration: 0.16)) { miniDragY = 125 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                    miniDragY = 0
                    manager.close()
                }
            } else if (dy < -30 || vy < -340) && abs(dy) > abs(dx) {
                haptic()
                withAnimation(.interactiveSpring(response: 0.30, dampingFraction: 0.86)) {
                    miniDragY = 0
                }
                model.expandCurrentVideoDetail()
            } else {
                withAnimation(.interactiveSpring(response: 0.26, dampingFraction: 0.85)) {
                    miniDragY = 0
                }
            }
        }
    }

    // MARK: - Expanded & Fullscreen HUD (Strictly > 20pt from System Edges & Control Center)

    @ViewBuilder
    private func playerHUD(width: CGFloat, height: CGFloat, isFullscreen: Bool) -> some View {
        // Horizontal inset is ALWAYS >= 22pt in portrait (and >= 44pt / Dynamic Island safe in landscape)
        // Top inset is >= 12pt inside portrait container (which already starts below safeAreaInsets.top >= 54pt -> >= 66pt from physical top!)
        // and >= 26pt in fullscreen landscape (strictly > 20pt from top edge so Control Center NEVER steals taps!)
        let sideSafe = max(safeInsets.leading, safeInsets.trailing)
        let horizontalPad: CGFloat = isFullscreen ? max(sideSafe, 44) : 22
        let topPad: CGFloat = isFullscreen ? max(safeInsets.top, 26) : 12
        let bottomPad: CGFloat = isFullscreen ? max(safeInsets.bottom, 22) : 10

        ZStack {
            if let ripple = seekRippleText {
                Text(ripple)
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.24), lineWidth: 0.8))
                    .allowsHitTesting(false)
                    .transition(.scale.combined(with: .opacity))
            }

            Group {
                LinearGradient(
                    colors: [Color.black.opacity(0.58), Color.black.opacity(0.10), Color.black.opacity(0.68)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)

                VStack(spacing: 0) {
                    // Top Controls Bar (strictly inside safe zone, >20pt from every system edge)
                    HStack(spacing: 10) {
                        Button {
                            haptic()
                            if isFullscreen {
                                manager.exitFullscreen()
                            } else {
                                model.minimizeToBrowse()
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                        }
                        .accessibilityLabel(isFullscreen ? "Salir de pantalla completa" : "Minimizar vídeo")

                        if manager.isPiPSupported {
                            Button {
                                haptic()
                                manager.startPictureInPicture()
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
                            Text(manager.currentTitle)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white.opacity(0.94))
                                .lineLimit(1)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                        }

                        Spacer(minLength: 8)

                        if isFullscreen {
                            Button {
                                haptic()
                                manager.toggleAspectFill()
                                showControlsTemporarily()
                            } label: {
                                Image(systemName: manager.isAspectFill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right.square")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 34, height: 34)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                            }
                            .accessibilityLabel("Ajustar pantalla panorámica")
                        }

                        AirPlayButton()
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))

                        // Native Quality Selector Menu (>20pt from right & top edges; never intercepted by Control Center)
                        Menu {
                            Section("Calidad de vídeo") {
                                ForEach(manager.availableQualities) { quality in
                                    Button {
                                        haptic()
                                        model.preferredQuality = quality
                                        showControlsTemporarily()
                                    } label: {
                                        if model.preferredQuality == quality {
                                            Label(quality.displayName, systemImage: "checkmark")
                                        } else {
                                            Text(quality.displayName)
                                        }
                                    }
                                }
                            }
                            Divider()
                            Button {
                                model.showSettingsSheet = true
                            } label: {
                                Label("Ajustes de Lumen", systemImage: "slider.horizontal.3")
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "sparkles.tv.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(
                                        LinearGradient(colors: [coralStart, coralEnd], startPoint: .topLeading, endPoint: .bottomTrailing)
                                    )
                                Text(manager.activeQualityBadge)
                                    .font(.system(size: 12, weight: .bold, design: .rounded))
                                    .foregroundColor(.white)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundColor(.white.opacity(0.72))
                            }
                            .padding(.horizontal, 11)
                            .frame(height: 34)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.26), lineWidth: 0.9))
                            .contentShape(Capsule())
                        }
                        .menuOrder(.fixed)
                        .accessibilityLabel("Selector de calidad")
                    }
                    .padding(.horizontal, horizontalPad)
                    .padding(.top, topPad)

                    Spacer(minLength: 0)

                    // Center Transport Row (-10s, Play/Pause, +10s)
                    HStack(spacing: isFullscreen ? 46 : (isCompactWidth ? 26 : 36)) {
                        Button {
                            haptic()
                            manager.seekBy(-10)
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
                            manager.togglePlayPause()
                            showControlsTemporarily()
                        } label: {
                            Image(systemName: manager.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: isFullscreen ? 28 : 24, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: isFullscreen ? 66 : 56, height: isFullscreen ? 66 : 56)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.30), lineWidth: 1))
                        }

                        Button {
                            haptic()
                            manager.seekBy(10)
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

                    // Bottom Scrubber & Fullscreen Toggle
                    HStack(spacing: 10) {
                        Text(formatTime(isScrubbing ? scrubValue : manager.currentTime))
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.94))
                            .frame(minWidth: 38, alignment: .leading)

                        Slider(
                            value: Binding(
                                get: { isScrubbing ? scrubValue : manager.currentTime },
                                set: { newVal in scrubValue = newVal }
                            ),
                            in: 0...max(manager.duration, 1),
                            onEditingChanged: { editing in
                                isScrubbing = editing
                                if editing {
                                    controlsHideWork?.cancel()
                                    scrubValue = manager.currentTime
                                } else {
                                    manager.seek(to: scrubValue)
                                    scheduleAutoHide()
                                }
                            }
                        )
                        .tint(coralStart)

                        Text(formatTime(manager.duration))
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.76))
                            .frame(minWidth: 38, alignment: .trailing)

                        Button {
                            haptic()
                            manager.toggleFullscreen()
                            showControlsTemporarily()
                        } label: {
                            Image(systemName: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                        }
                        .accessibilityLabel(isFullscreen ? "Salir de pantalla completa" : "Pantalla completa")
                    }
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
    private func miniBackground(width: CGFloat, height: CGFloat) -> some View {
        let progress: CGFloat = manager.duration > 0
            ? CGFloat(min(1, max(0, manager.currentTime / manager.duration)))
            : 0

        ZStack(alignment: .bottomLeading) {
            HStack(spacing: 10) {
                Color.clear.frame(width: 70, height: 40)

                VStack(alignment: .leading, spacing: 2) {
                    Text(manager.currentTitle.isEmpty ? "Reproduciendo..." : manager.currentTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Text(manager.currentAuthor)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.70))
                            .lineLimit(1)
                        Text("• \(manager.activeQualityBadge)")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .foregroundColor(coralStart)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Color.clear.frame(width: 72, height: 34)
            }
            .padding(.horizontal, 10)
            .frame(width: width, height: height)

            Rectangle()
                .fill(LinearGradient(colors: [coralStart, coralEnd], startPoint: .leading, endPoint: .trailing))
                .frame(width: max(0, width * progress), height: 2.5)
        }
        .frame(width: width, height: height)
        .background(
            ZStack {
                obsidianBg.opacity(0.62)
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
        .shadow(color: .black.opacity(0.52), radius: 16, y: 8)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func miniControls(width: CGFloat, height: CGFloat) -> some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)

            Button {
                haptic()
                manager.togglePlayPause()
            } label: {
                Image(systemName: manager.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.12), in: Circle())
            }
            .accessibilityLabel(manager.isPlaying ? "Pausar" : "Reproducir")

            Button {
                haptic()
                manager.close()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(.white.opacity(0.80))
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

    private func scheduleAutoHide() {
        controlsHideWork?.cancel()
        guard manager.isPlaying && !isScrubbing else { return }
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.24)) {
                controlsVisible = false
            }
        }
        controlsHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.2, execute: work)
    }

    private func showControlsTemporarily() {
        withAnimation(.easeOut(duration: 0.18)) {
            controlsVisible = true
        }
        scheduleAutoHide()
    }

    private func toggleControls() {
        if controlsVisible {
            controlsHideWork?.cancel()
            withAnimation(.easeOut(duration: 0.20)) { controlsVisible = false }
        } else {
            showControlsTemporarily()
        }
    }

    private func showSeekRipple(_ text: String) {
        withAnimation(.spring(response: 0.22, dampingFraction: 0.80)) {
            seekRippleText = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
            withAnimation(.easeOut(duration: 0.20)) {
                if seekRippleText == text { seekRippleText = nil }
            }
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
