import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var model = LumenWebModel()
    @State private var expandedDragY: CGFloat = 0
    @State private var miniDragY: CGFloat = 0

    private let obsidianBg = Color(red: 0.031, green: 0.035, blue: 0.055)
    private let coralAccent = Color(red: 1.0, green: 0.37, blue: 0.23)

    private func triggerLightHaptic() {
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.impactOccurred()
    }

    var body: some View {
        ZStack(alignment: .top) {
            // Full-bleed Obsidian canvas behind Dynamic Island & Home indicator
            obsidianBg
                .ignoresSafeArea()

            // Main Safe-Area-protected viewport (strictly below Dynamic Island / Status Bar)
            GeometryReader { geo in
                let isPortrait = geo.size.height >= geo.size.width
                let raw16x9 = (geo.size.width * 9.0 / 16.0).rounded()
                let fullPlayerHeight = isPortrait ? raw16x9 : min(raw16x9, (geo.size.height * 0.62).rounded())
                let isExpanded = model.nativePlayer.isVisible && !model.nativePlayer.isMinimized
                let isMini = model.nativePlayer.isVisible && model.nativePlayer.isMinimized
                let capsuleWidth = min(geo.size.width - 28, 332)

                ZStack(alignment: .top) {
                    // YouTube WebView: strictly clipped below top safe area and flush under expanded player
                    YouTubeWebView(model: model)
                        .padding(.top, isExpanded ? fullPlayerHeight : 0)
                        .clipped()
                        .ignoresSafeArea(edges: [.bottom])

                    // SINGLE PERSISTENT NATIVE AVPlayerViewController
                    if model.nativePlayer.isVisible {
                        VStack(spacing: 0) {
                            if isMini {
                                Spacer(minLength: 0)
                            }

                            ZStack {
                                // Mini-player Liquid Glass capsule shell
                                if isMini {
                                    HStack(spacing: 8) {
                                        Color.clear
                                            .frame(width: 68, height: 38)

                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(model.nativePlayer.currentTitle.isEmpty ? "Reproduciendo..." : model.nativePlayer.currentTitle)
                                                .font(.system(size: 12.5, weight: .semibold))
                                                .foregroundColor(.white)
                                                .lineLimit(1)
                                            Text(model.nativePlayer.currentAuthor)
                                                .font(.system(size: 10.5))
                                                .foregroundColor(.white.opacity(0.68))
                                                .lineLimit(1)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            triggerLightHaptic()
                                            model.nativePlayer.expandFromMini()
                                        }

                                        Button {
                                            triggerLightHaptic()
                                            model.nativePlayer.togglePlayPause()
                                        } label: {
                                            Image(systemName: model.nativePlayer.isPlaying ? "pause.fill" : "play.fill")
                                                .font(.system(size: 14, weight: .bold))
                                                .foregroundColor(.white)
                                                .frame(width: 28, height: 28)
                                        }

                                        Button {
                                            triggerLightHaptic()
                                            model.nativePlayer.close()
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 12, weight: .bold))
                                                .foregroundColor(.white.opacity(0.75))
                                                .frame(width: 26, height: 26)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .frame(width: capsuleWidth, height: 48)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                                    .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
                                }

                                // Persistent native AVPlayerViewController surface
                                NativeAVPlayerView(
                                    controller: model.nativePlayer,
                                    autoPiP: model.autoPiPEnabled,
                                    showControls: isExpanded
                                )
                                .frame(
                                    width: isMini ? 68 : geo.size.width,
                                    height: isMini ? 38 : fullPlayerHeight
                                )
                                .clipShape(RoundedRectangle(cornerRadius: isMini ? 8 : 0, style: .continuous))
                                .offset(x: isMini ? -(capsuleWidth / 2) + 42 : 0)
                                .onTapGesture {
                                    if isMini {
                                        triggerLightHaptic()
                                        model.nativePlayer.expandFromMini()
                                    }
                                }

                                // Accessible Quality Selector Gear Button (360p, 480p, 720p default, 1080p, Auto)
                                if isExpanded && !model.nativePlayer.isFullscreen {
                                    VStack {
                                        HStack {
                                            Spacer()
                                            Menu {
                                                Section("Calidad de vídeo (H.264 / HEVC)") {
                                                    ForEach(model.nativePlayer.availableQualities) { quality in
                                                        Button {
                                                            triggerLightHaptic()
                                                            model.preferredQuality = quality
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
                                                HStack(spacing: 4) {
                                                    Image(systemName: "gearshape.fill")
                                                        .font(.system(size: 11.5, weight: .semibold))
                                                    Text(model.nativePlayer.activeQualityBadge)
                                                        .font(.system(size: 11, weight: .bold, design: .rounded))
                                                }
                                                .foregroundColor(.white)
                                                .padding(.horizontal, 9)
                                                .padding(.vertical, 5)
                                                .background(.ultraThinMaterial, in: Capsule())
                                                .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                                                .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                                            }
                                            .padding(.top, 10)
                                            .padding(.trailing, 10)
                                            .accessibilityLabel("Selector de calidad y ajustes")
                                        }
                                        Spacer()
                                    }
                                    .frame(width: geo.size.width, height: fullPlayerHeight)
                                }

                                // Loading overlay
                                if isExpanded && model.nativePlayer.isLoading {
                                    ZStack {
                                        Color.black.opacity(0.65)
                                        ProgressView()
                                            .tint(coralAccent)
                                            .scaleEffect(1.18)
                                    }
                                    .frame(width: geo.size.width, height: fullPlayerHeight)
                                }
                            }
                            .offset(y: isExpanded ? expandedDragY : miniDragY)
                            .scaleEffect(
                                isExpanded
                                    ? max(0.92, 1.0 - (expandedDragY / 1600.0))
                                    : 1.0
                            )
                            .opacity(
                                isMini
                                    ? max(0.2, 1.0 - (max(0, miniDragY) / 110.0))
                                    : 1.0
                            )
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 16, coordinateSpace: .local)
                                    .onChanged { value in
                                        let dx = value.translation.width
                                        let dy = value.translation.height
                                        if isExpanded {
                                            if dy > 0 && abs(dy) > abs(dx) {
                                                expandedDragY = min(dy * 0.65, 140)
                                            }
                                        } else if isMini {
                                            if abs(dy) > abs(dx) {
                                                miniDragY = dy > 0 ? min(dy, 110) : max(dy * 0.4, -36)
                                            }
                                        }
                                    }
                                    .onEnded { value in
                                        let dx = value.translation.width
                                        let dy = value.translation.height
                                        let predictedY = value.predictedEndTranslation.height

                                        if isExpanded {
                                            // Swipe down -> minimize to mini-player & go Home
                                            let swipedDown = (dy > 56 || predictedY > 110) && abs(dy) > abs(dx)
                                            // Left-edge swipe right -> native iOS back to Home while keeping mini-player
                                            let edgeSwipeBack = value.startLocation.x < 34 && dx > 55 && abs(dx) > abs(dy)
                                            withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86)) {
                                                expandedDragY = 0
                                            }
                                            if swipedDown || edgeSwipeBack {
                                                triggerLightHaptic()
                                                model.minimizeToHome()
                                            }
                                        } else if isMini {
                                            // Swipe down on mini-player -> close & stop audio
                                            if (dy > 42 || predictedY > 80) && abs(dy) > abs(dx) {
                                                triggerLightHaptic()
                                                withAnimation(.easeOut(duration: 0.16)) {
                                                    miniDragY = 120
                                                }
                                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                                                    miniDragY = 0
                                                    model.nativePlayer.close()
                                                }
                                            } else if (dy < -32 || predictedY < -65) && abs(dy) > abs(dx) {
                                                // Swipe up on mini-player -> expand cleanly
                                                triggerLightHaptic()
                                                withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86)) {
                                                    miniDragY = 0
                                                }
                                                model.nativePlayer.expandFromMini()
                                            } else {
                                                withAnimation(.interactiveSpring(response: 0.26, dampingFraction: 0.85)) {
                                                    miniDragY = 0
                                                }
                                            }
                                        }
                                    }
                            )
                            .padding(.bottom, isMini ? 68 : 0)

                            if isExpanded {
                                Spacer(minLength: 0)
                            }
                        }
                    }

                    // Subtle glass toast
                    if let toast = model.toastMessage {
                        Text(toast)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
                            .padding(.top, 10)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
            }
        }
        .sheet(isPresented: $model.showSettingsSheet) {
            SettingsSheet(model: model)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }
}

struct SettingsSheet: View {
    @ObservedObject var model: LumenWebModel
    @Environment(\.dismiss) private var dismiss

    private let speeds: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        NavigationStack {
            List {
                Section("Calidad y rendimiento (H.264 / HEVC)") {
                    Picker("Calidad por defecto", selection: Binding(
                        get: { model.preferredQuality },
                        set: { model.preferredQuality = $0 }
                    )) {
                        ForEach(VideoQuality.allCases) { q in
                            Text(q.displayName).tag(q)
                        }
                    }
                    .pickerStyle(.navigationLink)
                }

                Section("Reproducción") {
                    Toggle("PiP automático al salir de la app", isOn: $model.autoPiPEnabled)
                        .onChange(of: model.autoPiPEnabled) { _ in model.syncConfig() }

                    Toggle("Audio con pantalla bloqueada", isOn: $model.backgroundAudioEnabled)
                        .onChange(of: model.backgroundAudioEnabled) { _ in model.syncConfig() }
                }

                Section("Bloqueo de anuncios") {
                    Toggle("Bloqueador de anuncios", isOn: $model.adBlockEnabled)
                        .onChange(of: model.adBlockEnabled) { _ in
                            model.syncConfig()
                            model.reload()
                        }

                    Toggle("SponsorBlock (saltar patrocinadores)", isOn: $model.sponsorBlockEnabled)
                        .onChange(of: model.sponsorBlockEnabled) { _ in model.syncConfig() }
                }

                Section("Velocidad") {
                    Picker("Velocidad", selection: $model.playbackRate) {
                        ForEach(speeds, id: \.self) { s in
                            Text(s == 1.0 ? "1x" : "\(String(format: "%g", s))x").tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: model.playbackRate) { _ in model.syncConfig() }
                }

                Section("Temporizador de apagado") {
                    HStack(spacing: 8) {
                        timerButton("Off", minutes: 0)
                        timerButton("15m", minutes: 15)
                        timerButton("30m", minutes: 30)
                        timerButton("60m", minutes: 60)
                    }
                }

                Section {
                    Button {
                        model.reload()
                        dismiss()
                    } label: {
                        Label("Recargar YouTube", systemImage: "arrow.clockwise")
                    }

                    Button(role: .destructive) {
                        model.clearCacheAndReload()
                        dismiss()
                    } label: {
                        Label("Limpiar caché (mantiene tu cuenta)", systemImage: "trash")
                    }
                }
            }
            .navigationTitle("Lumen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Listo") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func timerButton(_ title: String, minutes: Int) -> some View {
        Button(title) {
            model.setSleepTimer(minutes: minutes)
            dismiss()
        }
        .buttonStyle(.bordered)
        .frame(maxWidth: .infinity)
    }
}
