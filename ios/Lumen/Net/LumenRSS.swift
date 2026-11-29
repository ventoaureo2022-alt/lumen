import Foundation

/// Public YouTube channel feed (Atom). Works with no account, no cookies and no OAuth,
/// which is exactly why subscriptions are local + RSS based in Lumen.
final class LumenRSSParser: NSObject, XMLParserDelegate {

    private(set) var channelTitle: String?
    private(set) var channelId: String?
    private(set) var videos: [LumenVideo] = []

    private var currentElement = ""
    private var buffer = ""
    private var entry: [String: String] = [:]
    private var didFinish = false

    static func parse(_ data: Data) -> (channelName: String?, channelId: String?, videos: [LumenVideo])? {
        let parserDelegate = LumenRSSParser()
        let parser = XMLParser(data: data)
        parser.delegate = parserDelegate
        guard parser.parse(), parserDelegate.didFinish else { return nil }
        return (parserDelegate.channelTitle, parserDelegate.channelId, parserDelegate.videos)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        currentElement = elementName
        buffer = ""
        if elementName == "entry" {
            entry = [:]
        }
        if elementName == "link", let href = attributeDict["href"], href.contains("/watch?v=") {
            entry["url"] = href
        }
        if elementName == "media:thumbnail" || elementName == "thumbnail", entry["thumbnail"] == nil {
            if let url = attributeDict["url"] { entry["thumbnail"] = url }
        }
        if elementName == "media:statistics", let views = attributeDict["views"] {
            entry["views"] = views
        }
        if elementName == "yt:videoId" {
            buffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "yt:videoId":
            if !text.isEmpty { entry["videoId"] = text }
        case "title":
            if entry["videoId"] != nil {
                entry["title"] = entry["title"] ?? text
            } else if channelTitle == nil, !text.isEmpty {
                channelTitle = text
            }
        case "name":
            if entry["videoId"] != nil, entry["author"] == nil, !text.isEmpty {
                entry["author"] = text
            }
        case "published":
            if !text.isEmpty { entry["published"] = text }
        case "yt:channelId":
            if !text.isEmpty {
                if let existing = channelId, existing != text, entry["videoId"] == nil {
                    // keep the feed level one only
                } else if channelId == nil || entry["videoId"] != nil {
                    channelId = text
                }
                entry["channelId"] = text
            }
        case "entry":
            if let videoId = entry["videoId"], videoId.count == 11 {
                let viewsText = entry["views"].map { "\($0) vistas" }
                let published = LumenFormat.isoDate(entry["published"])
                videos.append(LumenVideo(
                    id: videoId,
                    title: LumenText.collapse(entry["title"] ?? ""),
                    channelId: entry["channelId"] ?? channelId,
                    channelName: entry["author"] ?? channelTitle,
                    durationSeconds: nil,
                    viewCountText: viewsText,
                    publishedText: published.map { LumenFormat.relative($0) },
                    isLive: false,
                    isShort: false,
                    source: "rss"
                ))
            }
            entry = [:]
        case "feed":
            didFinish = true
        default:
            break
        }
        buffer = ""
    }
}

enum LumenRSS {
    static func feedURL(channelId: String) -> URL? {
        URL(string: "https://www.youtube.com/feeds/videos.xml?channel_id=\(channelId)")
    }

    static func load(channelId: String) async throws -> (channelName: String?, videos: [LumenVideo]) {
        guard let url = feedURL(channelId: channelId) else { throw LumenError.parse("channel id invalido") }
        let text = try await LumenHTTP.shared.text(url, headers: ["User-Agent": LumenClients.webUserAgent], label: "rss")
        guard let data = text.data(using: .utf8), let parsed = LumenRSSParser.parse(data) else {
            throw LumenError.parse("feed RSS ilegible")
        }
        return (parsed.channelName, Array(parsed.videos.prefix(20)))
    }
}
