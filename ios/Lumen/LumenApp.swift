import SwiftUI
import UIKit
import AVFoundation

// MARK: - AppDelegate for True Landscape Fullscreen Orientation Control

final class LumenAppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .portrait

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }

    static func applyOrientation(_ mask: UIInterfaceOrientationMask) {
        orientationLock = mask
        DispatchQueue.main.async {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            for scene in scenes {
                for window in scene.windows {
                    window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                }
                if #available(iOS 16.0, *) {
                    let target: UIInterfaceOrientationMask = (mask == .landscape) ? .landscapeRight : .portrait
                    let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: target)
                    scene.requestGeometryUpdate(prefs) { _ in }
                }
            }
        }
    }
}

// MARK: - Restore Native iOS Left-Edge Swipe Back on All Navigation Stacks (Even with Hidden NavBar)

extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    open override func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.isEnabled = true
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        viewControllers.count > 1
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

// MARK: - Main App Entry Point

@main
struct LumenApp: App {
    @UIApplicationDelegateAdaptor(LumenAppDelegate.self) var appDelegate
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

// MARK: - Audio Session Manager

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
