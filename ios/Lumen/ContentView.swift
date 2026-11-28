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
        ZStack(alignment: .bottom) {
            Color(red: 0.03, green: 0.035, blue: 0.055)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Full YouTube Experience (real Google sign-in, Shorts, Chapters, zero ads)
                YouTubeWebView(model: model)
                    .ignoresSafeArea(edges: .horizontal)

                // Compact Native Liquid Glass Control Bar (5 real, 100%-working controls)
                controlBar
            }

            // Floating Toast Overlay (SponsorBlock skips, PiP hints, timer alerts)
            if let toast = model.toastMessage {
                VStack {
                    Text(toast)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
                        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
                        .padding(.top, 12)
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

    private var controlBar: some View {
        HStack(spacing: 6) {
            barButton(
                icon: "chevron.left",
                label: "Atrás",
                active: false,
                disabled: !model.canGoBack
            ) {
                model.goBack()
            }

            barButton(
                icon: "house.fill",
                label: "Inicio",
                active: model.currentPath == "/" || model.currentPath.isEmpty
            ) {
                model.navigate(to: "https://m.youtube.com")
            }

            barButton(
                icon: "bolt.fill",
                label: "Shorts",
                active: model.currentPath.hasPrefix("/shorts")
            ) {
                model.navigate(to: "https://m.youtube.com/shorts")
            }

            barButton(
                icon: "pip.enter",
                label: "PiP",
                active: false
            ) {
                model.togglePiP()
            }

            barButton(
                icon: "slider.horizontal.3",
                label: model.sleepRemainingSeconds > 0 ? formatTimer(model.sleepRemainingSeconds) : "Lumen",
                active: model.sleepRemainingSeconds > 0
            ) {
                showSettings = true
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(.ultraThinMaterial)
        .overlay(
            Rectangle()
                .frame(height: 0.5)
                .foregroundColor(Color.white.opacity(0.12)),
            alignment: .top
        )
    }

    private func barButton(
        icon: String,
        label: String,
        active: Bool,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                Text(label)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .foregroundStyle(active ? AnyShapeStyle(coralGradient) : AnyShapeStyle(Color.white.opacity(disabled ? 0.28 : 0.85)))
            .background(
                Capsule()
                    .fill(active ? Color(red: 1.0, green: 0.26, blue: 0.34).opacity(0.16) : Color.clear)
            )
        }
        .disabled(disabled)
    }

    private func formatTimer(_ secs: Int) -> String {
        let m = secs / 60
        let s = secs % 60
        return String(format: "%d:%02d", m, s)
    }
}

struct SettingsSheet: View {
    @ObservedObject var model: LumenWebModel
    @Environment(\.dismiss) private var dismiss

    private let speeds: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        NavigationStack {
            List {
                Section("Protección y segundo plano") {
                    Toggle("Bloqueador de anuncios", isOn: $model.adBlockEnabled)
                        .onChange(of: model.adBlockEnabled) { _ in
                            model.syncScriptConfig()
                            model.reload()
                        }

                    Toggle("Audio con pantalla bloqueada", isOn: $model.backgroundAudioEnabled)
                        .onChange(of: model.backgroundAudioEnabled) { _ in
                            model.syncScriptConfig()
                        }

                    Toggle("SponsorBlock (saltar patrocinadores)", isOn: $model.sponsorBlockEnabled)
                        .onChange(of: model.sponsorBlockEnabled) { _ in
                            model.syncScriptConfig()
                        }
                }

                Section("Velocidad de reproducción") {
                    Picker("Velocidad", selection: $model.playbackRate) {
                        ForEach(speeds, id: \.self) { s in
                            Text(s == 1.0 ? "1x (Normal)" : "\(String(format: "%g", s))x").tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: model.playbackRate) { _ in
                        model.syncScriptConfig()
                    }
                }

                Section("Temporizador de apagado") {
                    HStack(spacing: 8) {
                        timerButton("Off", minutes: 0)
                        timerButton("15m", minutes: 15)
                        timerButton("30m", minutes: 30)
                        timerButton("60m", minutes: 60)
                    }
                }

                Section("Acciones") {
                    Button {
                        model.reload()
                        dismiss()
                    } label: {
                        Label("Recargar página", systemImage: "arrow.clockwise")
                    }

                    Button(role: .destructive) {
                        model.clearCacheAndReload()
                        dismiss()
                    } label: {
                        Label("Limpiar caché (sin cerrar tu cuenta)", systemImage: "trash")
                    }
                }
            }
            .navigationTitle("Ajustes de Lumen")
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
