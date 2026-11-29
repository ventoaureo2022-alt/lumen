import Foundation
#if canImport(UIKit)
import UIKit
#endif
import SwiftUI

enum LumenPlayerMode: String {
    case hidden
    case mini
    case full
}

struct LumenHomeSection: Identifiable {
    enum Kind: String {
        case continueWatching
        case subscriptions
        case forYou
        case shorts
        case offline
    }

    let id: String
    let title: String
    let subtitle: String?
    let videos: [LumenVideo]
    let kind: Kind
}

/// App-wide state: what is on screen, what is playing and where the data comes from.
@MainActor
final class LumenAppState: ObservableObject {

    // MARK: navigation

    @Published var selectedTab: Int = 0
    @Published var playerMode: LumenPlayerMode = .hidden
    @Published private(set) var presentedVideo: LumenVideo?
    @Published var toast: String?
    @Published var isShowingQueue = false

    // MARK: feeds

    @Published private(set) var homeSections: [LumenHomeSection] = []
    @Published private(set) var isHomeLoading = false
    @Published private(set) var homeError: String?
    @Published private(set) var shortsFeed: [LumenVideo] = []
    @Published private(set) var isShortsLoading = false
    @Published private(set) var shortsError: String?
    @Published private(set) var subscriptionFeed: [LumenVideo] = []
    @Published private(set) var isSubsFeedLoading = false
    @Published private(set) var searchResults: [LumenVideo] = []
    @Published private(set) var searchContinuation: String?
    @Published private(set) var isSearching = false
    @Published private(set) var searchError: String?
    @Published private(set) var suggestions: [String] = []
    @Published private(set) var relatedVideos: [LumenVideo] = []
    @Published var currentChannel: LumenChannel?
    @Published private(set) var channelVideos: [LumenVideo] = []
    @Published private(set) var channelShorts: [LumenVideo] = []
    @Published private(set) var isChannelLoading = false
    @Published private(set) var channelError: String?

    // MARK: services

    let store: LumenStore
    let engine: LumenPlayerEngine
    let diag: LumenDiag
    private var toastTask: Task<Void, Never>?
    private var homeLoadedAt: Date = .distantPast
    private var lastSearchQuery = ""

    init(store: LumenStore = LumenStore(), diag: LumenDiag = .shared) {
        self.store = store
        self.diag = diag
        self.engine = LumenPlayerEngine(store: store, diag: diag)
        wireEngine()
    }

    private func wireEngine() {
        engine.onFinished = { [weak self] video in
            self?.advance(after: video)
        }
        engine.onNextRequested = { [weak self] in
            self?.playNext()
        }
        engine.onPreviousRequested = { [weak self] in
            self?.playPrevious()
        }
    }

    // MARK: app lifecycle

    func bootstrap() {
        diag.log("app", "arranque build \(LumenBuild.buildNumber) pipeline \(LumenBuild.pipelineMarker)")
        Task {
            await LumenInnerTube.shared.ensureVisitorData()
        }
        if store.subscriptions.isEmpty {
            diag.log("app", "sin suscripciones locales: la pestana Suscripciones explica como anadir")
        }
        refreshHome()
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            if !store.settings.backgroundAudio, engine.isPlaying {
                engine.pause()
                diag.log("app", "audio en segundo plano desactivado por ajuste: pausa")
            }
        case .active:
            engine.applySettings()
        default:
            break
        }
    }

    // MARK: player presentation

    func open(_ video: LumenVideo, from hint: LumenLoadHint = .feed) {
        presentedVideo = video
        playerMode = .full
        engine.load(video)
        diag.log("app", "abrir \(video.id) desde \(hint.rawValue)")
        Task { await loadRelated(for: video.id) }
    }

    func open(videoId: String, title: String, channelName: String? = nil, channelId: String? = nil) {
        let video = LumenVideo(id: videoId, title: title, channelId: channelId, channelName: channelName, source: "link")
        open(video, from: .url)
    }

    func openFromURL(_ text: String) {
        guard let videoId = LumenURL.videoId(from: text) else {
            showToast("Ese enlace no tiene un video de YouTube valido")
            return
        }
        open(videoId: videoId, title: "Video \(videoId)")
    }

    func minimizePlayer() {
        guard presentedVideo != nil else { return }
        playerMode = .mini
        engine.pause()
    }

    /// Minimizar con gesto real: primero abre PiP con el layer a pantalla completa
    /// (el sistema necesita la capa visible), y solo despues encoge la app. Si el
    /// dispositivo no soporta PiP se queda en mini en pausa, sin mentir al usuario.
    func minimizeToPictureInPicture() {
        guard presentedVideo != nil else { return }
        if engine.canUsePiP {
            engine.startPiP()
        }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self else { return }
            guard self.playerMode == .full else { return }
            self.playerMode = .mini
            if !self.engine.isPiPActive {
                self.engine.pause()
            }
        }
    }

    func expandPlayer() {
        guard presentedVideo != nil else { return }
        playerMode = .full
    }

    func closePlayer() {
        engine.stopAndClear()
        playerMode = .hidden
        presentedVideo = nil
        relatedVideos = []
    }

    func toggleMiniPlayerPlayback() {
        if engine.isPlaying {
            engine.pause()
            return
        }
        if engine.isPiPActive {
            engine.play()
            return
        }
        // Sin PiP el video no se ve desde la barra mini: se vuelve al reproductor completo.
        playerMode = .full
        engine.play()
    }

    // MARK: queue / next / previous

    func playNext() {
        if let next = store.dequeueNext() {
            open(videoId: next.videoId, title: next.title, channelName: next.channelName)
            return
        }
        if let candidate = relatedVideos.first(where: { $0.id != presentedVideo?.id }) {
            open(candidate, from: .related)
            return
        }
        showToast("No hay siguiente en la cola")
    }

    func playPrevious() {
        let previous = store.history.dropFirst().first(where: { $0.videoId != presentedVideo?.id })
        guard let previous else {
            engine.seek(to: 0)
            return
        }
        open(videoId: previous.videoId, title: previous.title, channelName: previous.channelName, channelId: previous.channelId)
    }

    private func advance(after video: LumenVideo) {
        diag.log("app", "siguiente tras \(video.id)")
        if let next = store.dequeueNext() {
            open(videoId: next.videoId, title: next.title, channelName: next.channelName)
            return
        }
        guard store.settings.autoPlayNext else { return }
        Task {
            if relatedVideos.isEmpty { await loadRelated(for: video.id) }
            if let candidate = relatedVideos.first(where: { $0.id != video.id && !$0.isShort }) {
                open(candidate, from: .related)
            } else {
                showToast("Fin: no encontre otro video relacionado")
            }
        }
    }

    func enqueue(_ video: LumenVideo) {
        let item = LumenQueueItem(
            videoId: video.id,
            title: video.title,
            channelName: video.channelName,
            durationSeconds: video.durationSeconds
        )
        store.enqueue(item)
        showToast("En cola: \(video.title.prefix(28))")
    }

    func enqueuePlaylist(_ videos: [LumenVideo]) {
        let items = videos.map {
            LumenQueueItem(videoId: $0.id, title: $0.title, channelName: $0.channelName, durationSeconds: $0.durationSeconds)
        }
        store.enqueue(contentsOf: items)
        showToast("\(items.count) videos en cola")
    }

    func toggleWatchLater(_ video: LumenVideo) {
        let item = LumenQueueItem(videoId: video.id, title: video.title, channelName: video.channelName, durationSeconds: video.durationSeconds)
        let added = store.toggleWatchLater(item)
        showToast(added ? "Guardado para luego" : "Quitado de Guardados")
    }

    // MARK: home

    func refreshHome(force: Bool = false) {
        if !force, Date().timeIntervalSince(homeLoadedAt) < 120, !homeSections.isEmpty { return }
        isHomeLoading = true
        homeError = nil
        Task {
            var sections: [LumenHomeSection] = []

            let continueEntries = store.continueWatching.prefix(12)
            if !continueEntries.isEmpty {
                let videos = continueEntries.map { entry in
                    LumenVideo(
                        id: entry.videoId,
                        title: entry.title,
                        channelId: entry.channelId,
                        channelName: entry.channelName,
                        durationSeconds: entry.duration,
                        isShort: entry.isShort,
                        source: "history"
                    )
                }
                sections.append(LumenHomeSection(id: "continue", title: "Seguir viendo", subtitle: nil, videos: Array(videos), kind: .continueWatching))
            }

            let subs = await refreshSubscriptionsFeed()
            if !subs.isEmpty {
                sections.append(LumenHomeSection(id: "subs", title: "Tus suscripciones", subtitle: "\(store.subscriptions.count) canales locales", videos: Array(subs.prefix(20)), kind: .subscriptions))
            }

            if let last = store.history.first {
                let related = await fetchRelated(videoId: last.videoId)
                if !related.isEmpty {
                    sections.append(LumenHomeSection(id: "foryou", title: "Porque viste \(last.title.prefix(38))", subtitle: nil, videos: Array(related.prefix(16)), kind: .forYou))
                }
            }

            if !store.watchLater.isEmpty {
                let videos = store.watchLater.prefix(12).map {
                    LumenVideo(id: $0.videoId, title: $0.title, channelName: $0.channelName, durationSeconds: $0.durationSeconds, source: "watchlater")
                }
                sections.append(LumenHomeSection(id: "later", title: "Guardados para luego", subtitle: nil, videos: Array(videos), kind: .offline))
            }

            if sections.isEmpty {
                homeError = store.subscriptions.isEmpty
                    ? "Anade canales en Suscripciones: Lumen no depende de la cuenta de Google"
                    : "No pude cargar novedades de tus canales ahora mismo"
            }

            homeSections = sections
            homeLoadedAt = Date()
            isHomeLoading = false
            diag.log("home", "secciones=\(sections.count) videos=\(sections.reduce(0) { $0 + $1.videos.count })")
        }
    }

    @discardableResult
    func refreshSubscriptionsFeed() async -> [LumenVideo] {
        let channels = store.subscriptions
        guard !channels.isEmpty else {
            subscriptionFeed = []
            return []
        }
        isSubsFeedLoading = true
        var collected: [LumenVideo] = []
        var failures = 0
        for channel in channels.prefix(24) {
            do {
                let feed = try await LumenRSS.load(channelId: channel.id)
                if !feed.videos.isEmpty {
                    store.storeFeed(channelId: channel.id, videos: feed.videos)
                }
                collected.append(contentsOf: feed.videos)
            } catch {
                failures += 1
                if let cached = store.cachedVideos(channelId: channel.id) {
                    collected.append(contentsOf: cached)
                }
            }
        }
        if failures > 0 {
            diag.log("rss", "\(failures) feeds fallaron; se uso cache local", isError: true)
        }
        var seen = Set<String>()
        let merged = collected.filter { seen.insert($0.id).inserted }
        subscriptionFeed = merged
        isSubsFeedLoading = false
        return merged
    }

    // MARK: shorts

    func refreshShorts(force: Bool = false) {
        if !force, !shortsFeed.isEmpty { return }
        guard !isShortsLoading else { return }
        isShortsLoading = true
        shortsError = nil
        Task {
            var shorts: [LumenVideo] = []
            for channel in store.subscriptions.prefix(6) {
                if let page = try? await LumenInnerTube.shared.channelPage(channelId: channel.id, shorts: true) {
                    shorts.append(contentsOf: page.items.filter { $0.isShort })
                }
            }
            if shorts.isEmpty {
                if let page = try? await LumenInnerTube.shared.search("shorts") {
                    shorts.append(contentsOf: page.items.filter { $0.isShort })
                }
            }
            var seen = Set<String>()
            shortsFeed = shorts.filter { seen.insert($0.id).inserted }
            isShortsLoading = false
            if shortsFeed.isEmpty {
                shortsError = "No encontre Shorts. Suscribete a canales o usa Buscar."
            }
            diag.log("shorts", "cargados \(shortsFeed.count) shorts")
        }
    }

    // MARK: search

    func runSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastSearchQuery = trimmed
        isSearching = true
        searchError = nil
        searchResults = []
        searchContinuation = nil
        store.addSearch(trimmed)
        Task {
            do {
                let page = try await LumenInnerTube.shared.search(trimmed)
                searchResults = page.items
                searchContinuation = page.continuation
                if page.items.isEmpty { searchError = "Sin resultados" }
                diag.log("search", "'\(trimmed)' -> \(page.items.count) resultados")
            } catch {
                searchError = error.localizedDescription
            }
            isSearching = false
        }
    }

    func loadMoreSearchResults() {
        guard let token = searchContinuation, !token.isEmpty, !isSearching else { return }
        isSearching = true
        Task {
            do {
                let page = try await LumenInnerTube.shared.searchMore(continuation: token)
                var seen = Set(searchResults.map { $0.id })
                searchResults.append(contentsOf: page.items.filter { seen.insert($0.id).inserted })
                searchContinuation = page.continuation
            } catch {
                diag.log("search", "pagina siguiente fallo: \(error.localizedDescription)", isError: true)
            }
            isSearching = false
        }
    }

    func updateSuggestions(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            suggestions = []
            return
        }
        Task {
            let values = (try? await LumenInnerTube.shared.suggestions(trimmed)) ?? []
            if lastSearchQuery != trimmed { suggestions = values }
        }
    }

    // MARK: channels

    func openChannel(id: String, name: String) {
        currentChannel = LumenChannel(id: id, name: name)
        loadChannel(id: id)
    }

    func closeChannel() {
        currentChannel = nil
        channelVideos = []
        channelShorts = []
        channelError = nil
    }

    func loadChannel(id: String) {
        isChannelLoading = true
        channelError = nil
        channelVideos = []
        channelShorts = []
        Task {
            async let videosPage = LumenInnerTube.shared.channelPage(channelId: id, shorts: false)
            async let shortsPage = LumenInnerTube.shared.channelPage(channelId: id, shorts: true)
            do {
                let (videos, shorts) = try await (videosPage, shortsPage)
                channelVideos = videos.items
                channelShorts = shorts.items
                if videos.items.isEmpty && shorts.items.isEmpty {
                    channelError = "Este canal no devolvio videos"
                }
            } catch {
                // The browse endpoint can be rate-limited by IP. The public RSS feed of the
                // channel works without any of that, so the channel still lists its videos.
                if let cached = store.cachedVideos(channelId: id), !cached.isEmpty {
                    channelVideos = cached
                    diag.log("channel", "canal \(id) desde cache (\(cached.count) videos)")
                } else if let feed = try? await LumenRSS.load(channelId: id), !feed.videos.isEmpty {
                    channelVideos = feed.videos
                    store.storeFeed(channelId: id, videos: feed.videos)
                    diag.log("channel", "canal \(id) servido por RSS (\(feed.videos.count) videos)")
                } else {
                    channelError = error.localizedDescription
                }
            }
            isChannelLoading = false
        }
    }

    func subscribe(_ channel: LumenChannel) {
        let added = store.toggleSubscription(channel)
        showToast(added ? "Suscrito a \(channel.name)" : "Ya no sigues a \(channel.name)")
        if added {
            Task {
                await refreshSubscriptionsFeed()
                refreshHome(force: true)
            }
        }
    }

    func addSubscriptionFromInput(_ input: String) {
        Task {
            do {
                let channel = try await LumenInnerTube.shared.resolveChannel(input)
                if store.isSubscribed(channelId: channel.id) {
                    showToast("Ya sigues a \(channel.name)")
                    return
                }
                store.toggleSubscription(channel)
                showToast("Suscrito a \(channel.name)")
                await refreshSubscriptionsFeed()
                refreshHome(force: true)
            } catch {
                showToast("No pude encontrar ese canal")
                diag.log("subs", "alta fallida para '\(input)': \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: related

    func loadRelated(for videoId: String) async {
        let related = await fetchRelated(videoId: videoId)
        relatedVideos = related
    }

    private func fetchRelated(videoId: String) async -> [LumenVideo] {
        do {
            let page = try await LumenInnerTube.shared.related(videoId: videoId)
            return page.items.filter { $0.id != videoId }
        } catch {
            diag.log("related", "fallo para \(videoId): \(error.localizedDescription)", isError: true)
            return []
        }
    }

    // MARK: diagnostics

    /// Prueba real lanzada desde Ajustes > Diagnostico: visitor, extraccion, busqueda y
    /// relacionados. Cada paso queda escrito en el log con su resultado exacto.
    func runDiagnosticProbe() {
        Task {
            diag.log("test", "== prueba de extraccion ==")
            await LumenInnerTube.shared.ensureVisitorData(force: true)
            do {
                let plan = try await LumenInnerTube.shared.playbackPlan(videoId: "dQw4w9WgXcQ", quality: .auto, preferHLS: store.settings.preferHLS)
                diag.log("test", "extraccion OK: cliente=\(plan.client) ruta=\(plan.kind) alturas=\(plan.availableHeights) live=\(plan.isLive) captions=\(plan.captions.count)")
            } catch {
                diag.log("test", "extraccion FALLO: \(error.localizedDescription)", isError: true)
            }
            do {
                let page = try await LumenInnerTube.shared.search("lofi")
                diag.log("test", "busqueda OK: \(page.items.count) resultados (primero \(page.items.first?.id ?? "-"))")
            } catch {
                diag.log("test", "busqueda FALLO: \(error.localizedDescription)", isError: true)
            }
            do {
                let page = try await LumenInnerTube.shared.related(videoId: "dQw4w9WgXcQ")
                diag.log("test", "relacionados OK: \(page.items.count) (primero \(page.items.first?.id ?? "-"))")
            } catch {
                diag.log("test", "relacionados FALLO: \(error.localizedDescription)", isError: true)
            }
            showToast("Prueba terminada: revisa el log")
        }
    }

    // MARK: settings

    func updateSettings(_ transform: (inout LumenSettings) -> Void) {
        store.updateSettings(transform)
        engine.applySettings()
    }

    func changeQuality(_ quality: LumenQuality) {
        updateSettings { $0.maxQuality = quality }
        if playerMode != .hidden { engine.reloadWithQuality() }
        showToast("Calidad: \(quality.label)")
    }

    // MARK: toast

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2600))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.toast = nil }
        }
    }
}
