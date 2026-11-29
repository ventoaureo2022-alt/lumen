import Foundation
import SwiftUI

// MARK: - Queue sheet

/// Sheet with the local play queue and the related videos of the current one.
struct QueueSheetView: View {
    @EnvironmentObject private var state: LumenAppState

    init() {}

    var body: some View {
        LumenQueueSheetContent(state: state, store: state.store)
    }
}

// MARK: - Content

struct LumenQueueSheetContent: View {
    @ObservedObject var state: LumenAppState
    @ObservedObject var store: LumenStore

    @Environment(\.dismiss) private var dismiss

    private var relatedVideos: [LumenVideo] {
        Array(state.relatedVideos.prefix(12))
    }

    var body: some View {
        NavigationStack {
            List {
                queueSection
                relatedSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Cola y relacionados")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cerrar") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    EditButton()
                        .disabled(store.queue.isEmpty)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Vaciar") {
                        store.clearQueue()
                    }
                    .disabled(store.queue.isEmpty)
                }
            }
        }
    }

    // MARK: queue section

    @ViewBuilder
    private var queueSection: some View {
        Section {
            if store.queue.isEmpty {
                LumenEmptyState(
                    icon: "list.bullet",
                    title: "La cola esta vacia",
                    message: "Anade videos con el boton Encolar de cualquier lista o con los relacionados de aqui abajo."
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                ForEach(store.queue) { item in
                    Button(action: {
                        openItem(item)
                    }) {
                        queueRow(item)
                    }
                    .buttonStyle(.plain)
                }
                .onDelete(perform: deleteQueueItems)
                .onMove(perform: moveQueueItems)
            }
        } header: {
            HStack {
                Text("En cola")
                Spacer(minLength: 0)
                if !store.queue.isEmpty {
                    Text("\(store.queue.count) videos")
                        .font(.system(size: 11))
                        .foregroundStyle(LumenTheme.textTertiary)
                }
            }
        }
    }

    private func queueRow(_ item: LumenQueueItem) -> some View {
        HStack(spacing: 10) {
            LumenThumbnail(
                url: LumenURL.thumbnail(videoId: item.videoId),
                overlayText: durationText(item.durationSeconds),
                corner: 8
            )
            .frame(width: 96, height: 54)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(LumenTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let channel = item.channelName, !channel.isEmpty {
                    Text(channel)
                        .font(.system(size: 11))
                        .foregroundStyle(LumenTheme.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }

    // MARK: related section

    @ViewBuilder
    private var relatedSection: some View {
        Section {
            if relatedVideos.isEmpty {
                Text("Sin videos relacionados por ahora.")
                    .font(.system(size: 12))
                    .foregroundStyle(LumenTheme.textTertiary)
            } else {
                Button {
                    state.enqueuePlaylist(Array(state.relatedVideos.prefix(12)))
                } label: {
                    Label("Encolar todos", systemImage: "text.badge.plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(LumenTheme.accent)
                }
                .buttonStyle(.plain)

                ForEach(relatedVideos) { video in
                    HStack(spacing: 8) {
                        LumenVideoRow(video: video)
                        Button {
                            state.enqueue(video)
                        } label: {
                            Text(store.isInQueue(videoId: video.id) ? "En cola" : "Encolar")
                                .font(.system(size: 11, weight: .semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(LumenTheme.accentSoft)
                                .foregroundStyle(LumenTheme.accent)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        } header: {
            HStack {
                Text("Relacionados")
                Spacer(minLength: 0)
                Text("\(relatedVideos.count)")
                    .font(.system(size: 11))
                    .foregroundStyle(LumenTheme.textTertiary)
            }
        }
    }

    // MARK: actions

    private func openItem(_ item: LumenQueueItem) {
        state.open(videoId: item.videoId, title: item.title, channelName: item.channelName)
        dismiss()
    }

    private func deleteQueueItems(_ offsets: IndexSet) {
        let ids = offsets.compactMap { index in
            store.queue.indices.contains(index) ? store.queue[index].videoId : nil
        }
        for id in ids {
            store.removeFromQueue(videoId: id)
        }
    }

    private func moveQueueItems(_ source: IndexSet, _ destination: Int) {
        guard let from = source.first else { return }
        store.moveInQueue(from: from, to: destination)
    }

    private func durationText(_ seconds: Double?) -> String? {
        guard let seconds, seconds > 0 else { return nil }
        return LumenFormat.duration(seconds)
    }
}
