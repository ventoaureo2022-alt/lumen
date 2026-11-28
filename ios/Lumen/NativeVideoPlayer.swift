import SwiftUI
import UIKit
import AVKit
import AVFoundation
import MediaPlayer
import Network

// MARK: - Video Quality Model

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
        case .auto: return "Auto (HD)"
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

    /// YouTube `movie_player.setPlaybackQualityRange` token
    var webPlayerToken: String {
        switch self {
        case .p360: return "medium"
        case .p480: return "large"
        case .p720: return "hd720"
        case .p1080: return "hd1080"
        case .auto: return "default"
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

    static func badge(forDecodedHeight height: Int) -> String {
        switch height {
        case ..<200: return "144p"
        case 200..<300: return "240p"
        case 300..<420: return "360p"
        case 420..<600: return "480p"
        case 600..<900: return "720p"
        case 900..<1260: return "1080p"
        case 1260..<1800: return "1440p"
        default: return "2160p"
        }
    }
}

// MARK: - Loopback HTTP Server for Exact Single-Variant HLS Playlists
// Serves filtered M3U8 master playlists over 127.0.0.1 with proper MIME type
// (`application/vnd.apple.mpegurl`) so AVPlayer ALWAYS locks onto exact 720p/1080p
// hardware variants and never fails custom-scheme UTI checks or drops to 360p.

final class LocalHLSServer {
    static let shared = LocalHLSServer()

    private let queue = DispatchQueue(label: "com.lumen.local-hls-server", qos: .userInitiated)
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var playlists: [String: Data] = [:]

    private init() {}

    func startIfNeeded() {
        queue.async { [weak self] in
            guard let self = self, self.listener == nil else { return }
            do {
                let params = NWParameters.tcp
                params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
                let newListener = try NWListener(using: params)
                newListener.stateUpdateHandler = { [weak self] state in
                    guard let self = self else { return }
                    switch state {
                    case .ready:
                        self.port = newListener.port?.rawValue ?? 0
                    case .failed, .cancelled:
                        self.listener = nil
                        self.port = 0
                    default:
                        break
                    }
                }
                newListener.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn)
                }
                newListener.start(queue: self.queue)
                self.listener = newListener
            } catch {
                self.listener = nil
                self.port = 0
            }
        }
    }

    func registerPlaylist(_ m3u8: String) -> URL? {
        queue.sync {
            guard port > 0 else { return nil }
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            // Keep memory bounded to last 6 manifests
            if playlists.count >= 6, let oldest = playlists.keys.first {
                playlists.removeValue(forKey: oldest)
            }
            playlists[token] = Data(m3u8.utf8)
            return URL(string: "http://127.0.0.1:\(port)/hls/\(token).m3u8")
        }
    }

    func clear() {
        queue.async { [weak self] in
            self?.playlists.removeAll()
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, _ in
            guard let self = self else {
                connection.cancel()
                return
            }
            let reqText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = reqText.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : ""

            let token: String? = {
                guard path.hasPrefix("/hls/"), path.hasSuffix(".m3u8") else { return nil }
                return String(path.dropFirst(5).dropLast(5))
            }()

            if let token = token, let body = self.playlists[token] {
                let header = [
                    "HTTP/1.1 200 OK",
                    "Content-Type: application/vnd.apple.mpegurl; charset=utf-8",
                    "Content-Length: \(body.count)",
                    "Cache-Control: no-store",
                    "Connection: close",
                    "", ""
                ].joined(separator: "\r\n")
                var response = Data(header.utf8)
                response.append(body)
                connection.send(content: response, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } else {
                let notFound = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                connection.send(content: notFound, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
    }
}

// MARK: - HLS Master Parsing & Exact Quality Filtering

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
        return lower.contains("avc1") || lower.contains("hvc1") || lower.contains("hev1")
    }

    var isHighAudioGroup: Bool {
        audioGroup == "234" || audioGroup.lowercased().contains("high")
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
            // Put 720p/1080p FIRST so AVPlayer starts in crisp HD instead of 144p/360p
            let autoPool = pool.filter { $0.height >= 360 && $0.height <= 1080 }
            let basePool = autoPool.isEmpty ? pool : autoPool
            let preferredStart = Self.selectBestVariant(from: basePool, targetHeight: 720)
            var ordered: [HLSVariant] = []
            if let first = preferredStart {
                ordered.append(first)
            }
            for v in basePool.sorted(by: { $0.bandwidth > $1.bandwidth }) {
                if v.urlString != preferredStart?.urlString {
                    ordered.append(v)
                }
            }
            for v in ordered {
                lines.append(v.streamInfLine)
                lines.append(v.urlString)
            }
            let badge = preferredStart.map { "\($0.height)p" } ?? "Auto"
            return (lines.joined(separator: "\n") + "\n", badge, preferredStart?.height ?? 720)
        }

        let target = quality.targetHeight ?? 720
        if let chosen = Self.selectBestVariant(from: pool, targetHeight: target) ?? pool.first {
            lines.append(chosen.streamInfLine)
            lines.append(chosen.urlString)
            return (lines.joined(separator: "\n") + "\n", "\(chosen.height)p", chosen.height)
        }
        return (lines.joined(separator: "\n") + "\n", quality.shortBadge, target)
    }

    var availableQualities: [VideoQuality] {
        let hwVariants = variants.filter { $0.isHardwareCodec }
        let pool = hwVariants.isEmpty ? variants : hwVariants
        let heights = Set(pool.map { $0.height })
        var list: [VideoQuality] = []
        for q in [VideoQuality.p360, .p480, .p720, .p1080] {
            if let th = q.targetHeight, heights.contains(where: { abs($0 - th) <= 44 }) {
                list.append(q)
            }
        }
        if list.isEmpty {
            list = [.p360, .p480, .p720, .p1080]
        }
        list.append(.auto)
        return list
    }

    private static func selectBestVariant(from pool: [HLSVariant], targetHeight: Int) -> HLSVariant? {
        guard !pool.isEmpty else { return nil }
        let exact = pool.filter { abs($0.height - targetHeight) <= 44 }
        if !exact.isEmpty {
            return pickTopQuality(from: exact)
        }
        let below = pool.filter { $0.height < targetHeight }
        if !below.isEmpty {
            let maxBelow = below.map { $0.height }.max() ?? 0
            return pickTopQuality(from: below.filter { $0.height == maxBelow })
        }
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
        // Always keep manual choices visible so WebView/native selector stays consistent
        return [.p360, .p480, .p720, .p1080, .auto]
    }

    func bestMP4URL(for quality: VideoQuality) -> (url: URL, badge: String) {
        let target = quality.targetHeight ?? 720
        let hw = mp4Options.filter { $0.isHardwareCodec }
        let pool = hw.isEmpty ? mp4Options : hw
        if let exact = pool.first(where: { abs($0.height - target) <= 44 }) {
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

// MARK: - Fast Native Stream Extractor (iOS HLS Primary)

enum YouTubeNativeExtractor {
    private static let apiKey = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 6.5
        cfg.timeoutIntervalForResource = 12
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private struct ClientProfile {
        let name: String
        let version: String
        let clientHeaderId: String
        let userAgent: String
        let payload: [String: Any]
        let expectsHLS: Bool
    }

    private static let iosModern = ClientProfile(
        name: "IOS",
        version: "21.02.3",
        clientHeaderId: "5",
        userAgent: "com.google.ios.youtube/21.02.3 (iPhone17,2; U; CPU iOS 18_4 like Mac OS X)",
        payload: [
            "clientName": "IOS",
            "clientVersion": "21.02.3",
            "deviceMake": "Apple",
            "deviceModel": "iPhone17,2",
            "osName": "iOS",
            "osVersion": "18.4.0.22E240",
            "hl": "es",
            "gl": "ES"
        ],
        expectsHLS: true
    )

    private static let iosLegacy = ClientProfile(
        name: "IOS",
        version: "20.11.6",
        clientHeaderId: "5",
        userAgent: "com.google.ios.youtube/20.11.6 (iPhone10,4; U; CPU iOS 16_7_7 like Mac OS X)",
        payload: [
            "clientName": "IOS",
            "clientVersion": "20.11.6",
            "deviceMake": "Apple",
            "deviceModel": "iPhone10,4",
            "osName": "iOS",
            "osVersion": "16.7.7.20H330",
            "hl": "es",
            "gl": "ES"
        ],
        expectsHLS: true
    )

    private static let androidFallback = ClientProfile(
        name: "ANDROID",
        version: "21.03.36",
        clientHeaderId: "3",
        userAgent: "com.google.android.youtube/21.03.36 (Linux; U; Android 16) gzip",
        payload: [
            "clientName": "ANDROID",
            "clientVersion": "21.03.36",
            "androidSdkVersion": 36,
            "hl": "es",
            "gl": "ES"
        ],
        expectsHLS: false
    )

    /// Pre-warms TLS/HTTP2 socket to youtube.com on app launch for instant first video start.
    static func prewarm() {
        guard let url = URL(string: "https://www.youtube.com/generate_204") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 4
        session.dataTask(with: req) { _, _, _ in }.resume()
    }

    static func resolveStream(videoId: String) async -> ResolvedYouTubeStream? {
        // Race modern iOS HLS client first (full 360p/480p/720p/1080p avc1 HLS!)
        if let primary = await fetchClient(videoId: videoId, profile: iosModern), primary.hlsMaster != nil {
            return primary
        }
        // Fallback to secondary iOS HLS client before ever considering 360p-only Android progressive MP4
        if let secondary = await fetchClient(videoId: videoId, profile: iosLegacy), secondary.hlsMaster != nil {
            return secondary
        }
        return await fetchClient(videoId: videoId, profile: androidFallback)
    }

    private static func fetchClient(videoId: String, profile: ClientProfile) async -> ResolvedYouTubeStream? {
        guard let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/player?key=\(apiKey)&prettyPrint=false") else {
            return nil
        }

        let body: [String: Any] = [
            "videoId": videoId,
            "context": ["client": profile.payload],
            "contentCheckOk": true,
            "racyCheckOk": true
        ]

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 6.5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(profile.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(profile.clientHeaderId, forHTTPHeaderField: "X-Youtube-Client-Name")
        req.setValue(profile.version, forHTTPHeaderField: "X-Youtube-Client-Version")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

            let playability = json["playabilityStatus"] as? [String: Any]
            guard (playability?["status"] as? String) == "OK" else { return nil }

            let details = json["videoDetails"] as? [String: Any]
            let title = details?["title"] as? String ?? "Vídeo"
            let author = details?["author"] as? String ?? "Lumen"
            let thumbURL = URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
            guard let streaming = json["streamingData"] as? [String: Any] else { return nil }

            var mp4Options: [MP4FormatOption] = []
            if let formats = streaming["formats"] as? [[String: Any]] {
                for fmt in formats {
                    let mime = fmt["mimeType"] as? String ?? ""
                    if mime.contains("video/mp4"), let urlStr = fmt["url"] as? String, let url = URL(string: urlStr) {
                        let h = fmt["height"] as? Int ?? 360
                        let br = fmt["bitrate"] as? Int ?? 0
                        let isHW = !mime.lowercased().contains("vp9") && !mime.lowercased().contains("av01")
                        mp4Options.append(MP4FormatOption(url: url, height: h, isHardwareCodec: isHW, bitrate: br))
                    }
                }
            }

            if profile.expectsHLS, let hlsStr = streaming["hlsManifestUrl"] as? String, let hlsURL = URL(string: hlsStr) {
                let parsedMaster = await fetchAndParseHLSMaster(url: hlsURL, userAgent: profile.userAgent)
                return ResolvedYouTubeStream(
                    videoId: videoId,
                    fallbackURL: hlsURL,
                    hlsMaster: parsedMaster,
                    mp4Options: mp4Options,
                    userAgent: profile.userAgent,
                    title: title,
                    author: author,
                    thumbnailURL: thumbURL
                )
            }

            if let best = mp4Options.max(by: { $0.height < $1.height }) {
                return ResolvedYouTubeStream(
                    videoId: videoId,
                    fallbackURL: best.url,
                    hlsMaster: nil,
                    mp4Options: mp4Options,
                    userAgent: profile.userAgent,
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
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let text = String(data: data, encoding: .utf8) else { return nil }

            let rawLines = text
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            var mediaLines: [String] = []
            var variants: [HLSVariant] = []

            var i = 0
            while i < rawLines.count {
                let line = rawLines[i]
                if line.hasPrefix("#EXT-X-MEDIA:") {
                    mediaLines.append(resolveMediaLineURI(line, relativeTo: url))
                } else if line.hasPrefix("#EXT-X-STREAM-INF:"), i + 1 < rawLines.count {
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
                i += 1
            }

            guard !variants.isEmpty else { return nil }
            return ParsedHLSMaster(baseURL: url, mediaLines: mediaLines, variants: variants)
        } catch {
            return nil
        }
    }

    /// Ensures every `URI="..."` inside `#EXT-X-MEDIA:` is an absolute HTTPS URL.
    private static func resolveMediaLineURI(_ line: String, relativeTo baseURL: URL) -> String {
        guard let startRange = line.range(of: "URI=\"") else { return line }
        let after = line[startRange.upperBound...]
        guard let endIdx = after.firstIndex(of: "\"") else { return line }
        let rawURI = String(after[..<endIdx])
        if rawURI.hasPrefix("http://") || rawURI.hasPrefix("https://") {
            return line
        }
        guard let resolved = URL(string: rawURI, relativeTo: baseURL)?.absoluteString else { return line }
        return line.replacingCharacters(in: startRange.upperBound..<endIdx, with: resolved)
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
        return Int(rest.prefix { $0.isNumber })
    }

    private static func parseDoubleAttr(_ key: String, from line: String) -> Double? {
        guard let range = line.range(of: "\(key)=") else { return nil }
        let rest = line[range.upperBound...]
        return Double(rest.prefix { $0.isNumber || $0 == "." })
    }

    private static func parseQuotedAttr(_ key: String, from line: String) -> String? {
        guard let range = line.range(of: "\(key)=\"") else { return nil }
        let rest = line[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }
}

// MARK: - Backup Custom Scheme Loader (used only if loopback server is unavailable)

final class FilteredHLSResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    private let queue = DispatchQueue(label: "com.lumen.hls-loader", qos: .userInitiated)
    private var playlistData: Data = Data()

    func updatePlaylist(_ m3u8: String) {
        queue.sync { self.playlistData = Data(m3u8.utf8) }
    }

    func clear() {
        queue.sync { self.playlistData = Data() }
    }

    func attach(to asset: AVURLAsset) {
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let url = loadingRequest.request.url, url.scheme == "lumen-hls" else { return false }
        let data = self.playlistData
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = "application/vnd.apple.mpegurl"
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = false
        }
        if let dataReq = loadingRequest.dataRequest {
            let offset = Int(dataReq.requestedOffset)
            if offset < data.count {
                let end = min(offset + dataReq.requestedLength, data.count)
                dataReq.respond(with: data.subdata(in: offset..<end))
            }
        }
        loadingRequest.finishLoading()
        return true
    }
}

// MARK: - SponsorBlock Segment

struct SponsorSegment {
    let id: String
    let start: Double
    let end: Double
}

// MARK: - Native Player Controller (Direct AVPlayerLayer + AVPictureInPictureControllerDelegate)

final class NativePlayerController: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published var isVisible = false
    @Published var isMinimized = false
    @Published var isLoading = false
    @Published var isBuffering = false
    @Published var isPlaying = false
    @Published var isPiPActive = false
    @Published var isFullscreen = false
    @Published var currentVideoId: String?
    @Published var currentTitle: String = ""
    @Published var currentAuthor: String = ""
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var selectedQuality: VideoQuality = .p720
    @Published var activeQualityBadge: String = "720p"
    @Published var availableQualities: [VideoQuality] = [.p360, .p480, .p720, .p1080, .auto]

    let player = AVPlayer()
    private(set) var pipController: AVPictureInPictureController?
    weak var playerLayerView: LumenPlayerLayerView?

    private let hlsLoader = FilteredHLSResourceLoader()
    private var currentResolvedStream: ResolvedYouTubeStream?
    private var usedDirectHLSFallback = false
    private var resolveTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var rateObserver: NSKeyValueObservation?
    private var statusObserver: NSKeyValueObservation?
    private var presentationSizeObserver: NSKeyValueObservation?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

    private var sponsorSegments: [SponsorSegment] = []
    private var skippedSponsorIDs: Set<String> = []
    private var sponsorBlockEnabled = true
    private var preferredRate: Float = 1.0
    private var autoPiPEnabled = true
    private var isTransitioning = false
    private var wasPlayingBeforeTransition = false
    private var pipRestoredToUI = false
    private var lastReportedHistorySecond: Double = -10
    private var currentArtwork: MPMediaItemArtwork?

    var onToast: ((String) -> Void)?
    var onWebPlayerVisibilityChange: ((Bool) -> Void)?
    var onPlaybackStateChanged: ((Bool) -> Void)?
    var onHistoryPing: ((String, Double, Double, Bool) -> Void)?
    var onPiPClosedPauseWebView: (() -> Void)?

    var isPiPSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    override init() {
        super.init()
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.automaticallyWaitsToMinimizeStalling = true
        player.preventsDisplaySleepDuringVideoPlayback = true
        setupObservers()
        setupRemoteCommands()
    }

    deinit {
        resolveTask?.cancel()
        artworkTask?.cancel()
        if let obs = timeObserver { player.removeTimeObserver(obs) }
        rateObserver?.invalidate()
        statusObserver?.invalidate()
        presentationSizeObserver?.invalidate()
        if let obs = interruptionObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = routeChangeObserver { NotificationCenter.default.removeObserver(obs) }
    }

    func attachPlayerLayerView(_ view: LumenPlayerLayerView) {
        if playerLayerView === view && pipController != nil {
            pipController?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
            return
        }
        playerLayerView = view
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect

        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if pipController?.playerLayer !== view.playerLayer {
            let pip = AVPictureInPictureController(playerLayer: view.playerLayer)
            pip?.delegate = self
            pip?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
            pip?.requiresLinearPlayback = false
            self.pipController = pip
        }
    }

    func startPictureInPicture() {
        guard let pip = pipController, pip.isPictureInPicturePossible else {
            onToast?("PiP no disponible todavía")
            return
        }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else {
            if isFullscreen { setFullscreen(false) }
            pipRestoredToUI = false
            pip.startPictureInPicture()
        }
    }

    private func setupObservers() {
        rateObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let playing = (p.timeControlStatus == .playing)
                let buffering = (p.timeControlStatus == .waitingToPlayAtSpecifiedRate)
                if self.isBuffering != buffering {
                    self.isBuffering = buffering
                }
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

            self.currentTime = max(0, sec)
            if let dur = self.player.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
                if abs(self.duration - dur) > 0.5 {
                    self.duration = dur
                }
            }

            // Sync real decoded resolution badge if presentationSize updated
            if let h = self.player.currentItem?.presentationSize.height, h > 60 {
                let realBadge = VideoQuality.badge(forDecodedHeight: Int(h.rounded()))
                if self.activeQualityBadge != realBadge {
                    self.activeQualityBadge = realBadge
                }
            }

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

            // Real-time YouTube watch history synchronization beacon every ~12s
            if let vid = self.currentVideoId, self.isPlaying {
                let validDur = self.duration > 0 ? self.duration : 0
                if (self.lastReportedHistorySecond < 0 && sec >= 1.5) || (sec - self.lastReportedHistorySecond >= 12.0) {
                    let isInitial = self.lastReportedHistorySecond < 0
                    self.lastReportedHistorySecond = sec
                    self.onHistoryPing?(vid, sec, validDur, isInitial)
                }
            }
        }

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
            self.seekBy(10)
            return .success
        }

        cmd.skipBackwardCommand.isEnabled = true
        cmd.skipBackwardCommand.preferredIntervals = [10]
        cmd.skipBackwardCommand.addTarget { [weak self] _ in
            guard let self = self, self.isVisible else { return .noActionableNowPlayingItem }
            self.seekBy(-10)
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
        if let art = currentArtwork {
            info[MPMediaItemPropertyArtwork] = art
        }
        let elapsed = CMTimeGetSeconds(player.currentTime())
        if elapsed.isFinite {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        }
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(preferredRate) : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func loadNowPlayingArtwork(from url: URL?) {
        artworkTask?.cancel()
        currentArtwork = nil
        guard let url = url else { return }
        artworkTask = Task { [weak self] in
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled, let img = UIImage(data: data) else { return }
                let artwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                await MainActor.run {
                    self?.currentArtwork = artwork
                    self?.updateNowPlayingPlaybackState()
                }
            } catch {}
        }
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
        pipController?.canStartPictureInPictureAutomaticallyFromInline = autoPiP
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
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil

        currentVideoId = videoId
        currentResolvedStream = nil
        usedDirectHLSFallback = false
        sponsorSegments = []
        skippedSponsorIDs = []
        lastReportedHistorySecond = -10
        currentTime = 0
        duration = 0
        sponsorBlockEnabled = sponsorBlock
        preferredRate = Float(playbackRate)
        autoPiPEnabled = autoPiP
        selectedQuality = preferredQuality
        activeQualityBadge = preferredQuality.shortBadge

        LocalHLSServer.shared.startIfNeeded()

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
                self.loadNowPlayingArtwork(from: resolved.thumbnailURL)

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

    func syncWebFallbackBadge(_ label: String) {
        guard !isVisible else { return }
        if activeQualityBadge != label {
            activeQualityBadge = label
        }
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
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil

        let headers = ["User-Agent": resolved.userAgent]
        let asset: AVURLAsset
        var resolvedBadge = quality.shortBadge

        if !forceDirectFallback, let hls = resolved.hlsMaster {
            let built = hls.buildFilteredPlaylist(for: quality)
            resolvedBadge = built.resolvedBadge
            if let loopbackURL = LocalHLSServer.shared.registerPlaylist(built.playlist) {
                asset = AVURLAsset(url: loopbackURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            } else {
                hlsLoader.updatePlaylist(built.playlist)
                let customURL = URL(string: "lumen-hls://master/\(resolved.videoId)/\(quality.rawValue).m3u8")!
                asset = AVURLAsset(url: customURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                hlsLoader.attach(to: asset)
            }
        } else if resolved.hlsMaster != nil {
            asset = AVURLAsset(url: resolved.fallbackURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        } else {
            let mp4 = resolved.bestMP4URL(for: quality)
            resolvedBadge = mp4.badge
            asset = AVURLAsset(url: mp4.url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }

        self.activeQualityBadge = resolvedBadge

        let item = AVPlayerItem(asset: asset)
        // Bounded 16s forward buffer for instant startup and minimal battery/RAM drain
        item.preferredForwardBufferDuration = 16.0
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

        statusObserver = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if observedItem.status == .failed && !self.usedDirectHLSFallback, let stream = self.currentResolvedStream {
                    self.usedDirectHLSFallback = true
                    self.loadPlayerItem(from: stream, quality: self.selectedQuality, seekTo: seekTo, shouldPlay: shouldPlay, forceDirectFallback: true)
                } else if observedItem.status == .readyToPlay {
                    if observedItem.duration.seconds.isFinite && observedItem.duration.seconds > 0 {
                        self.duration = observedItem.duration.seconds
                    }
                    self.updateNowPlayingPlaybackState()
                }
            }
        }

        presentationSizeObserver = item.observe(\.presentationSize, options: [.new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let h = Int(observedItem.presentationSize.height.rounded())
                guard h > 60 else { return }
                let realBadge = VideoQuality.badge(forDecodedHeight: h)
                if self.activeQualityBadge != realBadge {
                    self.activeQualityBadge = realBadge
                }
            }
        }

        player.replaceCurrentItem(with: item)
        if #available(iOS 16.0, *) {
            player.defaultRate = preferredRate
        }
        pipController?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled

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
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
            guard let self = self else { return }
            if self.wasPlayingBeforeTransition && self.isVisible && !self.isPiPActive && self.player.timeControlStatus != .playing {
                self.player.playImmediately(atRate: self.preferredRate)
            }
            self.isTransitioning = false
        }
    }

    func minimizeForBrowsing() {
        guard isVisible, !isMinimized else { return }
        if isFullscreen { setFullscreen(false) }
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

    func setFullscreen(_ enabled: Bool) {
        guard isFullscreen != enabled else { return }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            isFullscreen = enabled
        }
        if #available(iOS 16.0, *) {
            if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
                let prefs = UIWindowScene.GeometryPreferences.iOS(
                    interfaceOrientations: enabled ? .landscapeRight : .portrait
                )
                scene.requestGeometryUpdate(prefs) { _ in }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.playerLayerView?.setNeedsLayout()
            self?.playerLayerView?.layoutIfNeeded()
        }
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
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        currentTime = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        if player.timeControlStatus != .playing {
            player.playImmediately(atRate: preferredRate)
        }
    }

    func seekBy(_ delta: Double) {
        let now = CMTimeGetSeconds(player.currentTime())
        let base = now.isFinite ? now : currentTime
        seek(to: base + delta)
    }

    func pause() {
        isTransitioning = false
        wasPlayingBeforeTransition = false
        player.pause()
        updateNowPlayingPlaybackState()
    }

    func close() {
        if let vid = currentVideoId {
            let sec = CMTimeGetSeconds(player.currentTime())
            if sec.isFinite && sec > 1.0 {
                onHistoryPing?(vid, sec, duration, false)
            }
        }
        if isFullscreen { setFullscreen(false) }
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        resolveTask?.cancel()
        artworkTask?.cancel()
        statusObserver?.invalidate()
        statusObserver = nil
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil
        isTransitioning = false
        wasPlayingBeforeTransition = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        hlsLoader.clear()
        currentResolvedStream = nil
        currentArtwork = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        withAnimation(.easeOut(duration: 0.18)) {
            isVisible = false
            isMinimized = false
            isLoading = false
            isBuffering = false
            isPiPActive = false
            isFullscreen = false
            currentTime = 0
            duration = 0
        }
        currentVideoId = nil
        onWebPlayerVisibilityChange?(false)
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            self.pipRestoredToUI = false
            self.isPiPActive = true
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            self.isPiPActive = true
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        DispatchQueue.main.async {
            self.pipRestoredToUI = false
            self.isPiPActive = false
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        DispatchQueue.main.async {
            self.pipRestoredToUI = true
            self.guardTransitionPlayback()
            self.isVisible = true
            self.isMinimized = false
            self.isPiPActive = false
            self.onWebPlayerVisibilityChange?(true)

            // Wait one layout pass so SwiftUI positions the 16:9 container strictly below Safe Area
            // before iOS animates the PiP window back into place (zero top-header overlap!)
            DispatchQueue.main.async {
                self.playerLayerView?.superview?.layoutIfNeeded()
                self.playerLayerView?.layoutIfNeeded()
                completionHandler(true)
            }
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            let restored = self.pipRestoredToUI
            self.pipRestoredToUI = false
            self.isPiPActive = false

            if !restored {
                // User closed PiP by tapping the "X" button -> immediately pause native player AND WebView audio!
                self.pause()
                self.onPiPClosedPauseWebView?()
            } else {
                // Clean return to in-app container -> re-sync player layer bounds & preserve playback
                self.playerLayerView?.superview?.layoutIfNeeded()
                self.playerLayerView?.layoutIfNeeded()
                if self.wasPlayingBeforeTransition && self.isVisible && self.player.timeControlStatus != .playing {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                        guard let self = self else { return }
                        self.player.playImmediately(atRate: self.preferredRate)
                    }
                }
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

// MARK: - Clipped AVPlayerLayer Host View (Zero PiP Overflow)

final class LumenPlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        playerLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }
}

struct NativeAVPlayerView: UIViewRepresentable {
    @ObservedObject var controller: NativePlayerController
    var autoPiP: Bool

    func makeUIView(context: Context) -> LumenPlayerLayerView {
        let view = LumenPlayerLayerView(frame: .zero)
        controller.attachPlayerLayerView(view)
        return view
    }

    func updateUIView(_ uiView: LumenPlayerLayerView, context: Context) {
        controller.attachPlayerLayerView(uiView)
        controller.pipController?.canStartPictureInPictureAutomaticallyFromInline = autoPiP
        uiView.setNeedsLayout()
    }
}

// MARK: - Native AirPlay Route Picker Button

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView(frame: .zero)
        picker.tintColor = .white
        picker.activeTintColor = UIColor(red: 1.0, green: 0.37, blue: 0.23, alpha: 1.0)
        picker.prioritizesVideoDevices = true
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
