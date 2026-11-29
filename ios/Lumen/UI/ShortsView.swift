import Foundation
import SwiftUI

/// Shorts tab.
///
/// Shorts are browsed as a vertical, full-height pager of poster cards. There is
/// NO second video layer in this tab: tapping a card hands the video to the one
/// shared AVPlayer engine through `state.open(video, from: .shorts)`, which is
/// what gives no ads, native PiP, speed and quality.
struct ShortsView: View {
    @EnvironmentObject private var state: LumenAppState

    /// Local page index. It is always read through `page`, which clips it to the
    /// current feed size so a shrinking feed can never leave the pager on a page
    /// that no longer exists.
    @State private var index: Int = 0

    init() {}

    private var feed: [LumenVideo] { state.shortsFeed }

    private var page: Binding<Int> {
        Binding(
            get: { Self.clip(index, count: feed.count) },
            set: { index = $0 }
        )
    }

    private static func clip(_ value: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(0, value), count - 1)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(LumenTheme.background.ignoresSafeArea())
        .onAppear {
            state.refreshShorts()
            index = Self.clip(index, count: feed.count)
        }
        .onChange(of: state.shortsFeed.count) { _, newCount in
            index = Self.clip(index, count: newCount)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Shorts")
                    .font(.system(size: 26, weight: .heavy))
                    .foregroundStyle(LumenTheme.textPrimary)
                Text(feed.isEmpty ? "Sin Shorts cargados" : "\(feed.count) shorts cargados")
                    .font(.system(size: 11))
                    .foregroundStyle(LumenTheme.textTertiary)
            }
            Spacer(minLength: 0)
            if state.isShortsLoading {
                ProgressView()
                    .tint(LumenTheme.accent)
            }
            LumenIconButton(systemName: "arrow.clockwise", tint: LumenTheme.textSecondary) {
                state.refreshShorts(force: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if !feed.isEmpty {
            pager
        } else if state.isShortsLoading {
            LumenLoadingRow(label: "Buscando Shorts")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = state.shortsError {
            LumenEmptyState(
                icon: "bolt.slash",
                title: "Shorts no disponibles",
                message: error,
                actionTitle: "Suscribe a canales",
                action: { state.selectedTab = 2 }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            LumenEmptyState(
                icon: "bolt",
                title: "Sin Shorts todavia",
                message: "Tus canales no han publicado Shorts o aun no sigues ninguno. Anade canales en Suscripciones o busca en Inicio.",
                actionTitle: "Buscar Shorts",
                action: { state.selectedTab = 0 }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var pager: some View {
        GeometryReader { geometry in
            let chrome: CGFloat = 172
            let availablePosterHeight = max(120, geometry.size.height - chrome)
            let posterHeight = min(availablePosterHeight, max(120, geometry.size.width - 48) * 16.0 / 9.0)
            let posterWidth = posterHeight * 9.0 / 16.0

            TabView(selection: page) {
                ForEach(feed.indices, id: \.self) { position in
                    shortPage(
                        video: feed[position],
                        position: position,
                        posterWidth: posterWidth,
                        posterHeight: posterHeight
                    )
                    .tag(position)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - One short

    /// Reproduce este Short y encola los siguientes del feed, para que el autoplay
    /// siga con Shorts en vez de saltar a un video relacionado cualquiera.
    private func playFrom(_ video: LumenVideo) {
        if let index = state.shortsFeed.firstIndex(where: { $0.id == video.id }) {
            let upcoming = state.shortsFeed.dropFirst(index + 1).prefix(20)
            if !upcoming.isEmpty {
                let items = upcoming.map {
                    LumenQueueItem(
                        videoId: $0.id,
                        title: $0.title,
                        channelName: $0.channelName,
                        durationSeconds: $0.durationSeconds
                    )
                }
                state.store.enqueue(contentsOf: Array(items))
            }
        }
        state.open(video, from: .shorts)
    }

    private func meta(for video: LumenVideo) -> String {        let values = [LumenFormat.views(video.viewCountText), video.publishedText ?? ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return values.joined(separator: " - ")
    }

    @ViewBuilder
    private func shortPage(
        video: LumenVideo,
        position: Int,
        posterWidth: CGFloat,
        posterHeight: CGFloat
    ) -> some View {
        let metaText = meta(for: video)

        VStack(spacing: 12) {
            ZStack(alignment: .topTrailing) {
                LumenThumbnail(
                    url: video.thumbnailURL,
                    overlayText: video.durationLabel,
                    corner: 18
                )
                .frame(width: posterWidth, height: posterHeight)

                Text("\(position + 1)/\(feed.count)")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.62))
                    .foregroundStyle(Color.white)
                    .clipShape(Capsule())
                    .padding(10)
            }
            .contentShape(Rectangle())
            .onTapGesture { playFrom(video) }

            VStack(spacing: 4) {
                Text(video.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(LumenTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(video.channelName ?? "Canal desconocido")
                    .font(.system(size: 12))
                    .foregroundStyle(LumenTheme.textSecondary)
                    .lineLimit(1)
                if !metaText.isEmpty {
                    Text(metaText)
                        .font(.system(size: 11))
                        .foregroundStyle(LumenTheme.textTertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 20)

            HStack(spacing: 10) {
                Button {
                    playFrom(video)
                } label: {
                    Label("Reproducir", systemImage: "play.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(LumenTheme.accent)
                        .foregroundStyle(Color.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    state.enqueue(video)
                } label: {
                    Label("Encolar", systemImage: "text.badge.plus")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(LumenTheme.surfaceHigh)
                        .foregroundStyle(LumenTheme.textSecondary)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(.bottom, 8)
    }
}
