import Foundation
import SwiftUI

/// Subscriptions tab.
///
/// Everything here is local: the channels live in `LumenStore` because Lumen does
/// not use the Google account, and their videos come from the public YouTube RSS
/// feeds. The only network call is `refreshSubscriptionsFeed()`.
struct SubscriptionsView: View {
    @EnvironmentObject private var state: LumenAppState

    @State private var isAddingChannel = false
    @State private var channelInput = ""

    init() {}

    private var subscriptions: [LumenChannel] { state.store.subscriptions }

    /// The tab never renders more than 40 rows: the RSS feeds already cap each
    /// channel at 20 entries.
    private var feed: [LumenVideo] { Array(state.subscriptionFeed.prefix(40)) }

    private var trimmedInput: String {
        channelInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            List {
                if subscriptions.isEmpty {
                    emptySection
                } else {
                    channelsSection
                    videosSection
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(LumenTheme.background.ignoresSafeArea())
            .navigationTitle("Suscripciones")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    refreshButton
                }
            }
            .refreshable {
                _ = await state.refreshSubscriptionsFeed()
            }
            .sheet(isPresented: $isAddingChannel) {
                addChannelSheet
            }
        }
    }

    // MARK: - Toolbar

    private var refreshButton: some View {
        Button {
            refreshFeed()
        } label: {
            if state.isSubsFeedLoading {
                ProgressView()
                    .tint(LumenTheme.accent)
            } else {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(LumenTheme.textPrimary)
            }
        }
        .disabled(state.isSubsFeedLoading)
        .accessibilityLabel("Actualizar suscripciones")
    }

    // MARK: - Empty state

    private var emptySection: some View {
        Section {
            LumenEmptyState(
                icon: "person.badge.plus",
                title: "Sin suscripciones",
                message: "Lumen no usa tu cuenta de Google: los canales se guardan en este iPhone y se leen por RSS publico. Pega un @handle o una URL de canal.",
                actionTitle: "Anadir canal",
                action: { isAddingChannel = true }
            )
            .listRowBackground(LumenTheme.background)
            .listRowSeparator(.hidden)
        }
    }

    // MARK: - Section 1: channels

    private var channelsSection: some View {
        Section {
            HStack(spacing: 8) {
                Text("\(subscriptions.count) canales en este iPhone")
                    .font(.system(size: 12))
                    .foregroundStyle(LumenTheme.textSecondary)
                Spacer(minLength: 0)
                Button {
                    isAddingChannel = true
                } label: {
                    Label("Anadir canal", systemImage: "plus.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(LumenTheme.accent)
                }
                .buttonStyle(.plain)
            }
            .listRowBackground(LumenTheme.background)
            .listRowSeparator(.hidden)

            ForEach(subscriptions) { channel in
                channelRow(channel)
                    .listRowBackground(LumenTheme.background)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            unsubscribe(channel)
                        } label: {
                            Label("Dejar de seguir", systemImage: "person.badge.minus")
                        }
                    }
            }
        } header: {
            sectionHeader
        }
    }

    private var sectionHeader: some View {
        Text("Tus canales")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(LumenTheme.textPrimary)
            .textCase(nil)
    }

    private func channelRow(_ channel: LumenChannel) -> some View {
        Button {
            state.openChannel(id: channel.id, name: channel.name)
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(LumenTheme.surfaceHigh)
                    Text(initial(for: channel.name))
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(LumenTheme.textPrimary)
                }
                .frame(width: 38, height: 38)

                VStack(alignment: .leading, spacing: 2) {
                    Text(channel.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(LumenTheme.textPrimary)
                        .lineLimit(1)
                    Text("\(cachedCount(channelId: channel.id)) videos en cache")
                        .font(.system(size: 11))
                        .foregroundStyle(LumenTheme.textTertiary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(LumenTheme.textTertiary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Section 2: latest videos

    private var videosSection: some View {
        Section {
            if feed.isEmpty {
                if state.isSubsFeedLoading {
                    LumenLoadingRow(label: "Leyendo feeds RSS")
                        .listRowBackground(LumenTheme.background)
                        .listRowSeparator(.hidden)
                } else {
                    Text("Sin videos nuevos de tus canales ahora mismo.")
                        .font(.system(size: 12))
                        .foregroundStyle(LumenTheme.textSecondary)
                        .listRowBackground(LumenTheme.background)
                        .listRowSeparator(.hidden)
                }
            } else {
                ForEach(feed) { video in
                    videoRow(video)
                        .listRowBackground(LumenTheme.background)
                        .listRowSeparator(.hidden)
                }
            }
        } header: {
            videosHeader
        }
    }

    private var videosHeader: some View {
        HStack(spacing: 6) {
            Text("Ultimos videos")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(LumenTheme.textPrimary)
                .textCase(nil)
            Spacer(minLength: 0)
            if state.isSubsFeedLoading {
                ProgressView()
                    .tint(LumenTheme.accent)
            } else if !feed.isEmpty {
                Text("\(feed.count) videos")
                    .font(.system(size: 11))
                    .foregroundStyle(LumenTheme.textTertiary)
            }
        }
    }

    private func videoRow(_ video: LumenVideo) -> some View {
        Button {
            state.open(video, from: .feed)
        } label: {
            LumenVideoRow(video: video)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                state.enqueue(video)
            } label: {
                Label("Encolar", systemImage: "text.badge.plus")
            }
            Button {
                state.toggleWatchLater(video)
            } label: {
                Label("Guardar", systemImage: "bookmark")
            }
            if let channelId = video.channelId, !channelId.isEmpty {
                Button {
                    state.openChannel(id: channelId, name: video.channelName ?? "Canal")
                } label: {
                    Label("Ir al canal", systemImage: "person.crop.circle")
                }
            }
        }
    }

    // MARK: - Add channel sheet

    private var addChannelSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("Anadir un canal")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(LumenTheme.textPrimary)

                TextField("@handle, URL del canal o UC...", text: $channelInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(LumenTheme.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .submitLabel(.go)
                    .onSubmit { confirmAddChannel() }
                    .padding(12)
                    .background(LumenTheme.surfaceHigh)
                    .clipShape(Capsule())

                Text("Se acepta @handle, youtube.com/@handle, youtube.com/channel/UC... o un ID que empiece por UC. Lumen resuelve el canal con datos publicos: no se usa tu cuenta de Google.")
                    .font(.system(size: 11))
                    .foregroundStyle(LumenTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    confirmAddChannel()
                } label: {
                    Text("Anadir")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(trimmedInput.isEmpty ? LumenTheme.surfaceHigh : LumenTheme.accent)
                        .foregroundStyle(trimmedInput.isEmpty ? LumenTheme.textTertiary : Color.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(trimmedInput.isEmpty)

                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(LumenTheme.background.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") {
                        isAddingChannel = false
                    }
                    .foregroundStyle(LumenTheme.textSecondary)
                }
            }
        }
        .presentationDetents([.medium])
    }

    // MARK: - Actions

    private func refreshFeed() {
        Task {
            _ = await state.refreshSubscriptionsFeed()
        }
    }

    private func confirmAddChannel() {
        let text = trimmedInput
        guard !text.isEmpty else { return }
        state.addSubscriptionFromInput(text)
        channelInput = ""
        isAddingChannel = false
    }

    private func unsubscribe(_ channel: LumenChannel) {
        state.store.removeSubscription(channelId: channel.id)
        state.showToast("Ya no sigues a \(channel.name)")
        Task {
            _ = await state.refreshSubscriptionsFeed()
        }
    }

    private func cachedCount(channelId: String) -> Int {
        state.store.cachedVideos(channelId: channelId)?.count ?? 0
    }

    private func initial(for name: String) -> String {
        guard let first = name.trimmingCharacters(in: .whitespacesAndNewlines).first else {
            return "?"
        }
        return String(first).uppercased()
    }
}
