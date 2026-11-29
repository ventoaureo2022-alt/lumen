import Foundation
import SwiftUI
import UIKit
import MediaPlayer

// MARK: - Player chrome

/// Transparent control layer drawn on top of the immortal AVPlayerLayer owned by RootView.
/// This file never draws video pixels and never creates an AVPlayerLayer or a second player.
struct PlayerScreenView: View {
    @EnvironmentObject private var state: LumenAppState

    init() {}

    var body: some View {
        LumenPlayerChromeView(state: state, engine: state.engine, store: state.store)
    }
}

// MARK: - Chrome

struct LumenPlayerChromeView: View {
    @ObservedObject var state: LumenAppState
    @ObservedObject var engine: LumenPlayerEngine
    @ObservedObject var store: LumenStore

    @State private var controlsVisible = true
    @State private var dragValue: Double = 0
    @State private var isDragging = false
    @State private var speedBeforeHold: Double = 1

    let speedOptions: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]
    let skipSymbolSeconds: [Int] = [5, 10, 15, 30, 45, 60]

    private var video: LumenVideo? {
        state.presentedVideo ?? engine.video
    }
    var body: some View {
        GeometryReader { proxy in
            let safe = proxy.safeAreaInsets
            ZStack {
                gestureLayer
                topGradient
                bottomGradient
                controls(safe: safe)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .ignoresSafeArea()
    }

    // MARK: gesture surface (always below every control)

    private var gestureLayer: some View {
        LumenPlayerGestureLayer(
            onSingleTap: {
                controlsVisible.toggle()
            },
            onDoubleTap: { isLeftHalf in
                let delta = Double(store.settings.doubleTapSeconds)
                engine.skip(by: isLeftHalf ? -delta : delta)
            },
            onHoldBegan: {
                speedBeforeHold = engine.speed
                engine.setSpeed(2)
            },
            onHoldEnded: {
                engine.setSpeed(speedBeforeHold)
            }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: gradients (decorative depth only, never interactive)

    private var topGradient: some View {
        VStack(spacing: 0) {
            LinearGradient(
                colors: [Color.black.opacity(0.78), Color.black.opacity(0)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 168)
            Spacer(minLength: 0)
        }
        .allowsHitTesting(false)
        .opacity(controlsVisible ? 1 : 0)
        .animation(.easeInOut(duration: 0.22), value: controlsVisible)
    }

    private var bottomGradient: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            LinearGradient(
                colors: [Color.black.opacity(0), Color.black.opacity(0.86)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 236)
        }
        .allowsHitTesting(false)
        .opacity(controlsVisible ? 1 : 0)
        .animation(.easeInOut(duration: 0.22), value: controlsVisible)
    }

    // MARK: controls container

    private func controls(safe: EdgeInsets) -> some View {
        VStack(spacing: 0) {
            topBar
                .padding(.horizontal, 6)
                .padding(.top, max(safe.top, 10))
            Spacer(minLength: 0)
            centerControls
                .padding(.horizontal, 12)
            Spacer(minLength: 0)
            bottomControls
                .padding(.leading, max(safe.leading, 14))
                .padding(.trailing, max(safe.trailing, 14))
                .padding(.bottom, max(safe.bottom, 12))
        }
        .opacity(controlsVisible ? 1 : 0)
        .allowsHitTesting(controlsVisible)
        .animation(.easeInOut(duration: 0.22), value: controlsVisible)
    }

    // MARK: top bar

    private var topBar: some View {
        HStack(alignment: .top, spacing: 4) {
            LumenIconButton(systemName: "chevron.down", size: 18) {
                state.minimizeToPictureInPicture()
            }
            .accessibilityLabel(Text("Minimizar"))

            titleBlock
                .padding(.top, 10)

            Spacer(minLength: 0)

            topBarActions
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(video?.title ?? "Sin video")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            if let channel = video?.channelName, !channel.isEmpty {
                Text(channel)
                    .font(.system(size: 11))
                    .foregroundStyle(LumenTheme.textSecondary)
                    .lineLimit(1)
            }
        }
    }

    private var topBarActions: some View {
        HStack(spacing: 0) {
            queueButton
            pipButton
            saveButton
        }
    }

    private var queueButton: some View {
        LumenIconButton(systemName: "list.bullet", size: 17) {
            state.isShowingQueue = true
        }
        .accessibilityLabel(Text("Cola"))
    }

    private var pipButton: some View {
        LumenIconButton(
            systemName: engine.isPiPActive ? "pip.fill" : "pip.enter",
            size: 17,
            tint: engine.canUsePiP ? .white : LumenTheme.textTertiary
        ) {
            if engine.isPiPActive {
                engine.stopPiP()
            } else {
                engine.startPiP()
            }
        }
        .disabled(!engine.canUsePiP)
        .accessibilityLabel(Text(engine.isPiPActive ? "Salir de PiP" : "PiP"))
    }

    @ViewBuilder
    private var saveButton: some View {
        if let video {
            LumenIconButton(
                systemName: store.isInWatchLater(videoId: video.id) ? "bookmark.fill" : "bookmark",
                size: 17,
                tint: store.isInWatchLater(videoId: video.id) ? LumenTheme.accent : .white
            ) {
                state.toggleWatchLater(video)
            }
            .accessibilityLabel(Text("Guardar"))
        }
    }

    // MARK: center transport

    private var centerControls: some View {
        VStack(spacing: 16) {
            if showsSpinner {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
                    .scaleEffect(1.2)
            }
            HStack(spacing: 34) {
                LumenIconButton(systemName: skipBackSymbol, size: 24) {
                    engine.skip(by: -Double(store.settings.doubleTapSeconds))
                }
                .accessibilityLabel(Text("Retroceder"))

                Button {
                    engine.togglePlayPause()
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color.black.opacity(0.42))
                            .frame(width: 68, height: 68)
                        Image(systemName: playSymbol)
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(engine.isPlaying ? "Pausa" : "Reproducir"))

                LumenIconButton(systemName: skipForwardSymbol, size: 24) {
                    engine.skip(by: Double(store.settings.doubleTapSeconds))
                }
                .accessibilityLabel(Text("Avanzar"))
            }
            if let error = engine.errorText {
                errorBox(error)
            }
        }
    }

    private func errorBox(_ message: String) -> some View {
        VStack(spacing: 8) {
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(3)
            HStack(spacing: 8) {
                Button {
                    engine.retry()
                } label: {
                    Text("Reintentar")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(LumenTheme.accent)
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                if engine.isLive {
                    Button {
                        engine.seekToLiveEdge()
                    } label: {
                        Text("Ir al directo")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.16))
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: 360)
        .background(Color.black.opacity(0.62))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: bottom controls

    private var bottomControls: some View {
        VStack(spacing: 8) {
            if engine.isLive {
                liveRow
            } else {
                scrubber
            }
            secondaryRow
            diagnosticsRow
        }
        .padding(.top, 8)
    }

    private var liveRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Circle()
                    .fill(LumenTheme.accent)
                    .frame(width: 6, height: 6)
                Text("EN DIRECTO")
                    .font(.system(size: 10, weight: .heavy))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(LumenTheme.accent.opacity(0.24))
            .clipShape(Capsule())

            Button {
                engine.seekToLiveEdge()
            } label: {
                Text("Ir al directo")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.16))
                    .foregroundStyle(.white)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
        }
    }

    private var scrubber: some View {
        HStack(spacing: 10) {
            Text(LumenFormat.duration(displayedTime))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(LumenTheme.textSecondary)
                .frame(minWidth: 40, alignment: .trailing)

            VStack(spacing: 2) {
                Slider(
                    value: scrubBinding,
                    in: 0...max(engine.duration, 1),
                    onEditingChanged: { editing in
                        if editing {
                            dragValue = engine.currentTime
                            isDragging = true
                        } else {
                            isDragging = false
                            engine.seek(to: dragValue)
                        }
                    }
                )
                .tint(LumenTheme.accent)

                LumenProgressLine(fraction: engine.bufferedFraction, height: 2)
                    .padding(.horizontal, 6)
                    .opacity(0.85)
            }

            Text(LumenFormat.duration(engine.duration))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(LumenTheme.textSecondary)
                .frame(minWidth: 40, alignment: .leading)
        }
    }

    private var secondaryRow: some View {
        HStack(spacing: 12) {
            speedMenu
            qualityMenu
            Spacer(minLength: 0)
            LumenIconButton(systemName: "backward.end.fill", size: 15) {
                state.playPrevious()
            }
            .accessibilityLabel(Text("Anterior"))
            LumenIconButton(systemName: "forward.end.fill", size: 15) {
                state.playNext()
            }
            .accessibilityLabel(Text("Siguiente"))
        }
    }

    private var speedMenu: some View {
        Menu {
            ForEach(speedOptions, id: \.self) { option in
                Button {
                    engine.setSpeed(option)
                } label: {
                    if abs(engine.speed - option) < 0.01 {
                        Label(speedLabel(option), systemImage: "checkmark")
                    } else {
                        Text(speedLabel(option))
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(speedLabel(engine.speed))
                    .font(.system(size: 11, weight: .semibold))
                Image(systemName: "chevron.up")
                    .font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.14))
            .clipShape(Capsule())
        }
        .accessibilityLabel(Text("Velocidad"))
    }

    private var qualityMenu: some View {
        Menu {
            ForEach(LumenQuality.allCases) { quality in
                Button {
                    state.changeQuality(quality)
                } label: {
                    if quality == store.settings.maxQuality {
                        Label(quality.label, systemImage: "checkmark")
                    } else {
                        Text(quality.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "4k.tv")
                    .font(.system(size: 10, weight: .semibold))
                Text(store.settings.maxQuality.label)
                    .font(.system(size: 11, weight: .semibold))
                Image(systemName: "chevron.up")
                    .font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.14))
            .clipShape(Capsule())
        }
        .accessibilityLabel(Text("Calidad"))
    }

    private var diagnosticsRow: some View {
        Text("\(engine.qualityLabel) - \(engine.routeLabel)")
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(LumenTheme.textTertiary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: derived values

    private var showsSpinner: Bool {
        if engine.isBuffering {
            return true
        }
        switch engine.phase {
        case .resolving, .loading:
            return true
        default:
            return false
        }
    }

    private var playSymbol: String {
        if engine.isEnded {
            return "arrow.counterclockwise"
        }
        return engine.isPlaying ? "pause.fill" : "play.fill"
    }

    private var skipBackSymbol: String {
        skipSymbol("gobackward")
    }

    private var skipForwardSymbol: String {
        skipSymbol("goforward")
    }

    private func skipSymbol(_ base: String) -> String {
        let seconds = store.settings.doubleTapSeconds
        return skipSymbolSeconds.contains(seconds) ? "\(base).\(seconds)" : base
    }

    private func speedLabel(_ value: Double) -> String {
        String(format: "%gx", value)
    }

    private var displayedTime: Double {
        isDragging ? dragValue : engine.currentTime
    }

    private var scrubBinding: Binding<Double> {
        Binding(
            get: {
                let upper = max(engine.duration, 1)
                let raw = isDragging ? dragValue : engine.currentTime
                return min(max(raw, 0), upper)
            },
            set: { newValue in
                dragValue = newValue
            }
        )
    }
}

// MARK: - Gesture layer

/// Full size transparent UIKit surface. It sits below every SwiftUI control so buttons keep
/// working, and provides double tap skip, hold for 2x and vertical drag for brightness/volume.
struct LumenPlayerGestureLayer: UIViewRepresentable {
    var onSingleTap: () -> Void
    var onDoubleTap: (Bool) -> Void
    var onHoldBegan: () -> Void
    var onHoldEnded: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isOpaque = false

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap(_:))
        )
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        view.addGestureRecognizer(singleTap)

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.35
        view.addGestureRecognizer(longPress)

        let pan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handlePan(_:))
        )
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)

        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: LumenPlayerGestureLayer

        private var isHolding = false
        private var panLeftHalf = false
        private var startBrightness: Double = 0.5
        private var startVolume: Double = 0.5
        private var volumeView: MPVolumeView?
        private var volumeSlider: UISlider?

        init(_ parent: LumenPlayerGestureLayer) {
            self.parent = parent
            super.init()
        }

        @objc func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            parent.onSingleTap()
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let width = max(view.bounds.width, 1)
            let isLeftHalf = gesture.location(in: view).x < width / 2
            let feedback = UIImpactFeedbackGenerator(style: .light)
            feedback.impactOccurred()
            parent.onDoubleTap(isLeftHalf)
        }

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began:
                guard !isHolding else { return }
                isHolding = true
                parent.onHoldBegan()
            case .ended, .cancelled, .failed:
                guard isHolding else { return }
                isHolding = false
                parent.onHoldEnded()
            default:
                break
            }
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            let translation = gesture.translation(in: view)
            switch gesture.state {
            case .began:
                panLeftHalf = gesture.location(in: view).x < max(view.bounds.width, 1) / 2
                startBrightness = Self.screenBrightness()
                startVolume = Double(volumeSliderFor(view)?.value ?? 0.5)
            case .changed:
                guard abs(translation.y) > 30, abs(translation.y) > abs(translation.x) else { return }
                let normalized = max(-1.0, min(1.0, -Double(translation.y) / 120.0))
                if panLeftHalf {
                    Self.setBrightness(startBrightness + normalized)
                } else if let slider = volumeSliderFor(view) {
                    slider.value = Float(max(0, min(1, startVolume + normalized)))
                }
            default:
                break
            }
        }

        private func volumeSliderFor(_ host: UIView) -> UISlider? {
            if let slider = volumeSlider {
                return slider
            }
            let view = MPVolumeView(frame: CGRect(x: -200, y: -200, width: 40, height: 40))
            view.alpha = 0.01
            volumeView = view
            host.window?.addSubview(view)
            let slider = Self.firstSlider(in: view)
            volumeSlider = slider
            return slider
        }

        private static func firstSlider(in view: UIView) -> UISlider? {
            if let slider = view as? UISlider {
                return slider
            }
            for subview in view.subviews {
                if let found = firstSlider(in: subview) {
                    return found
                }
            }
            return nil
        }

        private static func screenBrightness() -> Double {
            let screen = UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.screen }
                .first
            return Double(screen?.brightness ?? 0.5)
        }

        private static func setBrightness(_ value: Double) {
            let screen = UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.screen }
                .first
            screen?.brightness = CGFloat(max(0.02, min(1, value)))
        }
    }
}
