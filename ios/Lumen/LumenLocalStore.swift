import Foundation
import Combine

// MARK: - Local Watch History & Subscriptions Models (Zero Google OAuth Dependency)

struct LumenHistoryItem: Codable, Identifiable, Equatable {
    var id: String { videoId }
    let videoId: String
    var title: String
    var channelName: String
    var channelId: String
    var lastPosition: Double
    var duration: Double
    var updatedAt: Date

    var thumbnailURL: URL? {
        URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
    }

    var progressRatio: Double {
        guard duration > 1 else { return 0 }
        return min(1.0, max(0.0, lastPosition / duration))
    }
}

struct LumenSubscription: Codable, Identifiable, Equatable {
    var id: String { channelId }
    let channelId: String
    var channelName: String
    var channelHandle: String
    var avatarURLString: String
    var subscribedAt: Date
}

struct LumenRSSVideo: Identifiable, Equatable {
    var id: String { videoId }
    let videoId: String
    let title: String
    let channelName: String
    let channelId: String
    let publishedAt: Date

    var thumbnailURL: URL? {
        URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
    }
}

struct LumenQueueItem: Codable, Identifiable, Equatable {
    var id: String { videoId }
    let videoId: String
    var title: String
    var channelName: String
    var channelId: String
    var addedAt: Date

    var thumbnailURL: URL? {
        URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
    }
}

private struct LumenLocalLibraryPayload: Codable {
    var version: Int = 1
    var history: [LumenHistoryItem]
    var subscriptions: [LumenSubscription]
    var queue: [LumenQueueItem]?
}

// MARK: - Local Persistence & Free RSS Feed Store (LumenLocalStore.shared)

final class LumenLocalStore: ObservableObject {
    static let shared = LumenLocalStore()

    @Published private(set) var history: [LumenHistoryItem] = []
    @Published private(set) var subscriptions: [LumenSubscription] = []
    @Published private(set) var queue: [LumenQueueItem] = []
    @Published private(set) var subscriptionFeed: [LumenRSSVideo] = []
    @Published private(set) var isRefreshingFeed: Bool = false

    private let maxHistoryItems = 250
    private let maxFeedChannels = 50
    private let maxFeedVideos = 150
    private let fileURL: URL
    private let ioQueue = DispatchQueue(label: "com.lumen.localstore.io", qos: .utility)
    private var lastPersistDate: Date = .distantPast
    private var feedRefreshGeneration: UInt64 = 0
    private var feedRefreshTask: Task<Void, Never>?

    private func runOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func runSyncOnMain<T>(_ work: () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync(execute: work)
    }

    private init() {
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = baseDir.appendingPathComponent("Lumen", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.fileURL = folder.appendingPathComponent("lumen_local_library_v1.json")
        loadFromDisk()
    }

    // MARK: - Watch History & Exact Resume Position

    func recordProgress(
        videoId: String,
        title: String,
        channelName: String,
        channelId: String,
        position: Double,
        duration: Double,
        forcePersist: Bool = false
    ) {
        let cleanId = LumenEmbedConfig.sanitizeVideoId(videoId)
        guard !cleanId.isEmpty else { return }

        let safePos = position.isFinite ? max(0, position) : 0
        let safeDur = duration.isFinite ? max(0, duration) : 0

        runOnMain {
            if let idx = self.history.firstIndex(where: { $0.videoId == cleanId }) {
                var existing = self.history.remove(at: idx)
                if !title.isEmpty && title != "Cargando..." { existing.title = title }
                if !channelName.isEmpty && channelName != "Lumen" { existing.channelName = channelName }
                if !channelId.isEmpty { existing.channelId = channelId }
                if safePos > 0 { existing.lastPosition = safePos }
                if safeDur > 0 { existing.duration = safeDur }
                existing.updatedAt = Date()
                self.history.insert(existing, at: 0)
            } else {
                let entry = LumenHistoryItem(
                    videoId: cleanId,
                    title: title.isEmpty ? "Video" : title,
                    channelName: channelName.isEmpty ? "Lumen" : channelName,
                    channelId: channelId,
                    lastPosition: safePos,
                    duration: safeDur,
                    updatedAt: Date()
                )
                self.history.insert(entry, at: 0)
            }

            if self.history.count > self.maxHistoryItems {
                self.history = Array(self.history.prefix(self.maxHistoryItems))
            }

            let now = Date()
            if forcePersist || now.timeIntervalSince(self.lastPersistDate) >= 4.0 {
                self.lastPersistDate = now
                self.persistToDisk()
            }
        }
    }

    /// Returns exact saved playback position if the video was partially watched (5s .. 93% of duration).
    func resumePosition(for videoId: String) -> Double? {
        runSyncOnMain {
            let cleanId = LumenEmbedConfig.sanitizeVideoId(videoId)
            guard let item = history.first(where: { $0.videoId == cleanId }) else { return nil }
            guard item.lastPosition >= 5.0 else { return nil }
            if item.duration > 30 && item.lastPosition >= item.duration * 0.93 {
                return nil
            }
            return item.lastPosition
        }
    }

    func removeHistoryItem(videoId: String) {
        runOnMain {
            self.history.removeAll { $0.videoId == videoId }
            self.persistToDisk()
        }
    }

    func clearHistory() {
        runOnMain {
            self.history.removeAll()
            self.persistToDisk()
        }
    }

    // MARK: - Manual Play Queue (Autoplay Next Without Login)

    func enqueue(videoId: String, title: String, channelName: String, channelId: String) {
        let cleanId = LumenEmbedConfig.sanitizeVideoId(videoId)
        guard !cleanId.isEmpty else { return }
        let item = LumenQueueItem(
            videoId: cleanId,
            title: title.isEmpty ? "Video" : title,
            channelName: channelName.isEmpty ? "Lumen" : channelName,
            channelId: channelId,
            addedAt: Date()
        )
        runOnMain {
            // De-duplicate: a video already queued is not appended twice.
            if !self.queue.contains(where: { $0.videoId == cleanId }) {
                self.queue.append(item)
                self.persistToDisk()
            }
        }
    }

    func removeFromQueue(videoId: String) {
        runOnMain {
            self.queue.removeAll { $0.videoId == videoId }
            self.persistToDisk()
        }
    }

    func clearQueue() {
        runOnMain {
            self.queue.removeAll()
            self.persistToDisk()
        }
    }

    /// Pops the next item (FIFO) and persists. Safe from any thread; mutates on main.
    func dequeueNext() -> LumenQueueItem? {
        runSyncOnMain {
            guard !queue.isEmpty else { return nil }
            let item = queue.removeFirst()
            persistToDisk()
            return item
        }
    }

    // MARK: - Local Subscriptions (Works Without Google Login)

    func isSubscribed(channelId: String, channelName: String = "") -> Bool {
        runSyncOnMain {
            let trimmedId = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedId.isEmpty {
                return subscriptions.contains { $0.channelId == trimmedId }
            }
            let trimmedName = channelName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmedName.isEmpty else { return false }
            let localId = "local:\(trimmedName)"
            return subscriptions.contains {
                $0.channelId == localId || $0.channelName.lowercased() == trimmedName
            }
        }
    }

    @discardableResult
    func toggleSubscription(
        channelId: String,
        channelName: String,
        channelHandle: String = "",
        avatarURLString: String = ""
    ) -> Bool {
        runSyncOnMain {
            let trimmedId = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanName = channelName.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerName = cleanName.lowercased()
            let hasExplicitId = !trimmedId.isEmpty
            let effectiveId = hasExplicitId ? trimmedId : "local:\(lowerName)"
            guard !effectiveId.isEmpty && !cleanName.isEmpty else { return false }

            let matchIndex: Int?
            if hasExplicitId {
                matchIndex = subscriptions.firstIndex { $0.channelId == trimmedId }
            } else {
                matchIndex = subscriptions.firstIndex {
                    $0.channelId == effectiveId || $0.channelName.lowercased() == lowerName
                }
            }

            if let idx = matchIndex {
                let removed = subscriptions.remove(at: idx)
                subscriptionFeed.removeAll { $0.channelId == removed.channelId }
                persistToDisk()
                return false
            } else {
                if hasExplicitId {
                    // Upgrade any previous name-only local entry for the same channel name.
                    let legacyLocalId = "local:\(lowerName)"
                    subscriptions.removeAll { $0.channelId == legacyLocalId }
                }
                let sub = LumenSubscription(
                    channelId: effectiveId,
                    channelName: cleanName,
                    channelHandle: channelHandle,
                    avatarURLString: avatarURLString,
                    subscribedAt: Date()
                )
                subscriptions.insert(sub, at: 0)
                persistToDisk()
                if effectiveId.hasPrefix("UC") {
                    refreshSubscriptionFeed()
                }
                return true
            }
        }
    }

    func unsubscribe(channelId: String) {
        runOnMain {
            self.subscriptions.removeAll { $0.channelId == channelId }
            self.subscriptionFeed.removeAll { $0.channelId == channelId }
            self.persistToDisk()
        }
    }

    // MARK: - Free Public YouTube RSS Feed Aggregator (Zero API Keys / Zero OAuth Cookies)

    func refreshSubscriptionFeed() {
        runOnMain {
            self.feedRefreshTask?.cancel()
            self.feedRefreshGeneration &+= 1
            let generation = self.feedRefreshGeneration

            let ucChannels = self.subscriptions.filter { $0.channelId.hasPrefix("UC") }
            guard !ucChannels.isEmpty else {
                self.subscriptionFeed = []
                self.isRefreshingFeed = false
                self.feedRefreshTask = nil
                return
            }

            self.isRefreshingFeed = true
            let channelsToFetch = Array(ucChannels.prefix(self.maxFeedChannels))
            let maxVideos = self.maxFeedVideos

            self.feedRefreshTask = Task { [weak self] in
                var collected: [LumenRSSVideo] = []
                let maxConcurrent = 8
                await withTaskGroup(of: [LumenRSSVideo].self) { group in
                    var nextIndex = 0
                    let initialCount = min(maxConcurrent, channelsToFetch.count)
                    while nextIndex < initialCount {
                        let sub = channelsToFetch[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            await Self.fetchChannelRSS(channelId: sub.channelId, fallbackName: sub.channelName)
                        }
                    }
                    for await batch in group {
                        if Task.isCancelled { break }
                        collected.append(contentsOf: batch)
                        if nextIndex < channelsToFetch.count {
                            let sub = channelsToFetch[nextIndex]
                            nextIndex += 1
                            group.addTask {
                                await Self.fetchChannelRSS(channelId: sub.channelId, fallbackName: sub.channelName)
                            }
                        }
                    }
                }
                guard !Task.isCancelled, let store = self else { return }
                let sorted = collected.sorted { $0.publishedAt > $1.publishedAt }
                await MainActor.run {
                    guard !Task.isCancelled, store.feedRefreshGeneration == generation else {
                        return
                    }
                    let activeIds = Set(store.subscriptions.map { $0.channelId })
                    let filtered = sorted.filter { activeIds.contains($0.channelId) }
                    store.subscriptionFeed = Array(filtered.prefix(maxVideos))
                    store.isRefreshingFeed = false
                    store.feedRefreshTask = nil
                }
            }
        }
    }

    private static func fetchChannelRSS(channelId: String, fallbackName: String) async -> [LumenRSSVideo] {
        guard let url = URL(string: "https://www.youtube.com/feeds/videos.xml?channel_id=\(channelId)") else {
            return []
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6.0
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }
            let parser = LumenYouTubeRSSParser(channelId: channelId, fallbackChannelName: fallbackName)
            return parser.parse(data: data)
        } catch {
            return []
        }
    }

    // MARK: - Disk Persistence (Atomic JSON)

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(LumenLocalLibraryPayload.self, from: data) else {
            return
        }
        self.history = payload.history
        self.subscriptions = payload.subscriptions
        self.queue = payload.queue ?? []
    }

    private func persistToDisk() {
        let payload = LumenLocalLibraryPayload(history: history, subscriptions: subscriptions, queue: queue)
        let targetURL = fileURL
        ioQueue.async {
            guard let data = try? JSONEncoder().encode(payload) else { return }
            try? data.write(to: targetURL, options: .atomic)
        }
    }

    func exportJSONString() -> String? {
        let payload = LumenLocalLibraryPayload(history: history, subscriptions: subscriptions, queue: queue)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(payload) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Native XMLParser for Public YouTube Channel RSS Feeds

private final class LumenYouTubeRSSParser: NSObject, XMLParserDelegate {
    private let channelId: String
    private let fallbackChannelName: String
    private var videos: [LumenRSSVideo] = []

    private var inEntry = false
    private var currentText = ""

    private var entryVideoId = ""
    private var entryTitle = ""
    private var entryAuthor = ""
    private var entryPublished = ""

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoFallbackFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    init(channelId: String, fallbackChannelName: String) {
        self.channelId = channelId
        self.fallbackChannelName = fallbackChannelName
    }

    func parse(data: Data) -> [LumenRSSVideo] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return videos
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""
        if elementName == "entry" {
            inEntry = true
            entryVideoId = ""
            entryTitle = ""
            entryAuthor = ""
            entryPublished = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inEntry {
            currentText += string
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard inEntry else { return }
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        switch elementName {
        case "yt:videoId":
            entryVideoId = trimmed
        case "title":
            entryTitle = trimmed
        case "name":
            if entryAuthor.isEmpty { entryAuthor = trimmed }
        case "published":
            entryPublished = trimmed
        case "entry":
            inEntry = false
            if !entryVideoId.isEmpty {
                let date = Self.isoFormatter.date(from: entryPublished)
                    ?? Self.isoFallbackFormatter.date(from: entryPublished)
                    ?? .distantPast
                videos.append(LumenRSSVideo(
                    videoId: entryVideoId,
                    title: entryTitle.isEmpty ? "Video" : entryTitle,
                    channelName: entryAuthor.isEmpty ? fallbackChannelName : entryAuthor,
                    channelId: channelId,
                    publishedAt: date
                ))
            }
        default:
            break
        }
    }
}
