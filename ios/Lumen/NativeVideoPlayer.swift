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

// MARK: - Self-Healing Loopback HTTP Server (Survives PiP & App Backgrounding)

final class LocalHLSServer: @unchecked Sendable {
    static let shared = LocalHLSServer()

    private let queue = DispatchQueue(label: "com.lumen.local-hls-server", qos: .userInitiated)
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var isListeningReady = false
    private var playlists: [String: Data] = [:]
    private var order: [String] = []

    private init() {}

    var isReady: Bool {
        queue.sync { isListeningReady && port > 0 }
    }

    func startIfNeeded() {
        queue.async { [weak self] in
            self?.startLocked(forceRestart: false)
        }
    }

    func ensureReadyAsync() async -> Bool {
        if isReady { return true }
        queue.async { [weak self] in
            self?.startLocked(forceRestart: true)
        }
        for _ in 0..<12 {
            if isReady { return true }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        return isReady
    }

    private func startLocked(forceRestart: Bool) {
        if !forceRestart && listener != nil && isListeningReady && port > 0 {
            return
        }
        if let existing = listener {
            existing.stateUpdateHandler = nil
            existing.newConnectionHandler = nil
            existing.cancel()
            listener = nil
            port = 0
            isListeningReady = false
        }
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
            let newListener = try NWListener(using: params)
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    self.port = newListener.port?.rawValue ?? 0
                    self.isListeningReady = (self.port > 0)
                case .waiting:
                    self.isListeningReady = false
                case .failed, .cancelled:
                    self.isListeningReady = false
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
            self.isListeningReady = false
        }
    }

    func registerPlaylist(_ m3u8: String) -> URL? {
        queue.sync {
            guard isListeningReady && port > 0 else { return nil }
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            playlists[token] = Data(m3u8.utf8)
            order.append(token)
            while order.count > 48 {
                let evicted = order.removeFirst()
                playlists.removeValue(forKey: evicted)
            }
            return URL(string: "http://127.0.0.1:\(port)/hls/\(token).m3u8")
        }
    }

    func clear() {
        queue.async { [weak self] in
            self?.playlists.removeAll()
            self?.order.removeAll()
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.stateUpdateHandler = { state in
            if case .failed = state { connection.cancel() }
        }
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, err in
            guard let self = self, err == nil else {
                connection.cancel()
                return
            }
            let reqText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = reqText.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.first.map(String.init) ?? "GET"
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
                if method != "HEAD" { response.append(body) }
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

// MARK: - Adaptive fMP4 Formats & ISO BMFF `sidx` -> HLS v7 Synthesizer

struct ByteRangeSpec {
    let start: Int64
    let end: Int64
    var length: Int64 { max(0, end - start + 1) }
}

struct AdaptiveVideoFormat {
    let itag: Int
    let url: URL
    let width: Int
    let height: Int
    let fps: Double
    let bitrate: Int
    let codec: String
    let initRange: ByteRangeSpec
    let indexRange: ByteRangeSpec

    var isHardwareCodec: Bool {
        let c = codec.lowercased()
        return c.contains("avc1") || c.contains("hvc1") || c.contains("hev1")
    }
}

struct AdaptiveAudioFormat {
    let itag: Int
    let url: URL
    let bitrate: Int
    let codec: String
    let isDefaultTrack: Bool
    let initRange: ByteRangeSpec
    let indexRange: ByteRangeSpec
}

struct SidxSegment {
    let offset: Int64
    let size: Int64
    let duration: Double
}

actor AdaptiveSidxCache {
    static let shared = AdaptiveSidxCache()
    private var cache: [String: [SidxSegment]] = [:]

    func segments(forKey key: String) -> [SidxSegment]? { cache[key] }

    func store(_ segments: [SidxSegment], forKey key: String) {
        if cache.count > 48, let first = cache.keys.first {
            cache.removeValue(forKey: first)
        }
        cache[key] = segments
    }
}

enum AdaptiveHLSSynthesizer {
    static func parseSidx(data: Data, indexEnd: Int64) -> [SidxSegment]? {
        let bytes = [UInt8](data)
        let count = bytes.count
        var off = 0

        func readUInt16(_ i: Int) -> UInt16 {
            (UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1])
        }
        func readUInt32(_ i: Int) -> UInt32 {
            (UInt32(bytes[i]) << 24) | (UInt32(bytes[i + 1]) << 16) | (UInt32(bytes[i + 2]) << 8) | UInt32(bytes[i + 3])
        }
        func readUInt64(_ i: Int) -> UInt64 {
            (UInt64(readUInt32(i)) << 32) | UInt64(readUInt32(i + 4))
        }

        while off + 8 <= count {
            let boxSize = Int(readUInt32(off))
            if bytes[off + 4] == 0x73 && bytes[off + 5] == 0x69 && bytes[off + 6] == 0x64 && bytes[off + 7] == 0x78 {
                break
            }
            if boxSize < 8 { return nil }
            off += boxSize
        }

        guard off + 12 <= count else { return nil }
        let version = bytes[off + 8]
        var p = off + 12

        guard p + 8 <= count else { return nil }
        p += 4
        let timescale = readUInt32(p); p += 4
        guard timescale > 0 else { return nil }

        let firstOffset: Int64
        if version == 0 {
            guard p + 8 <= count else { return nil }
            p += 4
            firstOffset = Int64(readUInt32(p)); p += 4
        } else {
            guard p + 16 <= count else { return nil }
            p += 8
            firstOffset = Int64(readUInt64(p)); p += 8
        }

        guard p + 4 <= count else { return nil }
        p += 2
        let refCount = Int(readUInt16(p)); p += 2
        guard refCount > 0 else { return nil }

        var byteOffset = indexEnd + 1 + firstOffset
        var segments: [SidxSegment] = []
        segments.reserveCapacity(refCount)

        for _ in 0..<refCount {
            guard p + 12 <= count else { break }
            let refSize = Int64(readUInt32(p) & 0x7FFF_FFFF)
            let subDur = readUInt32(p + 4)
            p += 12
            if refSize > 0 && subDur > 0 {
                segments.append(SidxSegment(
                    offset: byteOffset,
                    size: refSize,
                    duration: Double(subDur) / Double(timescale)
                ))
                byteOffset += refSize
            }
        }
        return segments.isEmpty ? nil : segments
    }

    static func fetchSegments(
        url: URL,
        indexRange: ByteRangeSpec,
        cacheKey: String,
        userAgent: String,
        session: URLSession
    ) async -> [SidxSegment]? {
        if let cached = await AdaptiveSidxCache.shared.segments(forKey: cacheKey) {
            return cached
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5.5
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("bytes=\(indexRange.start)-\(indexRange.end)", forHTTPHeaderField: "Range")
        do {
            let (data, resp) = try await session.data(for: req)
            guard !Task.isCancelled,
                  let http = resp as? HTTPURLResponse, (http.statusCode == 206 || http.statusCode == 200),
                  let segs = parseSidx(data: data, indexEnd: indexRange.end) else { return nil }
            await AdaptiveSidxCache.shared.store(segs, forKey: cacheKey)
            return segs
        } catch {
            return nil
        }
    }

    static func buildMediaPlaylist(url: URL, initRange: ByteRangeSpec, segments: [SidxSegment]) -> String {
        let maxDur = max(1, Int(ceil(segments.map(\.duration).max() ?? 6.0)))
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-TARGETDURATION:\(maxDur)",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-MAP:URI=\"\(url.absoluteString)\",BYTERANGE=\"\(initRange.length)@\(initRange.start)\""
        ]
        lines.reserveCapacity(segments.count * 3 + 10)
        let uri = url.absoluteString
        for seg in segments {
            lines.append(String(format: "#EXTINF:%.6f,", seg.duration))
            lines.append("#EXT-X-BYTERANGE:\(seg.size)@\(seg.offset)")
            lines.append(uri)
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    static func synthesizeLoopbackMasterURL(
        videoId: String,
        video: AdaptiveVideoFormat,
        audio: AdaptiveAudioFormat,
        userAgent: String,
        session: URLSession
    ) async -> URL? {
        guard await LocalHLSServer.shared.ensureReadyAsync() else { return nil }
        async let vSegsTask = fetchSegments(
            url: video.url, indexRange: video.indexRange,
            cacheKey: "\(videoId)_v_\(video.itag)", userAgent: userAgent, session: session
        )
        async let aSegsTask = fetchSegments(
            url: audio.url, indexRange: audio.indexRange,
            cacheKey: "\(videoId)_a_\(audio.itag)", userAgent: userAgent, session: session
        )

        guard let vSegs = await vSegsTask, let aSegs = await aSegsTask, !Task.isCancelled else { return nil }

        let videoM3U8 = buildMediaPlaylist(url: video.url, initRange: video.initRange, segments: vSegs)
        let audioM3U8 = buildMediaPlaylist(url: audio.url, initRange: audio.initRange, segments: aSegs)

        guard let videoURL = LocalHLSServer.shared.registerPlaylist(videoM3U8),
              let audioURL = LocalHLSServer.shared.registerPlaylist(audioM3U8) else { return nil }

        let totalBW = max(video.bitrate + audio.bitrate, 500_000)
        let codecs = "\(video.codec),\(audio.codec)"
        let masterM3U8 = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"lumen-aud\",NAME=\"Original\",DEFAULT=YES,AUTOSELECT=YES,URI=\"\(audioURL.absoluteString)\"",
            "#EXT-X-STREAM-INF:BANDWIDTH=\(totalBW),RESOLUTION=\(video.width)x\(video.height),FRAME-RATE=\(String(format: "%.3f", video.fps)),CODECS=\"\(codecs)\",AUDIO=\"lumen-aud\"",
            videoURL.absoluteString,
            ""
        ].joined(separator: "\n")

        return LocalHLSServer.shared.registerPlaylist(masterM3U8)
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
            let autoPool = pool.filter { $0.height >= 360 && $0.height <= 1080 }
            let basePool = autoPool.isEmpty ? pool : autoPool
            let preferredStart = Self.selectBestVariant(from: basePool, targetHeight: 720)
            var ordered: [HLSVariant] = []
            if let first = preferredStart { ordered.append(first) }
            for v in basePool.sorted(by: { $0.bandwidth > $1.bandwidth }) {
                if v.urlString != preferredStart?.urlString { ordered.append(v) }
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
        if list.isEmpty { list = [.p360, .p480, .p720, .p1080] }
        list.append(.auto)
        return list
    }

    private static func selectBestVariant(from pool: [HLSVariant], targetHeight: Int) -> HLSVariant? {
        guard !pool.isEmpty else { return nil }
        let exact = pool.filter { abs($0.height - targetHeight) <= 44 }
        if !exact.isEmpty { return pickTopQuality(from: exact) }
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
            if a.frameRate != b.frameRate { return a.frameRate < b.frameRate }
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
    let fallbackURL: URL?
    let hlsMaster: ParsedHLSMaster?
    let adaptiveVideos: [AdaptiveVideoFormat]
    let adaptiveAudio: AdaptiveAudioFormat?
    let mp4Options: [MP4FormatOption]
    let userAgent: String
    let title: String
    let author: String
    let thumbnailURL: URL?

    var hasHDSource: Bool {
        if hlsMaster != nil { return true }
        return !adaptiveVideos.isEmpty && adaptiveAudio != nil
    }

    var availableQualities: [VideoQuality] {
        if let hls = hlsMaster { return hls.availableQualities }
        if !adaptiveVideos.isEmpty && adaptiveAudio != nil {
            let heights = Set(adaptiveVideos.map(\.height))
            var list: [VideoQuality] = []
            for q in [VideoQuality.p360, .p480, .p720, .p1080] {
                if let th = q.targetHeight, heights.contains(where: { abs($0 - th) <= 44 }) {
                    list.append(q)
                }
            }
            if list.isEmpty { list = [.p360, .p480, .p720, .p1080] }
            list.append(.auto)
            return list
        }
        return [.p360, .p480, .p720, .p1080, .auto]
    }

    func bestAdaptiveVideo(for quality: VideoQuality) -> AdaptiveVideoFormat? {
        guard !adaptiveVideos.isEmpty else { return nil }
        let hw = adaptiveVideos.filter(\.isHardwareCodec)
        let pool = hw.isEmpty ? adaptiveVideos : hw
        let target = quality.targetHeight ?? 720

        let exact = pool.filter { abs($0.height - target) <= 44 }
        if !exact.isEmpty {
            return exact.max { a, b in
                if a.fps != b.fps { return a.fps < b.fps }
                return a.bitrate < b.bitrate
            }
        }
        let below = pool.filter { $0.height < target }
        if !below.isEmpty {
            let maxH = below.map(\.height).max() ?? 0
            return below.filter { $0.height == maxH }.max { $0.bitrate < $1.bitrate }
        }
        let minAbove = pool.map(\.height).min() ?? 0
        return pool.filter { $0.height == minAbove }.max { $0.bitrate < $1.bitrate }
    }

    func bestMP4URL(for quality: VideoQuality) -> (url: URL, badge: String)? {
        let target = quality.targetHeight ?? 720
        let hw = mp4Options.filter(\.isHardwareCodec)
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
        if let fb = fallbackURL { return (fb, quality.shortBadge) }
        return nil
    }
}

// MARK: - Fast Native Stream Extractor

enum YouTubeNativeExtractor {
    private static let apiKey = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"

    static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 6.5
        cfg.timeoutIntervalForResource = 12
        cfg.httpMaximumConnectionsPerHost = 8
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
        name: "IOS", version: "21.02.3", clientHeaderId: "5",
        userAgent: "com.google.ios.youtube/21.02.3 (iPhone17,2; U; CPU iOS 18_4 like Mac OS X)",
        payload: [
            "clientName": "IOS", "clientVersion": "21.02.3",
            "deviceMake": "Apple", "deviceModel": "iPhone17,2",
            "osName": "iOS", "osVersion": "18.4.0.22E240", "hl": "es", "gl": "ES"
        ],
        expectsHLS: true
    )

    private static let iosLegacy = ClientProfile(
        name: "IOS", version: "20.11.6", clientHeaderId: "5",
        userAgent: "com.google.ios.youtube/20.11.6 (iPhone10,4; U; CPU iOS 16_7_7 like Mac OS X)",
        payload: [
            "clientName": "IOS", "clientVersion": "20.11.6",
            "deviceMake": "Apple", "deviceModel": "iPhone10,4",
            "osName": "iOS", "osVersion": "16.7.7.20H330", "hl": "es", "gl": "ES"
        ],
        expectsHLS: true
    )

    private static let androidFallback = ClientProfile(
        name: "ANDROID", version: "21.03.36", clientHeaderId: "3",
        userAgent: "com.google.android.youtube/21.03.36 (Linux; U; Android 16) gzip",
        payload: [
            "clientName": "ANDROID", "clientVersion": "21.03.36",
            "androidSdkVersion": 36, "hl": "es", "gl": "ES"
        ],
        expectsHLS: false
    )

    static func prewarm() {
        guard let url = URL(string: "https://www.youtube.com/generate_204") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 4
        session.dataTask(with: req) { _, _, _ in }.resume()
    }

    static func resolveStream(videoId: String) async -> ResolvedYouTubeStream? {
        if let primary = await fetchClient(videoId: videoId, profile: iosModern), primary.hasHDSource {
            return primary
        }
        if let secondary = await fetchClient(videoId: videoId, profile: iosLegacy), secondary.hasHDSource {
            return secondary
        }
        return await fetchClient(videoId: videoId, profile: androidFallback)
    }

    private static func fetchClient(videoId: String, profile: ClientProfile) async -> ResolvedYouTubeStream? {
        guard let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/player?key=\(apiKey)&prettyPrint=false") else { return nil }
        let body: [String: Any] = [
            "videoId": videoId,
            "context": ["client": profile.payload],
            "contentCheckOk": true, "racyCheckOk": true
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

            var adaptiveVideos: [AdaptiveVideoFormat] = []
            var adaptiveAudios: [AdaptiveAudioFormat] = []
            if let adapts = streaming["adaptiveFormats"] as? [[String: Any]] {
                for fmt in adapts {
                    guard let urlStr = fmt["url"] as? String, let url = URL(string: urlStr),
                          let mime = fmt["mimeType"] as? String,
                          let initDict = fmt["initRange"] as? [String: Any],
                          let idxDict = fmt["indexRange"] as? [String: Any],
                          let initStart = parseInt64(initDict["start"]),
                          let initEnd = parseInt64(initDict["end"]),
                          let idxStart = parseInt64(idxDict["start"]),
                          let idxEnd = parseInt64(idxDict["end"]) else { continue }

                    let itag = fmt["itag"] as? Int ?? 0
                    let bitrate = fmt["bitrate"] as? Int ?? 0
                    let codec = extractCodec(from: mime)
                    let initRange = ByteRangeSpec(start: initStart, end: initEnd)
                    let indexRange = ByteRangeSpec(start: idxStart, end: idxEnd)

                    if mime.hasPrefix("video/mp4") {
                        let w = fmt["width"] as? Int ?? 0
                        let h = fmt["height"] as? Int ?? 0
                        let fps = Double(fmt["fps"] as? Int ?? 30)
                        if w > 0 && h >= 240 && (codec.lowercased().contains("avc1") || codec.lowercased().contains("hvc1") || codec.lowercased().contains("hev1")) {
                            adaptiveVideos.append(AdaptiveVideoFormat(
                                itag: itag, url: url, width: w, height: h, fps: fps,
                                bitrate: bitrate, codec: codec, initRange: initRange, indexRange: indexRange
                            ))
                        }
                    } else if mime.hasPrefix("audio/mp4") && codec.lowercased().contains("mp4a") {
                        let audioTrack = fmt["audioTrack"] as? [String: Any]
                        let isDef = (audioTrack?["audioIsDefault"] as? Bool) ?? (audioTrack == nil)
                        adaptiveAudios.append(AdaptiveAudioFormat(
                            itag: itag, url: url, bitrate: bitrate, codec: codec,
                            isDefaultTrack: isDef, initRange: initRange, indexRange: indexRange
                        ))
                    }
                }
            }

            let bestAudio = adaptiveAudios.max { a, b in
                if a.isDefaultTrack != b.isDefaultTrack { return !a.isDefaultTrack && b.isDefaultTrack }
                return a.bitrate < b.bitrate
            }

            var parsedMaster: ParsedHLSMaster?
            var hlsURL: URL?
            if profile.expectsHLS, let hlsStr = streaming["hlsManifestUrl"] as? String, let url = URL(string: hlsStr) {
                hlsURL = url
                parsedMaster = await fetchAndParseHLSMaster(url: url, userAgent: profile.userAgent)
            }

            if parsedMaster != nil || (!adaptiveVideos.isEmpty && bestAudio != nil) || !mp4Options.isEmpty {
                return ResolvedYouTubeStream(
                    videoId: videoId,
                    fallbackURL: hlsURL ?? mp4Options.max(by: { $0.height < $1.height })?.url,
                    hlsMaster: parsedMaster,
                    adaptiveVideos: adaptiveVideos,
                    adaptiveAudio: bestAudio,
                    mp4Options: mp4Options,
                    userAgent: profile.userAgent,
                    title: title, author: author, thumbnailURL: thumbURL
                )
            }
            return nil
        } catch { return nil }
    }

    private static func parseInt64(_ val: Any?) -> Int64? {
        if let s = val as? String { return Int64(s) }
        if let n = val as? Int64 { return n }
        if let n = val as? Int { return Int64(n) }
        return nil
    }

    private static func extractCodec(from mime: String) -> String {
        guard let r = mime.range(of: "codecs=\"") else { return "" }
        let rest = mime[r.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return "" }
        return String(rest[..<end])
    }

    private static func fetchAndParseHLSMaster(url: URL, userAgent: String) async -> ParsedHLSMaster? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let text = String(data: data, encoding: .utf8) else { return nil }

            let rawLines = text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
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
                                streamInfLine: line, urlString: resolvedURI, width: w, height: h,
                                bandwidth: bw, frameRate: fps, codecs: codecs, audioGroup: audio
                            ))
                        }
                        i += 1
                    }
                }
                i += 1
            }
            guard !variants.isEmpty else { return nil }
            return ParsedHLSMaster(baseURL: url, mediaLines: mediaLines, variants: variants)
        } catch { return nil }
    }

    private static func resolveMediaLineURI(_ line: String, relativeTo baseURL: URL) -> String {
        guard let startRange = line.range(of: "URI=\"") else { return line }
        let after = line[startRange.upperBound...]
        guard let endIdx = after.firstIndex(of: "\"") else { return line }
        let rawURI = String(after[..<endIdx])
        if rawURI.hasPrefix("http://") || rawURI.hasPrefix("https://") { return line }
        guard let resolved = URL(string: rawURI, relativeTo: baseURL)?.absoluteString else { return line }
        return line.replacingCharacters(in: startRange.upperBound..<endIdx, with: resolved)
    }

    private static func parseResolution(from line: String) -> (Int, Int) {
        guard let range = line.range(of: "RESOLUTION=") else { return (0, 0) }
        let parts = line[range.upperBound...].prefix { $0 != "," && $0 != " " }.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return (0, 0) }
        return (w, h)
    }

    private static func parseIntAttr(_ key: String, from line: String) -> Int? {
        guard let range = line.range(of: "\(key)=") else { return nil }
        return Int(line[range.upperBound...].prefix { $0.isNumber })
    }

    private static func parseDoubleAttr(_ key: String, from line: String) -> Double? {
        guard let range = line.range(of: "\(key)=") else { return nil }
        return Double(line[range.upperBound...].prefix { $0.isNumber || $0 == "." })
    }

    private static func parseQuotedAttr(_ key: String, from line: String) -> String? {
        guard let range = line.range(of: "\(key)=\"") else { return nil }
        let rest = line[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }
}

// MARK: - Backup Custom Scheme Loader

final class FilteredHLSResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    private let queue = DispatchQueue(label: "com.lumen.hls-loader", qos: .userInitiated)
    private var playlistData: Data = Data()

    func updatePlaylist(_ m3u8: String) { queue.sync { self.playlistData = Data(m3u8.utf8) } }
    func clear() { queue.sync { self.playlistData = Data() } }
    func attach(to asset: AVURLAsset) { asset.resourceLoader.setDelegate(self, queue: queue) }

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

// MARK: - Serialized Player State Coordinator (250ms Debounce + Generation Tokens + 3s Stall Watchdog)

final class PlayerStateCoordinator {
    private(set) var generation: UInt64 = 0
    private var qualityDebounceWork: DispatchWorkItem?
    private var transitionDebounceWork: DispatchWorkItem?
    private var watchdogWork: DispatchWorkItem?
    private(set) var stallRecoveryAttempts: Int = 0

    @discardableResult
    func nextGeneration() -> UInt64 {
        generation &+= 1
        stallRecoveryAttempts = 0
        cancelWatchdog()
        return generation
    }

    func isCurrent(_ token: UInt64) -> Bool {
        token == generation
    }

    /// Cancels any pending seeks, asset loading, and KVO tasks cleanly on the single reused AVPlayer.
    func cancelInFlightMedia(on player: AVPlayer) {
        if let currentItem = player.currentItem {
            currentItem.cancelPendingSeeks()
            (currentItem.asset as? AVURLAsset)?.cancelLoading()
        }
    }

    /// Debounces rapid quality switches (e.g. 360p -> 1080p -> 480p) by 250ms so intermediate streams never saturate network.
    func scheduleQualityChange(delayMs: Int = 250, _ action: @escaping () -> Void) {
        qualityDebounceWork?.cancel()
        let work = DispatchWorkItem(block: action)
        qualityDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
    }

    /// Coalesces rapid presentation transitions (Fullscreen <-> PiP <-> Inline) by 250ms.
    func schedulePresentationGuard(delayMs: Int = 250, _ action: @escaping () -> Void) {
        transitionDebounceWork?.cancel()
        let work = DispatchWorkItem(block: action)
        transitionDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
    }

    /// Starts a 3-second stall watchdog when AVPlayer enters `.waitingToPlayAtSpecifiedRate`.
    func armStallWatchdog(seconds: Double = 3.0, _ onStall: @escaping (_ attempt: Int) -> Void) {
        watchdogWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.stallRecoveryAttempts += 1
            onStall(self.stallRecoveryAttempts)
        }
        watchdogWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func cancelWatchdog() {
        watchdogWork?.cancel()
        watchdogWork = nil
    }

    func resetStallCounter() {
        stallRecoveryAttempts = 0
        cancelWatchdog()
    }

    func cancelAll() {
        qualityDebounceWork?.cancel()
        qualityDebounceWork = nil
        transitionDebounceWork?.cancel()
        transitionDebounceWork = nil
        cancelWatchdog()
    }
}

// MARK: - Native Player Controller (Serialized Lifecycle, Zero-Freeze PiP/Fullscreen, Exact Seek)

final class NativePlayerController: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published var isVisible = false
    @Published var isMinimized = false
    @Published var isLoading = false
    @Published var isBuffering = false
    @Published var isPlaying = false
    @Published var isPiPActive = false
    @Published var isCompactPiPAnchor = false
    @Published var isFullscreen = false
    @Published var isAspectFill = false
    @Published var currentVideoId: String?
    @Published var currentTitle: String = ""
    @Published var currentAuthor: String = ""
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var selectedQuality: VideoQuality = .p720
    @Published var activeQualityBadge: String = "720p"
    @Published var actualVideoSize: CGSize = .zero
    @Published var availableQualities: [VideoQuality] = [.p360, .p480, .p720, .p1080, .auto]

    let player = AVPlayer()
    private let coordinator = PlayerStateCoordinator()
    private(set) var pipController: AVPictureInPictureController?
    weak var playerLayerView: LumenPlayerLayerView?

    private let hlsLoader = FilteredHLSResourceLoader()
    private var currentResolvedStream: ResolvedYouTubeStream?
    private var loadedQuality: VideoQuality?
    private var usedDirectHLSFallback = false
    private var resolveTask: Task<Void, Never>?
    private var loadItemTask: Task<Void, Never>?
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
    private var isPausedByUser = false
    private var wasPlayingBeforeTransition = false
    private var pipRestoredToUI = false
    private var lastValidTimeSeconds: Double = 0
    private var stallReferenceTimeSeconds: Double = 0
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
        coordinator.cancelAll()
        resolveTask?.cancel()
        loadItemTask?.cancel()
        artworkTask?.cancel()
        if let obs = timeObserver { player.removeTimeObserver(obs) }
        rateObserver?.invalidate()
        statusObserver?.invalidate()
        presentationSizeObserver?.invalidate()
        if let obs = interruptionObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = routeChangeObserver { NotificationCenter.default.removeObserver(obs) }
    }

    func attachPlayerLayerView(_ view: LumenPlayerLayerView) {
        view.playerLayer.videoGravity = (isFullscreen && isAspectFill) ? .resizeAspectFill : .resizeAspect
        if playerLayerView === view && pipController != nil {
            pipController?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
            return
        }
        playerLayerView = view
        view.playerLayer.player = player

        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if pipController?.playerLayer !== view.playerLayer {
            let pip = AVPictureInPictureController(playerLayer: view.playerLayer)
            pip?.delegate = self
            pip?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
            pip?.requiresLinearPlayback = false
            self.pipController = pip
        }
    }

    /// Compact PiP entry: shrinks source layer to 160x90 BEFORE startPictureInPicture()
    /// without touching or recreating the active AVPlayerItem.
    func startPictureInPicture() {
        guard let pip = pipController, pip.isPictureInPicturePossible else {
            onToast?("PiP no disponible todavía")
            return
        }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
            return
        }
        wasPlayingBeforeTransition = !isPausedByUser && (player.timeControlStatus == .playing || player.rate > 0)
        if isFullscreen {
            // Exit fullscreen orientation cleanly WITHOUT reloading AVPlayerItem
            isAspectFill = false
            isFullscreen = false
            LumenAppDelegate.applyOrientation(.portrait)
        }
        pipRestoredToUI = false
        isCompactPiPAnchor = true
        if let layerView = playerLayerView {
            layerView.playerLayer.videoGravity = .resizeAspect
            layerView.frame.size = CGSize(width: 160, height: 90)
            layerView.bounds = CGRect(x: 0, y: 0, width: 160, height: 90)
            layerView.playerLayer.frame = layerView.bounds
            layerView.layoutIfNeeded()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.pipController?.startPictureInPicture()
        }
    }

    private func setupObservers() {
        rateObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let status = p.timeControlStatus
                let playing = (status == .playing)
                let waiting = (status == .waitingToPlayAtSpecifiedRate)

                if self.isBuffering != waiting { self.isBuffering = waiting }
                if self.isPlaying != playing {
                    self.isPlaying = playing
                    self.onPlaybackStateChanged?(playing)
                    self.updateNowPlayingPlaybackState()
                }

                if playing {
                    self.coordinator.resetStallCounter()
                } else if waiting && self.isVisible && !self.isLoading && !self.isPausedByUser {
                    self.armStallRecoveryWatchdog()
                } else if status == .paused {
                    self.coordinator.cancelWatchdog()
                }
            }
        }

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self else { return }
            let sec = CMTimeGetSeconds(time)
            guard sec.isFinite && sec >= 0 else { return }

            self.currentTime = sec
            if sec > 0.2 {
                self.lastValidTimeSeconds = sec
            }
            if let dur = self.player.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
                if abs(self.duration - dur) > 0.5 { self.duration = dur }
            }

            if self.isPlaying && abs(sec - self.stallReferenceTimeSeconds) >= 0.35 {
                self.coordinator.resetStallCounter()
            }

            self.syncRealResolutionBadge(from: self.player.currentItem)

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
                if opts.contains(.shouldResume) && self.isVisible && !self.isPausedByUser {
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
            if reason == .oldDeviceUnavailable { self.pause() }
        }
    }

    /// 3-second automatic stall recovery watchdog:
    /// Attempt 1: soft exact seek + playImmediately on active item.
    /// Attempt 2: clean stream reconnection on the exact saved CMTime.
    private func armStallRecoveryWatchdog() {
        let token = coordinator.generation
        stallReferenceTimeSeconds = max(currentTime, lastValidTimeSeconds)
        coordinator.armStallWatchdog(seconds: 3.0) { [weak self] attempt in
            guard let self = self,
                  self.coordinator.isCurrent(token),
                  self.isVisible,
                  !self.isLoading,
                  !self.isPausedByUser,
                  self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }

            let nowSec = CMTimeGetSeconds(self.player.currentTime())
            let liveSec = (nowSec.isFinite && nowSec > 0) ? nowSec : self.lastValidTimeSeconds
            // If playback actually advanced during the 3s window, no recovery needed
            if abs(liveSec - self.stallReferenceTimeSeconds) >= 0.35 {
                self.coordinator.resetStallCounter()
                return
            }

            let targetTime = CMTime(seconds: max(0, liveSec), preferredTimescale: 600)
            if attempt == 1, let item = self.player.currentItem, item.status == .readyToPlay {
                item.cancelPendingSeeks()
                AudioSessionManager.shared.ensureActive()
                self.player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    guard let self = self, self.coordinator.isCurrent(token), !self.isPausedByUser else { return }
                    self.player.playImmediately(atRate: self.preferredRate)
                }
                self.armStallRecoveryWatchdog()
            } else if attempt <= 2, let stream = self.currentResolvedStream {
                // Full clean stream reconnection at exact saved second
                self.loadPlayerItemAsync(
                    from: stream,
                    quality: self.selectedQuality,
                    seekTo: targetTime,
                    shouldPlay: true,
                    showQualityToast: false,
                    forceDirectFallback: (attempt > 2)
                )
            }
        }
    }

    private func syncRealResolutionBadge(from item: AVPlayerItem?) {
        guard let item = item else { return }
        let size = item.presentationSize
        if size.height > 60 {
            if actualVideoSize != size { actualVideoSize = size }
            let realBadge = VideoQuality.badge(forDecodedHeight: Int(size.height.rounded()))
            if activeQualityBadge != realBadge { activeQualityBadge = realBadge }
            return
        }
        if let videoTrack = item.tracks.compactMap({ $0.assetTrack }).first(where: { $0.mediaType == .video }) {
            Task { [weak self] in
                if let trackSize = try? await videoTrack.load(.naturalSize), trackSize.height > 60 {
                    await MainActor.run { [weak self] in
                        guard let self = self else { return }
                        if self.actualVideoSize != trackSize { self.actualVideoSize = trackSize }
                        let realBadge = VideoQuality.badge(forDecodedHeight: Int(trackSize.height.rounded()))
                        if self.activeQualityBadge != realBadge { self.activeQualityBadge = realBadge }
                    }
                }
            }
        }
    }

    private func setupRemoteCommands() {
        let cmd = MPRemoteCommandCenter.shared()
        cmd.playCommand.isEnabled = true
        cmd.playCommand.addTarget { [weak self] _ in
            guard let self = self, self.isVisible else { return .noActionableNowPlayingItem }
            self.isPausedByUser = false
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
        if let art = currentArtwork { info[MPMediaItemPropertyArtwork] = art }
        let elapsed = CMTimeGetSeconds(player.currentTime())
        if elapsed.isFinite { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed }
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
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
                await MainActor.run { [weak self] in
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
        if self.selectedQuality != preferredQuality { self.selectedQuality = preferredQuality }
        if #available(iOS 16.0, *) { player.defaultRate = Float(playbackRate) }
        if player.timeControlStatus == .playing { player.rate = Float(playbackRate) }
        pipController?.canStartPictureInPictureAutomaticallyFromInline = autoPiP
    }

    func openVideo(
        videoId: String,
        autoPiP: Bool,
        sponsorBlock: Bool,
        playbackRate: Double,
        preferredQuality: VideoQuality
    ) {
        // Same video already active -> simply expand without touching AVPlayerItem!
        if currentVideoId == videoId && isVisible {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) { isMinimized = false }
            onWebPlayerVisibilityChange?(true)
            return
        }

        coordinator.cancelAll()
        let token = coordinator.nextGeneration()
        coordinator.cancelInFlightMedia(on: player)
        resolveTask?.cancel()
        loadItemTask?.cancel()
        statusObserver?.invalidate()
        statusObserver = nil
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil

        currentVideoId = videoId
        currentResolvedStream = nil
        loadedQuality = nil
        usedDirectHLSFallback = false
        sponsorSegments = []
        skippedSponsorIDs = []
        lastReportedHistorySecond = -10
        currentTime = 0
        lastValidTimeSeconds = 0
        duration = 0
        actualVideoSize = .zero
        isPausedByUser = false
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

            await MainActor.run { [weak self] in
                guard let self = self, self.coordinator.isCurrent(token) else { return }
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
                self.loadNowPlayingArtwork(from: resolved.thumbnailURL)
                self.loadPlayerItemAsync(
                    from: resolved,
                    quality: self.selectedQuality,
                    seekTo: nil,
                    shouldPlay: true,
                    showQualityToast: false
                )
            }
        }
    }

    /// Serialized + 250ms debounced quality switch:
    /// Rapid 360p -> 1080p -> 480p taps cancel intermediate work before touching network/AVPlayer.
    func selectQuality(_ quality: VideoQuality) {
        selectedQuality = quality
        guard let stream = currentResolvedStream, isVisible else {
            activeQualityBadge = quality.shortBadge
            return
        }
        // Skip redundant reload if the exact same quality is already loaded and healthy
        if loadedQuality == quality && player.currentItem?.status == .readyToPlay {
            onToast?("Calidad: \(activeQualityBadge)")
            return
        }

        // Preserve accurate playback position BEFORE cancelling any in-flight item
        let liveSec = CMTimeGetSeconds(player.currentTime())
        if liveSec.isFinite && liveSec > 0.2 {
            lastValidTimeSeconds = liveSec
        }
        let targetResumeSec = lastValidTimeSeconds
        let shouldPlay = !isPausedByUser

        coordinator.scheduleQualityChange(delayMs: 250) { [weak self] in
            guard let self = self, self.isVisible, self.currentResolvedStream?.videoId == stream.videoId else { return }
            self.usedDirectHLSFallback = false
            let resumeCMTime: CMTime? = targetResumeSec > 0.3
                ? CMTime(seconds: targetResumeSec, preferredTimescale: 600)
                : nil
            self.loadPlayerItemAsync(
                from: stream,
                quality: quality,
                seekTo: resumeCMTime,
                shouldPlay: shouldPlay,
                showQualityToast: true
            )
        }
    }

    func syncWebFallbackBadge(_ label: String) {
        guard !isVisible else { return }
        if activeQualityBadge != label { activeQualityBadge = label }
    }

    private func loadPlayerItemAsync(
        from resolved: ResolvedYouTubeStream,
        quality: VideoQuality,
        seekTo: CMTime?,
        shouldPlay: Bool,
        showQualityToast: Bool,
        forceDirectFallback: Bool = false
    ) {
        loadItemTask?.cancel()
        let token = coordinator.nextGeneration()
        coordinator.cancelInFlightMedia(on: player)
        statusObserver?.invalidate()
        statusObserver = nil
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil

        loadItemTask = Task { [weak self] in
            guard let self = self else { return }
            let headers = ["User-Agent": resolved.userAgent]
            var asset: AVURLAsset?
            var resolvedBadge = quality.shortBadge

            // Ensure loopback HTTP server is healthy (especially after PiP/background!)
            let serverOK = await LocalHLSServer.shared.ensureReadyAsync()

            // Path 1: Native iOS HLS Master
            if !forceDirectFallback, let hls = resolved.hlsMaster {
                let built = hls.buildFilteredPlaylist(for: quality)
                resolvedBadge = built.resolvedBadge
                if serverOK, let loopbackURL = LocalHLSServer.shared.registerPlaylist(built.playlist) {
                    asset = AVURLAsset(url: loopbackURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                } else {
                    hlsLoader.updatePlaylist(built.playlist)
                    let customURL = URL(string: "lumen-hls://master/\(resolved.videoId)/\(quality.rawValue).m3u8")!
                    let customAsset = AVURLAsset(url: customURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                    hlsLoader.attach(to: customAsset)
                    asset = customAsset
                }
            }

            // Path 2: Adaptive fMP4 HD (1080p / 720p / 480p / 360p H.264/HEVC + AAC) synthesized to HLS v7
            if asset == nil && !forceDirectFallback,
               let adaptiveVid = resolved.bestAdaptiveVideo(for: quality),
               let adaptiveAud = resolved.adaptiveAudio {
                if let masterURL = await AdaptiveHLSSynthesizer.synthesizeLoopbackMasterURL(
                    videoId: resolved.videoId,
                    video: adaptiveVid,
                    audio: adaptiveAud,
                    userAgent: resolved.userAgent,
                    session: YouTubeNativeExtractor.session
                ) {
                    resolvedBadge = "\(adaptiveVid.height)p"
                    asset = AVURLAsset(url: masterURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                }
            }

            // Path 3: Direct fallback
            if asset == nil {
                if let mp4 = resolved.bestMP4URL(for: quality) {
                    resolvedBadge = mp4.badge
                    asset = AVURLAsset(url: mp4.url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                } else if let fb = resolved.fallbackURL {
                    asset = AVURLAsset(url: fb, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                }
            }

            guard !Task.isCancelled, let finalAsset = asset else { return }
            let finalBadge = resolvedBadge

            await MainActor.run { [weak self] in
                guard let self = self, self.coordinator.isCurrent(token) else {
                    finalAsset.cancelLoading()
                    return
                }
                self.isLoading = false
                self.loadedQuality = quality
                self.installAsset(
                    finalAsset,
                    token: token,
                    resolved: resolved,
                    quality: quality,
                    resolvedBadge: finalBadge,
                    seekTo: seekTo,
                    shouldPlay: shouldPlay
                )
                if showQualityToast {
                    self.onToast?("Calidad: \(finalBadge)")
                }
            }
        }
    }

    private func installAsset(
        _ asset: AVURLAsset,
        token: UInt64,
        resolved: ResolvedYouTubeStream,
        quality: VideoQuality,
        resolvedBadge: String,
        seekTo: CMTime?,
        shouldPlay: Bool
    ) {
        statusObserver?.invalidate()
        statusObserver = nil
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil

        self.activeQualityBadge = resolvedBadge

        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 16.0
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        if quality != .auto { item.preferredMaximumResolution = quality.maxResolution }

        let titleMeta = AVMutableMetadataItem()
        titleMeta.identifier = .commonIdentifierTitle
        titleMeta.value = resolved.title as NSString
        let artistMeta = AVMutableMetadataItem()
        artistMeta.identifier = .commonIdentifierArtist
        artistMeta.value = resolved.author as NSString
        item.externalMetadata = [titleMeta, artistMeta]

        // Wait for `.readyToPlay` BEFORE issuing exact-tolerance seek to prevent HLS fMP4 seek deadlocks!
        statusObserver = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self = self, self.coordinator.isCurrent(token) else { return }
                if observedItem.status == .failed && !self.usedDirectHLSFallback, let stream = self.currentResolvedStream {
                    self.usedDirectHLSFallback = true
                    self.loadPlayerItemAsync(
                        from: stream, quality: self.selectedQuality,
                        seekTo: seekTo, shouldPlay: shouldPlay,
                        showQualityToast: false, forceDirectFallback: true
                    )
                } else if observedItem.status == .readyToPlay {
                    if observedItem.duration.seconds.isFinite && observedItem.duration.seconds > 0 {
                        self.duration = observedItem.duration.seconds
                    }
                    self.syncRealResolutionBadge(from: observedItem)
                    self.updateNowPlayingPlaybackState()

                    if let target = seekTo, CMTimeGetSeconds(target) > 0.3 {
                        self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                            guard let self = self, self.coordinator.isCurrent(token), shouldPlay, !self.isPausedByUser else { return }
                            AudioSessionManager.shared.ensureActive()
                            self.player.playImmediately(atRate: self.preferredRate)
                        }
                    } else if shouldPlay && !self.isPausedByUser {
                        AudioSessionManager.shared.ensureActive()
                        self.player.playImmediately(atRate: self.preferredRate)
                    }
                }
            }
        }

        presentationSizeObserver = item.observe(\.presentationSize, options: [.new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self = self, self.coordinator.isCurrent(token) else { return }
                self.syncRealResolutionBadge(from: observedItem)
            }
        }

        // Reuse the single AVPlayer instance
        player.replaceCurrentItem(with: item)
        if #available(iOS 16.0, *) { player.defaultRate = preferredRate }
        pipController?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled

        if shouldPlay && !isPausedByUser && seekTo == nil {
            AudioSessionManager.shared.ensureActive()
            player.playImmediately(atRate: preferredRate)
        }
        armStallRecoveryWatchdog()
    }

    /// Preserves playback across presentation transitions (Fullscreen / PiP / Mini) WITHOUT touching AVPlayerItem.
    private func preservePlaybackAcrossTransition() {
        let shouldKeepPlaying = !isPausedByUser && (player.timeControlStatus == .playing || player.rate > 0 || wasPlayingBeforeTransition)
        wasPlayingBeforeTransition = shouldKeepPlaying
        coordinator.schedulePresentationGuard(delayMs: 250) { [weak self] in
            guard let self = self, self.isVisible, !self.isPausedByUser, shouldKeepPlaying else { return }
            if self.player.timeControlStatus != .playing {
                AudioSessionManager.shared.ensureActive()
                self.player.playImmediately(atRate: self.preferredRate)
            }
        }
    }

    func minimizeForBrowsing() {
        guard isVisible, !isMinimized else { return }
        if isFullscreen { setFullscreen(false) }
        preservePlaybackAcrossTransition()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) { isMinimized = true }
        onWebPlayerVisibilityChange?(false)
    }

    func expandFromMini() {
        guard isVisible, isMinimized else { return }
        preservePlaybackAcrossTransition()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) { isMinimized = false }
        onWebPlayerVisibilityChange?(true)
    }

    /// Real Horizontal Landscape Fullscreen (reuses active AVPlayerItem + exact CMTime without reload).
    func setFullscreen(_ enabled: Bool) {
        guard isFullscreen != enabled else { return }
        preservePlaybackAcrossTransition()
        if !enabled { isAspectFill = false }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
            isFullscreen = enabled
        }
        LumenAppDelegate.applyOrientation(enabled ? .landscape : .portrait)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self = self else { return }
            self.playerLayerView?.playerLayer.videoGravity = (self.isFullscreen && self.isAspectFill) ? .resizeAspectFill : .resizeAspect
            self.playerLayerView?.setNeedsLayout()
            self.playerLayerView?.layoutIfNeeded()
        }
    }

    func toggleAspectFill() {
        guard isFullscreen else { return }
        isAspectFill.toggle()
        playerLayerView?.playerLayer.videoGravity = isAspectFill ? .resizeAspectFill : .resizeAspect
        onToast?(isAspectFill ? "Pantalla panorámica completa" : "Ajuste original")
    }

    func togglePlayPause() {
        wasPlayingBeforeTransition = false
        if player.timeControlStatus == .playing {
            isPausedByUser = true
            coordinator.cancelWatchdog()
            player.pause()
        } else {
            isPausedByUser = false
            AudioSessionManager.shared.ensureActive()
            player.playImmediately(atRate: preferredRate)
        }
    }

    func seek(to seconds: Double) {
        guard isVisible else { return }
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        currentTime = clamped
        lastValidTimeSeconds = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.currentItem?.cancelPendingSeeks()
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        if !isPausedByUser && player.timeControlStatus != .playing {
            player.playImmediately(atRate: preferredRate)
        }
    }

    func seekBy(_ delta: Double) {
        let now = CMTimeGetSeconds(player.currentTime())
        seek(to: (now.isFinite ? now : currentTime) + delta)
    }

    func pause() {
        isPausedByUser = true
        wasPlayingBeforeTransition = false
        coordinator.cancelWatchdog()
        player.pause()
        player.rate = 0
        updateNowPlayingPlaybackState()
    }

    func close() {
        if let vid = currentVideoId {
            let sec = CMTimeGetSeconds(player.currentTime())
            if sec.isFinite && sec > 1.0 { onHistoryPing?(vid, sec, duration, false) }
        }
        if isFullscreen { setFullscreen(false) }
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        coordinator.cancelAll()
        _ = coordinator.nextGeneration()
        coordinator.cancelInFlightMedia(on: player)
        resolveTask?.cancel()
        loadItemTask?.cancel()
        artworkTask?.cancel()
        statusObserver?.invalidate()
        statusObserver = nil
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil
        wasPlayingBeforeTransition = false
        isPausedByUser = false
        isCompactPiPAnchor = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        hlsLoader.clear()
        currentResolvedStream = nil
        loadedQuality = nil
        currentArtwork = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        withAnimation(.easeOut(duration: 0.18)) {
            isVisible = false
            isMinimized = false
            isLoading = false
            isBuffering = false
            isPiPActive = false
            isFullscreen = false
            isAspectFill = false
            currentTime = 0
            lastValidTimeSeconds = 0
            duration = 0
            actualVideoSize = .zero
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
            self.isCompactPiPAnchor = false
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        DispatchQueue.main.async {
            self.pipRestoredToUI = false
            self.isPiPActive = false
            self.isCompactPiPAnchor = false
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        DispatchQueue.main.async {
            self.pipRestoredToUI = true
            self.isCompactPiPAnchor = false
            self.preservePlaybackAcrossTransition()
            self.isVisible = true
            self.isMinimized = false
            self.isPiPActive = false
            self.onWebPlayerVisibilityChange?(true)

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
            self.isCompactPiPAnchor = false

            if !restored {
                // User closed PiP with "X" -> immediately stop ALL audio (Native + WebView)
                self.pause()
                self.onPiPClosedPauseWebView?()
            } else {
                // Clean return to in-app container -> keep exact CMTime & same AVPlayerItem!
                LocalHLSServer.shared.startIfNeeded()
                self.playerLayerView?.superview?.layoutIfNeeded()
                self.playerLayerView?.layoutIfNeeded()
                self.preservePlaybackAcrossTransition()
            }
        }
    }

    private func fetchSponsorSegments(videoId: String) async -> [SponsorSegment] {
        let cats = "%5B%22sponsor%22%2C%22selfpromo%22%2C%22intro%22%2C%22outro%22%5D"
        guard let url = URL(string: "https://sponsor.ajay.app/api/skipSegments?videoID=\(videoId)&categories=\(cats)") else { return [] }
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
        } catch { return [] }
    }
}

// MARK: - Clipped AVPlayerLayer Host View

final class LumenPlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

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

// MARK: - Fullscreen & Inline Gesture Overlay (Real UIKit Pan + UIScreenEdgePan + Tap/DoubleTap)
// Works seamlessly even when HUD controls are hidden, and never blocks HUD buttons or UISlider.

struct FullscreenGestureOverlay: UIViewRepresentable {
    var isEnabled: Bool
    var onSingleTap: () -> Void
    var onDoubleTapLeft: () -> Void
    var onDoubleTapRight: () -> Void
    var onPanChanged: (CGPoint, Bool) -> Void          // (translation, isEdgeSwipe)
    var onPanEnded: (CGPoint, CGPoint, Bool) -> Void   // (translation, velocity, isEdgeSwipe)

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.delegate = context.coordinator

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = context.coordinator
        singleTap.require(toFail: doubleTap)

        let edgePan = UIScreenEdgePanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleEdgePan(_:)))
        edgePan.edges = .left
        edgePan.delegate = context.coordinator

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = context.coordinator
        pan.cancelsTouchesInView = false
        pan.require(toFail: edgePan)

        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(edgePan)
        view.addGestureRecognizer(pan)

        context.coordinator.panRecognizer = pan
        context.coordinator.edgePanRecognizer = edgePan
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.panRecognizer?.isEnabled = isEnabled
        context.coordinator.edgePanRecognizer?.isEnabled = isEnabled
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: FullscreenGestureOverlay
        weak var panRecognizer: UIPanGestureRecognizer?
        weak var edgePanRecognizer: UIScreenEdgePanGestureRecognizer?

        init(parent: FullscreenGestureOverlay) {
            self.parent = parent
        }

        @objc func handleSingleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended else { return }
            parent.onSingleTap()
        }

        @objc func handleDoubleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended, let view = gr.view else { return }
            let loc = gr.location(in: view)
            if loc.x < view.bounds.width * 0.5 {
                parent.onDoubleTapLeft()
            } else {
                parent.onDoubleTapRight()
            }
        }

        @objc func handleEdgePan(_ gr: UIScreenEdgePanGestureRecognizer) {
            guard let view = gr.view else { return }
            switch gr.state {
            case .changed:
                parent.onPanChanged(gr.translation(in: view), true)
            case .ended, .cancelled, .failed:
                parent.onPanEnded(gr.translation(in: view), gr.velocity(in: view), true)
            default:
                break
            }
        }

        @objc func handlePan(_ gr: UIPanGestureRecognizer) {
            guard let view = gr.view else { return }
            switch gr.state {
            case .changed:
                parent.onPanChanged(gr.translation(in: view), false)
            case .ended, .cancelled, .failed:
                parent.onPanEnded(gr.translation(in: view), gr.velocity(in: view), false)
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if otherGestureRecognizer.view is UISlider { return false }
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if let pan = gestureRecognizer as? UIPanGestureRecognizer,
               !(gestureRecognizer is UIScreenEdgePanGestureRecognizer),
               let view = pan.view {
                guard parent.isEnabled else { return false }
                let loc = pan.location(in: view)
                // Reserve bottom 48pt for scrubber slider when view is tall
                if view.bounds.height > 120 && loc.y > view.bounds.height - 48 {
                    return false
                }
                let vel = pan.velocity(in: view)
                // Begin vertical pan cleanly (or left-edge horizontal pan)
                return abs(vel.y) > abs(vel.x) * 0.7 || loc.x < 36
            }
            return true
        }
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
