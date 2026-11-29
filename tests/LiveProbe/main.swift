import Foundation
import AVFoundation

// Live end-to-end probe: real InnerTube extraction, real HLS rewrite, real AVPlayer
// playback on the CI host. Runs non-gating (see workflow) so a blocked datacenter IP
// cannot paint the build red, but the log shows exactly what happened.

let diag = LumenDiag()

func log(_ message: String) {
    print("LIVE \(message)")
}

func spin(_ seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        spin(0.05)
    }
    return condition()
}

func playbackCheck(label: String, plan: LumenPlaybackPlan, builder: LumenItemBuilder) async -> (ok: Bool, note: String) {
    do {
        let built = try await builder.build(plan: plan, quality: .auto)
        let item = built.item
        let player = AVPlayer(playerItem: item)
        player.isMuted = true

        let becameReady = waitUntil(25) { item.status == .readyToPlay || item.status == .failed }
        if item.status == .failed {
            return (false, "item failed: \(item.error?.localizedDescription ?? "desconocido")")
        }
        if !becameReady {
            return (false, "item never became ready (status unknown, route=\(built.route))")
        }
        let rawDuration = item.duration.seconds
        let duration = rawDuration.isFinite && rawDuration > 20 ? rawDuration : plan.lengthSeconds
        player.play()
        let advanced = waitUntil(20) { player.currentTime().seconds > 1.0 }
        if !advanced {
            return (false, "playback did not advance (t=\(player.currentTime().seconds), duration=\(duration))")
        }
        // Seek with the metadata duration: the composition path may misreport its own.
        let target = plan.lengthSeconds > 20 ? plan.lengthSeconds * 0.5 : 10
        // The 1-arg seek resolves to the async overload inside an async context.
        _ = await player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        let seeked = waitUntil(15) { abs(player.currentTime().seconds - target) < 6 }
        player.pause()
        let bitrate = item.accessLog()?.events.last?.indicatedBitrate ?? 0
        let note = "route=\(built.route) heights=\(built.heights) duration=\(String(format: "%.1f", duration)) bitrate=\(Int(bitrate))"
        return (advanced && seeked, note)
    } catch {
        return (false, "build error: \(error.localizedDescription)")
    }
}

setvbuf(stdout, nil, _IONBF, 0)

Task {
    var allOK = true
    let videoId = "dQw4w9WgXcQ"
    let server = LumenPlaylistServer(diag: diag)
    let builder = LumenItemBuilder(diag: diag, http: .shared, server: server)

    // 1) extraction + HLS playback
    do {
        let plan = try await LumenInnerTube.shared.playbackPlan(videoId: videoId, quality: .auto, preferHLS: true)
        log("plan.hls kind=\(plan.kind) client=\(plan.client) heights=\(plan.availableHeights) live=\(plan.isLive) captions=\(plan.captions.count)")
        let result = await playbackCheck(label: "hls", plan: plan, builder: builder)
        log("hls_playback=\(result.ok) \(result.note)")
        if !result.ok { allOK = false }
    } catch {
        log("hls_extraction_error=\(error.localizedDescription)")
        allOK = false
    }

    // 2) progressive H.264 + AAC composition playback
    do {
        let plan = try await LumenInnerTube.shared.playbackPlan(videoId: videoId, quality: .p720, preferHLS: false)
        log("plan.adaptive kind=\(plan.kind) client=\(plan.client) heights=\(plan.availableHeights)")
        let result = await playbackCheck(label: "adaptive", plan: plan, builder: builder)
        log("adaptive_playback=\(result.ok) \(result.note)")
        if !result.ok { allOK = false }
    } catch {
        log("adaptive_extraction_error=\(error.localizedDescription)")
        allOK = false
    }

    // 3) metadata path used by search
    do {
        let page = try await LumenInnerTube.shared.search("lofi")
        log("search.items=\(page.items.count) continuation=\(page.continuation != nil) first=\(page.items.first?.id ?? "-")")
        if page.items.count < 5 { allOK = false }
    } catch {
        log("search_error=\(error.localizedDescription)")
        allOK = false
    }

    // 4) related videos (autoplay source)
    do {
        let page = try await LumenInnerTube.shared.related(videoId: videoId)
        log("related.items=\(page.items.count) first=\(page.items.first?.id ?? "-")")
        if page.items.isEmpty { allOK = false }
    } catch {
        log("related_error=\(error.localizedDescription)")
        allOK = false
    }

    // 5) RSS subscription feed
    do {
        let feed = try await LumenRSS.load(channelId: "UCXuqSBlHAE6Xw-yeJA0Tunw")
        log("rss.videos=\(feed.videos.count) channel=\(feed.channelName ?? "-")")
        if feed.videos.count < 3 { allOK = false }
    } catch {
        log("rss_error=\(error.localizedDescription)")
        allOK = false
    }

    server.stop()
    log(allOK ? "LIVE_PROBE=PASS" : "LIVE_PROBE=FAIL")
    exit(allOK ? 0 : 2)
}

RunLoop.main.run()
