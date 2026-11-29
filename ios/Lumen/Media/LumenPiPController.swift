#if canImport(UIKit)
import AVFoundation
import AVKit

/// Native Picture in Picture. This is the real thing: AVPictureInPictureController on an
/// AVPlayerLayer, with system automatic PiP when the app goes to background.
final class LumenPiPController: NSObject, AVPictureInPictureControllerDelegate {

    private var controller: AVPictureInPictureController!
    private let diag: LumenDiag

    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onFailure: ((Int) -> Void)?

    init?(playerLayer: AVPlayerLayer, diag: LumenDiag = .shared) {
        self.diag = diag
        super.init()
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return nil }
        guard let created = AVPictureInPictureController(playerLayer: playerLayer) else { return nil }
        controller = created
        controller.delegate = self
        setAutomatic(true)
    }

    var isActive: Bool { controller.isPictureInPictureActive }
    var isPossible: Bool { controller.isPictureInPicturePossible }

    func setAutomatic(_ enabled: Bool) {
        if #available(iOS 14.2, *) {
            controller.canStartPictureInPictureAutomaticallyFromInline = enabled
        }
    }

    func start() {
        guard !controller.isPictureInPictureActive else { return }
        guard controller.isPictureInPicturePossible else {
            diag.log("pip", "PiP no posible todavia (falta video en capa)", isError: true)
            return
        }
        controller.startPictureInPicture()
        diag.log("pip", "startPictureInPicture solicitado")
    }

    func stop() {
        guard controller.isPictureInPictureActive else { return }
        controller.stopPictureInPicture()
    }

    // MARK: AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        diag.log("pip", "PiP arrancando")
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        diag.log("pip", "PiP activo")
        onStart?()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        diag.log("pip", "PiP fallo al arrancar: \(error.localizedDescription)", isError: true)
        onFailure?((error as NSError).code)
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        diag.log("pip", "PiP parando")
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        diag.log("pip", "PiP cerrado")
        onStop?()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
}
#endif
