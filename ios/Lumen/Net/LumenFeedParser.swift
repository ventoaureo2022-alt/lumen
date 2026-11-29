import Foundation

/// Tolerant extractor: YouTube keeps renaming renderers, so Lumen walks the JSON tree
/// looking for anything that describes a video instead of hard-coding one layout.
enum LumenFeedParser {

    private static let rendererKeys: Set<String> = [
        "videoRenderer",
        "compactVideoRenderer",
        "gridVideoRenderer",
        "playlistVideoRenderer",
        "reelItemRenderer",
        "shortsLockupViewModel",
        "lockupViewModel",
        "videoWithContextRenderer",
        "playlistPanelVideoRenderer",
        "compactRadioRenderer",
        "radioRenderer",
    ]

    private static let durationPattern = "^\\d{1,2}:\\d{2}(:\\d{2})?$"

    static func page(from json: LumenJSON) -> LumenFeedPage {
        LumenFeedPage(items: videos(from: json), continuation: continuation(from: json), shelfTitle: nil)
    }

    static func videos(from json: LumenJSON, limit: Int = 80) -> [LumenVideo] {
        var ordered: [(key: String, node: LumenJSON)] = []
        collectOrdered(json.raw, into: &ordered, budget: 400_000, found: 0, maxFound: limit * 3)
        var seen = Set<String>()
        var results: [LumenVideo] = []
        for candidate in ordered {
            guard results.count < limit else { break }
            guard let video = video(from: candidate.node, rendererKey: candidate.key) else { continue }
            guard !seen.contains(video.id) else { continue }
            seen.insert(video.id)
            results.append(video)
        }
        return results
    }

    // MARK: ordered traversal

    private static func collectOrdered(_ node: Any, into results: inout [(key: String, node: LumenJSON)], budget: Int, found: Int, maxFound: Int) {
        if results.count >= maxFound { return }
        var visited = 0
        var stack: [Any] = [node]
        while let current = stack.popLast() {
            visited += 1
            if visited > budget { return }
            if let dict = current as? [String: Any] {
                // Deterministic key order keeps shelves/rows ordered.
                for key in dict.keys.sorted() {
                    guard let value = dict[key] else { continue }
                    if rendererKeys.contains(key), value is [String: Any] {
                        results.append((key, LumenJSON(value)))
                        if results.count >= maxFound { return }
                        continue
                    }
                    if value is [String: Any] || value is [Any] {
                        stack.append(value)
                    }
                }
            } else if let array = current as? [Any] {
                // Push in reverse so array order is preserved when popping.
                for value in array.reversed() where value is [String: Any] || value is [Any] {
                    stack.append(value)
                }
            }
        }
    }

    // MARK: one item

    static func video(from node: LumenJSON, rendererKey: String) -> LumenVideo? {
        guard let id = videoId(from: node, rendererKey: rendererKey) else { return nil }

        var title = node.pathString("title.simpleText")
            ?? LumenText.runsText(node["title"])
            ?? node.pathString("metadata.lockupMetadataViewModel.title.content")
            ?? node.pathString("overlayMetadata.primaryText.content")
            ?? node.string("headline")
            ?? node.pathString("title")
        if title == nil {
            title = accessibilityTitle(node)
        }
        guard let finalTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines), !finalTitle.isEmpty else {
            return nil
        }

        let channel = channelInfo(from: node)
        let durationText = node.pathString("lengthText.simpleText")
            ?? node.pathString("thumbnailOverlayTimeStatusRenderer.text.simpleText")
            ?? firstDurationString(in: node)
        let duration = LumenFormat.parseDuration(durationText)

        let views = node.pathString("viewCountText.simpleText")
            ?? node.pathString("shortViewCountText.simpleText")
            ?? firstStringContaining(["views", "vistas"], in: node)
        let published = node.pathString("publishedTimeText.simpleText")
            ?? node.pathString("metadata.lockupMetadataViewModel.metadata.contentMetadataViewModel.metadataRows.0.metadataParts.0.text.content")

        let rawDump = node.description
        let isLive = rawDump.contains("BADGE_STYLE_TYPE_LIVE_NOW")
            || (published?.lowercased() == "live")
            || rawDump.contains("\"isLive\":true")
        let isShort = rendererKey == "shortsLockupViewModel"
            || rendererKey == "reelItemRenderer"
            || rawDump.contains("/shorts/\(id)")

        return LumenVideo(
            id: id,
            title: LumenText.collapse(finalTitle),
            channelId: channel.id,
            channelName: channel.name,
            durationSeconds: duration,
            viewCountText: views.map { LumenFormat.views($0) },
            publishedText: published,
            isLive: isLive,
            isShort: isShort,
            source: rendererKey
        )
    }

    // MARK: field helpers

    static func videoId(from node: LumenJSON, rendererKey: String) -> String? {
        if let direct = node.string("videoId"), direct.count == 11 { return direct }
        if let contentId = node.string("contentId"), contentId.count == 11 { return contentId }
        if let watch = node.pathString("navigationEndpoint.watchEndpoint.videoId"), watch.count == 11 { return watch }
        for key in ["watchEndpoint", "reelWatchEndpoint"] {
            for watchNode in node.findAll(key, limit: 6) {
                if let id = watchNode.string("videoId"), id.count == 11 { return id }
            }
        }
        // Shorts shelves in the HTML payload carry the id inside entityId
        // ("shorts-shelf-item-<videoId>") and inside onTap.reelWatchEndpoint.
        if let entity = node.string("entityId"), let id = lastVideoIdToken(entity) { return id }
        let urls = node.collectStrings(matching: "(?:/shorts/|/watch\\?v=)([A-Za-z0-9_-]{11})", limit: 4)
        for url in urls {
            if let id = LumenURL.videoId(from: url) { return id }
        }
        return nil
    }

    private static func lastVideoIdToken(_ text: String) -> String? {
        let tokens = text.split(separator: "-").map(String.init)
        for token in tokens.reversed() where token.count == 11 {
            if token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) { return token }
        }
        return nil
    }

    static func channelInfo(from node: LumenJSON) -> (id: String?, name: String?) {
        var name = LumenText.runsText(node["ownerText"])
            ?? LumenText.runsText(node["longBylineText"])
            ?? LumenText.runsText(node["shortBylineText"])
            ?? LumenText.runsText(node["attributedDescription"])
            ?? node.pathString("ownerText")
        var channelId: String?

        if let owner = node.path("ownerText.runs")?.arrayValue?.first {
            let ownerNode = LumenJSON(owner)
            name = ownerNode.string("text") ?? name
            channelId = ownerNode.pathString("navigationEndpoint.browseEndpoint.browseId")
        }
        if channelId == nil, let byline = node.path("longBylineText.runs")?.arrayValue?.first {
            let bylineNode = LumenJSON(byline)
            name = name ?? bylineNode.string("text")
            channelId = bylineNode.pathString("navigationEndpoint.browseEndpoint.browseId")
        }
        if channelId == nil {
            let browseNodes = node.findAll("browseEndpoint", limit: 6)
            for browse in browseNodes {
                if let id = browse.string("browseId"), id.hasPrefix("UC"), id.count == 24 {
                    channelId = id
                    break
                }
            }
        }
        if name == nil, let label = node.string("a11yLabel") ?? node.pathString("rendererContext.accessibilityContext.label") {
            if let extracted = LumenText.firstMatch("channel\\s+(.+)$", in: label) {
                name = extracted
            }
        }
        return (channelId, name)
    }

    static func accessibilityTitle(_ node: LumenJSON) -> String? {
        let candidates = [
            node.string("accessibilityText"),
            node.pathString("title.accessibility.accessibilityData.label"),
            node.pathString("thumbnailOverlayTimeStatusRenderer.text.accessibilityData.label"),
            node.pathString("rendererContext.accessibilityContext.label"),
        ]
        for candidate in candidates {
            guard let text = candidate, !text.isEmpty else { continue }
            var value = text
            // Strip a trailing duration phrase: "<title> 3 minutes, 54 seconds"
            if let range = value.range(of: "\\s+\\d+\\s+(second|minute|hour)", options: .regularExpression) {
                value = String(value[..<range.lowerBound])
            }
            // Strip the shorts suffix: "<title>, 117 thousand views - play Short"
            if let range = value.range(of: "\\s*-\\s*play short", options: [.regularExpression, .caseInsensitive]) {
                value = String(value[..<range.lowerBound])
            }
            if let comma = value.range(of: ", ", options: .backwards) {
                let tail = String(value[comma.upperBound...]).lowercased()
                if tail.contains("view") || tail.contains("vista") || tail.contains("visualiz") {
                    value = String(value[..<comma.lowerBound])
                }
            }
            let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        return nil
    }

    static func firstDurationString(in node: LumenJSON) -> String? {
        let candidates = node.collectStrings(matching: durationPattern, limit: 6)
        return candidates.first
    }

    static func firstStringContaining(_ needles: [String], in node: LumenJSON) -> String? {
        let candidates = node.collectStrings(matching: "\\d[\\d,\\.\\s]*(views|vistas|visualizaciones)", limit: 6)
        return candidates.first { candidate in
            needles.contains { candidate.lowercased().contains($0) }
        }
    }

    // MARK: continuation

    static func continuation(from json: LumenJSON) -> String? {
        let commands = json.findAll("continuationCommand", limit: 30)
        var fallback: String?
        for command in commands {
            guard let token = command.string("token"), !token.isEmpty else { continue }
            let request = command.string("request") ?? ""
            if request.contains("CONTINUATION_REQUEST_TYPE_SEARCH")
                || request.contains("CONTINUATION_REQUEST_TYPE_BROWSE")
                || request.contains("CONTINUATION_REQUEST_TYPE_WATCH_NEXT") {
                return token
            }
            if fallback == nil { fallback = token }
        }
        if fallback == nil {
            let legacy = json.findAll("nextContinuationData", limit: 8)
            for node in legacy {
                if let token = node.string("continuation"), !token.isEmpty { return token }
            }
        }
        return fallback
    }

    // MARK: channels

    static func channels(from json: LumenJSON, limit: Int = 20) -> [LumenChannel] {
        var results: [LumenChannel] = []
        let renderers = json.findAllObjects(underKeys: ["channelRenderer"], limit: limit)
        for entry in renderers {
            let node = entry.node
            guard let id = node.string("channelId"), id.hasPrefix("UC") else { continue }
            let name = node.pathString("title.simpleText") ?? LumenText.runsText(node["title"]) ?? id
            let handle = node.pathString("subscriberCountText.simpleText")
            results.append(LumenChannel(id: id, name: name, handle: handle))
        }
        return results
    }
}
