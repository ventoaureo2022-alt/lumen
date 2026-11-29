import Foundation

/// InnerTube client. Two different clients are used on purpose:
/// - IOS: VOD playback (adaptive + HLS), most reliable right now.
/// - ANDROID: live streams (they ship an HLS manifest) and a muxed fallback.
/// Metadata (search/browse/next) uses the WEB client because its payloads are smaller.
actor LumenInnerTube {

    static let shared = LumenInnerTube()

    private struct Client {
        let id: String
        let key: String
        let userAgent: String
        let nameHeader: String
        let version: String
        let context: [String: Any]
    }

    private let http: LumenHTTP
    private let diag: LumenDiag
    private var visitorData: String?
    private var visitorStamp = Date.distantPast

    init(http: LumenHTTP = .shared, diag: LumenDiag = .shared) {
        self.http = http
        self.diag = diag
    }

    // MARK: clients

    private var iosClient: Client {
        Client(
            id: "IOS",
            key: LumenClients.iosAPIKey,
            userAgent: LumenClients.iosUserAgent,
            nameHeader: "5",
            version: LumenClients.iosVersion,
            context: [
                "clientName": "IOS",
                "clientVersion": LumenClients.iosVersion,
                "deviceModel": "iPhone16,2",
                "osName": "iPhone",
                "osVersion": "18.3.2.22D82",
                "hl": "en",
                "gl": "US",
                "utcOffsetMinutes": 0,
            ]
        )
    }

    private var androidClient: Client {
        Client(
            id: "ANDROID",
            key: LumenClients.androidAPIKey,
            userAgent: LumenClients.androidUserAgent,
            nameHeader: "3",
            version: LumenClients.androidVersion,
            context: [
                "clientName": "ANDROID",
                "clientVersion": LumenClients.androidVersion,
                "androidSdkVersion": 34,
                "osName": "Android",
                "osVersion": "14",
                "hl": "en",
                "gl": "US",
                "utcOffsetMinutes": 0,
            ]
        )
    }

    private var webClient: Client {
        Client(
            id: "WEB",
            key: LumenClients.webAPIKey,
            userAgent: LumenClients.webUserAgent,
            nameHeader: "1",
            version: LumenClients.webVersion,
            context: [
                "clientName": "WEB",
                "clientVersion": LumenClients.webVersion,
                "hl": "en",
                "gl": "US",
                "utcOffsetMinutes": 0,
            ]
        )
    }

    // MARK: visitor data

    func ensureVisitorData(force: Bool = false) async {
        if !force, visitorData != nil, Date().timeIntervalSince(visitorStamp) < 6 * 3600 {
            return
        }
        guard let url = URL(string: "https://www.youtube.com/") else { return }
        do {
            let reply = try await http.get(url, headers: [
                "User-Agent": LumenClients.webUserAgent,
                "Accept-Language": LumenClients.acceptLanguage,
            ], label: "visitor")
            if let match = LumenText.firstMatch("\"VISITOR_DATA\":\"([^\"]+)\"", in: reply.text) {
                visitorData = match
                visitorStamp = Date()
                diag.log("innertube", "visitorData obtenido")
            } else {
                diag.log("innertube", "sin visitorData en la portada (se continua sin el)")
            }
        } catch {
            diag.log("innertube", "visitorData no disponible: \(error.localizedDescription)")
        }
    }

    // MARK: request plumbing

    private func headers(for client: Client, web: Bool = false) -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": client.userAgent,
            "X-YouTube-Client-Name": client.nameHeader,
            "X-YouTube-Client-Version": client.version,
            "Accept-Language": LumenClients.acceptLanguage,
            "Origin": "https://www.youtube.com",
            // EU consent cookie: without it some regions answer 400 on the WEB client.
            "Cookie": "SOCS=CAI",
        ]
        if let visitor = visitorData {
            headers["X-Goog-Visitor-Id"] = visitor
        }
        if !web {
            headers["Content-Type"] = "application/json"
        }
        return headers
    }

    private func endpointURL(_ path: String, client: Client, host: String) -> URL? {
        URL(string: "\(host)/youtubei/v1/\(path)?key=\(client.key)&prettyPrint=false")
    }

    /// Two hosts: the public site and Google's own InnerTube frontend. Some networks
    /// answer 400 on one of them while the other works.
    private let apiHosts = ["https://www.youtube.com", "https://youtubei.googleapis.com"]

    private func post(_ path: String, client: Client, body: [String: Any], label: String) async throws -> LumenJSON {
        var lastError: Error = LumenError.parse("sin host disponible")
        for host in apiHosts {
            guard let url = endpointURL(path, client: client, host: host) else { continue }
            do {
                let reply = try await http.postJSON(url, body: body, headers: headers(for: client), label: "\(label)@\(host.replacingOccurrences(of: "https://", with: ""))")
                return try reply.json()
            } catch {
                lastError = error
                diag.log("innertube", "\(label) fallo en \(host): \(error.localizedDescription)", isError: true)
            }
        }
        throw lastError
    }

    private func contextPayload(for client: Client) -> [String: Any] {
        var context: [String: Any] = ["client": client.context]
        if visitorData != nil {
            context["user"] = ["lockedSafetyMode": false]
        }
        return context
    }

    // MARK: player / playback plan

    func playbackPlan(videoId: String, quality: LumenQuality, preferHLS: Bool) async throws -> LumenPlaybackPlan {
        await ensureVisitorData()
        var errors: [String] = []

        for client in [iosClient, androidClient] {
            do {
                let json = try await post("player", client: client, body: [
                    "videoId": videoId,
                    "context": contextPayload(for: client),
                    "playbackContext": ["contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]],
                    "contentCheckOk": true,
                    "racyCheckOk": true,
                ], label: "player[\(client.id)]")

                let data = try LumenPlayerParser.parse(json, fallbackVideoId: videoId, clientUsed: client.id)
                let plan = try LumenStreamResolver.plan(from: data, quality: quality, preferHLS: preferHLS)
                diag.bump { $0.playerExtractions += 1 }
                switch plan.kind {
                case .hls: diag.bump { $0.hlsPlans += 1 }
                case .adaptive: diag.bump { $0.adaptivePlans += 1 }
                case .muxed: diag.bump { $0.muxedPlans += 1 }
                }
                diag.log("plan", "\(videoId) via \(client.id): \(planKindLabel(plan)) alturas=\(plan.availableHeights.last ?? 0)p live=\(plan.isLive)")
                return plan
            } catch {
                let message = error.localizedDescription
                errors.append("\(client.id): \(message)")
                diag.log("plan", "\(videoId) cliente \(client.id) no valido: \(message)", isError: true)
            }
        }

        let summary = errors.joined(separator: " | ")
        throw LumenError.unsupported(summary.isEmpty ? "sin clientes disponibles" : summary)
    }

    private func planKindLabel(_ plan: LumenPlaybackPlan) -> String {
        switch plan.kind {
        case .hls: return "hls"
        case .adaptive: return "adaptive"
        case .muxed: return "muxed"
        }
    }

    // MARK: metadata

    /// Metadata endpoints: try WEB first (small payloads), then ANDROID.
    /// The WEB client occasionally answers 400 depending on region/IP; the fallback keeps
    /// search, channels and related working instead of breaking the whole app.
    private func postMetadata(_ path: String, extra: [String: Any], label: String) async throws -> LumenJSON {
        var lastError: Error = LumenError.parse("sin cliente de metadatos")
        for client in [webClient, androidClient] {
            do {
                var body = contextPayload(for: client)
                for (key, value) in extra { body[key] = value }
                return try await post(path, client: client, body: body, label: "\(label)[\(client.id)]")
            } catch {
                lastError = error
                diag.log("innertube", "\(label) fallo con \(client.id): \(error.localizedDescription)", isError: true)
            }
        }
        throw lastError
    }

    /// Last-resort path: the public HTML page embeds `ytInitialData`, exactly what a browser
    /// reads. Used only when the InnerTube metadata endpoints reject the request (some
    /// datacenter IPs get HTTP 400 on them while playback still works).
    private func htmlPage(_ url: URL, label: String) async throws -> LumenJSON {
        let text = try await http.text(url, headers: [
            "User-Agent": LumenClients.webUserAgent,
            "Accept-Language": LumenClients.acceptLanguage,
            "Cookie": "SOCS=CAI",
        ], label: label)
        guard let jsonText = LumenText.extractJSONObject(in: text, after: "var ytInitialData = ") else {
            throw LumenError.parse("la pagina no incluye ytInitialData")
        }
        return try LumenJSON.parse(jsonText)
    }

    private func searchHTML(_ query: String) async throws -> LumenFeedPage {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? query
        guard let url = URL(string: "https://www.youtube.com/results?search_query=\(encoded)&hl=en&gl=US") else {
            throw LumenError.parse("consulta invalida")
        }
        let json = try await htmlPage(url, label: "search-html")
        let page = LumenFeedParser.page(from: json)
        guard !page.items.isEmpty else { throw LumenError.parse("HTML de busqueda sin resultados reconocibles") }
        diag.log("innertube", "busqueda por HTML: \(page.items.count) resultados")
        return page
    }

    private func relatedHTML(_ videoId: String) async throws -> LumenFeedPage {
        guard let url = URL(string: "https://www.youtube.com/watch?v=\(videoId)&hl=en&gl=US") else {
            throw LumenError.parse("video invalido")
        }
        let json = try await htmlPage(url, label: "watch-html")
        let page = LumenFeedParser.page(from: json)
        let filtered = page.items.filter { $0.id != videoId }
        guard !filtered.isEmpty else { throw LumenError.parse("pagina de watch sin relacionados") }
        diag.log("innertube", "relacionados por HTML: \(filtered.count)")
        return LumenFeedPage(items: filtered, continuation: page.continuation, shelfTitle: page.shelfTitle)
    }

    func search(_ query: String) async throws -> LumenFeedPage {
        await ensureVisitorData()
        do {
            let json = try await postMetadata("search", extra: ["query": query], label: "search")
            return LumenFeedParser.page(from: json)
        } catch {
            diag.log("innertube", "busqueda por API fallo (\(error.localizedDescription)); probando HTML", isError: true)
            return try await searchHTML(query)
        }
    }

    func searchMore(continuation: String) async throws -> LumenFeedPage {
        let json = try await postMetadata("search", extra: ["continuation": continuation], label: "search+")
        return LumenFeedParser.page(from: json)
    }

    func related(videoId: String) async throws -> LumenFeedPage {
        await ensureVisitorData()
        do {
            let json = try await postMetadata("next", extra: ["videoId": videoId], label: "next")
            return LumenFeedParser.page(from: json)
        } catch {
            diag.log("innertube", "relacionados por API fallo (\(error.localizedDescription)); probando HTML", isError: true)
            return try await relatedHTML(videoId)
        }
    }

    func channelPage(channelId: String, shorts: Bool) async throws -> LumenFeedPage {
        await ensureVisitorData()
        // EgZ2aWRlb3M= -> videos tab, EgZzaG9ydHM= -> shorts tab
        let params = shorts ? "EgZzaG9ydHM%3D" : "EgZ2aWRlb3M%3D"
        let json = try await postMetadata("browse", extra: [
            "browseId": channelId,
            "params": params,
        ], label: shorts ? "browse[shorts]" : "browse[videos]")
        return LumenFeedParser.page(from: json)
    }

    func browseMore(continuation: String) async throws -> LumenFeedPage {
        let json = try await postMetadata("browse", extra: ["continuation": continuation], label: "browse+")
        return LumenFeedParser.page(from: json)
    }

    func suggestions(_ query: String) async throws -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 0 else { return [] }
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://suggestqueries.google.com/complete/search?client=chrome&ds=yt&hl=en&gl=us&q=\(encoded)") else {
            return []
        }
        let text = try await http.text(url, headers: ["User-Agent": LumenClients.webUserAgent], label: "suggest")
        guard let data = text.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [Any],
              array.count > 1,
              let items = array[1] as? [String] else {
            return []
        }
        return Array(items.prefix(10))
    }

    /// Accepts "UCxxxx", "@handle", a channel URL, or a plain name.
    func resolveChannel(_ input: String) async throws -> LumenChannel {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LumenError.parse("entrada vacia") }

        if let channelId = LumenURL.channelId(from: trimmed) {
            let name = (try? await LumenRSS.load(channelId: channelId))?.channelName ?? channelId
            return LumenChannel(id: channelId, name: name)
        }

        if trimmed.hasPrefix("@") || trimmed.contains("youtube.com") || trimmed.contains("youtu.be") {
            let handle = trimmed.hasPrefix("@") ? trimmed : trimmed
            let urlString = trimmed.contains("youtube.com") || trimmed.contains("youtu.be")
                ? (trimmed.hasPrefix("http") ? trimmed : "https://\(trimmed)")
                : "https://www.youtube.com/\(handle.hasPrefix("@") ? "" : "@")\(handle)"
            if let url = URL(string: urlString) {
                let reply = try await http.get(url, headers: [
                    "User-Agent": LumenClients.webUserAgent,
                    "Accept-Language": LumenClients.acceptLanguage,
                ], label: "channel-page")
                let html = reply.text
                if let channelId = LumenText.firstMatch("\"channelId\":\"(UC[A-Za-z0-9_-]{22})\"", in: html)
                    ?? LumenText.firstMatch("channel_id=(UC[A-Za-z0-9_-]{22})", in: html) {
                    let ogTitle = LumenText.firstMatch("<meta property=\"og:title\" content=\"([^\"]+)\"", in: html)
                        ?? LumenText.firstMatch("<title>([^<]+)</title>", in: html)?.replacingOccurrences(of: " - YouTube", with: "")
                    return LumenChannel(id: channelId, name: ogTitle ?? channelId)
                }
            }
        }

        await ensureVisitorData()
        let json = try await postMetadata("search", extra: [
            "query": trimmed,
            "params": "EgIQAg%3D%3D", // channels filter
        ], label: "search[channels]")
        let channels = LumenFeedParser.channels(from: json, limit: 6)
        guard let first = channels.first else { throw LumenError.parse("no se encontro el canal") }
        return first
    }
}
