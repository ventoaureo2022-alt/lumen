import Foundation
import AVFoundation

// MARK: - Lumen Quality Model (720p HD Default for Instant Start & Battery Efficiency)

enum LumenQuality: String, CaseIterable, Identifiable, Hashable {
    case p1080 = "1080p"
    case p720  = "720p"
    case p480  = "480p"
    case p360  = "360p"
    case auto  = "auto"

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
        case ..<200:       return "144p"
        case 200..<300:    return "240p"
        case 300..<420:    return "360p"
        case 420..<600:    return "480p"
        case 600..<900:    return "720p"
        case 900..<1260:   return "1080p"
        case 1260..<1800:  return "1440p"
        default:           return "2160p"
        }
    }
}

// MARK: - 100% In-Memory HLS Manifest Store (Zero TCP Sockets, Immune to iOS Lock Screen & PiP Suspension)

final class LumenHLSManifestStore: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let shared = LumenHLSManifestStore()
    static let scheme = "lumen-hls"

    let delegateQueue = DispatchQueue(label: "com.lumen.inmemory-hls-loader", qos: .userInitiated)
    private let lock = NSLock()
    private var manifests: [String: Data] = [:]
    private var lruKeys: [String] = []
    private let maxEntries = 256

    private override init() {
        super.init()
    }

    /// Registers an HLS playlist in RAM and returns its custom-scheme URL (`lumen-hls://playlist/<token>.m3u8`).
    /// Never opens any TCP port and never dies when iOS backgrounds the app or runs Picture-in-Picture.
    func register(playlist: String, role: String = "master") -> URL {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let key = "\(role)/\(token).m3u8"
        let data = Data(playlist.utf8)

        lock.lock()
        manifests[key] = data
        lruKeys.append(key)
        while lruKeys.count > maxEntries {
            let evicted = lruKeys.removeFirst()
            manifests.removeValue(forKey: evicted)
        }
        lock.unlock()

        return URL(string: "\(Self.scheme)://\(key)")!
    }

    func lookup(for url: URL) -> Data? {
        let host = url.host ?? ""
        let trimmedPath = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
        let key = "\(host)/\(trimmedPath)"
        lock.lock()
        let data = manifests[key]
        lock.unlock()
        return data
    }

    func attach(to asset: AVURLAsset) {
        asset.resourceLoader.setDelegate(self, queue: delegateQueue)
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let url = loadingRequest.request.url, url.scheme == Self.scheme else {
            return false
        }
        guard let data = lookup(for: url) else {
            loadingRequest.finishLoading(with: NSError(
                domain: "com.lumen.hls",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "In-memory HLS manifest not found: \(url.absoluteString)"]
            ))
            return true
        }

        if let info = loadingRequest.contentInformationRequest {
            info.contentType = "application/vnd.apple.mpegurl"
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = true
        }

        if let dataRequest = loadingRequest.dataRequest {
            let requestedOffset = Int(dataRequest.requestedOffset)
            let currentOffset = Int(dataRequest.currentOffset)
            let start = max(requestedOffset, currentOffset)
            if start < data.count {
                let remaining = data.count - start
                let length = dataRequest.requestsAllDataToEndOfResource
                    ? remaining
                    : min(dataRequest.requestedLength, remaining)
                if length > 0 {
                    dataRequest.respond(with: data.subdata(in: start..<(start + length)))
                }
            }
        }

        loadingRequest.finishLoading()
        return true
    }
}

// MARK: - Media Stream Models

struct LumenByteRange: Sendable {
    let start: Int64
    let end: Int64
    var length: Int64 { max(0, end - start + 1) }
}

struct LumenAdaptiveVideo: Sendable {
    let itag: Int
    let url: URL
    let width: Int
    let height: Int
    let fps: Double
    let bitrate: Int
    let codec: String
    let initRange: LumenByteRange
    let indexRange: LumenByteRange

    var isHardwareCodec: Bool {
        let lower = codec.lowercased()
        return lower.contains("avc1") || lower.contains("hvc1") || lower.contains("hev1")
    }
}

struct LumenAdaptiveAudio: Sendable {
    let itag: Int
    let url: URL
    let bitrate: Int
    let codec: String
    let isDefaultTrack: Bool
    let initRange: LumenByteRange
    let indexRange: LumenByteRange
}

struct LumenProgressiveMP4: Sendable {
    let url: URL
    let height: Int
    let bitrate: Int
    let isHardwareCodec: Bool
}

struct LumenHLSVariant: Sendable {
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

struct LumenHLSMediaLine: Sendable {
    let rawLine: String
    let type: String
    let groupId: String
}

struct LumenParsedHLSMaster: Sendable {
    let masterURL: URL
    let mediaLines: [LumenHLSMediaLine]
    let variants: [LumenHLSVariant]

    var availableQualities: [LumenQuality] {
        let hw = variants.filter(\.isHardwareCodec)
        let pool = hw.isEmpty ? variants : hw
        let heights = Set(pool.map(\.height))
        var out: [LumenQuality] = []
        for q in [LumenQuality.p1080, .p720, .p480, .p360] {
            if let th = q.targetHeight, heights.contains(where: { abs($0 - th) <= 44 }) {
                out.append(q)
            }
        }
        if out.isEmpty { out = [.p1080, .p720, .p480, .p360] }
        out.append(.auto)
        return out
    }

    func buildFilteredPlaylist(for quality: LumenQuality) -> (playlist: String, badge: String, height: Int) {
        let hw = variants.filter(\.isHardwareCodec)
        let pool = hw.isEmpty ? variants : hw

        var selectedVariants: [LumenHLSVariant] = []
        var badge = quality.shortBadge
        var effectiveHeight = quality.targetHeight ?? 720

        if quality == .auto {
            let scoped = pool.filter { $0.height >= 360 && $0.height <= 1080 }
            let base = scoped.isEmpty ? pool : scoped
            if let starter = Self.selectBestVariant(from: base, targetHeight: 720) {
                selectedVariants.append(starter)
                badge = "\(starter.height)p"
                effectiveHeight = starter.height
            }
            for v in base.sorted(by: { $0.bandwidth > $1.bandwidth }) where v.urlString != selectedVariants.first?.urlString {
                selectedVariants.append(v)
            }
        } else {
            let target = quality.targetHeight ?? 720
            if let chosen = Self.selectBestVariant(from: pool, targetHeight: target) ?? pool.first {
                selectedVariants = [chosen]
                badge = "\(chosen.height)p"
                effectiveHeight = chosen.height
            }
        }

        let neededAudioGroups = Set(selectedVariants.map(\.audioGroup).filter { !$0.isEmpty })
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-INDEPENDENT-SEGMENTS"
        ]
        for media in mediaLines {
            if media.type == "AUDIO" {
                if neededAudioGroups.isEmpty || neededAudioGroups.contains(media.groupId) {
                    lines.append(media.rawLine)
                }
            } else {
                lines.append(media.rawLine)
            }
        }
        for v in selectedVariants {
            lines.append(v.streamInfLine)
            lines.append(v.urlString)
        }
        return (lines.joined(separator: "\n") + "\n", badge, effectiveHeight)
    }

    private static func selectBestVariant(from pool: [LumenHLSVariant], targetHeight: Int) -> LumenHLSVariant? {
        guard !pool.isEmpty else { return nil }
        let exact = pool.filter { abs($0.height - targetHeight) <= 44 }
        if !exact.isEmpty { return pickHighest(from: exact) }
        let below = pool.filter { $0.height < targetHeight }
        if !below.isEmpty {
            let maxH = below.map(\.height).max() ?? 0
            return pickHighest(from: below.filter { $0.height == maxH })
        }
        let minAbove = pool.map(\.height).min() ?? 0
        return pickHighest(from: pool.filter { $0.height == minAbove })
    }

    private static func pickHighest(from list: [LumenHLSVariant]) -> LumenHLSVariant? {
        list.max { a, b in
            if a.isHighAudioGroup != b.isHighAudioGroup {
                return !a.isHighAudioGroup && b.isHighAudioGroup
            }
            if a.frameRate != b.frameRate { return a.frameRate < b.frameRate }
            return a.bandwidth < b.bandwidth
        }
    }
}

// MARK: - ISO BMFF `sidx` Parser & In-Memory Cache (Sub-Second Quality Switching)

struct LumenSidxSegment: Sendable {
    let offset: Int64
    let size: Int64
    let duration: Double
}

actor LumenSidxCache {
    static let shared = LumenSidxCache()
    private var segmentsByKey: [String: [LumenSidxSegment]] = [:]
    private var lruOrder: [String] = []

    func get(_ key: String) -> [LumenSidxSegment]? {
        segmentsByKey[key]
    }

    func set(_ segments: [LumenSidxSegment], forKey key: String) {
        if segmentsByKey[key] == nil {
            lruOrder.append(key)
            while lruOrder.count > 128 {
                let old = lruOrder.removeFirst()
                segmentsByKey.removeValue(forKey: old)
            }
        }
        segmentsByKey[key] = segments
    }
}

enum LumenFMP4Synthesizer {
    static func parseSidx(data: Data, indexEnd: Int64) -> [LumenSidxSegment]? {
        let bytes = [UInt8](data)
        let count = bytes.count
        var off = 0

        func u16(_ i: Int) -> UInt16 { (UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1]) }
        func u32(_ i: Int) -> UInt32 {
            (UInt32(bytes[i]) << 24) | (UInt32(bytes[i + 1]) << 16) | (UInt32(bytes[i + 2]) << 8) | UInt32(bytes[i + 3])
        }
        func u64(_ i: Int) -> UInt64 { (UInt64(u32(i)) << 32) | UInt64(u32(i + 4)) }

        while off + 8 <= count {
            let boxSize = Int(u32(off))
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
        let timescale = u32(p); p += 4
        guard timescale > 0 else { return nil }

        let firstOffset: Int64
        if version == 0 {
            guard p + 8 <= count else { return nil }
            p += 4
            firstOffset = Int64(u32(p)); p += 4
        } else {
            guard p + 16 <= count else { return nil }
            p += 8
            firstOffset = Int64(u64(p)); p += 8
        }

        guard p + 4 <= count else { return nil }
        p += 2
        let refCount = Int(u16(p)); p += 2
        guard refCount > 0 else { return nil }

        var byteOffset = indexEnd + 1 + firstOffset
        var segments: [LumenSidxSegment] = []
        segments.reserveCapacity(refCount)

        for _ in 0..<refCount {
            guard p + 12 <= count else { break }
            let refSize = Int64(u32(p) & 0x7FFF_FFFF)
            let subDur = u32(p + 4)
            p += 12
            if refSize > 0 && subDur > 0 {
                segments.append(LumenSidxSegment(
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
        indexRange: LumenByteRange,
        cacheKey: String,
        userAgent: String,
        session: URLSession
    ) async -> [LumenSidxSegment]? {
        if let cached = await LumenSidxCache.shared.get(cacheKey) {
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
                  let parsed = parseSidx(data: data, indexEnd: indexRange.end) else { return nil }
            await LumenSidxCache.shared.set(parsed, forKey: cacheKey)
            return parsed
        } catch {
            return nil
        }
    }

    static func buildMediaPlaylist(url: URL, initRange: LumenByteRange, segments: [LumenSidxSegment]) -> String {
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

    static func synthesizeInMemoryMasterURL(
        videoId: String,
        video: LumenAdaptiveVideo,
        audio: LumenAdaptiveAudio,
        userAgent: String,
        session: URLSession
    ) async -> URL? {
        async let vSegsTask = fetchSegments(
            url: video.url, indexRange: video.indexRange,
            cacheKey: "\(videoId)_v_\(video.itag)", userAgent: userAgent, session: session
        )
        async let aSegsTask = fetchSegments(
            url: audio.url, indexRange: audio.indexRange,
            cacheKey: "\(videoId)_a_\(audio.itag)", userAgent: userAgent, session: session
        )

        guard let vSegs = await vSegsTask, let aSegs = await aSegsTask, !Task.isCancelled else {
            return nil
        }

        let videoM3U8 = buildMediaPlaylist(url: video.url, initRange: video.initRange, segments: vSegs)
        let audioM3U8 = buildMediaPlaylist(url: audio.url, initRange: audio.initRange, segments: aSegs)

        let videoURL = LumenHLSManifestStore.shared.register(playlist: videoM3U8, role: "video")
        let audioURL = LumenHLSManifestStore.shared.register(playlist: audioM3U8, role: "audio")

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

        return LumenHLSManifestStore.shared.register(playlist: masterM3U8, role: "master")
    }
}

// MARK: - Complete In-Memory Quality Map for Active Video

struct LumenPreparedStream: Sendable {
    let url: URL
    let usesCustomScheme: Bool
    let badge: String
    let expectedHeight: Int
    let userAgent: String

    func makeAsset() -> AVURLAsset {
        let headers = ["User-Agent": userAgent]
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        if usesCustomScheme {
            LumenHLSManifestStore.shared.attach(to: asset)
        }
        return asset
    }
}

final class LumenVideoSource: @unchecked Sendable {
    let videoId: String
    let clientLabel: String
    let userAgent: String
    let title: String
    let author: String
    let thumbnailURL: URL?
    let hlsMaster: LumenParsedHLSMaster?
    let adaptiveVideos: [LumenAdaptiveVideo]
    let adaptiveAudio: LumenAdaptiveAudio?
    let progressiveMP4s: [LumenProgressiveMP4]
    let directFallbackURL: URL?

    private let cacheLock = NSLock()
    private var preparedCache: [LumenQuality: LumenPreparedStream] = [:]

    init(
        videoId: String,
        clientLabel: String,
        userAgent: String,
        title: String,
        author: String,
        thumbnailURL: URL?,
        hlsMaster: LumenParsedHLSMaster?,
        adaptiveVideos: [LumenAdaptiveVideo],
        adaptiveAudio: LumenAdaptiveAudio?,
        progressiveMP4s: [LumenProgressiveMP4],
        directFallbackURL: URL?
    ) {
        self.videoId = videoId
        self.clientLabel = clientLabel
        self.userAgent = userAgent
        self.title = title
        self.author = author
        self.thumbnailURL = thumbnailURL
        self.hlsMaster = hlsMaster
        self.adaptiveVideos = adaptiveVideos
        self.adaptiveAudio = adaptiveAudio
        self.progressiveMP4s = progressiveMP4s
        self.directFallbackURL = directFallbackURL

        // Pre-populate ALL HLS qualities into RAM instantly (< 1ms) when HLS master is available
        if let master = hlsMaster {
            for q in LumenQuality.allCases {
                let built = master.buildFilteredPlaylist(for: q)
                let masterURL = LumenHLSManifestStore.shared.register(playlist: built.playlist, role: "master")
                preparedCache[q] = LumenPreparedStream(
                    url: masterURL,
                    usesCustomScheme: true,
                    badge: built.badge,
                    expectedHeight: built.height,
                    userAgent: userAgent
                )
            }
        }
    }

    var hasHDSource: Bool {
        hlsMaster != nil || (!adaptiveVideos.isEmpty && adaptiveAudio != nil)
    }

    var availableQualities: [LumenQuality] {
        if let master = hlsMaster {
            return master.availableQualities
        }
        if !adaptiveVideos.isEmpty && adaptiveAudio != nil {
            let heights = Set(adaptiveVideos.map(\.height))
            var list: [LumenQuality] = []
            for q in [LumenQuality.p1080, .p720, .p480, .p360] {
                if let th = q.targetHeight, heights.contains(where: { abs($0 - th) <= 44 }) {
                    list.append(q)
                }
            }
            if list.isEmpty { list = [.p1080, .p720, .p480, .p360] }
            list.append(.auto)
            return list
        }
        return [.p720, .p480, .p360, .auto]
    }

    func cachedStream(for quality: LumenQuality) -> LumenPreparedStream? {
        cacheLock.lock()
        let val = preparedCache[quality]
        cacheLock.unlock()
        return val
    }

    private func storeCachedStream(_ stream: LumenPreparedStream, for quality: LumenQuality) {
        cacheLock.lock()
        preparedCache[quality] = stream
        cacheLock.unlock()
    }

    func bestAdaptiveVideo(for quality: LumenQuality) -> LumenAdaptiveVideo? {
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

    func bestProgressiveMP4(for quality: LumenQuality) -> LumenProgressiveMP4? {
        guard !progressiveMP4s.isEmpty else { return nil }
        let target = quality.targetHeight ?? 720
        let hw = progressiveMP4s.filter(\.isHardwareCodec)
        let pool = hw.isEmpty ? progressiveMP4s : hw
        if let exact = pool.first(where: { abs($0.height - target) <= 44 }) { return exact }
        if let below = pool.filter({ $0.height <= target }).max(by: { $0.height < $1.height }) { return below }
        return pool.min(by: { abs($0.height - target) < abs($1.height - target) })
    }

    /// Returns a ready-to-play `LumenPreparedStream` from RAM cache or synthesizes the in-memory HLS v7 fMP4 manifest.
    func prepareStream(
        for quality: LumenQuality,
        forceAdaptivePath: Bool = false,
        forceDirectFallback: Bool = false,
        session: URLSession = LumenStreamResolver.session
    ) async -> LumenPreparedStream? {
        if !forceAdaptivePath && !forceDirectFallback, let cached = cachedStream(for: quality) {
            return cached
        }

        // Path 1: Filtered HLS Master (in-memory lumen-hls://)
        if !forceAdaptivePath && !forceDirectFallback, let master = hlsMaster {
            let built = master.buildFilteredPlaylist(for: quality)
            let masterURL = LumenHLSManifestStore.shared.register(playlist: built.playlist, role: "master")
            let prepared = LumenPreparedStream(
                url: masterURL,
                usesCustomScheme: true,
                badge: built.badge,
                expectedHeight: built.height,
                userAgent: userAgent
            )
            storeCachedStream(prepared, for: quality)
            return prepared
        }

        // Path 2: Adaptive fMP4 (1080p/720p/480p/360p H.264/HEVC + AAC) synthesized in RAM via lumen-hls://
        if !forceDirectFallback, let vid = bestAdaptiveVideo(for: quality), let aud = adaptiveAudio {
            if let masterURL = await LumenFMP4Synthesizer.synthesizeInMemoryMasterURL(
                videoId: videoId,
                video: vid,
                audio: aud,
                userAgent: userAgent,
                session: session
            ) {
                let prepared = LumenPreparedStream(
                    url: masterURL,
                    usesCustomScheme: true,
                    badge: "\(vid.height)p",
                    expectedHeight: vid.height,
                    userAgent: userAgent
                )
                if !forceAdaptivePath {
                    storeCachedStream(prepared, for: quality)
                }
                return prepared
            }
        }

        // Path 3: Direct progressive MP4 or raw HLS URL fallback
        if let mp4 = bestProgressiveMP4(for: quality) {
            return LumenPreparedStream(
                url: mp4.url,
                usesCustomScheme: false,
                badge: "\(mp4.height)p",
                expectedHeight: mp4.height,
                userAgent: userAgent
            )
        }
        if let fallback = directFallbackURL {
            return LumenPreparedStream(
                url: fallback,
                usesCustomScheme: false,
                badge: quality.shortBadge,
                expectedHeight: quality.targetHeight ?? 720,
                userAgent: userAgent
            )
        }
        return nil
    }

    /// Background-warms all remaining qualities into RAM after initial playback begins so switching is < 0.4s.
    func warmAllQualitiesInBackground(excluding active: LumenQuality, session: URLSession = LumenStreamResolver.session) -> Task<Void, Never>? {
        guard hlsMaster == nil, !adaptiveVideos.isEmpty, adaptiveAudio != nil else { return nil }
        let targets: [LumenQuality] = [.p1080, .p720, .p480, .p360].filter { $0 != active }
        return Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self = self else { return }
            for q in targets {
                guard !Task.isCancelled else { return }
                _ = await self.prepareStream(for: q, session: session)
            }
        }
    }
}

// MARK: - SponsorBlock Fast Client

struct LumenSponsorSegment: Sendable {
    let id: String
    let start: Double
    let end: Double
}

enum LumenSponsorBlockClient {
    static func fetchSegments(videoId: String) async -> [LumenSponsorSegment] {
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
                return LumenSponsorSegment(id: id, start: seg[0], end: seg[1])
            }
        } catch {
            return []
        }
    }
}

// MARK: - Multi-Client InnerTube Resolver (IOS + ANDROID_VR + ANDROID, Anti-403)

enum LumenStreamResolver {
    private static let apiKey = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"

    static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 6.0
        cfg.timeoutIntervalForResource = 14.0
        cfg.httpMaximumConnectionsPerHost = 10
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private struct InnerTubeClient {
        let label: String
        let version: String
        let headerId: String
        let userAgent: String
        let payload: [String: Any]
        let expectsHLS: Bool
    }

    private static let iosModern = InnerTubeClient(
        label: "IOS",
        version: "21.02.3",
        headerId: "5",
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

    private static let androidVR = InnerTubeClient(
        label: "ANDROID_VR",
        version: "1.61.48",
        headerId: "28",
        userAgent: "com.google.android.apps.youtube.vr.oculus/1.61.48 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
        payload: [
            "clientName": "ANDROID_VR",
            "clientVersion": "1.61.48",
            "deviceMake": "Oculus",
            "deviceModel": "Quest 3",
            "osName": "Android",
            "osVersion": "12L",
            "androidSdkVersion": 32,
            "hl": "es",
            "gl": "ES"
        ],
        expectsHLS: false
    )

    private static let androidFallback = InnerTubeClient(
        label: "ANDROID",
        version: "21.03.36",
        headerId: "3",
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

    static func prewarm() {
        guard let url = URL(string: "https://www.youtube.com/generate_204") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 4.0
        session.dataTask(with: req) { _, _, _ in }.resume()
    }

    static func resolve(videoId: String, preferVRFirst: Bool = false) async -> LumenVideoSource? {
        let order = preferVRFirst
            ? [androidVR, iosModern, androidFallback]
            : [iosModern, androidVR, androidFallback]

        var bestNonHD: LumenVideoSource?
        for client in order {
            guard !Task.isCancelled else { return nil }
            if let source = await fetch(videoId: videoId, client: client) {
                if source.hasHDSource {
                    return source
                }
                if bestNonHD == nil {
                    bestNonHD = source
                }
            }
        }
        return bestNonHD
    }

    private static func fetch(videoId: String, client: InnerTubeClient) async -> LumenVideoSource? {
        guard let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/player?key=\(apiKey)&prettyPrint=false") else {
            return nil
        }
        let body: [String: Any] = [
            "videoId": videoId,
            "context": ["client": client.payload],
            "contentCheckOk": true,
            "racyCheckOk": true
        ]
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 6.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(client.headerId, forHTTPHeaderField: "X-Youtube-Client-Name")
        req.setValue(client.version, forHTTPHeaderField: "X-Youtube-Client-Version")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, resp) = try await session.data(for: req)
            guard !Task.isCancelled,
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

            let playability = json["playabilityStatus"] as? [String: Any]
            guard (playability?["status"] as? String) == "OK" else { return nil }

            let details = json["videoDetails"] as? [String: Any]
            let title = details?["title"] as? String ?? "Vídeo"
            let author = details?["author"] as? String ?? "Lumen"
            let thumbURL = URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
            guard let streaming = json["streamingData"] as? [String: Any] else { return nil }

            var mp4s: [LumenProgressiveMP4] = []
            if let formats = streaming["formats"] as? [[String: Any]] {
                for fmt in formats {
                    let mime = fmt["mimeType"] as? String ?? ""
                    if mime.contains("video/mp4"), let urlStr = fmt["url"] as? String, let url = URL(string: urlStr) {
                        let h = fmt["height"] as? Int ?? 360
                        let br = fmt["bitrate"] as? Int ?? 0
                        let isHW = !mime.lowercased().contains("vp9") && !mime.lowercased().contains("av01")
                        mp4s.append(LumenProgressiveMP4(url: url, height: h, bitrate: br, isHardwareCodec: isHW))
                    }
                }
            }

            var adaptiveVideos: [LumenAdaptiveVideo] = []
            var adaptiveAudios: [LumenAdaptiveAudio] = []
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
                    let initRange = LumenByteRange(start: initStart, end: initEnd)
                    let indexRange = LumenByteRange(start: idxStart, end: idxEnd)

                    if mime.hasPrefix("video/mp4") {
                        let w = fmt["width"] as? Int ?? 0
                        let h = fmt["height"] as? Int ?? 0
                        let fps = Double(fmt["fps"] as? Int ?? 30)
                        let lowerCodec = codec.lowercased()
                        if w > 0 && h >= 144 && (lowerCodec.contains("avc1") || lowerCodec.contains("hvc1") || lowerCodec.contains("hev1")) {
                            adaptiveVideos.append(LumenAdaptiveVideo(
                                itag: itag, url: url, width: w, height: h, fps: fps,
                                bitrate: bitrate, codec: codec, initRange: initRange, indexRange: indexRange
                            ))
                        }
                    } else if mime.hasPrefix("audio/mp4") && codec.lowercased().contains("mp4a") {
                        let audioTrack = fmt["audioTrack"] as? [String: Any]
                        let isDef = (audioTrack?["audioIsDefault"] as? Bool) ?? (audioTrack == nil)
                        adaptiveAudios.append(LumenAdaptiveAudio(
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

            var parsedMaster: LumenParsedHLSMaster?
            var hlsURL: URL?
            if client.expectsHLS, let hlsStr = streaming["hlsManifestUrl"] as? String, let url = URL(string: hlsStr) {
                hlsURL = url
                parsedMaster = await fetchAndParseHLSMaster(url: url, userAgent: client.userAgent)
            }

            guard parsedMaster != nil || (!adaptiveVideos.isEmpty && bestAudio != nil) || !mp4s.isEmpty else {
                return nil
            }

            return LumenVideoSource(
                videoId: videoId,
                clientLabel: client.label,
                userAgent: client.userAgent,
                title: title,
                author: author,
                thumbnailURL: thumbURL,
                hlsMaster: parsedMaster,
                adaptiveVideos: adaptiveVideos,
                adaptiveAudio: bestAudio,
                progressiveMP4s: mp4s,
                directFallbackURL: hlsURL ?? mp4s.max(by: { $0.height < $1.height })?.url
            )
        } catch {
            return nil
        }
    }

    private static func fetchAndParseHLSMaster(url: URL, userAgent: String) async -> LumenParsedHLSMaster? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 4.5
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await session.data(for: req)
            guard !Task.isCancelled,
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let text = String(data: data, encoding: .utf8) else { return nil }

            let lines = text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            var mediaLines: [LumenHLSMediaLine] = []
            var variants: [LumenHLSVariant] = []
            var i = 0
            while i < lines.count {
                let line = lines[i]
                if line.hasPrefix("#EXT-X-MEDIA:") {
                    let resolvedLine = resolveMediaURI(line, relativeTo: url)
                    let mType = parseBareAttr("TYPE", from: resolvedLine) ?? ""
                    let grp = parseQuotedAttr("GROUP-ID", from: resolvedLine) ?? ""
                    mediaLines.append(LumenHLSMediaLine(rawLine: resolvedLine, type: mType, groupId: grp))
                } else if line.hasPrefix("#EXT-X-STREAM-INF:"), i + 1 < lines.count {
                    let next = lines[i + 1]
                    if !next.hasPrefix("#") {
                        let resolvedURI = URL(string: next, relativeTo: url)?.absoluteString ?? next
                        let (w, h) = parseResolution(from: line)
                        let bw = parseIntAttr("BANDWIDTH", from: line) ?? 0
                        let fps = parseDoubleAttr("FRAME-RATE", from: line) ?? 30.0
                        let codecs = parseQuotedAttr("CODECS", from: line) ?? ""
                        let audio = parseQuotedAttr("AUDIO", from: line) ?? ""
                        if h > 0 {
                            variants.append(LumenHLSVariant(
                                streamInfLine: line, urlString: resolvedURI,
                                width: w, height: h, bandwidth: bw, frameRate: fps,
                                codecs: codecs, audioGroup: audio
                            ))
                        }
                        i += 1
                    }
                }
                i += 1
            }

            guard !variants.isEmpty else { return nil }
            return LumenParsedHLSMaster(masterURL: url, mediaLines: mediaLines, variants: variants)
        } catch {
            return nil
        }
    }

    private static func resolveMediaURI(_ line: String, relativeTo base: URL) -> String {
        guard let r = line.range(of: "URI=\"") else { return line }
        let after = line[r.upperBound...]
        guard let end = after.firstIndex(of: "\"") else { return line }
        let raw = String(after[..<end])
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") { return line }
        guard let abs = URL(string: raw, relativeTo: base)?.absoluteString else { return line }
        return line.replacingCharacters(in: r.upperBound..<end, with: abs)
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

    private static func parseResolution(from line: String) -> (Int, Int) {
        guard let r = line.range(of: "RESOLUTION=") else { return (0, 0) }
        let parts = line[r.upperBound...].prefix { $0 != "," && $0 != " " }.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return (0, 0) }
        return (w, h)
    }

    private static func parseIntAttr(_ key: String, from line: String) -> Int? {
        guard let r = line.range(of: "\(key)=") else { return nil }
        return Int(line[r.upperBound...].prefix { $0.isNumber })
    }

    private static func parseDoubleAttr(_ key: String, from line: String) -> Double? {
        guard let r = line.range(of: "\(key)=") else { return nil }
        return Double(line[r.upperBound...].prefix { $0.isNumber || $0 == "." })
    }

    private static func parseBareAttr(_ key: String, from line: String) -> String? {
        guard let r = line.range(of: "\(key)=") else { return nil }
        return String(line[r.upperBound...].prefix { $0 != "," && $0 != " " })
    }

    private static func parseQuotedAttr(_ key: String, from line: String) -> String? {
        guard let r = line.range(of: "\(key)=\"") else { return nil }
        let rest = line[r.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }
}
