import SwiftUI
import UIKit
import AVFoundation

// MARK: - AppDelegate for Strict Orientation Control (Portrait Default, Landscape Fullscreen Only)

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

// MARK: - Restore Native iOS Left-Edge Swipe Back on All Navigation Stacks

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
        LumenAudioSession.shared.configureIfNeeded()
        _ = LumenPlaybackEngine.shared
        LumenStreamResolver.prewarm()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .active:
                LumenAudioSession.shared.ensureActive()
                LumenPlaybackEngine.shared.handleWillEnterForeground()
            case .background:
                LumenPlaybackEngine.shared.handleDidEnterBackground()
            default:
                break
            }
        }
    }
}
