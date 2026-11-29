import Foundation

/// YouTube hands out HLS masters that mix H.264 and VP9 variants. AVFoundation cannot
/// decode VP9/HLS, so Lumen rewrites the master: keep only `avc1` variants (optionally a
/// single pinned resolution), keep the audio/subtitle renditions those variants reference,
/// and hand AVPlayer a clean playlist. Pure string logic: unit tested in CI.
enum LumenHLSRewriter {

    struct Result {
        let playlist: String
        let keptHeights: [Int]
        let droppedVariants: Int
        let audioGroups: [String]
    }

    private struct Variant {
        let attributes: [String: String]
        let uri: String
        var height: Int {
            guard let resolution = attributes["RESOLUTION"] else { return 0 }
            let parts = resolution.lowercased().split(separator: "x")
            guard parts.count == 2, let value = Int(parts[1]) else { return 0 }
            return value
        }
        var codecs: String { (attributes["CODECS"] ?? "").lowercased() }
        var isH264: Bool { codecs.contains("avc1") }
    }

    private struct MediaRendition {
        let groupId: String
        let tag: String
    }

    static func rewrite(master: String, pinnedHeight: Int?, baseURL: URL?) -> Result? {
        var versions: [String] = []
        var media: [MediaRendition] = []
        var variants: [Variant] = []
        var pendingAttributes: [String: String]?

        let lines = master.components(separatedBy: .newlines)
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-VERSION") || line.hasPrefix("#EXT-X-INDEPENDENT-SEGMENTS") {
                versions.append(line)
                continue
            }
            if line.hasPrefix("#EXT-X-MEDIA:") {
                let attributes = parseAttributes(String(line.dropFirst("#EXT-X-MEDIA:".count)))
                let group = attributes["GROUP-ID"] ?? "audio"
                media.append(MediaRendition(groupId: group, tag: line))
                continue
            }
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pendingAttributes = parseAttributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                continue
            }
            if line.hasPrefix("#") { continue }
            if let attributes = pendingAttributes {
                variants.append(Variant(attributes: attributes, uri: absoluteURI(line, base: baseURL)))
                pendingAttributes = nil
            }
        }

        let h264 = variants.filter { $0.isH264 && $0.height > 0 }
        guard !h264.isEmpty else { return nil }

        let heights = Array(Set(h264.map { $0.height })).sorted()
        let selected = selectVariants(h264, pinnedHeight: pinnedHeight)
        guard !selected.isEmpty else { return nil }

        var usedGroups = Set<String>()
        for variant in selected {
            if let audio = variant.attributes["AUDIO"] { usedGroups.insert(audio) }
            if let subtitles = variant.attributes["SUBTITLES"], subtitles.uppercased() != "NONE" {
                usedGroups.insert(subtitles)
            }
        }

        var output: [String] = ["#EXTM3U"]
        output.append(contentsOf: versions)
        if !versions.contains(where: { $0.hasPrefix("#EXT-X-VERSION") }) {
            output.insert("#EXT-X-VERSION:3", at: 1)
        }
        for rendition in media where usedGroups.contains(rendition.groupId) {
            output.append(rendition.tag)
        }
        for variant in selected {
            var attributes = variant.attributes
            attributes.removeValue(forKey: "CLOSED-CAPTIONS")
            let attrLine = attributes.keys.sorted().map { "\($0)=\(attributes[$0] ?? "")" }.joined(separator: ",")
            output.append("#EXT-X-STREAM-INF:\(attrLine)")
            output.append(variant.uri)
        }

        return Result(
            playlist: output.joined(separator: "\n") + "\n",
            keptHeights: selected.compactMap { $0.height > 0 ? $0.height : nil },
            droppedVariants: variants.count - selected.count,
            audioGroups: Array(usedGroups).sorted()
        )
    }

    private static func selectVariants(_ h264: [Variant], pinnedHeight: Int?) -> [Variant] {
        guard let pin = pinnedHeight else {
            // Auto: keep highest quality plus the next two rungs so AVPlayer has real ABR
            // choice without ever seeing VP9.
            let sorted = h264.sorted { $0.height > $1.height }
            var picked: [Variant] = []
            var seenHeights = Set<Int>()
            for variant in sorted where picked.count < 3 {
                if seenHeights.insert(variant.height).inserted { picked.append(variant) }
            }
            return picked
        }
        let exact = h264.filter { $0.height == pin }
        let below = h264.filter { $0.height < pin }.sorted { $0.height > $1.height }
        let above = h264.filter { $0.height > pin }.sorted { $0.height < $1.height }
        var picked: [Variant] = []
        if let first = exact.first {
            picked.append(first)
        } else if let first = below.first {
            picked.append(first)
        } else if let first = above.first {
            picked.append(first)
        }
        // One lower rung for safety on a weak connection.
        if let current = picked.first, let lower = below.first(where: { $0.height < current.height }) {
            picked.append(lower)
        }
        return picked
    }

    private static func absoluteURI(_ uri: String, base: URL?) -> String {
        if uri.hasPrefix("http://") || uri.hasPrefix("https://") { return uri }
        guard let base else { return uri }
        return URL(string: uri, relativeTo: base)?.absoluteString ?? uri
    }

    static func parseAttributes(_ text: String) -> [String: String] {
        var attributes: [String: String] = [:]
        var key = ""
        var value = ""
        var inQuotes = false
        var readingKey = true
        for character in text {
            if readingKey {
                if character == "=" {
                    readingKey = false
                } else if character == "," {
                    key = ""
                } else {
                    key.append(character)
                }
                continue
            }
            if character == "\"" {
                inQuotes.toggle()
                value.append(character)
                continue
            }
            if character == "," && !inQuotes {
                attributes[key.trimmingCharacters(in: .whitespaces)] = value
                key = ""
                value = ""
                readingKey = true
                continue
            }
            value.append(character)
        }
        if !key.isEmpty {
            attributes[key.trimmingCharacters(in: .whitespaces)] = value
        }
        return attributes
    }
}
