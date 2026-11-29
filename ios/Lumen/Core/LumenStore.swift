import Foundation
#if canImport(Combine)
import Combine
#endif

/// Local-only persistence: subscriptions, history, queue, watch later, feed cache
/// and settings. No account, no Google login, no cloud. JSON on the app sandbox.
final class LumenStore: ObservableObject {

    struct Snapshot: Codable {
        var settings: LumenSettings = .default
        var subscriptions: [LumenChannel] = []
        var history: [LumenHistoryEntry] = []
        var queue: [LumenQueueItem] = []
        var watchLater: [LumenQueueItem] = []
        var recentSearches: [String] = []
        var feedCache: [String: CachedFeed] = [:]
        var schema = 2
    }

    struct CachedFeed: Codable {
        var videos: [LumenVideo]
        var updatedAt: Date
    }

    static let historyLimit = 500
    static let queueLimit = 200
    static let searchLimit = 12
    static let feedCacheLimit = 40

    @Published private(set) var settings: LumenSettings
    @Published private(set) var subscriptions: [LumenChannel]
    @Published private(set) var history: [LumenHistoryEntry]
    @Published private(set) var queue: [LumenQueueItem]
    @Published private(set) var watchLater: [LumenQueueItem]
    @Published private(set) var recentSearches: [String]

    private var feedCache: [String: CachedFeed]
    private let root: URL
    private let stateURL: URL
    private var saveWork: DispatchWorkItem?
    private let fileQueue = DispatchQueue(label: "com.lumen.store.io")
    private let diag: LumenDiag

    // MARK: init

    init(root: URL? = nil, diag: LumenDiag = .shared) {
        let directory = root ?? LumenStore.defaultRoot()
        self.root = directory
        self.diag = diag
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.stateURL = directory.appendingPathComponent("state.json")

        if let data = try? Data(contentsOf: stateURL),
           let snapshot = try? JSONDecoder.lumen.decode(Snapshot.self, from: data) {
            settings = snapshot.settings
            subscriptions = snapshot.subscriptions
            history = snapshot.history
            queue = snapshot.queue
            watchLater = snapshot.watchLater
            recentSearches = snapshot.recentSearches
            feedCache = snapshot.feedCache
            diag.log("store", "estado cargado: subs=\(subscriptions.count) hist=\(history.count) cola=\(queue.count)")
        } else {
            settings = .default
            subscriptions = []
            history = []
            queue = []
            watchLater = []
            recentSearches = []
            feedCache = [:]
            diag.log("store", "estado nuevo en \(directory.path)")
        }
    }

    static func defaultRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Lumen", isDirectory: true)
    }

    // MARK: persistence

    private func currentSnapshot() -> Snapshot {
        var snapshot = Snapshot()
        snapshot.settings = settings
        snapshot.subscriptions = subscriptions
        snapshot.history = history
        snapshot.queue = queue
        snapshot.watchLater = watchLater
        snapshot.recentSearches = recentSearches
        snapshot.feedCache = feedCache
        return snapshot
    }

    func flush() {
        saveWork?.cancel()
        saveWork = nil
        let snapshot = currentSnapshot()
        let url = stateURL
        do {
            let data = try JSONEncoder.lumen.encode(snapshot)
            try data.write(to: url, options: [.atomic])
        } catch {
            diag.log("store", "no se pudo guardar: \(error.localizedDescription)", isError: true)
        }
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.flush()
        }
        saveWork = work
        fileQueue.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    // MARK: settings

    func updateSettings(_ transform: (inout LumenSettings) -> Void) {
        var copy = settings
        transform(&copy)
        settings = copy
        scheduleSave()
    }

    func resetSettings() {
        settings = .default
        scheduleSave()
    }

    // MARK: subscriptions

    var subscribedChannelIDs: Set<String> {
        Set(subscriptions.map { $0.id })
    }

    func isSubscribed(channelId: String) -> Bool {
        subscriptions.contains { $0.id == channelId }
    }

    @discardableResult
    func toggleSubscription(_ channel: LumenChannel) -> Bool {
        if isSubscribed(channelId: channel.id) {
            subscriptions.removeAll { $0.id == channel.id }
            diag.log("subs", "baja de \(channel.name)")
            scheduleSave()
            return false
        }
        subscriptions.insert(channel, at: 0)
        diag.log("subs", "alta de \(channel.name) (\(channel.id))")
        scheduleSave()
        return true
    }

    func removeSubscription(channelId: String) {
        subscriptions.removeAll { $0.id == channelId }
        scheduleSave()
    }

    func cachedVideos(channelId: String) -> [LumenVideo]? {
        feedCache[channelId]?.videos
    }

    func storeFeed(channelId: String, videos: [LumenVideo]) {
        guard !videos.isEmpty else { return }
        feedCache[channelId] = CachedFeed(videos: videos, updatedAt: Date())
        if feedCache.count > LumenStore.feedCacheLimit {
            let sorted = feedCache.sorted { $0.value.updatedAt > $1.value.updatedAt }
            feedCache = Dictionary(uniqueKeysWithValues: sorted.prefix(LumenStore.feedCacheLimit).map { ($0.key, $0.value) })
        }
        scheduleSave()
    }

    // MARK: history

    func recordProgress(
        videoId: String,
        title: String,
        channelName: String?,
        channelId: String?,
        position: Double,
        duration: Double,
        isShort: Bool = false,
        forceCompleted: Bool = false
    ) {
        guard settings.saveWatchHistory else { return }
        let completed = forceCompleted || (duration > 120 && position / max(duration, 1) > 0.95)
        if let index = history.firstIndex(where: { $0.videoId == videoId }) {
            var entry = history[index]
            entry.title = title
            entry.channelName = channelName ?? entry.channelName
            entry.channelId = channelId ?? entry.channelId
            entry.position = position
            entry.duration = max(duration, entry.duration)
            entry.updatedAt = Date()
            entry.completed = completed
            entry.isShort = isShort
            history.remove(at: index)
            history.insert(entry, at: 0)
        } else {
            let entry = LumenHistoryEntry(
                videoId: videoId,
                title: title,
                channelName: channelName,
                channelId: channelId,
                position: position,
                duration: duration,
                updatedAt: Date(),
                completed: completed,
                isShort: isShort
            )
            history.insert(entry, at: 0)
        }
        if history.count > LumenStore.historyLimit {
            history.removeLast(history.count - LumenStore.historyLimit)
        }
        scheduleSave()
    }

    func resumePosition(for videoId: String) -> Double? {
        guard settings.resumePlayback else { return nil }
        guard let entry = history.first(where: { $0.videoId == videoId }) else { return nil }
        guard !entry.completed, entry.position > 8 else { return nil }
        if entry.duration > 60, entry.position / entry.duration > 0.96 { return nil }
        return entry.position
    }

    func removeHistory(videoId: String) {
        history.removeAll { $0.videoId == videoId }
        scheduleSave()
    }

    func clearHistory() {
        history.removeAll()
        scheduleSave()
    }

    var continueWatching: [LumenHistoryEntry] {
        history.filter { !$0.completed && $0.position > 15 && $0.duration > 0 }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: queue

    func enqueue(_ item: LumenQueueItem) {
        if let index = queue.firstIndex(where: { $0.videoId == item.videoId }) {
            let existing = queue.remove(at: index)
            queue.append(existing)
        } else {
            queue.append(item)
        }
        if queue.count > LumenStore.queueLimit { queue.removeFirst(queue.count - LumenStore.queueLimit) }
        diag.log("cola", "encolado \(item.videoId) (\(queue.count) en cola)")
        scheduleSave()
    }

    func enqueue(contentsOf items: [LumenQueueItem]) {
        for item in items where !queue.contains(where: { $0.videoId == item.videoId }) {
            queue.append(item)
        }
        if queue.count > LumenStore.queueLimit { queue.removeFirst(queue.count - LumenStore.queueLimit) }
        scheduleSave()
    }

    func dequeueNext() -> LumenQueueItem? {
        guard !queue.isEmpty else { return nil }
        let item = queue.removeFirst()
        scheduleSave()
        diag.log("cola", "siguiente de la cola: \(item.videoId)")
        return item
    }

    func removeFromQueue(videoId: String) {
        queue.removeAll { $0.videoId == videoId }
        scheduleSave()
    }

    func moveInQueue(from source: Int, to destination: Int) {
        guard queue.indices.contains(source) else { return }
        let item = queue.remove(at: source)
        let target = max(0, min(destination, queue.count))
        queue.insert(item, at: target)
        scheduleSave()
    }

    func clearQueue() {
        queue.removeAll()
        scheduleSave()
    }

    func isInQueue(videoId: String) -> Bool {
        queue.contains { $0.videoId == videoId }
    }

    // MARK: watch later

    func isInWatchLater(videoId: String) -> Bool {
        watchLater.contains { $0.videoId == videoId }
    }

    @discardableResult
    func toggleWatchLater(_ item: LumenQueueItem) -> Bool {
        if isInWatchLater(videoId: item.videoId) {
            watchLater.removeAll { $0.videoId == item.videoId }
            scheduleSave()
            return false
        }
        watchLater.insert(item, at: 0)
        scheduleSave()
        return true
    }

    func clearWatchLater() {
        watchLater.removeAll()
        scheduleSave()
    }

    // MARK: searches

    func addSearch(_ term: String) {
        let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count > 1 else { return }
        recentSearches.removeAll { $0.caseInsensitiveCompare(clean) == .orderedSame }
        recentSearches.insert(clean, at: 0)
        if recentSearches.count > LumenStore.searchLimit {
            recentSearches.removeLast(recentSearches.count - LumenStore.searchLimit)
        }
        scheduleSave()
    }

    func clearSearches() {
        recentSearches.removeAll()
        scheduleSave()
    }

    // MARK: stats / maintenance

    var storageBytes: Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for file in files {
            if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    func resetEverything() {
        settings = .default
        subscriptions = []
        history = []
        queue = []
        watchLater = []
        recentSearches = []
        feedCache = [:]
        flush()
        diag.log("store", "todos los datos locales borrados")
    }

    func clearFeedCache() {
        feedCache.removeAll()
        scheduleSave()
        diag.log("store", "cache de feeds borrada")
    }
}

// MARK: - Coders

extension JSONEncoder {
    static var lumen: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var lumen: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
