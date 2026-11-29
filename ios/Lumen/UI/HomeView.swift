import SwiftUI

// LUMEN - Inicio: cabecera, buscador, cola y secciones del feed.

struct HomeView: View {
    @EnvironmentObject private var state: LumenAppState

    @State private var isSearchPresented = false
    @State private var searchPrefill = ""
    @State private var expandedSectionIDs: Set<String> = []

    init() {}

    var body: some View {
        NavigationStack {
            ZStack {
                LumenTheme.background.ignoresSafeArea()
                VStack(spacing: 0) {
                    header
                    feed
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $isSearchPresented) {
                SearchView(initialQuery: searchPrefill)
                    .environmentObject(state)
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Text("Lumen")
                    .font(.system(size: 26, weight: .heavy, design: .rounded))
                    .foregroundStyle(LumenTheme.textPrimary)
                Spacer(minLength: 0)
                queueButton
            }
            searchButton
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private var searchButton: some View {
        Button {
            isSearchPresented = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(LumenTheme.textSecondary)
                Text("Buscar en YouTube")
                    .font(.system(size: 13))
                    .foregroundStyle(LumenTheme.textSecondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(LumenTheme.surfaceHigh)
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var queueButton: some View {
        Button {
            state.isShowingQueue = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "list.bullet")
                    .font(.system(size: 15, weight: .semibold))
                if !state.store.queue.isEmpty {
                    Text("\(state.store.queue.count)")
                        .font(.system(size: 11, weight: .bold))
                }
            }
            .foregroundStyle(state.store.queue.isEmpty ? LumenTheme.textSecondary : LumenTheme.accent)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(state.store.queue.isEmpty ? Color.clear : LumenTheme.accentSoft)
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Feed

    private var feed: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if state.homeSections.isEmpty {
                    homePlaceholder
                } else {
                    ForEach(state.homeSections) { section in
                        sectionView(section)
                    }
                }
            }
            .padding(.top, 2)
            .padding(.bottom, 24)
        }
        .refreshable {
            await refreshHomeAndWait()
        }
    }

    @MainActor
    private func refreshHomeAndWait() async {
        state.refreshHome(force: true)
        for _ in 0..<40 {
            if !state.isHomeLoading {
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    @ViewBuilder
    private var homePlaceholder: some View {
        VStack(spacing: 10) {
            if state.isHomeLoading {
                LumenLoadingRow(label: "Cargando inicio")
            } else if let error = state.homeError {
                LumenEmptyState(
                    icon: "square.stack.3d.up.slash",
                    title: "Sin contenido todavia",
                    message: error,
                    actionTitle: "Anadir canales",
                    action: {
                        state.selectedTab = 2
                    }
                )
                discoverChips
            } else {
                LumenEmptyState(
                    icon: "play.rectangle.on.rectangle",
                    title: "Tu inicio esta vacio",
                    message: "Busca videos o anade canales a tus suscripciones para llenar el inicio.",
                    actionTitle: "Buscar",
                    action: {
                        openSearch("")
                    }
                )
                discoverChips
            }
        }
    }

    /// Arranque en frio: temas reales que lanzan una busqueda de verdad.
    private var discoverChips: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Empieza por aqui")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(LumenTheme.textSecondary)
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(discoverTopics, id: \.self) { topic in
                        LumenChip(title: topic, selected: false) {
                            openSearch(topic)
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .scrollIndicators(.hidden)
            .padding(.horizontal, -16)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
    }

    private let discoverTopics: [String] = ["Musica", "Documentales", "Tecnologia", "Noticias", "Aprender"]

    private func openSearch(_ topic: String) {
        searchPrefill = topic
        isSearchPresented = true
    }

    @ViewBuilder
    private func sectionView(_ section: LumenHomeSection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            LumenSectionHeader(
                title: section.title,
                subtitle: section.subtitle,
                actionTitle: expandTitle(for: section),
                action: expandAction(for: section)
            )
            .padding(.horizontal, 16)

            if isCardsSection(section) {
                cardsRow(for: section)
            } else {
                rowsStack(for: section)
            }
        }
        .padding(.bottom, 4)
    }

    private func isCardsSection(_ section: LumenHomeSection) -> Bool {
        switch section.kind {
        case .continueWatching, .forYou:
            return true
        case .subscriptions, .shorts, .offline:
            return false
        }
    }

    private func isContinueWatching(_ section: LumenHomeSection) -> Bool {
        if case .continueWatching = section.kind {
            return true
        }
        return false
    }

    private func expandTitle(for section: LumenHomeSection) -> String? {
        guard !isCardsSection(section), section.videos.count > 6 else { return nil }
        return expandedSectionIDs.contains(section.id) ? "Ver menos" : "Ver mas"
    }

    private func expandAction(for section: LumenHomeSection) -> (() -> Void)? {
        guard expandTitle(for: section) != nil else { return nil }
        let action: () -> Void = {
            toggleExpanded(section.id)
        }
        return action
    }

    private func toggleExpanded(_ id: String) {
        if expandedSectionIDs.contains(id) {
            expandedSectionIDs.remove(id)
        } else {
            expandedSectionIDs.insert(id)
        }
    }

    private func visibleVideos(for section: LumenHomeSection) -> [LumenVideo] {
        guard !isCardsSection(section),
              !expandedSectionIDs.contains(section.id),
              section.videos.count > 6 else {
            return section.videos
        }
        return Array(section.videos.prefix(6))
    }

    private func cardsRow(for section: LumenHomeSection) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(section.videos) { video in
                    videoCard(video, showProgress: isContinueWatching(section))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
    }

    private func videoCard(_ video: LumenVideo, showProgress: Bool) -> some View {
        Button {
            state.open(video, from: .feed)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                LumenThumbnail(
                    url: video.thumbnailURL,
                    overlayText: video.durationLabel,
                    isLive: video.isLive,
                    corner: 10
                )
                .frame(width: 160, height: 90)
                .overlay(alignment: .bottom) {
                    if showProgress, let fraction = progressFraction(for: video) {
                        LumenProgressLine(fraction: fraction)
                    }
                }
                Text(video.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LumenTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(width: 160, alignment: .leading)
            }
            .frame(width: 160, alignment: .leading)
        }
        .buttonStyle(.plain)
        .contextMenu {
            videoMenu(for: video)
        }
    }

    private func progressFraction(for video: LumenVideo) -> Double? {
        guard let entry = state.store.history.first(where: { $0.videoId == video.id }) else {
            return nil
        }
        return entry.progressFraction
    }

    private func rowsStack(for section: LumenHomeSection) -> some View {
        VStack(spacing: 0) {
            ForEach(visibleVideos(for: section)) { video in
                videoRow(video)
            }
        }
        .padding(.horizontal, 16)
    }

    private func videoRow(_ video: LumenVideo) -> some View {
        Button {
            state.open(video, from: .feed)
        } label: {
            LumenVideoRow(video: video, showChannel: true)
        }
        .buttonStyle(.plain)
        .contextMenu {
            videoMenu(for: video)
        }
    }

    @ViewBuilder
    private func videoMenu(for video: LumenVideo) -> some View {
        Button {
            state.open(video, from: .feed)
        } label: {
            Label("Ver ahora", systemImage: "play.fill")
        }
        Button {
            state.enqueue(video)
        } label: {
            Label("Encolar", systemImage: "text.append")
        }
        Button {
            state.toggleWatchLater(video)
        } label: {
            Label("Guardar para luego", systemImage: "bookmark")
        }
        if let channelId = video.channelId {
            Button {
                state.openChannel(id: channelId, name: video.channelName ?? "Canal")
            } label: {
                Label("Ir al canal", systemImage: "person.crop.circle")
            }
        }
    }
}
