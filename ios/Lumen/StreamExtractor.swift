import Foundation
import CoreGraphics
import AVFoundation
import Network

// MARK: - Video Quality Model (720p HD Default for Fast Start & Battery Efficiency)

enum VideoQuality: String, CaseIterable, Identifiable {
    case p1080 = "1080p"
    case p720 = "720p"
    case p480 = "480p"
    case p360 = "360p"
    case auto = "auto"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .p1080: return "1080p Full HD"
        case .p720:  return "720p HD"
        case .p480:  return "480p"
        case .p360:  return "360p"
        case .auto:  return "Auto (HD)"
        }
    }

    var shortBadge: String {
        switch self {
        case .p1080: return "1080p"
        case .p720:  return "720p"
        case .p480:  return "480p"
        case .p360:  return "360p"
        case .auto:  return "Auto"
        }
    }

    var webPlayerToken: String {
        switch self {
        case .p1080: return "hd1080"
        case .p720:  return "hd720"
        case .p480:  return "large"
        case .p360:  return "medium"
        case .auto:  return "default"
        }
    }

    var targetHeight: Int? {
        switch self {
        case .p1080: return 1080
        case .p720:  return 720
        case .p480:  return 480
        case .p360:  return 360
        case .auto:  return nil
        }
    }

    static func badge(forDecodedHeight height: Int) -> String {
        switch height {
        case ..<200:      return "144p"
        case 200..<300:   return "240p"
        case 300..<420:   return "360p"
        case 420..<600:   return "480p"
        case 600..<900:   return "720p"
        case 900..<1260:  return "1080p"
        case 1260..<1800: return "1440p"
        default:          return "2160p"
        }
    }
}

// MARK: - Self-Healing Loopback HLS Server (127.0.0.1, Full HTTP Framing & Byte-Range Support)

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
        for _ in 0..<16 {
            if isReady { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return isReady
    }

    private func startLocked(forceRestart: Bool) {
        if !forceRestart && listener != nil && isListeningReady && port > 0 { return }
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
            newListener.start(queue: queue)
            listener = newListener
        } catch {
            listener = nil
            port = 0
            isListeningReady = false
        }
    }

    func registerPlaylist(_ m3u8: String) -> URL? {
        queue.sync {
            guard isListeningReady && port > 0 else { return nil }
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            playlists[token] = Data(m3u8.utf8)
            order.append(token)
            while order.count > 128 {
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
        readRequest(connection: connection, buffer: Data())
    }

    private func readRequest(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, err in
            guard let self = self, err == nil else {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let chunk = data, !chunk.isEmpty {
                accumulated.append(chunk)
            }

            let reqText = String(data: accumulated, encoding: .utf8) ?? ""
            if !reqText.contains("\r\n\r\n") && !isComplete && accumulated.count < 16384 {
                self.readRequest(connection: connection, buffer: accumulated)
                return
            }

            let lines = reqText.components(separatedBy: "\r\n")
            let firstLine = lines.first ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.first.map(String.init) ?? "GET"
            let rawPath = parts.count >= 2 ? String(parts[1]) : ""
            let path = rawPath.split(separator: "?").first.map(String.init) ?? rawPath

            let token: String? = {
                guard path.hasPrefix("/hls/"), path.hasSuffix(".m3u8") else { return nil }
                return String(path.dropFirst(5).dropLast(5))
            }()

            guard let token = token, let body = self.playlists[token] else {
                let notFound = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                connection.send(content: notFound, completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            // Support HTTP Byte-Range probes if AVFoundation sends Range: bytes=start-end
            if let rangeHeader = lines.first(where: { $0.lowercased().hasPrefix("range:") }),
               let eqIdx = rangeHeader.range(of: "bytes="),
               body.count > 0 {
                let spec = rangeHeader[eqIdx.upperBound...].trimmingCharacters(in: .whitespaces)
                let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
                if bounds.count == 2, let start = Int(bounds[0]), start >= 0, start < body.count {
                    let end = min(Int(bounds[1]) ?? (body.count - 1), body.count - 1)
                    if end >= start {
                        let slice = body.subdata(in: start..<(end + 1))
                        let header = [
                            "HTTP/1.1 206 Partial Content",
                            "Content-Type: application/vnd.apple.mpegurl; charset=utf-8",
                            "Accept-Ranges: bytes",
                            "Content-Range: bytes \(start)-\(end)/\(body.count)",
                            "Content-Length: \(slice.count)",
                            "Cache-Control: no-store",
                            "Connection: close",
                            "", ""
                        ].joined(separator: "\r\n")
                        var response = Data(header.utf8)
                        if method != "HEAD" { response.append(slice) }
                        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                        return
                    }
                }
            }

            let header = [
                "HTTP/1.1 200 OK",
                "Content-Type: application/vnd.apple.mpegurl; charset=utf-8",
                "Accept-Ranges: bytes",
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
        }
    }
}

// MARK: - Backup Custom Scheme Loader (Only if Loopback Unavailable)

final class FallbackHLSResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    private let queue = DispatchQueue(label: "com.lumen.fallback-hls-loader", qos: .userInitiated)
    private var playlistData = Data()

    func updatePlaylist(_ m3u8: String) { queue.sync { self.playlistData = Data(m3u8.utf8) } }
    func clear() { queue.sync { self.playlistData = Data() } }
    func attach(to asset: AVURLAsset) { asset.resourceLoader.setDelegate(self, queue: queue) }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let url = loadingRequest.request.url, url.scheme == "lumen-hls" else { return false }
        let data = playlistData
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
        if cache.count > 96, let first = cache.keys.first {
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
        req.timeoutInterval = 5.0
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

    /// Delayed low-priority background prefetch of tiny `sidx` index ranges (~2-4 KB)
    /// Waits 1.2s so initial video playback gets 100% of bandwidth first.
    static func prefetchQualities(
        for stream: ResolvedYouTubeStream,
        excluding activeQuality: VideoQuality,
        session: URLSession
    ) -> Task<Void, Never>? {
        guard stream.hlsMaster == nil, !stream.adaptiveVideos.isEmpty else { return nil }
        let candidates: [VideoQuality] = [.p1080, .p720, .p480, .p360].filter { $0 != activeQuality }
        return Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            for q in candidates {
                guard !Task.isCancelled, let vid = stream.bestAdaptiveVideo(for: q) else { continue }
                _ = await fetchSegments(
                    url: vid.url,
                    indexRange: vid.indexRange,
                    cacheKey: "\(stream.videoId)_v_\(vid.itag)",
                    userAgent: stream.userAgent,
                    session: session
                )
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
            let autoPool = pool.filter { $0.height >= 360 && $0.height <= 1080 }
            let basePool = autoPool.isEmpty ? pool : autoPool
            let preferredStart = Self.selectBestVariant(from: basePool, targetHeight: 720)
            var ordered: [HLSVariant] = []
            if let first = preferredStart { ordered.append(first) }
            for v in basePool.sorted(by: { $0.bandwidth > $1.bandwidth }) where v.urlString != preferredStart?.urlString {
                ordered.append(v)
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
        let heights = Set(pool.map(\.height))
        var list: [VideoQuality] = []
        for q in [VideoQuality.p1080, .p720, .p480, .p360] {
            if let th = q.targetHeight, heights.contains(where: { abs($0 - th) <= 44 }) {
                list.append(q)
            }
        }
        if list.isEmpty { list = [.p1080, .p720, .p480, .p360] }
        list.append(.auto)
        return list
    }

    private static func selectBestVariant(from pool: [HLSVariant], targetHeight: Int) -> HLSVariant? {
        guard !pool.isEmpty else { return nil }
        let exact = pool.filter { abs($0.height - targetHeight) <= 44 }
        if !exact.isEmpty { return pickTopQuality(from: exact) }
        let below = pool.filter { $0.height < targetHeight }
        if !below.isEmpty {
            let maxBelow = below.map(\.height).max() ?? 0
            return pickTopQuality(from: below.filter { $0.height == maxBelow })
        }
        let minAbove = pool.map(\.height).min() ?? 0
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
            for q in [VideoQuality.p1080, .p720, .p480, .p360] {
                if let th = q.targetHeight, heights.contains(where: { abs($0 - th) <= 44 }) {
                    list.append(q)
                }
            }
            if list.isEmpty { list = [.p1080, .p720, .p480, .p360] }
            list.append(.auto)
            return list
        }
        return [.p1080, .p720, .p480, .p360, .auto]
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

// MARK: - SponsorBlock Client

struct SponsorSegment {
    let id: String
    let start: Double
    let end: Double
}

enum SponsorBlockClient {
    static func fetchSegments(videoId: String) async -> [SponsorSegment] {
        let cats = "%5B%22sponsor%22%2C%22selfpromo%22%2C%22intro%22%2C%22outro%22%5D"
        guard let url = URL(string: "https://sponsor.ajay.app/api/skipSegments?videoID=\(videoId)&categories=\(cats)") else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.0
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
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

// MARK: - Fast Native Stream Extractor

enum YouTubeNativeExtractor {
    private static let apiKey = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"

    static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 5.5
        cfg.timeoutIntervalForResource = 12
        cfg.httpMaximumConnectionsPerHost = 10
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private struct ClientProfile {
        let version: String
        let clientHeaderId: String
        let userAgent: String
        let payload: [String: Any]
        let expectsHLS: Bool
    }

    private static let iosModern = ClientProfile(
        version: "21.02.3", clientHeaderId: "5",
        userAgent: "com.google.ios.youtube/21.02.3 (iPhone17,2; U; CPU iOS 18_4 like Mac OS X)",
        payload: [
            "clientName": "IOS", "clientVersion": "21.02.3",
            "deviceMake": "Apple", "deviceModel": "iPhone17,2",
            "osName": "iOS", "osVersion": "18.4.0.22E240", "hl": "es", "gl": "ES"
        ],
        expectsHLS: true
    )

    private static let iosLegacy = ClientProfile(
        version: "20.11.6", clientHeaderId: "5",
        userAgent: "com.google.ios.youtube/20.11.6 (iPhone10,4; U; CPU iOS 16_7_7 like Mac OS X)",
        payload: [
            "clientName": "IOS", "clientVersion": "20.11.6",
            "deviceMake": "Apple", "deviceModel": "iPhone10,4",
            "osName": "iOS", "osVersion": "16.7.7.20H330", "hl": "es", "gl": "ES"
        ],
        expectsHLS: true
    )

    private static let androidFallback = ClientProfile(
        version: "21.03.36", clientHeaderId: "3",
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
        req.timeoutInterval = 5.5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(profile.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(profile.clientHeaderId, forHTTPHeaderField: "X-Youtube-Client-Name")
        req.setValue(profile.version, forHTTPHeaderField: "X-Youtube-Client-Version")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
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
                        let lowerCodec = codec.lowercased()
                        if w > 0 && h >= 240 && (lowerCodec.contains("avc1") || lowerCodec.contains("hvc1") || lowerCodec.contains("hev1")) {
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
        } catch {
            return nil
        }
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
        req.timeoutInterval = 4.5
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let text = String(data: data, encoding: .utf8) else { return nil }

            let rawLines = text.components(separatedBy: .newlines)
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
        } catch {
            return nil
        }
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
