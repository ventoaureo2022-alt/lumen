import Foundation
import SwiftUI

// Ajustes reales de LUMEN.
// Cada control escribe en LumenSettings (via LumenAppState.updateSettings) y el
// motor lo aplica de verdad; no hay interruptores decorativos.

struct SettingsView: View {
    @EnvironmentObject private var state: LumenAppState

    var body: some View {
        LumenSettingsScreen(store: state.store)
    }
}

private struct LumenSettingsScreen: View {
    @EnvironmentObject private var state: LumenAppState
    @ObservedObject var store: LumenStore

    @State private var linkText = ""
    @State private var confirmReset = false

    var body: some View {
        NavigationStack {
            Form {
                playbackSection
                backgroundSection
                privacySection
                linkSection
                diagnosticsSection
                aboutSection
            }
            .scrollContentBackground(.hidden)
            .background(LumenTheme.background)
            .navigationTitle("Ajustes")
            .confirmationDialog(
                "Restablecer todos los datos?",
                isPresented: $confirmReset,
                titleVisibility: .visible
            ) {
                Button("Borrar todo", role: .destructive) {
                    resetAll()
                }
                Button("Cancelar", role: .cancel) { }
            } message: {
                Text("Se borran ajustes, suscripciones, historial, cola, guardados y cache de feeds. Esta accion no se puede deshacer.")
            }
        }
        .tint(LumenTheme.accent)
    }

    // MARK: - Bindings

    private var qualityBinding: Binding<LumenQuality> {
        Binding(
            get: { store.settings.maxQuality },
            set: { quality in state.changeQuality(quality) }
        )
    }

    private var speedBinding: Binding<Double> {
        Binding(
            get: { store.settings.defaultSpeed },
            set: { value in
                state.updateSettings { $0.defaultSpeed = value }
                state.engine.setSpeed(value)
            }
        )
    }

    private var doubleTapBinding: Binding<Int> {
        Binding(
            get: { store.settings.doubleTapSeconds },
            set: { value in
                state.updateSettings { $0.doubleTapSeconds = value }
            }
        )
    }

    private func boolBinding(_ keyPath: WritableKeyPath<LumenSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { store.settings[keyPath: keyPath] },
            set: { value in
                state.updateSettings { $0[keyPath: keyPath] = value }
            }
        )
    }

    // MARK: - Reproduccion

    private var speedOptions: [Double] {
        let base: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
        let current = store.settings.defaultSpeed
        guard !base.contains(where: { abs($0 - current) < 0.001 }) else { return base }
        return (base + [current]).sorted()
    }

    private var doubleTapOptions: [Int] {
        [5, 10, 15, 30]
    }

    private func speedLabel(_ value: Double) -> String {
        "\(String(format: "%g", value))x"
    }

    private var playbackSection: some View {
        Section {
            Picker("Calidad maxima", selection: qualityBinding) {
                ForEach(LumenQuality.allCases) { quality in
                    Text(quality.label).tag(quality)
                }
            }

            Picker("Velocidad por defecto", selection: speedBinding) {
                ForEach(speedOptions, id: \.self) { speed in
                    Text(speedLabel(speed)).tag(speed)
                }
            }

            Toggle("Autoplay: un video tras otro", isOn: boolBinding(\.autoPlayNext))
            Toggle("Reanudar donde lo deje", isOn: boolBinding(\.resumePlayback))
            Toggle("Preferir HLS (calidad adaptativa)", isOn: boolBinding(\.preferHLS))

            Picker("Salto de doble toque", selection: doubleTapBinding) {
                ForEach(doubleTapOptions, id: \.self) { seconds in
                    Text("\(seconds) s").tag(seconds)
                }
            }
        } header: {
            Text("Reproduccion")
        } footer: {
            Text("Preferir HLS usa la ruta con bitrate adaptativo y subtitulos nativos; desactivado, Lumen usa pistas progresivas separadas de video y audio. El salto de doble toque tambien define los botones de salto de la pantalla bloqueada y del centro de control.")
        }
    }

    // MARK: - Segundo plano y PiP

    private var backgroundSection: some View {
        Section {
            Toggle("Audio en segundo plano", isOn: boolBinding(\.backgroundAudio))
            Toggle("Picture in Picture automatico al salir", isOn: boolBinding(\.autoPictureInPicture))
            LumenPiPStatusRow(engine: state.engine)
        } header: {
            Text("Segundo plano y PiP")
        } footer: {
            Text("El PiP automatico al salir depende de iOS: activa Ajustes > General > Picture in Picture > Iniciar PiP automaticamente. Lumen lo solicita al salir y el sistema decide si lo concede.")
        }
    }

    // MARK: - Privacidad y datos

    private var privacySection: some View {
        Section {
            Toggle("Guardar historial local", isOn: boolBinding(\.saveWatchHistory))

            Button {
                store.clearHistory()
                store.flush()
                state.showToast("Historial borrado")
            } label: {
                Text("Borrar historial")
            }

            Button {
                store.clearFeedCache()
                store.flush()
                state.showToast("Cache de feeds borrada")
            } label: {
                Text("Borrar cache de feeds")
            }

            Button {
                store.clearSearches()
                store.flush()
                state.showToast("Busquedas recientes borradas")
            } label: {
                Text("Borrar busquedas recientes")
            }

            Button(role: .destructive) {
                confirmReset = true
            } label: {
                Text("Restablecer todos los datos")
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Privacidad y datos")
        } footer: {
            Text("Todo se guarda como JSON en el sandbox de la app. Si desactivas el historial, dejan de guardarse posiciones nuevas; lo ya guardado sigue aqui hasta que lo borres.")
        }
    }

    // MARK: - Abrir enlace

    private var linkSection: some View {
        Section {
            TextField("https://youtu.be/...", text: $linkText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.go)
                .onSubmit {
                    openLink()
                }

            Button {
                openLink()
            } label: {
                Text("Abrir")
            }
            .disabled(linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } header: {
            Text("Abrir enlace")
        } footer: {
            Text("Acepta enlaces watch?v=, youtu.be, /shorts/ y tambien un id de 11 caracteres.")
        }
    }

    private func openLink() {
        let text = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        state.openFromURL(text)
        linkText = ""
    }

    // MARK: - Diagnostico

    private var diagnosticsSection: some View {
        Section {
            LumenDiagnosticsLinkRow(engine: state.engine)
        } footer: {
            Text("Registro real de peticiones, extracciones de stream y eventos del reproductor.")
        }
    }

    // MARK: - Acerca de

    private var aboutSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("build \(LumenBuild.buildNumber) - version \(LumenBuild.marketingVersion)")
                Text(LumenBuild.pipelineMarker)
            }
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(LumenTheme.textSecondary)
            .textSelection(.enabled)

            Text("Reproduce con AVPlayer a partir de URLs de stream extraidas localmente en el dispositivo. No hay cuenta de Google, no hay servidor propio y no sale ningun dato del movil salvo las peticiones a YouTube.")
                .font(.footnote)
                .foregroundStyle(LumenTheme.textSecondary)
        } header: {
            Text("Acerca de")
        }
    }

    // MARK: - Acciones

    private func resetAll() {
        store.resetEverything()
        state.engine.applySettings()
        state.refreshHome(force: true)
        state.showToast("Datos locales borrados")
    }
}

// MARK: - Filas auxiliares

private struct LumenPiPStatusRow: View {
    @ObservedObject var engine: LumenPlayerEngine

    var body: some View {
        Text(status)
            .font(.footnote)
            .foregroundStyle(LumenTheme.textSecondary)
    }

    private var status: String {
        if engine.isPiPActive { return "PiP activo" }
        return engine.canUsePiP ? "PiP disponible" : "PiP no disponible en este dispositivo"
    }
}

private struct LumenDiagnosticsLinkRow: View {
    @ObservedObject var engine: LumenPlayerEngine

    var body: some View {
        NavigationLink {
            DiagnosticsView()
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text("Diagnostico")
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(LumenTheme.textSecondary)
                    .lineLimit(2)
            }
        }
    }

    private var subtitle: String {
        "Calidad \(engine.qualityLabel) - ruta \(engine.routeLabel) - build \(LumenBuild.buildNumber)"
    }
}
