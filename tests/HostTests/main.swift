import Foundation

// Host-side test harness for LUMEN. Compiled by CI with the same pure/*.swift sources
// the iOS app uses, so parser/resolver/store/playlist logic is executed for real.
// Exit code != 0 means a gate failed.

var failures = 0
var checks = 0

func check(_ label: String, _ condition: Bool, _ detail: String = "") {
    checks += 1
    if condition {
        print("PASS  \(label)")
    } else {
        failures += 1
        print("FAIL  \(label)\(detail.isEmpty ? "" : " -> \(detail)")")
    }
}

func checkEqual<T: Equatable>(_ label: String, _ value: T, _ expected: T) {
    check(label, value == expected, "esperado=\(expected) obtenido=\(value)")
}

let environment = ProcessInfo.processInfo.environment
let fixturesRoot = URL(fileURLWithPath: environment["LUMEN_FIXTURES"] ?? "tests/Fixtures")

func fixtureData(_ name: String) -> Data? {
    try? Data(contentsOf: fixturesRoot.appendingPathComponent(name))
}

func fixtureText(_ name: String) -> String? {
    fixtureData(name).flatMap { String(data: $0, encoding: .utf8) }
}

func fetchSynchronously(_ url: URL, timeout: TimeInterval = 6) -> String? {
    let semaphore = DispatchSemaphore(value: 0)
    var result: String?
    var request = URLRequest(url: url)
    request.timeoutInterval = timeout
    let task = URLSession.shared.dataTask(with: request) { data, _, _ in
        if let data { result = String(data: data, encoding: .utf8) }
        semaphore.signal()
    }
    task.resume()
    _ = semaphore.wait(timeout: .now() + timeout + 2)
    return result
}

print("=== LUMEN host tests ===")
print("fixtures: \(fixturesRoot.path)")

// MARK: - 1. JSON tree

if let data = fixtureData("player_vod_ios.json"), let json = try? LumenJSON.parse(data) {
    check("json.status", json.path("playabilityStatus.status")?.stringValue == "OK")
    check("json.title", (json.pathString("videoDetails.title") ?? "").count > 3)
    check("json.findAll", json.findAll("adaptiveFormats").count >= 1)
} else {
    check("json.fixture.load", false, "no se pudo leer player_vod_ios.json")
}

// MARK: - 2. player parsing (VOD, IOS)

var vodData: LumenPlayerData?
if let data = fixtureData("player_vod_ios.json"),
   let json = try? LumenJSON.parse(data),
   let parsed = try? LumenPlayerParser.parse(json, fallbackVideoId: "dQw4w9WgXcQ", clientUsed: "IOS") {
    vodData = parsed
    checkEqual("vod.videoId", parsed.videoId, "dQw4w9WgXcQ")
    check("vod.title", parsed.title.lowercased().contains("rick"), parsed.title)
    check("vod.length", parsed.lengthSeconds >= 200, "\(parsed.lengthSeconds)")
    check("vod.formats", parsed.formats.count >= 4, "\(parsed.formats.count)")
    check("vod.hls", parsed.hlsManifestURL?.absoluteString.contains("example.invalid") == true)
    check("vod.captions", parsed.captions.count >= 1, "\(parsed.captions.count)")
    check("vod.expires", parsed.expiresInSeconds > 0)
} else {
    check("vod.parse", false)
}

// MARK: - 3. resolver

if let vod = vodData {
    let hlsPlan = try? LumenStreamResolver.plan(from: vod, quality: .auto, preferHLS: true)
    if case .hls = hlsPlan?.kind {
        check("resolver.hls", true)
    } else {
        check("resolver.hls", false, "no eligio HLS")
    }
    check("resolver.hls.heights", (hlsPlan?.availableHeights.count ?? 0) >= 1, "\(hlsPlan?.availableHeights ?? [])")

    let adaptivePlan = try? LumenStreamResolver.plan(from: vod, quality: .p720, preferHLS: false)
    if case let .adaptive(videoURL, audioURL)? = adaptivePlan?.kind {
        check("resolver.adaptive.video", videoURL.absoluteString.contains("example.invalid"))
        check("resolver.adaptive.audio", audioURL != nil)
        check("resolver.adaptive.height", (adaptivePlan?.availableHeights.last ?? 0) <= 1080)
    } else {
        check("resolver.adaptive", false, "no construyo composicion")
    }
}

if let data = fixtureData("player_no_hls_android.json"),
   let json = try? LumenJSON.parse(data),
   let parsed = try? LumenPlayerParser.parse(json, fallbackVideoId: "66ZZhoh9Kxg", clientUsed: "ANDROID") {
    check("nohls.hls.absent", parsed.hlsManifestURL == nil)
    let plan = try? LumenStreamResolver.plan(from: parsed, quality: .auto, preferHLS: true)
    if case .muxed = plan?.kind {
        check("nohls.fallback.muxed", true)
    } else {
        check("nohls.fallback.muxed", false, "no cayo al mp4 muxed")
    }
} else {
    check("nohls.parse", false)
}

if let data = fixtureData("player_live_android.json"),
   let json = try? LumenJSON.parse(data),
   let parsed = try? LumenPlayerParser.parse(json, fallbackVideoId: "t3fvgmDDmdc", clientUsed: "ANDROID") {
    check("live.isLive", parsed.isLive)
    let livePlan = try? LumenStreamResolver.plan(from: parsed, quality: .auto, preferHLS: true)
    if case .hls = livePlan?.kind {
        check("live.hls", true)
    } else {
        check("live.hls", false, "el directo debe usar HLS")
    }
    var threw = false
    do {
        _ = try LumenStreamResolver.plan(from: parsed, quality: .auto, preferHLS: false)
    } catch {
        threw = true
    }
    check("live.without.hls.throws", threw)
} else {
    check("live.parse", false)
}

// MARK: - 4. HLS rewriter

if let master = fixtureText("hls_master.m3u8") {
    if let rewritten = LumenHLSRewriter.rewrite(master: master, pinnedHeight: nil, baseURL: nil) {
        check("hls.rewrite.avcOnly", !rewritten.playlist.contains("vp09"), "quedan variantes vp9")
        check("hls.rewrite.equalsIgnoreAv1", !rewritten.playlist.contains("av01"))
        check("hls.rewrite.kept", rewritten.keptHeights.count >= 1 && rewritten.keptHeights.count <= 3, "\(rewritten.keptHeights)")
        check("hls.rewrite.dropped", rewritten.droppedVariants > 0, "\(rewritten.droppedVariants)")
        check("hls.rewrite.audioKept", rewritten.audioGroups.count >= 1, "\(rewritten.audioGroups)")
        check("hls.rewrite.header", rewritten.playlist.hasPrefix("#EXTM3U"))
        check("hls.rewrite.streaminf", rewritten.playlist.contains("#EXT-X-STREAM-INF"))
    } else {
        check("hls.rewrite", false, "no reescribio el master")
    }
    if let pinned = LumenHLSRewriter.rewrite(master: master, pinnedHeight: 720, baseURL: nil) {
        check("hls.pin.720", pinned.keptHeights.first == 720, "\(pinned.keptHeights)")
    } else {
        check("hls.pin.720", false)
    }
    let vp9Only = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-STREAM-INF:BANDWIDTH=1000,CODECS=\"vp09.00.10.08\",RESOLUTION=640x360\nhttps://example.invalid/v.m3u8\n"
    check("hls.rewrite.vp9only.nil", LumenHLSRewriter.rewrite(master: vp9Only, pinnedHeight: nil, baseURL: nil) == nil)
} else {
    check("hls.fixture", false)
}

// MARK: - 5. feed parser

if let data = fixtureData("search_web.json") {
    let page = LumenFeedParser.page(from: (try? LumenJSON.parse(data)) ?? LumenJSON([:]))
    check("feed.search.items", page.items.count >= 4, "\(page.items.count)")
    check("feed.search.firstID", page.items.first?.id.count == 11 && page.items.first?.id.isEmpty == false)
    check("feed.search.titles", page.items.allSatisfy { !$0.title.isEmpty })
    check("feed.search.continuation", (page.continuation?.count ?? 0) > 10)
    check("feed.search.channel", page.items.contains { ($0.channelName ?? "").isEmpty == false })
} else {
    check("feed.search.fixture", false)
}

if let data = fixtureData("next_web.json") {
    let page = LumenFeedParser.page(from: (try? LumenJSON.parse(data)) ?? LumenJSON([:]))
    check("feed.next.items", page.items.count >= 3, "\(page.items.count)")
    check("feed.next.ids", page.items.allSatisfy { $0.id.count == 11 })
} else {
    check("feed.next.fixture", false)
}

if let data = fixtureData("channel_videos.json") {
    let page = LumenFeedParser.page(from: (try? LumenJSON.parse(data)) ?? LumenJSON([:]))
    check("feed.channel.items", page.items.count >= 3, "\(page.items.count)")
} else {
    check("feed.channel.fixture", false)
}

// MARK: - 6. RSS

if let data = fixtureData("rss_channel.xml") {
    if let parsed = LumenRSSParser.parse(data) {
        check("rss.videos", parsed.videos.count >= 3, "\(parsed.videos.count)")
        check("rss.ids", parsed.videos.allSatisfy { $0.id.count == 11 })
        check("rss.channelName", (parsed.channelName ?? "").isEmpty == false, parsed.channelName ?? "nil")
        if let first = parsed.videos.first {
            check("rss.title", !first.title.isEmpty)
            check("rss.channelId", first.channelId?.hasPrefix("UC") == true, first.channelId ?? "nil")
        }
    } else {
        check("rss.parse", false)
    }
} else {
    check("rss.fixture", false)
}

// MARK: - 7. store

let temporaryRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("lumen-host-tests-\(UUID().uuidString)", isDirectory: true)
let store = LumenStore(root: temporaryRoot, diag: LumenDiag(enabled: false))

let channel = LumenChannel(id: "UCXuqSBlHAE6Xw-yeJA0Tunw", name: "Test Channel")
check("store.subscribe.toggle", store.toggleSubscription(channel) == true)
check("store.subscribe.isSubscribed", store.isSubscribed(channelId: channel.id))
check("store.subscribe.count", store.subscriptions.count == 1)

store.recordProgress(videoId: "dQw4w9WgXcQ", title: "Test", channelName: "C", channelId: "UC1", position: 42, duration: 213)
check("store.history.count", store.history.count == 1)
checkEqual("store.resume", store.resumePosition(for: "dQw4w9WgXcQ"), 42.0)
check("store.continueWatching", store.continueWatching.count == 1)

let queueA = LumenQueueItem(videoId: "AAAAAAAAAAA", title: "A")
let queueB = LumenQueueItem(videoId: "BBBBBBBBBBB", title: "B")
store.enqueue(queueA)
store.enqueue(queueB)
check("store.queue.count", store.queue.count == 2)
checkEqual("store.queue.first", store.dequeueNext()?.videoId ?? "nil", "AAAAAAAAAAA")
checkEqual("store.queue.second", store.dequeueNext()?.videoId ?? "nil", "BBBBBBBBBBB")
check("store.queue.empty", store.dequeueNext() == nil)

let later = LumenQueueItem(videoId: "CCCCCCCCCCC", title: "C")
check("store.later.add", store.toggleWatchLater(later) == true)
check("store.later.contains", store.isInWatchLater(videoId: later.videoId))
check("store.later.remove", store.toggleWatchLater(later) == false)

store.storeFeed(channelId: channel.id, videos: [LumenVideo(id: "DDDDDDDDDDD", title: "D", source: "test")])
check("store.feedCache", store.cachedVideos(channelId: channel.id)?.count == 1)

store.flush()
let reloaded = LumenStore(root: temporaryRoot, diag: LumenDiag(enabled: false))
check("store.persist.subs", reloaded.subscriptions.count == 1)
check("store.persist.history", reloaded.history.count == 1)
checkEqual("store.persist.resume", reloaded.resumePosition(for: "dQw4w9WgXcQ"), 42.0)
check("store.persist.feed", reloaded.cachedVideos(channelId: channel.id)?.count == 1)
check("store.storageBytes", reloaded.storageBytes > 0)

reloaded.resetEverything()
check("store.reset", reloaded.subscriptions.isEmpty && reloaded.history.isEmpty)
try? FileManager.default.removeItem(at: temporaryRoot)

// MARK: - 8. formatting and URL parsing

checkEqual("format.duration.3723", LumenFormat.duration(3723), "1:02:03")
checkEqual("format.duration.62", LumenFormat.duration(62), "1:02")
checkEqual("format.parse.clock", LumenFormat.parseDuration("1:02:03"), 3723)
checkEqual("format.parse.accessibility", LumenFormat.parseDuration("3 minutes, 54 seconds"), 234)
checkEqual("format.parse.seconds", LumenFormat.parseDuration("45 seconds"), 45)
checkEqual("format.views", LumenFormat.views("1,585 views"), "1,585")
checkEqual("url.watch", LumenURL.videoId(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ") ?? "nil", "dQw4w9WgXcQ")
checkEqual("url.shorts", LumenURL.videoId(from: "https://youtube.com/shorts/66ZZhoh9Kxg") ?? "nil", "66ZZhoh9Kxg")
checkEqual("url.youtu.be", LumenURL.videoId(from: "https://youtu.be/kJQP7kiw5Fk?t=10") ?? "nil", "kJQP7kiw5Fk")
checkEqual("url.raw", LumenURL.videoId(from: " dQw4w9WgXcQ ") ?? "nil", "dQw4w9WgXcQ")
checkEqual("channel.url", LumenURL.channelId(from: "https://www.youtube.com/channel/UCXuqSBlHAE6Xw-yeJA0Tunw") ?? "nil", "UCXuqSBlHAE6Xw-yeJA0Tunw")

// MARK: - 9. loopback playlist server (real HTTP round trip)

let server = LumenPlaylistServer(diag: LumenDiag(enabled: false))
if server.start() {
    check("server.started", server.isRunning)
    let playlist = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-STREAM-INF:BANDWIDTH=900000,CODECS=\"avc1.4D401F,mp4a.40.2\",RESOLUTION=1280x720\nhttps://example.invalid/v.m3u8\n"
    if let url = server.publish(id: "hosttest", playlist: playlist) {
        let body = fetchSynchronously(url)
        check("server.served", body == playlist, "bytes=\(body?.count ?? -1)")
        check("server.url.shape", url.absoluteString.hasPrefix("http://127.0.0.1:"))
    } else {
        check("server.publish", false)
    }
    server.stop()
    check("server.stopped", !server.isRunning)
} else {
    check("server.started", false, "no pudo abrir puerto loopback")
}

// MARK: - 10. HTML fallback path (what the app uses when InnerTube answers 400)

if let data = fixtureData("search_html.json") {
    let page = LumenFeedParser.page(from: (try? LumenJSON.parse(data)) ?? LumenJSON([:]))
    check("html.search.items", page.items.count >= 4, "\(page.items.count)")
    check("html.search.ids", page.items.allSatisfy { $0.id.count == 11 })
    let shorts = page.items.filter { $0.isShort }
    check("html.search.shorts", shorts.count >= 2, "\(shorts.count)")
    check("html.search.shorts.ids", shorts.allSatisfy { $0.id.count == 11 })
    check("html.search.titles", page.items.allSatisfy { !$0.title.isEmpty })
    check("html.search.titles.clean", page.items.allSatisfy {
        let lower = $0.title.lowercased()
        return !lower.contains("play short") && !lower.hasSuffix(" views")
    }, page.items.map { $0.title }.joined(separator: " | "))
} else {
    check("html.search.fixture", false)
}

let fakeHTML = "<html><script>var ytInitialData = {\"a\":{\"b\":\"}{ no cierra\",\"c\":[1,2]},\"d\":{}};</script></html>"
let extracted = LumenText.extractJSONObject(in: fakeHTML, after: "var ytInitialData = ")
check("html.extract.braces", extracted == "{\"a\":{\"b\":\"}{ no cierra\",\"c\":[1,2]},\"d\":{}}", extracted ?? "nil")
check("html.extract.missing", LumenText.extractJSONObject(in: "no marker here", after: "var ytInitialData = ") == nil)

// MARK: - summary

print("=== checks=\(checks) failures=\(failures) ===")
if failures > 0 {
    print("HOST_TESTS=FAIL")
    exit(1)
}
print("HOST_TESTS=PASS")
exit(0)
