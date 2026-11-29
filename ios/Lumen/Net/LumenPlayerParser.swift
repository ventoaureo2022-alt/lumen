import Foundation

/// One media format returned by the InnerTube `player` endpoint.
struct LumenMediaFormat: Equatable {
    let itag: Int
    let mimeType: String
    let codecs: String
    let url: URL?
    let height: Int
    let width: Int
    let audioQuality: String?
    let contentLength: Int64
    let bitrate: Int
    let fps: Int

    var hasVideo: Bool { height > 0 }
    var hasAudio: Bool { audioQuality != nil }
    var isMuxed: Bool { hasVideo && hasAudio }
    var isH264: Bool { codecsLowercased.hasPrefix("avc1") }
    var isH265: Bool { codecsLowercased.hasPrefix("hvc1") || codecsLowercased.hasPrefix("hev1") }
    var isAV1: Bool { codecsLowercased.hasPrefix("av01") }
    var isVP9: Bool { codecsLowercased.hasPrefix("vp09") }
    var isAAC: Bool { codecsLowercased.hasPrefix("mp4a") }
    var isOpus: Bool { codecsLowercased.hasPrefix("opus") }

    private var codecsLowercased: String { codecs.lowercased() }

    /// AVFoundation on iOS decodes H.264 and HEVC reliably; everything else is a coin flip.
    var isPlayableByAVFoundation: Bool {
        if hasVideo { return isH264 || isH265 }
        return isAAC
    }
}

/// Parsed `player` response.
struct LumenPlayerData {
    let videoId: String
    let title: String
    let author: String
    let channelId: String
    let lengthSeconds: Double
    let isLive: Bool
    let viewCount: Int64
    let publishDate: String
    let playabilityStatus: String
    let playabilityReason: String
    let formats: [LumenMediaFormat]
    let hlsManifestURL: URL?
    let expiresInSeconds: Double
    let captions: [LumenCaptionTrack]
    let clientUsed: String
}

enum LumenPlayerParser {

    static func parse(_ json: LumenJSON, fallbackVideoId: String, clientUsed: String) throws -> LumenPlayerData {
        let status = json.path("playabilityStatus.status")?.stringValue ?? "UNKNOWN"
        let reason = json.path("playabilityStatus.reason")?.stringValue ?? ""
        if status != "OK" {
            let detail = reason.isEmpty ? status : reason
            throw LumenError.playability(detail)
        }

        let details = json["videoDetails"]
        let videoId = details?.string("videoId") ?? fallbackVideoId
        let streaming = json["streamingData"]

        var formats: [LumenMediaFormat] = []
        if let direct = streaming?.array("formats") {
            formats.append(contentsOf: direct.compactMap { format(from: $0) })
        }
        if let adaptive = streaming?.array("adaptiveFormats") {
            formats.append(contentsOf: adaptive.compactMap { format(from: $0) })
        }

        let hlsString = streaming?.string("hlsManifestUrl")
        let hlsURL = hlsString.flatMap { URL(string: $0) }
        let expires = streaming?.number("expiresInSeconds") ?? 0

        var captions: [LumenCaptionTrack] = []
        if let tracks = json.path("captions.playerCaptionsTracklistRenderer.captionTracks")?.arrayValue {
            for track in tracks {
                let node = LumenJSON(track)
                guard let base = node.string("baseUrl"), let url = URL(string: base) else { continue }
                let language = node.string("languageCode") ?? "und"
                var name = node.pathString("name.simpleText") ?? language
                if let runs = node.path("name.runs")?.arrayValue, let first = runs.first {
                    if let text = LumenJSON(first).string("text"), !text.isEmpty {
                        name = text
                    }
                }
                let isAuto = (node.string("kind") ?? "") == "asr"
                captions.append(LumenCaptionTrack(
                    id: "\(language)-\(captions.count)",
                    languageCode: language,
                    name: name,
                    baseURL: url,
                    isAutomatic: isAuto
                ))
            }
        }

        let length = details?.number("lengthSeconds") ?? 0
        let live = details?.bool("isLiveContent") ?? false
        let views = Int64(details?.string("viewCount") ?? "") ?? Int64(details?.number("viewCount") ?? 0)
        let publish = json.pathString("microformat.playerMicroformatRenderer.publishDate") ?? ""

        return LumenPlayerData(
            videoId: videoId,
            title: details?.string("title") ?? "Video \(videoId)",
            author: details?.string("author") ?? "",
            channelId: details?.string("channelId") ?? "",
            lengthSeconds: length,
            isLive: live,
            viewCount: views,
            publishDate: publish,
            playabilityStatus: status,
            playabilityReason: reason,
            formats: formats,
            hlsManifestURL: hlsURL,
            expiresInSeconds: expires,
            captions: captions,
            clientUsed: clientUsed
        )
    }

    static func format(from node: LumenJSON) -> LumenMediaFormat? {
        guard let itag = node.int("itag") else { return nil }
        let mime = node.string("mimeType") ?? ""
        let codecs = LumenText.firstMatch("codecs=\"([^\"]+)\"", in: mime) ?? ""
        let urlString = node.string("url") ?? ""
        let url = urlString.isEmpty ? nil : URL(string: urlString)
        // Signed/ciphered formats are skipped: we always request clients that hand out plain URLs.
        if url == nil, node.path("signatureCipher") != nil || node.path("cipher") != nil {
            return nil
        }
        return LumenMediaFormat(
            itag: itag,
            mimeType: mime.components(separatedBy: ";").first ?? mime,
            codecs: codecs,
            url: url,
            height: node.int("height") ?? 0,
            width: node.int("width") ?? 0,
            audioQuality: node.string("audioQuality"),
            contentLength: Int64(node.string("contentLength") ?? "") ?? Int64(node.number("contentLength") ?? 0),
            bitrate: node.int("bitrate") ?? 0,
            fps: node.int("fps") ?? 0
        )
    }
}

// MARK: - Stream resolution

enum LumenStreamResolver {

    /// Turns a parsed player response into something AVFoundation can actually play.
    static func plan(from data: LumenPlayerData, quality: LumenQuality, preferHLS: Bool) throws -> LumenPlaybackPlan {
        let pipeable = data.formats.filter { $0.url != nil }

        let videoHeights = pipeable.filter { $0.hasVideo && $0.isH264 }.map { $0.height }.filter { $0 > 0 }
        let heights = Array(Set(videoHeights)).sorted()

        // 1) HLS: adaptive, native PiP/AirPlay/captions, best possible path.
        if preferHLS, let hls = data.hlsManifestURL, data.isLive || !videoHeights.isEmpty {
            return LumenPlaybackPlan(
                videoId: data.videoId,
                title: data.title,
                author: data.author,
                lengthSeconds: data.lengthSeconds,
                isLive: data.isLive,
                kind: .hls(masterURL: hls),
                availableHeights: heights,
                client: data.clientUsed,
                expiresAt: expiry(from: data),
                captions: data.captions
            )
        }

        // 2) Live without HLS cannot be played by AVPlayer (chunked DVR URLs only).
        if data.isLive {
            throw LumenError.unsupported("directo sin manifiesto HLS")
        }

        // 3) Progressive H.264 video + AAC audio, muxed by AVPlayer.
        if let video = bestVideo(pool: pipeable, cap: quality.maxHeight),
           let videoURL = video.url {
            let audio = bestAudio(pool: pipeable)
            return LumenPlaybackPlan(
                videoId: data.videoId,
                title: data.title,
                author: data.author,
                lengthSeconds: data.lengthSeconds,
                isLive: data.isLive,
                kind: .adaptive(videoURL: videoURL, audioURL: audio?.url),
                availableHeights: heights,
                client: data.clientUsed,
                expiresAt: expiry(from: data),
                captions: data.captions
            )
        }

        // 4) Old-school muxed file (360p / 720p single MP4).
        if let muxed = pipeable.first(where: { $0.isMuxed && $0.isPlayableByAVFoundation && $0.url != nil }),
           let url = muxed.url {
            return LumenPlaybackPlan(
                videoId: data.videoId,
                title: data.title,
                author: data.author,
                lengthSeconds: data.lengthSeconds,
                isLive: data.isLive,
                kind: .muxed(url: url),
                availableHeights: heights,
                client: data.clientUsed,
                expiresAt: expiry(from: data),
                captions: data.captions
            )
        }

        throw LumenError.noPlayableStream
    }

    static func bestVideo(pool: [LumenMediaFormat], cap: Int) -> LumenMediaFormat? {
        let candidates = pool.filter { $0.hasVideo && !$0.hasAudio && $0.isH264 && $0.url != nil }
        let withinCap = candidates.filter { $0.height <= cap }
        if let best = withinCap.max(by: { $0.height == $1.height ? $0.bitrate < $1.bitrate : $0.height < $1.height }) {
            return best
        }
        return candidates.min(by: { $0.height < $1.height })
    }

    static func bestAudio(pool: [LumenMediaFormat]) -> LumenMediaFormat? {
        let candidates = pool.filter { $0.hasAudio && !$0.hasVideo && $0.isAAC && $0.url != nil }
        return candidates.max(by: { $0.bitrate < $1.bitrate })
    }

    static func expiry(from data: LumenPlayerData) -> Date? {
        guard data.expiresInSeconds > 0 else { return nil }
        return Date().addingTimeInterval(data.expiresInSeconds)
    }
}
