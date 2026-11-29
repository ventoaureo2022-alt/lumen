import Foundation

// LUMEN 6.0 - foundational value types shared by every layer.
// Pure Foundation: this file is also compiled by the CI host harness on macOS.

// MARK: - Workspace marker

enum LumenBuild {
    /// Bumped by hand when the media pipeline contract changes.
    /// The CI greps for this exact literal inside the packaged binary.
    static let pipelineMarker = "lumen-native-pipeline-v1"
    static let buildNumber = "61"
    static let marketingVersion = "6.0.0"
}

// MARK: - Quality

enum LumenQuality: String, Codable, CaseIterable, Identifiable {
    case auto
    case p2160
    case p1440
    case p1080
    case p720
    case p480
    case p360
    case p240

    var id: String { rawValue }

    var maxHeight: Int {
        switch self {
        case .auto: return 2160
        case .p2160: return 2160
        case .p1440: return 1440
        case .p1080: return 1080
        case .p720: return 720
        case .p480: return 480
        case .p360: return 360
        case .p240: return 240
        }
    }

    /// nil means "let AVPlayer adapt freely".
    var pinnedHeight: Int? {
        self == .auto ? nil : maxHeight
    }

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .p2160: return "2160p"
        case .p1440: return "1440p"
        case .p1080: return "1080p"
        case .p720: return "720p"
        case .p480: return "480p"
        case .p360: return "360p"
        case .p240: return "240p"
        }
    }
}

// MARK: - Feed items

struct LumenVideo: Codable, Identifiable, Hashable {
    let id: String
    var title: String
    var channelId: String?
    var channelName: String?
    var durationSeconds: Double?
    var viewCountText: String?
    var publishedText: String?
    var isLive: Bool
    var isShort: Bool
    var source: String

    init(
        id: String,
        title: String,
        channelId: String? = nil,
        channelName: String? = nil,
        durationSeconds: Double? = nil,
        viewCountText: String? = nil,
        publishedText: String? = nil,
        isLive: Bool = false,
        isShort: Bool = false,
        source: String = "unknown"
    ) {
        self.id = id
        self.title = title.isEmpty ? id : title
        self.channelId = channelId
        self.channelName = channelName
        self.durationSeconds = durationSeconds
        self.viewCountText = viewCountText
        self.publishedText = publishedText
        self.isLive = isLive
        self.isShort = isShort
        self.source = source
    }

    var thumbnailURL: URL? { LumenURL.thumbnail(videoId: id) }

    var durationLabel: String {
        if isLive { return "EN DIRECTO" }
        guard let d = durationSeconds, d > 0 else { return "" }
        return LumenFormat.duration(d)
    }
}

struct LumenChannel: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var handle: String?
    var subscribedAt: Date

    init(id: String, name: String, handle: String? = nil, subscribedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.handle = handle
        self.subscribedAt = subscribedAt
    }

    var rssURL: URL? {
        URL(string: "https://www.youtube.com/feeds/videos.xml?channel_id=\(id)")
    }
}

struct LumenQueueItem: Codable, Identifiable, Hashable {
    var id: String { videoId }
    let videoId: String
    var title: String
    var channelName: String?
    var durationSeconds: Double?
    var addedAt: Date

    init(videoId: String, title: String, channelName: String? = nil, durationSeconds: Double? = nil, addedAt: Date = Date()) {
        self.videoId = videoId
        self.title = title
        self.channelName = channelName
        self.durationSeconds = durationSeconds
        self.addedAt = addedAt
    }
}

struct LumenHistoryEntry: Codable, Identifiable, Hashable {
    var id: String { videoId }
    let videoId: String
    var title: String
    var channelName: String?
    var channelId: String?
    var position: Double
    var duration: Double
    var updatedAt: Date
    var completed: Bool
    var isShort: Bool

    var progressFraction: Double {
        guard duration > 1 else { return 0 }
        return min(1, max(0, position / duration))
    }

    var isFinished: Bool { completed || (duration > 120 && progressFraction > 0.95) }
}

// MARK: - Settings

struct LumenSettings: Codable, Equatable {
    var maxQuality: LumenQuality = .auto
    var defaultSpeed: Double = 1.0
    var autoPlayNext: Bool = true
    var backgroundAudio: Bool = true
    var autoPictureInPicture: Bool = true
    var saveWatchHistory: Bool = true
    var resumePlayback: Bool = true
    var preferHLS: Bool = true
    var autoplayShorts: Bool = true
    var doubleTapSeconds: Int = 10

    static let `default` = LumenSettings()
}

// MARK: - Playback plan

enum LumenStreamKind: Equatable {
    /// Adaptive HLS: AVPlayer picks the bitrate (best quality path).
    case hls(masterURL: URL)
    /// Separate video-only and audio-only progressive MP4 (muxed by AVPlayer via composition).
    case adaptive(videoURL: URL, audioURL: URL?)
    /// Single progressive file that already contains both tracks.
    case muxed(url: URL)
}

struct LumenCaptionTrack: Identifiable, Equatable {
    let id: String
    let languageCode: String
    let name: String
    let baseURL: URL
    let isAutomatic: Bool
}

struct LumenPlaybackPlan: Equatable {
    let videoId: String
    let title: String
    let author: String
    let lengthSeconds: Double
    let isLive: Bool
    let kind: LumenStreamKind
    let availableHeights: [Int]
    let client: String
    let expiresAt: Date?
    let captions: [LumenCaptionTrack]

    var availableHeightLabels: [String] {
        availableHeights.sorted(by: >).map { "\($0)p" }
    }
}

// MARK: - Player state

enum LumenPlayerPhase: Equatable {
    case idle
    case resolving
    case loading
    case playing
    case paused
    case buffering
    case ended
    case failed(String)
    case liveCatchup
}

enum LumenLoadHint: String {
    case feed
    case search
    case related
    case channel
    case queue
    case shorts
    case url
}

// MARK: - Errors

enum LumenError: LocalizedError, Equatable {
    case http(status: Int, url: String)
    case network(String)
    case parse(String)
    case playability(String)
    case noPlayableStream
    case expired
    case cancelled
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case let .http(status, url):
            return "HTTP \(status) en \(LumenFormat.shortHost(url))"
        case let .network(message):
            return "Red: \(message)"
        case let .parse(message):
            return "Respuesta no valida: \(message)"
        case let .playability(reason):
            return "YouTube no permite reproducir: \(reason)"
        case .noPlayableStream:
            return "Este video no tiene ningun formato compatible"
        case .expired:
            return "Los enlaces han caducado; se reintenta"
        case .cancelled:
            return "Cancelado"
        case let .unsupported(detail):
            return "No soportado: \(detail)"
        }
    }

    var canRetry: Bool {
        switch self {
        case .expired, .network, .http:
            return true
        default:
            return false
        }
    }
}

// MARK: - URL helpers

enum LumenURL {
    static func thumbnail(videoId: String) -> URL? {
        URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
    }

    static func largeThumbnail(videoId: String) -> URL? {
        URL(string: "https://i.ytimg.com/vi/\(videoId)/maxresdefault.jpg")
    }

    static func watch(videoId: String) -> URL? {
        URL(string: "https://www.youtube.com/watch?v=\(videoId)")
    }

    static func channel(channelId: String) -> URL? {
        URL(string: "https://www.youtube.com/channel/\(channelId)")
    }

    /// Extracts a video id from any common YouTube URL shape.
    static func videoId(from string: String) -> String? {
        let patterns = [
            "(?:v=|/v/)([A-Za-z0-9_-]{11})",
            "/shorts/([A-Za-z0-9_-]{11})",
            "youtu\\.be/([A-Za-z0-9_-]{11})",
            "/embed/([A-Za-z0-9_-]{11})",
            "/live/([A-Za-z0-9_-]{11})",
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(string.startIndex..., in: string)
                if let match = regex.firstMatch(in: string, range: range),
                   match.numberOfRanges > 1,
                   let r = Range(match.range(at: 1), in: string) {
                    return String(string[r])
                }
            }
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count == 11, trimmed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) {
            return trimmed
        }
        return nil
    }

    static func channelId(from string: String) -> String? {
        if let regex = try? NSRegularExpression(pattern: "/channel/(UC[A-Za-z0-9_-]{22})") {
            let range = NSRange(string.startIndex..., in: string)
            if let match = regex.firstMatch(in: string, range: range),
               let r = Range(match.range(at: 1), in: string) {
                return String(string[r])
            }
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("UC"), trimmed.count == 24 {
            return trimmed
        }
        return nil
    }
}

// MARK: - Feed page

struct LumenFeedPage: Equatable {
    var items: [LumenVideo]
    var continuation: String?
    var shelfTitle: String?

    static let empty = LumenFeedPage(items: [], continuation: nil, shelfTitle: nil)
}
