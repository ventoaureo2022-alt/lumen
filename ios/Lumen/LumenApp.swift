import SwiftUI
import AVFoundation

@main
struct LumenApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        AudioSessionManager.shared.configureIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
        .onChange(of: scenePhase) { newPhase in
            // Avoid re-calling setCategory on every phase transition (which causes micro-cuts).
            // Only ensure the session remains active when becoming active or entering background.
            if newPhase == .active || newPhase == .background {
                AudioSessionManager.shared.ensureActive()
            }
        }
    }
}

final class AudioSessionManager {
    static let shared = AudioSessionManager()

    private var isConfigured = false

    private init() {}

    func configureIfNeeded() {
        let session = AVAudioSession.sharedInstance()
        if !isConfigured || session.category != .playback {
            do {
                try session.setCategory(.playback, mode: .moviePlayback, options: [])
                isConfigured = true
            } catch {
                // Retry on next playback activation
            }
        }
        ensureActive()
    }

    func ensureActive() {
        let session = AVAudioSession.sharedInstance()
        if !isConfigured {
            try? session.setCategory(.playback, mode: .moviePlayback, options: [])
            isConfigured = true
        }
        try? session.setActive(true, options: [])
    }
}
