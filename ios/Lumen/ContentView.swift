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
                // Native Apple AVPlayer at top 16:9 (swipe down to minimize to Home without pausing)
                if model.nativePlayer.isVisible && !model.nativePlayer.isMinimized {
                    ZStack {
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

                // Clean full-screen YouTube (Home, Shorts, Subscriptions, Profile)
                YouTubeWebView(model: model)
                    .ignoresSafeArea(edges: [.horizontal, .bottom])
            }

            // Compact Mini-Player positioned cleanly ABOVE YouTube's bottom tab bar (zero overlap!)
            if model.nativePlayer.isVisible && model.nativePlayer.isMinimized {
                VStack {
                    Spacer()
                    miniPlayerBar
                        .padding(.horizontal, 14)
                        .padding(.bottom, 68)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Ultra-minimal single Settings button ONLY when idle (zero clutter when watching/minimized)
            if !model.nativePlayer.isVisible {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            showSettings = true
                        } label: {
                            Image(systemName: "sparkles")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(coralGradient)
                                .frame(width: 34, height: 34)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.14), lineWidth: 0.8))
                                .opacity(0.85)
                        }
                        .padding(.trailing, 14)
                        .padding(.bottom, 68)
                        .accessibilityLabel("Ajustes de Lumen")
                    }
                }
            }

            // Subtle Toast (SponsorBlock skips / timer)
            if let toast = model.toastMessage {
                VStack {
                    Text(toast)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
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
            NativeAVPlayerView(controller: model.nativePlayer, autoPiP: model.autoPiPEnabled, showControls: false)
                .frame(width: 68, height: 38)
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
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 28, height: 28)
            }

            Button {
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
        .frame(maxWidth: 310)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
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
