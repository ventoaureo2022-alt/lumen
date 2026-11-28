import SwiftUI
import AVFoundation

@main
struct LumenApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        AudioSessionManager.shared.configureIfNeeded()
        LocalHLSServer.shared.startIfNeeded()
        YouTubeNativeExtractor.prewarm()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                AudioSessionManager.shared.ensureActive()
                LocalHLSServer.shared.startIfNeeded()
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
