import SwiftUI
import UIKit
import AVKit
import AVFoundation
import MediaPlayer

enum VideoQuality: String, CaseIterable, Identifiable {
    case p360 = "360p"
    case p480 = "480p"
    case p720 = "720p"
    case p1080 = "1080p"
    case auto = "auto"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .p360: return "360p"
        case .p480: return "480p"
        case .p720: return "720p HD"
        case .p1080: return "1080p Full HD"
        case .auto: return "Auto (H.264/HEVC)"
        }
    }

    var shortBadge: String {
        switch self {
        case .p360: return "360p"
        case .p480: return "480p"
        case .p720: return "720p"
        case .p1080: return "1080p"
        case .auto: return "Auto"
        }
    }

    var targetHeight: Int? {
        switch self {
        case .p360: return 360
        case .p480: return 480
        case .p720: return 720
        case .p1080: return 1080
        case .auto: return nil
        }
    }

    var maxResolution: CGSize {
        switch self {
        case .p360: return CGSize(width: 640, height: 360)
        case .p480: return CGSize(width: 854, height: 480)
        case .p720: return CGSize(width: 1280, height: 720)
        case .p1080: return CGSize(width: 1920, height: 1080)
        case .auto: return .zero
        }
    }
}

struct HLSVariant {
    let streamInfLine: String
    let urlString: String
    let width: Int
    let height: Int
    let bandwidth: Int
    let frameRate: Double
    let codecs: String
    let audioGroup: String

    var isHardwareCodec: Bool {
        let lower = codecs.lowercased()
        // Apple Silicon hardware decoders: H.264 (avc1) and HEVC (hvc1 / hev1)
        if lower.contains("avc1") || lower.contains("hvc1") || lower.contains("hev1") {
            return true
        }
        return false
    }

    var isHighAudioGroup: Bool {
        audioGroup == "234" || audioGroup.contains("high")
    }
}

struct ParsedHLSMaster {
    let baseURL: URL
    let mediaLines: [String]
    let variants: [HLSVariant]

    func buildFilteredPlaylist(for quality: VideoQuality) -> (playlist: String, resolvedBadge: String, effectiveHeight: Int) {
        let hwVariants = variants.filter { $0.isHardwareCodec }
        let pool = hwVariants.isEmpty ? variants : hwVariants

        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-INDEPENDENT-SEGMENTS"
        ]
        lines.append(contentsOf: mediaLines)

        if quality == .auto {
            // Keep all hardware-accelerated variants (up to 1080p) so Apple ABR adapts smoothly without software VP9/AV1
            let autoPool = pool.filter { $0.height <= 1080 }
            let chosen = (autoPool.isEmpty ? pool : autoPool).sorted { $0.bandwidth < $1.bandwidth }
            for v in chosen {
                lines.append(v.streamInfLine)
                lines.append(v.urlString)
            }
            return (lines.joined(separator: "\n") + "\n", "Auto", 0)
        }

        let target = quality.targetHeight ?? 720
        let chosen = Self.selectBestVariant(from: pool, targetHeight: target) ?? pool.first
        if let v = chosen {
            lines.append(v.streamInfLine)
            lines.append(v.urlString)
            return (lines.joined(separator: "\n") + "\n", "\(v.height)p", v.height)
        }
        return (lines.joined(separator: "\n") + "\n", quality.shortBadge, target)
    }

    var availableQualities: [VideoQuality] {
        let hwVariants = variants.filter { $0.isHardwareCodec }
        let pool = hwVariants.isEmpty ? variants : hwVariants
        let heights = Set(pool.map { $0.height })
        var list: [VideoQuality] = []
        for q in [VideoQuality.p360, .p480, .p720, .p1080] {
            if let th = q.targetHeight, heights.contains(where: { abs($0 - th) <= 40 }) {
                list.append(q)
            }
        }
        if list.isEmpty {
            list = [.p720]
        }
        list.append(.auto)
        return list
    }

    private static func selectBestVariant(from pool: [HLSVariant], targetHeight: Int) -> HLSVariant? {
        guard !pool.isEmpty else { return nil }

        // 1. Exact height match (within ±36px for non-16:9 aspect ratios)
        let exact = pool.filter { abs($0.height - targetHeight) <= 36 }
        if !exact.isEmpty {
            return pickTopQuality(from: exact)
        }

        // 2. Highest available below targetHeight
        let below = pool.filter { $0.height < targetHeight }
        if !below.isEmpty {
            let maxBelow = below.map { $0.height }.max() ?? 0
            return pickTopQuality(from: below.filter { $0.height == maxBelow })
        }

        // 3. Lowest available above targetHeight
        let minAbove = pool.map { $0.height }.min() ?? 0
        return pickTopQuality(from: pool.filter { $0.height == minAbove })
    }

    private static func pickTopQuality(from candidates: [HLSVariant]) -> HLSVariant? {
        candidates.max { a, b in
            if a.isHighAudioGroup != b.isHighAudioGroup {
                return !a.isHighAudioGroup && b.isHighAudioGroup
            }
            if a.frameRate != b.frameRate {
                return a.frameRate < b.frameRate
            }
            return a.bandwidth < b.bandwidth
        }
    }
}

struct MP4FormatOption {
    let url: URL
    let height: Int
    let isHardwareCodec: Bool
    let bitrate: Int
}

struct ResolvedYouTubeStream {
    let videoId: String
    let fallbackURL: URL
    let hlsMaster: ParsedHLSMaster?
    let mp4Options: [MP4FormatOption]
    let userAgent: String
    let title: String
    let author: String
    let thumbnailURL: URL?

    var availableQualities: [VideoQuality] {
        if let hls = hlsMaster {
            return hls.availableQualities
        }
        let heights = Set(mp4Options.map { $0.height })
        var list: [VideoQuality] = []
        for q in [VideoQuality.p360, .p480, .p720, .p1080] {
            if let th = q.targetHeight, heights.contains(where: { abs($0 - th) <= 40 }) {
                list.append(q)
            }
        }
        if list.isEmpty { list = [.p720] }
        list.append(.auto)
        return list
    }

    func bestMP4URL(for quality: VideoQuality) -> (url: URL, badge: String) {
        let target = quality.targetHeight ?? 720
        let hw = mp4Options.filter { $0.isHardwareCodec }
        let pool = hw.isEmpty ? mp4Options : hw
        if let exact = pool.first(where: { abs($0.height - target) <= 40 }) {
            return (exact.url, "\(exact.height)p")
        }
        if let below = pool.filter({ $0.height <= target }).max(by: { $0.height < $1.height }) {
            return (below.url, "\(below.height)p")
        }
        if let first = pool.min(by: { abs($0.height - target) < abs($1.height - target) }) {
            return (first.url, "\(first.height)p")
        }
        return (fallbackURL, quality.shortBadge)
    }
}

enum YouTubeNativeExtractor {
    private static let apiKey = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"
    private static let iosUA = "com.google.ios.youtube/20.11.6 (iPhone10,4; U; CPU iOS 16_7_7 like Mac OS X)"
    private static let androidUA = "com.google.android.youtube/21.03.36 (Linux; U; Android 16) gzip"

    static func resolveStream(videoId: String) async -> ResolvedYouTubeStream? {
        async let iosStream = fetchClient(videoId: videoId, useIOS: true)
        async let androidStream = fetchClient(videoId: videoId, useIOS: false)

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

        let ua = useIOS ? iosUA : androidUA
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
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

            var mp4Options: [MP4FormatOption] = []
            if let formats = streaming["formats"] as? [[String: Any]] {
                for fmt in formats {
                    let mime = fmt["mimeType"] as? String ?? ""
                    if mime.contains("video/mp4"), let urlStr = fmt["url"] as? String, let url = URL(string: urlStr) {
                        let h = fmt["height"] as? Int ?? 360
                        let br = fmt["bitrate"] as? Int ?? 0
                        let isHW = mime.lowercased().contains("avc1") || mime.lowercased().contains("hev1") || mime.lowercased().contains("hvc1") || !mime.lowercased().contains("vp9")
                        mp4Options.append(MP4FormatOption(url: url, height: h, isHardwareCodec: isHW, bitrate: br))
                    }
                }
            }

            if useIOS, let hlsStr = streaming["hlsManifestUrl"] as? String, let hlsURL = URL(string: hlsStr) {
                let parsedMaster = await fetchAndParseHLSMaster(url: hlsURL, userAgent: ua)
                return ResolvedYouTubeStream(
                    videoId: videoId,
                    fallbackURL: hlsURL,
                    hlsMaster: parsedMaster,
                    mp4Options: mp4Options,
                    userAgent: ua,
                    title: title,
                    author: author,
                    thumbnailURL: thumbURL
                )
            }

            // Progressive MP4 fallback: prioritize 720p H.264 over 360p
            if let best = mp4Options.sorted(by: { lhs, rhs in
                let lDist = abs(lhs.height - 720)
                let rDist = abs(rhs.height - 720)
                if lDist != rDist { return lDist < rDist }
                return lhs.isHardwareCodec && !rhs.isHardwareCodec
            }).first {
                return ResolvedYouTubeStream(
                    videoId: videoId,
                    fallbackURL: best.url,
                    hlsMaster: nil,
                    mp4Options: mp4Options,
                    userAgent: ua,
                    title: title,
                    author: author,
                    thumbnailURL: thumbURL
                )
            }
            return nil
        } catch {
            return nil
        }
    }

    private static func fetchAndParseHLSMaster(url: URL, userAgent: String) async -> ParsedHLSMaster? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let text = String(data: data, encoding: .utf8) else { return nil }

            let rawLines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            var mediaLines: [String] = []
            var variants: [HLSVariant] = []

            var i = 0
            while i < rawLines.count {
                let line = rawLines[i]
                if line.hasPrefix("#EXT-X-MEDIA:") {
                    mediaLines.append(line)
                } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                    if i + 1 < rawLines.count {
                        let nextLine = rawLines[i + 1]
                        if !nextLine.hasPrefix("#") {
                            let resolvedURI = URL(string: nextLine, relativeTo: url)?.absoluteString ?? nextLine
                            let (w, h) = parseResolution(from: line)
                            let bw = parseIntAttr("BANDWIDTH", from: line) ?? 0
                            let fps = parseDoubleAttr("FRAME-RATE", from: line) ?? 30.0
                            let codecs = parseQuotedAttr("CODECS", from: line) ?? ""
                            let audio = parseQuotedAttr("AUDIO", from: line) ?? ""
                            if h > 0 {
                                variants.append(HLSVariant(
                                    streamInfLine: line,
                                    urlString: resolvedURI,
                                    width: w,
                                    height: h,
                                    bandwidth: bw,
                                    frameRate: fps,
                                    codecs: codecs,
                                    audioGroup: audio
                                ))
                            }
                            i += 1
                        }
                    }
                }
                i += 1
            }

            guard !variants.isEmpty else { return nil }
            return ParsedHLSMaster(baseURL: url, mediaLines: mediaLines, variants: variants)
        } catch {
            return nil
        }
    }

    private static func parseResolution(from line: String) -> (Int, Int) {
        guard let range = line.range(of: "RESOLUTION=") else { return (0, 0) }
        let rest = line[range.upperBound...]
        let token = rest.prefix { $0 != "," && $0 != " " }
        let parts = token.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return (0, 0) }
        return (w, h)
    }

    private static func parseIntAttr(_ key: String, from line: String) -> Int? {
        guard let range = line.range(of: "\(key)=") else { return nil }
        let rest = line[range.upperBound...]
        let token = rest.prefix { $0.isNumber }
        return Int(token)
    }

    private static func parseDoubleAttr(_ key: String, from line: String) -> Double? {
        guard let range = line.range(of: "\(key)=") else { return nil }
        let rest = line[range.upperBound...]
        let token = rest.prefix { $0.isNumber || $0 == "." }
        return Double(token)
    }

    private static func parseQuotedAttr(_ key: String, from line: String) -> String? {
        guard let range = line.range(of: "\(key)=\"") else { return nil }
        let rest = line[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }
}

/// Serves a synthesized filtered HLS master playlist in-memory to AVPlayer.
/// All media/audio/subtitle URIs inside remain direct HTTPS GoogleVideo URLs,
/// so AVPlayer downloads media natively with zero proxy overhead while honoring exact 720p H.264/HEVC selection.
final class FilteredHLSResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    private let queue = DispatchQueue(label: "com.lumen.hls-loader", qos: .userInitiated)
    private var playlistData: Data = Data()

    func updatePlaylist(_ m3u8: String) {
        queue.sync {
            self.playlistData = Data(m3u8.utf8)
        }
    }

    func clear() {
        queue.sync {
            self.playlistData = Data()
        }
    }

    func attach(to asset: AVURLAsset) {
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let url = loadingRequest.request.url, url.scheme == "lumen-hls" else {
            return false
        }

        let data = self.playlistData
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = "public.m3u-playlist"
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = true
        }

        if let dataReq = loadingRequest.dataRequest {
            let offset = Int(dataReq.requestedOffset)
            let length = dataReq.requestedLength
            if offset < data.count {
                let end = min(offset + length, data.count)
                dataReq.respond(with: data.subdata(in: offset..<end))
            }
        }

        loadingRequest.finishLoading()
        return true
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
    @Published var isPiPActive = false
    @Published var isFullscreen = false
    @Published var currentVideoId: String?
    @Published var currentTitle: String = ""
    @Published var currentAuthor: String = ""
    @Published var selectedQuality: VideoQuality = .p720
    @Published var activeQualityBadge: String = "720p"
    @Published var availableQualities: [VideoQuality] = [.p360, .p480, .p720, .p1080, .auto]

    let player = AVPlayer()
    weak var playerVC: AVPlayerViewController?

    private let hlsLoader = FilteredHLSResourceLoader()
    private var currentResolvedStream: ResolvedYouTubeStream?
    private var usedDirectHLSFallback = false
    private var resolveTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var rateObserver: NSKeyValueObservation?
    private var statusObserver: NSKeyValueObservation?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var orientationObserver: NSObjectProtocol?

    private var sponsorSegments: [SponsorSegment] = []
    private var skippedSponsorIDs: Set<String> = []
    private var sponsorBlockEnabled = true
    private var preferredRate: Float = 1.0
    private var autoPiPEnabled = true
    private var isTransitioning = false
    private var wasPlayingBeforeTransition = false
    private var lastReportedHistorySecond: Double = -10

    var onToast: ((String) -> Void)?
    var onWebPlayerVisibilityChange: ((Bool) -> Void)?
    var onPlaybackStateChanged: ((Bool) -> Void)?
    var onHistoryPing: ((String, Double, Double, Bool) -> Void)?

    override init() {
        super.init()
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.automaticallyWaitsToMinimizeStalling = true
        player.preventsDisplaySleepDuringVideoPlayback = true

        setupObservers()
        setupRemoteCommands()
    }

    deinit {
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
        }
        if let obs = interruptionObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = routeChangeObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = orientationObserver { NotificationCenter.default.removeObserver(obs) }
    }

    private func setupObservers() {
        rateObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let playing = (p.timeControlStatus == .playing)
                if self.isPlaying != playing {
                    self.isPlaying = playing
                    self.onPlaybackStateChanged?(playing)
                    self.updateNowPlayingPlaybackState()
                }
                if !playing && self.isTransitioning && self.wasPlayingBeforeTransition && p.timeControlStatus == .paused {
                    self.player.playImmediately(atRate: self.preferredRate)
                }
            }
        }

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self else { return }
            let sec = CMTimeGetSeconds(time)
            guard sec.isFinite else { return }

            // SponsorBlock native skip
            if self.sponsorBlockEnabled && !self.sponsorSegments.isEmpty {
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

            // Real-time YouTube watch history synchronization beacon every ~12s (and initial at 2s)
            if let vid = self.currentVideoId, self.isPlaying {
                let dur = self.player.currentItem?.duration.seconds ?? 0
                let validDur = dur.isFinite && dur > 0 ? dur : 0
                if (self.lastReportedHistorySecond < 0 && sec >= 1.5) || (sec - self.lastReportedHistorySecond >= 12.0) {
                    let isInitial = self.lastReportedHistorySecond < 0
                    self.lastReportedHistorySecond = sec
                    self.onHistoryPing?(vid, sec, validDur, isInitial)
                }
            }
        }

        // Handle phone calls / Siri audio interruptions smoothly without desync
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let info = note.userInfo,
                  let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
            if type == .ended {
                let optVal = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let opts = AVAudioSession.InterruptionOptions(rawValue: optVal)
                if opts.contains(.shouldResume) && self.isVisible {
                    AudioSessionManager.shared.ensureActive()
                    self.player.playImmediately(atRate: self.preferredRate)
                }
            }
        }

        // Pause cleanly if headphones unplug (standard Apple UX)
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let info = note.userInfo,
                  let reasonVal = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal) else { return }
            if reason == .oldDeviceUnavailable {
                self.pause()
            }
        }

        // Re-sync AVPlayerViewController layout on orientation changes so controls/scrubber never misalign
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, let vc = self.playerVC else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                vc.view.setNeedsLayout()
                vc.view.layoutIfNeeded()
            }
        }
    }

    private func setupRemoteCommands() {
        let cmd = MPRemoteCommandCenter.shared()
        cmd.playCommand.isEnabled = true
        cmd.playCommand.addTarget { [weak self] _ in
            guard let self = self, self.isVisible else { return .noActionableNowPlayingItem }
            AudioSessionManager.shared.ensureActive()
            self.player.playImmediately(atRate: self.preferredRate)
            return .success
        }

        cmd.pauseCommand.isEnabled = true
        cmd.pauseCommand.addTarget { [weak self] _ in
            guard let self = self, self.isVisible else { return .noActionableNowPlayingItem }
            self.pause()
            return .success
        }

        cmd.togglePlayPauseCommand.isEnabled = true
        cmd.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self, self.isVisible else { return .noActionableNowPlayingItem }
            self.togglePlayPause()
            return .success
        }

        cmd.skipForwardCommand.isEnabled = true
        cmd.skipForwardCommand.preferredIntervals = [10]
        cmd.skipForwardCommand.addTarget { [weak self] _ in
            guard let self = self, self.isVisible else { return .noActionableNowPlayingItem }
            let now = CMTimeGetSeconds(self.player.currentTime())
            if now.isFinite { self.seek(to: now + 10) }
            return .success
        }

        cmd.skipBackwardCommand.isEnabled = true
        cmd.skipBackwardCommand.preferredIntervals = [10]
        cmd.skipBackwardCommand.addTarget { [weak self] _ in
            guard let self = self, self.isVisible else { return .noActionableNowPlayingItem }
            let now = CMTimeGetSeconds(self.player.currentTime())
            if now.isFinite { self.seek(to: max(0, now - 10)) }
            return .success
        }

        cmd.changePlaybackPositionCommand.isEnabled = true
        cmd.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self = self, self.isVisible,
                  let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self.seek(to: posEvent.positionTime)
            return .success
        }
    }

    private func updateNowPlayingPlaybackState() {
        guard isVisible else { return }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = currentTitle
        info[MPMediaItemPropertyArtist] = currentAuthor
        let elapsed = CMTimeGetSeconds(player.currentTime())
        if elapsed.isFinite {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        }
        if let dur = player.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = dur
        }
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(preferredRate) : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func updateConfig(sponsorBlock: Bool, playbackRate: Double, autoPiP: Bool, preferredQuality: VideoQuality) {
        self.sponsorBlockEnabled = sponsorBlock
        self.preferredRate = Float(playbackRate)
        self.autoPiPEnabled = autoPiP
        if self.selectedQuality != preferredQuality {
            self.selectedQuality = preferredQuality
        }
        if #available(iOS 16.0, *) {
            player.defaultRate = Float(playbackRate)
        }
        if player.timeControlStatus == .playing {
            player.rate = Float(playbackRate)
        }
        playerVC?.canStartPictureInPictureAutomaticallyFromInline = autoPiP
    }

    func openVideo(
        videoId: String,
        autoPiP: Bool,
        sponsorBlock: Bool,
        playbackRate: Double,
        preferredQuality: VideoQuality
    ) {
        if currentVideoId == videoId && isVisible {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                isMinimized = false
            }
            onWebPlayerVisibilityChange?(true)
            return
        }

        resolveTask?.cancel()
        statusObserver?.invalidate()
        statusObserver = nil
        currentVideoId = videoId
        currentResolvedStream = nil
        usedDirectHLSFallback = false
        sponsorSegments = []
        skippedSponsorIDs = []
        lastReportedHistorySecond = -10
        sponsorBlockEnabled = sponsorBlock
        preferredRate = Float(playbackRate)
        autoPiPEnabled = autoPiP
        selectedQuality = preferredQuality
        activeQualityBadge = preferredQuality.shortBadge

        withAnimation(.easeOut(duration: 0.18)) {
            isVisible = true
            isMinimized = false
            isLoading = true
        }
        onWebPlayerVisibilityChange?(true)
        AudioSessionManager.shared.ensureActive()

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
                    self.isLoading = false
                    self.isVisible = false
                    self.currentVideoId = nil
                    self.onWebPlayerVisibilityChange?(false)
                    return
                }

                self.currentResolvedStream = resolved
                self.currentTitle = resolved.title
                self.currentAuthor = resolved.author
                self.availableQualities = resolved.availableQualities
                self.isLoading = false

                self.loadPlayerItem(from: resolved, quality: self.selectedQuality, seekTo: nil, shouldPlay: true)
            }
        }
    }

    func selectQuality(_ quality: VideoQuality) {
        selectedQuality = quality
        guard let stream = currentResolvedStream, isVisible else {
            activeQualityBadge = quality.shortBadge
            return
        }
        usedDirectHLSFallback = false
        let currentSec = CMTimeGetSeconds(player.currentTime())
        let resumeAt: CMTime? = (currentSec.isFinite && currentSec > 0.5) ? CMTime(seconds: currentSec, preferredTimescale: 600) : nil
        let shouldPlay = (player.timeControlStatus == .playing) || (player.rate > 0) || isLoading
        loadPlayerItem(from: stream, quality: quality, seekTo: resumeAt, shouldPlay: shouldPlay)
        onToast?("Calidad: \(activeQualityBadge)")
    }

    private func loadPlayerItem(
        from resolved: ResolvedYouTubeStream,
        quality: VideoQuality,
        seekTo: CMTime?,
        shouldPlay: Bool,
        forceDirectFallback: Bool = false
    ) {
        statusObserver?.invalidate()
        statusObserver = nil

        let headers = ["User-Agent": resolved.userAgent]
        let asset: AVURLAsset
        var resolvedBadge = quality.shortBadge

        if !forceDirectFallback, let hls = resolved.hlsMaster {
            let built = hls.buildFilteredPlaylist(for: quality)
            resolvedBadge = built.resolvedBadge
            hlsLoader.updatePlaylist(built.playlist)
            let customURL = URL(string: "lumen-hls://master/\(resolved.videoId)/\(quality.rawValue).m3u8")!
            asset = AVURLAsset(url: customURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            hlsLoader.attach(to: asset)
        } else if resolved.hlsMaster != nil {
            // Direct HTTPS master HLS fallback with AVPlayerItem resolution cap
            asset = AVURLAsset(url: resolved.fallbackURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        } else {
            let mp4 = resolved.bestMP4URL(for: quality)
            resolvedBadge = mp4.badge
            asset = AVURLAsset(url: mp4.url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }

        self.activeQualityBadge = resolvedBadge

        let item = AVPlayerItem(asset: asset)
        // Limit read-ahead buffer to 18s (15-20s target) for instant start and minimal RAM/battery drain
        item.preferredForwardBufferDuration = 18.0
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        if quality != .auto {
            item.preferredMaximumResolution = quality.maxResolution
        }

        let titleMeta = AVMutableMetadataItem()
        titleMeta.identifier = .commonIdentifierTitle
        titleMeta.value = resolved.title as NSString
        let artistMeta = AVMutableMetadataItem()
        artistMeta.identifier = .commonIdentifierArtist
        artistMeta.value = resolved.author as NSString
        item.externalMetadata = [titleMeta, artistMeta]

        // Automatic fallback to direct HTTPS HLS if custom resource loader ever encounters an error
        statusObserver = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if observedItem.status == .failed && !self.usedDirectHLSFallback, let stream = self.currentResolvedStream {
                    self.usedDirectHLSFallback = true
                    self.loadPlayerItem(from: stream, quality: self.selectedQuality, seekTo: seekTo, shouldPlay: shouldPlay, forceDirectFallback: true)
                } else if observedItem.status == .readyToPlay {
                    self.updateNowPlayingPlaybackState()
                }
            }
        }

        player.replaceCurrentItem(with: item)
        if #available(iOS 16.0, *) {
            player.defaultRate = preferredRate
        }
        playerVC?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled

        if let target = seekTo {
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                guard let self = self, shouldPlay else { return }
                self.player.playImmediately(atRate: self.preferredRate)
            }
        } else if shouldPlay {
            player.playImmediately(atRate: preferredRate)
        }
    }

    private func guardTransitionPlayback() {
        wasPlayingBeforeTransition = (player.timeControlStatus == .playing) || (player.rate > 0)
        isTransitioning = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
            guard let self = self else { return }
            if self.wasPlayingBeforeTransition && self.isVisible && self.player.timeControlStatus != .playing {
                self.player.playImmediately(atRate: self.preferredRate)
            }
            self.isTransitioning = false
        }
    }

    func minimizeForBrowsing() {
        guard isVisible, !isMinimized else { return }
        guardTransitionPlayback()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            isMinimized = true
        }
        onWebPlayerVisibilityChange?(false)
    }

    func expandFromMini() {
        guard isVisible, isMinimized else { return }
        guardTransitionPlayback()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            isMinimized = false
        }
        onWebPlayerVisibilityChange?(true)
    }

    func togglePlayPause() {
        isTransitioning = false
        wasPlayingBeforeTransition = false
        if player.timeControlStatus == .playing {
            player.pause()
        } else {
            AudioSessionManager.shared.ensureActive()
            player.playImmediately(atRate: preferredRate)
        }
    }

    func seek(to seconds: Double) {
        guard isVisible else { return }
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        if player.timeControlStatus != .playing {
            player.playImmediately(atRate: preferredRate)
        }
    }

    func pause() {
        isTransitioning = false
        wasPlayingBeforeTransition = false
        player.pause()
    }

    func close() {
        // Send one final history beacon before releasing item
        if let vid = currentVideoId {
            let sec = CMTimeGetSeconds(player.currentTime())
            let dur = player.currentItem?.duration.seconds ?? 0
            if sec.isFinite && sec > 1.0 {
                onHistoryPing?(vid, sec, dur.isFinite ? dur : 0, false)
            }
        }
        resolveTask?.cancel()
        statusObserver?.invalidate()
        statusObserver = nil
        isTransitioning = false
        wasPlayingBeforeTransition = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        hlsLoader.clear()
        currentResolvedStream = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        withAnimation(.easeOut(duration: 0.18)) {
            isVisible = false
            isMinimized = false
            isLoading = false
            isPiPActive = false
            isFullscreen = false
        }
        currentVideoId = nil
        onWebPlayerVisibilityChange?(false)
    }

    // MARK: - AVPlayerViewControllerDelegate

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
    ) {
        guardTransitionPlayback()
        DispatchQueue.main.async {
            self.isFullscreen = true
        }
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
    ) {
        guardTransitionPlayback()
        coordinator.animate(alongsideTransition: nil) { [weak self] context in
            guard let self = self, !context.isCancelled else { return }
            DispatchQueue.main.async {
                self.isFullscreen = false
                playerViewController.view.setNeedsLayout()
                playerViewController.view.layoutIfNeeded()
                if self.wasPlayingBeforeTransition {
                    self.player.playImmediately(atRate: self.preferredRate)
                }
            }
        }
    }

    func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        DispatchQueue.main.async {
            self.isPiPActive = true
        }
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        guardTransitionPlayback()
        DispatchQueue.main.async {
            self.isVisible = true
            self.isMinimized = false
            self.isPiPActive = false
            completionHandler(true)
            if self.wasPlayingBeforeTransition {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    guard let self = self else { return }
                    self.player.playImmediately(atRate: self.preferredRate)
                }
            }
        }
    }

    func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        DispatchQueue.main.async {
            self.isPiPActive = false
        }
        if wasPlayingBeforeTransition && isVisible && player.timeControlStatus != .playing {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self = self else { return }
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
        if uiViewController.view.superview != nil {
            uiViewController.view.setNeedsLayout()
        }
    }
}
