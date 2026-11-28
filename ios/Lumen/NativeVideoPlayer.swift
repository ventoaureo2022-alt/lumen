import SwiftUI
import AVKit
import AVFoundation
import MediaPlayer

struct ResolvedYouTubeStream {
    let url: URL
    let userAgent: String
    let title: String
    let author: String
    let thumbnailURL: URL?
}

enum YouTubeNativeExtractor {
    private static let apiKey = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"
    private static let iosUA = "com.google.ios.youtube/20.11.6 (iPhone10,4; U; CPU iOS 16_7_7 like Mac OS X)"
    private static let androidUA = "com.google.android.youtube/21.03.36 (Linux; U; Android 16) gzip"

    static func resolveStream(videoId: String) async -> ResolvedYouTubeStream? {
        async let iosStream = fetchClient(videoId: videoId, useIOS: true)
        async let androidStream = fetchClient(videoId: videoId, useIOS: false)

        // Prefer iOS native HLS (1080p/4K adaptive HD + native AVPlayer PiP), fallback to Android progressive MP4
        if let ios = await iosStream {
            return ios
        }
        return await androidStream
    }

    private static func fetchClient(videoId: String, useIOS: Bool) async -> ResolvedYouTubeStream? {
        guard let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/player?key=\(apiKey)&prettyPrint=false") else {
            return nil
        }

        let clientDict: [String: Any] = useIOS ? [
            "clientName": "IOS",
            "clientVersion": "20.11.6",
            "deviceMake": "Apple",
            "deviceModel": "iPhone10,4",
            "osName": "iOS",
            "osVersion": "16.7.7.20H330",
            "hl": "es",
            "gl": "ES"
        ] : [
            "clientName": "ANDROID",
            "clientVersion": "21.03.36",
            "androidSdkVersion": 36,
            "hl": "es",
            "gl": "ES"
        ]

        let body: [String: Any] = [
            "videoId": videoId,
            "context": ["client": clientDict],
            "contentCheckOk": true,
            "racyCheckOk": true
        ]

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(useIOS ? iosUA : androidUA, forHTTPHeaderField: "User-Agent")
        req.setValue(useIOS ? "5" : "3", forHTTPHeaderField: "X-Youtube-Client-Name")
        req.setValue(useIOS ? "20.11.6" : "21.03.36", forHTTPHeaderField: "X-Youtube-Client-Version")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

            let playability = json["playabilityStatus"] as? [String: Any]
            if (playability?["status"] as? String) != "OK" { return nil }

            let details = json["videoDetails"] as? [String: Any]
            let title = details?["title"] as? String ?? "Vídeo"
            let author = details?["author"] as? String ?? "YouTube"
            let thumbURL = URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")

            guard let streaming = json["streamingData"] as? [String: Any] else { return nil }

            if useIOS, let hlsStr = streaming["hlsManifestUrl"] as? String, let hlsURL = URL(string: hlsStr) {
                return ResolvedYouTubeStream(url: hlsURL, userAgent: iosUA, title: title, author: author, thumbnailURL: thumbURL)
            }

            if let formats = streaming["formats"] as? [[String: Any]] {
                for fmt in formats {
                    let mime = fmt["mimeType"] as? String ?? ""
                    if mime.contains("video/mp4"), let urlStr = fmt["url"] as? String, let url = URL(string: urlStr) {
                        return ResolvedYouTubeStream(url: url, userAgent: useIOS ? iosUA : androidUA, title: title, author: author, thumbnailURL: thumbURL)
                    }
                }
            }
            return nil
        } catch {
            return nil
        }
    }
}

struct SponsorSegment {
    let id: String
    let start: Double
    let end: Double
}

final class NativePlayerController: NSObject, ObservableObject, AVPlayerViewControllerDelegate {
    @Published var isVisible = false
    @Published var isMinimized = false
    @Published var isLoading = false
    @Published var isPlaying = false
    @Published var currentVideoId: String?
    @Published var currentTitle: String = ""
    @Published var currentAuthor: String = ""

    let player = AVPlayer()
    weak var playerVC: AVPlayerViewController?

    private var resolveTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var rateObserver: NSKeyValueObservation?
    private var sponsorSegments: [SponsorSegment] = []
    private var skippedSponsorIDs: Set<String> = []
    private var sponsorBlockEnabled = true
    private var preferredRate: Float = 1.0
    private var shouldKeepPlaying = false

    var onToast: ((String) -> Void)?
    var onWebPlayerVisibilityChange: ((Bool) -> Void)?

    override init() {
        super.init()
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.automaticallyWaitsToMinimizeStalling = true
        player.preventsDisplaySleepDuringVideoPlayback = true

        rateObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                let playing = (p.timeControlStatus == .playing)
                self?.isPlaying = playing
                if playing {
                    self?.shouldKeepPlaying = true
                }
            }
        }

        // Periodic observer for SponsorBlock (runs cleanly on native AVPlayer)
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self, self.sponsorBlockEnabled, !self.sponsorSegments.isEmpty else { return }
            let sec = CMTimeGetSeconds(time)
            guard sec.isFinite else { return }
            for seg in self.sponsorSegments {
                if self.skippedSponsorIDs.contains(seg.id) { continue }
                if sec >= seg.start && sec < seg.end - 0.4 {
                    self.skippedSponsorIDs.insert(seg.id)
                    let target = CMTime(seconds: seg.end, preferredTimescale: 600)
                    self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                    self.onToast?("Sponsor saltado (+\(Int(seg.end - sec))s)")
                    break
                }
            }
        }
    }

    deinit {
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
        }
    }

    func updateConfig(sponsorBlock: Bool, playbackRate: Double, autoPiP: Bool) {
        self.sponsorBlockEnabled = sponsorBlock
        self.preferredRate = Float(playbackRate)
        if #available(iOS 16.0, *) {
            player.defaultRate = Float(playbackRate)
        }
        if player.timeControlStatus == .playing {
            player.rate = Float(playbackRate)
        }
        playerVC?.canStartPictureInPictureAutomaticallyFromInline = autoPiP
    }

    func openVideo(videoId: String, autoPiP: Bool, sponsorBlock: Bool, playbackRate: Double) {
        if currentVideoId == videoId && isVisible {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                isMinimized = false
            }
            onWebPlayerVisibilityChange?(true)
            return
        }

        resolveTask?.cancel()
        currentVideoId = videoId
        sponsorSegments = []
        skippedSponsorIDs = []
        sponsorBlockEnabled = sponsorBlock
        preferredRate = Float(playbackRate)

        withAnimation(.easeOut(duration: 0.2)) {
            isVisible = true
            isMinimized = false
            isLoading = true
        }
        onWebPlayerVisibilityChange?(true)

        // Ensure audio session is active for background + PiP
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [])
        try? session.setActive(true)

        resolveTask = Task { [weak self] in
            guard let self = self else { return }
            async let streamTask = YouTubeNativeExtractor.resolveStream(videoId: videoId)
            async let sbTask = self.fetchSponsorSegments(videoId: videoId)

            let resolved = await streamTask
            let segments = await sbTask
            guard !Task.isCancelled else { return }

            await MainActor.run {
                self.sponsorSegments = segments
                guard let resolved = resolved else {
                    // Graceful fallback: let YouTube WebView play it if DRM/restricted
                    self.isLoading = false
                    self.isVisible = false
                    self.currentVideoId = nil
                    self.onWebPlayerVisibilityChange?(false)
                    return
                }

                self.currentTitle = resolved.title
                self.currentAuthor = resolved.author
                self.isLoading = false

                let headers = ["User-Agent": resolved.userAgent]
                let asset = AVURLAsset(url: resolved.url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                let item = AVPlayerItem(asset: asset)
                item.preferredForwardBufferDuration = 5

                // Attach Lock Screen / Control Center metadata directly to AVPlayerItem
                let titleMeta = AVMutableMetadataItem()
                titleMeta.identifier = .commonIdentifierTitle
                titleMeta.value = resolved.title as NSString
                let artistMeta = AVMutableMetadataItem()
                artistMeta.identifier = .commonIdentifierArtist
                artistMeta.value = resolved.author as NSString
                item.externalMetadata = [titleMeta, artistMeta]

                self.player.replaceCurrentItem(with: item)
                if #available(iOS 16.0, *) {
                    self.player.defaultRate = self.preferredRate
                }
                self.playerVC?.canStartPictureInPictureAutomaticallyFromInline = autoPiP
                self.shouldKeepPlaying = true
                self.player.playImmediately(atRate: self.preferredRate)
            }
        }
    }

    func minimizeForBrowsing() {
        guard isVisible else { return }
        let wasPlaying = shouldKeepPlaying || (player.timeControlStatus == .playing) || (player.rate > 0)
        withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
            isMinimized = true
        }
        onWebPlayerVisibilityChange?(false)
        if wasPlaying {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self = self, self.shouldKeepPlaying else { return }
                if self.player.timeControlStatus != .playing {
                    self.player.playImmediately(atRate: self.preferredRate)
                }
            }
        }
    }

    func expandFromMini() {
        guard isVisible else { return }
        let wasPlaying = shouldKeepPlaying || (player.timeControlStatus == .playing) || (player.rate > 0)
        withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
            isMinimized = false
        }
        onWebPlayerVisibilityChange?(true)
        if wasPlaying {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self = self, self.shouldKeepPlaying else { return }
                if self.player.timeControlStatus != .playing {
                    self.player.playImmediately(atRate: self.preferredRate)
                }
            }
        }
    }

    func togglePlayPause() {
        if player.timeControlStatus == .playing {
            shouldKeepPlaying = false
            player.pause()
        } else {
            shouldKeepPlaying = true
            player.playImmediately(atRate: preferredRate)
        }
    }

    func seek(to seconds: Double) {
        guard isVisible else { return }
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        if player.timeControlStatus != .playing {
            shouldKeepPlaying = true
            player.playImmediately(atRate: preferredRate)
        }
    }

    func pause() {
        shouldKeepPlaying = false
        player.pause()
    }

    func close() {
        resolveTask?.cancel()
        shouldKeepPlaying = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        withAnimation(.easeOut(duration: 0.2)) {
            isVisible = false
            isMinimized = false
            isLoading = false
        }
        currentVideoId = nil
        onWebPlayerVisibilityChange?(false)
    }

    // CRITICAL FIX: Prevent iOS AVPlayerViewController from pausing when exiting fullscreen!
    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
    ) {
        let wasPlaying = shouldKeepPlaying || (player.timeControlStatus == .playing) || (player.rate > 0)
        coordinator.animate(alongsideTransition: nil) { [weak self] context in
            guard let self = self, !context.isCancelled else { return }
            if wasPlaying {
                self.shouldKeepPlaying = true
                self.player.playImmediately(atRate: self.preferredRate)
            }
        }
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        let wasPlaying = shouldKeepPlaying || (player.timeControlStatus == .playing) || (player.rate > 0)
        DispatchQueue.main.async {
            self.isVisible = true
            self.isMinimized = false
            completionHandler(true)
            if wasPlaying {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    guard let self = self else { return }
                    self.player.playImmediately(atRate: self.preferredRate)
                }
            }
        }
    }

    func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        if shouldKeepPlaying && isVisible && player.timeControlStatus != .playing {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self = self, self.shouldKeepPlaying else { return }
                self.player.playImmediately(atRate: self.preferredRate)
            }
        }
    }

    private func fetchSponsorSegments(videoId: String) async -> [SponsorSegment] {
        let cats = "%5B%22sponsor%22%2C%22selfpromo%22%2C%22intro%22%2C%22outro%22%5D"
        guard let url = URL(string: "https://sponsor.ajay.app/api/skipSegments?videoID=\(videoId)&categories=\(cats)") else {
            return []
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.5
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return [] }
            guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
            return arr.compactMap { dict in
                guard let id = dict["UUID"] as? String,
                      let seg = dict["segment"] as? [Double], seg.count >= 2, seg[1] > seg[0] else { return nil }
                return SponsorSegment(id: id, start: seg[0], end: seg[1])
            }
        } catch {
            return []
        }
    }
}

struct NativeAVPlayerView: UIViewControllerRepresentable {
    @ObservedObject var controller: NativePlayerController
    var autoPiP: Bool
    var showControls: Bool = true

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = controller.player
        vc.delegate = controller
        vc.showsPlaybackControls = showControls
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = autoPiP
        vc.updatesNowPlayingInfoCenter = true
        vc.entersFullScreenWhenPlaybackBegins = false
        vc.exitsFullScreenWhenPlaybackEnds = false
        vc.view.backgroundColor = .black
        controller.playerVC = vc
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        uiViewController.canStartPictureInPictureAutomaticallyFromInline = autoPiP
        uiViewController.showsPlaybackControls = showControls
    }
}
