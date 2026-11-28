import SwiftUI

struct ContentView: View {
    @StateObject private var model = LumenWebModel()
    @State private var showSettings = false
    @State private var pillOffset = CGSize.zero
    @State private var pillLastOffset = CGSize.zero

    private let coralGradient = LinearGradient(
        colors: [Color(red: 1.0, green: 0.37, blue: 0.23), Color(red: 1.0, green: 0.16, blue: 0.41)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    var body: some View {
        ZStack {
            // Full-bleed native Pro Max canvas — ZERO double bottom bar!
            Color(red: 0.031, green: 0.035, blue: 0.055)
                .ignoresSafeArea()

            YouTubeWebView(model: model)
                .ignoresSafeArea(edges: [.horizontal, .bottom])

            // Subtle draggable Liquid Glass Lumen pill (never crowds the screen)
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    floatingLumenPill
                        .padding(.trailing, 14)
                        .padding(.bottom, 74)
                        .offset(pillOffset)
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    pillOffset = CGSize(
                                        width: pillLastOffset.width + value.translation.width,
                                        height: pillLastOffset.height + value.translation.height
                                    )
                                }
                                .onEnded { _ in
                                    pillLastOffset = pillOffset
                                }
                        )
                }
            }

            // Floating Liquid Glass Toast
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

    private var floatingLumenPill: some View {
        Button {
            showSettings = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(coralGradient)
                if model.sleepRemainingSeconds > 0 {
                    Text(formatTimer(model.sleepRemainingSeconds))
                        .font(.system(size: 12, weight: .bold).monospacedDigit())
                        .foregroundColor(.white)
                }
            }
            .padding(.horizontal, model.sleepRemainingSeconds > 0 ? 12 : 11)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .stroke(
                        LinearGradient(
                            colors: [Color(red: 1.0, green: 0.37, blue: 0.23).opacity(0.55), Color.white.opacity(0.16)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
            .shadow(color: .black.opacity(0.42), radius: 14, y: 6)
        }
        .accessibilityLabel("Ajustes de Lumen")
    }

    private func formatTimer(_ secs: Int) -> String {
        String(format: "%d:%02d", secs / 60, secs % 60)
    }
}

struct SettingsSheet: View {
    @ObservedObject var model: LumenWebModel
    @Environment(\.dismiss) private var dismiss

    private let speeds: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        NavigationStack {
            List {
                Section("Lumen — Reproducción") {
                    Toggle("PiP automático al salir de la app", isOn: $model.autoPiPEnabled)
                        .onChange(of: model.autoPiPEnabled) { _ in model.syncScriptConfig() }

                    Toggle("Audio con pantalla bloqueada", isOn: $model.backgroundAudioEnabled)
                        .onChange(of: model.backgroundAudioEnabled) { _ in model.syncScriptConfig() }

                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            model.togglePiP()
                        }
                    } label: {
                        Label("Activar PiP ahora", systemImage: "pip.enter")
                    }
                }

                Section("Bloqueo de anuncios") {
                    Toggle("Bloqueador de anuncios", isOn: $model.adBlockEnabled)
                        .onChange(of: model.adBlockEnabled) { _ in
                            model.syncScriptConfig()
                            model.reload()
                        }

                    Toggle("SponsorBlock (saltar patrocinadores)", isOn: $model.sponsorBlockEnabled)
                        .onChange(of: model.sponsorBlockEnabled) { _ in model.syncScriptConfig() }
                }

                Section("Velocidad") {
                    Picker("Velocidad", selection: $model.playbackRate) {
                        ForEach(speeds, id: \.self) { s in
                            Text(s == 1.0 ? "1x" : "\(String(format: "%g", s))x").tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: model.playbackRate) { _ in model.syncScriptConfig() }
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
