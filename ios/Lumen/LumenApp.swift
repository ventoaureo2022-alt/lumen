import SwiftUI
import UIKit

// MARK: - AppDelegate for Strict Orientation Control (Portrait Default, Landscape Fullscreen Only)

final class LumenAppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .portrait

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        LumenDiag.log("launch \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))")
        return true
    }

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
            guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            guard #available(iOS 16.0, *) else { return }
            let wantsLandscape = mask.contains(.landscape)
            let deviceOrientation = UIDevice.current.orientation
            // UIDeviceOrientation.landscapeLeft (home button on the right) == UIInterfaceOrientation.landscapeRight.
            let preferLeft = (deviceOrientation == .landscapeRight)
            let target: UIInterfaceOrientationMask = wantsLandscape ? (preferLeft ? .landscapeLeft : .landscapeRight) : .portrait
            let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: target)
            scene.requestGeometryUpdate(prefs) { error in
                LumenDiag.log("geometry FAIL \(target.rawValue) \(error.localizedDescription)")
                guard wantsLandscape else { return }
                let alternate: UIInterfaceOrientationMask = preferLeft ? .landscapeRight : .landscapeLeft
                scene.requestGeometryUpdate(UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: alternate)) { _ in }
            }
            LumenDiag.log("geometry -> \(target.rawValue)")
        }
    }
}

// MARK: - Navigation Stacks
//
// The sheets that use NavigationStack/NavigationView keep UIKit's default interactive-pop gesture:
// swizzling `UINavigationController.viewDidLoad` through an extension (and accepting every
// simultaneous gesture) used to interfere with scrolling and sliders, so it was removed.

// MARK: - Main App Entry Point

@main
struct LumenApp: App {
    @UIApplicationDelegateAdaptor(LumenAppDelegate.self) var appDelegate

    init() {
        LumenPerf.markLaunchStart()
        LumenCrashGuard.install()
        if let previousCrash = LumenCrashGuard.harvestPreviousCrash() {
            LumenDiag.log("PREVIOUS CRASH \(String(previousCrash.prefix(700)))")
        }
        LumenDiag.log(LumenCrashGuard.environmentSummary())
        LumenAudioSession.shared.configureIfNeeded()
        _ = LumenLocalStore.shared
        _ = LumenPlaybackEngine.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}
