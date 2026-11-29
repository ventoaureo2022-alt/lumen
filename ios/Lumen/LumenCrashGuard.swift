import Foundation
import UIKit

// MARK: - Crash Guard (uncatchable Objective-C exceptions → readable next-launch diagnostics)

/// WebKit aborts some invalid media transitions by raising an Objective-C exception, which neither
/// Swift nor JavaScript can catch. This handler persists name + reason + stack, and the next launch
/// folds it into `LumenDiag`, so "la app se cierra" can always be explained from Ajustes.
enum LumenCrashGuard {
    private static let fileName = "lumen_last_crash.txt"
    private static var previousHandler: (@convention(c) (NSException) -> Void)?
    private static var isInstalled = false

    private static var fileURL: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let folder = dir.appendingPathComponent("Lumen", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(fileName)
    }

    static func install() {
        guard !isInstalled else { return }
        isInstalled = true
        previousHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            var text = "\(Date()) \(exception.name.rawValue): \(exception.reason ?? "sin motivo")\n"
            text += exception.callStackSymbols.prefix(40).joined(separator: "\n")
            LumenCrashGuard.persist(text)
            LumenCrashGuard.previousHandler?(exception)
        }
    }

    /// Returns (and deletes) the crash of the previous run; nil when the previous run was clean.
    static func harvestPreviousCrash() -> String? {
        guard let url = fileURL, let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: url)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func persist(_ text: String) {
        guard let url = fileURL else { return }
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Compact device/OS/screen fingerprint: proves which geometry (Standard vs Display Zoom) is live.
    static func environmentSummary() -> String {
        let screen = UIScreen.main
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })
        let insetsText: String
        if let insets = keyWindow?.safeAreaInsets {
            insetsText = String(format: "%.0f/%.0f/%.0f/%.0f", insets.top, insets.bottom, insets.left, insets.right)
        } else {
            insetsText = "no-scene"
        }
        let memoryMB = ProcessInfo.processInfo.physicalMemory / (1024 * 1024)
        return String(
            format: "env %@ %@%@ %.0fx%.0f@%.0fx insets=%@ mem=%lluMB",
            UIDevice.current.model,
            UIDevice.current.systemName,
            UIDevice.current.systemVersion,
            screen.bounds.width,
            screen.bounds.height,
            screen.scale,
            insetsText,
            memoryMB
        )
    }
}

// MARK: - Launch Performance Marker

/// One line in Diagnostics with the cold-start cost, so "ligera y rápida" is measured, not claimed.
enum LumenPerf {
    private(set) static var launchStamp: Date?

    /// Must be called from `LumenApp.init()`: a `static let` here would be initialised lazily on the
    /// first read (inside `markFirstFrame`) and every measurement would read 0 ms.
    static func markLaunchStart() {
        if launchStamp == nil { launchStamp = Date() }
    }

    static func markFirstFrame() {
        guard let start = launchStamp else {
            LumenDiag.log("first frame (launch stamp missing)")
            return
        }
        let ms = Date().timeIntervalSince(start) * 1000
        LumenDiag.log(String(format: "first frame %.0f ms", ms))
    }
}
