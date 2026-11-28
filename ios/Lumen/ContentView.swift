import SwiftUI

struct ContentView: View {
    @StateObject private var model = LumenWebModel()
    @State private var showSettings = false

    private let coralGradient = LinearGradient(
        colors: [Color(red: 1.0, green: 0.37, blue: 0.23), Color(red: 1.0, green: 0.16, blue: 0.41)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    var body: some View {
        ZStack {
            Color(red: 0.031, green: 0.035, blue: 0.055)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Native Apple AVPlayer docked cleanly at top 16:9 when watching a video
                // Gives TRUE automatic iOS PiP on swipe-home + uninterrupted background audio!
                if model.nativePlayer.isVisible && !model.nativePlayer.isMinimized {
                    ZStack(alignment: .topTrailing) {
                        NativeAVPlayerView(controller: model.nativePlayer, autoPiP: model.autoPiPEnabled)
                            .aspectRatio(16.0 / 9.0, contentMode: .fit)
                            .background(Color.black)

                        if model.nativePlayer.isLoading {
                            ZStack {
                                Color.black.opacity(0.65)
                                ProgressView()
                                    .tint(Color(red: 1.0, green: 0.37, blue: 0.23))
                                    .scaleEffect(1.2)
                            }
                            .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        }
                    }
                    // Intuitive YouTube-style swipe-down gesture on the video to minimize without pausing!
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 36)
                            .onEnded { value in
                                if value.translation.height > 65 && abs(value.translation.height) > abs(value.translation.width) {
                                    model.minimizeToHome()
                                }
                            }
                    )
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                // Real YouTube (Home, Google Account, Shorts, Chapters, Comments, Up Next)
                YouTubeWebView(model: model)
                    .ignoresSafeArea(edges: [.horizontal, .bottom])
            }

            // Compact Floating Mini-Player Bar when navigating Back / Home inside Lumen!
            // Keep AVPlayerView mounted at tiny corner so iOS Auto-PiP STILL fires if user swipes Home!
            if model.nativePlayer.isVisible && model.nativePlayer.isMinimized {
                VStack {
                    Spacer()
                    miniPlayerBar
                        .padding(.horizontal, 12)
                        .padding(.bottom, 64)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Subtle Liquid Glass Floating Back (when applicable) + Settings Pill
            VStack {
                Spacer()
                HStack {
                    if model.canGoBack || (model.nativePlayer.isVisible && !model.nativePlayer.isMinimized) {
                        Button {
                            model.goBack()
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 40, height: 40)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1))
                                .shadow(color: .black.opacity(0.42), radius: 12, y: 4)
                        }
                        .padding(.leading, 14)
                        .accessibilityLabel("Atrás")
                    }

                    Spacer()

                    Button {
                        showSettings = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(coralGradient)
                            if model.sleepRemainingSeconds > 0 {
                                Text(String(format: "%d:%02d", model.sleepRemainingSeconds / 60, model.sleepRemainingSeconds % 60))
                                    .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                                    .foregroundColor(.white)
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                        .shadow(color: .black.opacity(0.42), radius: 12, y: 4)
                    }
                    .padding(.trailing, 14)
                }
                .padding(.bottom, model.nativePlayer.isMinimized ? 132 : 70)
            }

            // Floating Toast
            if let toast = model.toastMessage {
                VStack {
                    Text(toast)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
                        .padding(.top, 10)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(model: model)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private var miniPlayerBar: some View {
        HStack(spacing: 8) {
            // Ultra-compact live native AVPlayer preview (stays live & auto-PiP ready!)
            NativeAVPlayerView(controller: model.nativePlayer, autoPiP: model.autoPiPEnabled, showControls: false)
                .frame(width: 72, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onTapGesture {
                    model.nativePlayer.expandFromMini()
                }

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
                model.nativePlayer.expandFromMini()
            }

            Button {
                model.nativePlayer.togglePlayPause()
            } label: {
                Image(systemName: model.nativePlayer.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 30, height: 30)
            }

            Button {
                model.nativePlayer.close()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(.white.opacity(0.75))
                    .frame(width: 28, height: 28)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: 320)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
    }
}

struct SettingsSheet: View {
    @ObservedObject var model: LumenWebModel
    @Environment(\.dismiss) private var dismiss

    private let speeds: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        NavigationStack {
            List {
                Section("Reproductor nativo Apple (AVPlayer)") {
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
