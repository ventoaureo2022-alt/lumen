import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Channel sheet.
///
/// RootView sets `state.currentChannel` and `state.loadChannel(id:)` before
/// presenting this view, so the header can be painted immediately while the
/// channel pages are still loading. Closing the sheet goes through
/// `state.closeChannel()`; this view never assigns `currentChannel` itself.
struct ChannelView: View {
    let channel: LumenChannel

    @EnvironmentObject private var state: LumenAppState
    @Environment(\.dismiss) private var dismiss

    init(channel: LumenChannel) {
        self.channel = channel
    }

    private var isSubscribed: Bool {
        state.store.isSubscribed(channelId: channel.id)
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    channelContent
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .background(LumenTheme.background.ignoresSafeArea())
            .refreshable { await reload() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cerrar") { close() }
                        .foregroundStyle(LumenTheme.textSecondary)
                }
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(LumenTheme.surfaceHigh)
                    Text(initial)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(LumenTheme.textPrimary)
                }
                .frame(width: 46, height: 46)

                VStack(alignment: .leading, spacing: 3) {
                    Text(channel.name)
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(LumenTheme.textPrimary)
                        .lineLimit(2)
                    Text(channel.id)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(LumenTheme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Button {
                    state.subscribe(channel)
                } label: {
                    Text(isSubscribed ? "Suscrito" : "Suscribirse")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(isSubscribed ? LumenTheme.surfaceHigh : LumenTheme.accent)
                        .foregroundStyle(isSubscribed ? LumenTheme.textSecondary : Color.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    copyChannelId()
                } label: {
                    Label("Copiar ID", systemImage: "doc.on.doc")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(LumenTheme.surfaceHigh)
                        .foregroundStyle(LumenTheme.textSecondary)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 12)
    }

    private var initial: String {
        guard let first = channel.name.trimmingCharacters(in: .whitespacesAndNewlines).first else {
            return "?"
        }
        return String(first).uppercased()
    }

    // MARK: - Body

    @ViewBuilder
    private var channelContent: some View {
        if state.isChannelLoading {
            LumenLoadingRow(label: "Cargando canal")
        } else if let error = state.channelError {
            errorBanner(error)
        } else {
            if !state.channelShorts.isEmpty {
                shortsRow
            }
            if state.channelVideos.isEmpty {
                if state.channelShorts.isEmpty {
                    LumenEmptyState(
                        icon: "film",
                        title: "Sin videos",
                        message: "El canal no devolvio ningun video en este momento.",
                        actionTitle: "Reintentar",
                        action: { state.loadChannel(id: channel.id) }
                    )
                    .padding(.top, 16)
                }
            } else {
                LumenSectionHeader(
                    title: "Videos",
                    subtitle: "\(state.channelVideos.count) en el canal",
                    actionTitle: "Encolar todo",
                    action: { state.enqueuePlaylist(Array(state.channelVideos.prefix(20))) }
                )
                ForEach(state.channelVideos) { video in
                    Button {
                        state.open(video, from: .channel)
                    } label: {
                        LumenVideoRow(video: video)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var shortsRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            LumenSectionHeader(
                title: "Shorts",
                subtitle: "\(state.channelShorts.count) clips cortos"
            )
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(state.channelShorts) { video in
                        Button {
                            state.open(video, from: .channel)
                        } label: {
                            LumenShortTile(video: video)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(LumenTheme.accent)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(LumenTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                state.loadChannel(id: channel.id)
            } label: {
                Text("Reintentar")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(LumenTheme.accentSoft)
                    .foregroundStyle(LumenTheme.accent)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LumenTheme.surface)
        .padding(.top, 8)
    }

    // MARK: - Actions

    private func close() {
        dismiss()
        state.closeChannel()
    }

    private func copyChannelId() {
        #if canImport(UIKit)
        UIPasteboard.general.string = channel.id
        #endif
        state.showToast("ID copiado: \(channel.id)")
    }

    /// `loadChannel` starts its work in a Task and flags `isChannelLoading`
    /// synchronously, so pull-to-refresh waits for that flag to clear.
    private func reload() async {
        state.loadChannel(id: channel.id)
        var attempts = 0
        while state.isChannelLoading && attempts < 40 {
            try? await Task.sleep(for: .milliseconds(200))
            attempts += 1
        }
    }
}
