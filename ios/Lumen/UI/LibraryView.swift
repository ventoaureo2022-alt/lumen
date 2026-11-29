import SwiftUI

// Biblioteca local de LUMEN.
// Todo lo que se ve sale de LumenStore (JSON en el sandbox de la app); no hay
// numeros inventados ni filas decorativas: cada fila abre un video y cada boton
// escribe en el store.

struct LibraryView: View {
    @EnvironmentObject private var state: LumenAppState

    var body: some View {
        LumenLibraryScreen(store: state.store)
    }
}

private struct LumenLibraryScreen: View {
    @EnvironmentObject private var state: LumenAppState
    @ObservedObject var store: LumenStore

    @State private var confirmClearHistory = false

    var body: some View {
        NavigationStack {
            List {
                historySection
                watchLaterSection
                queueSection
                storageSection
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(LumenTheme.background)
            .navigationTitle("Biblioteca")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        confirmClearHistory = true
                    } label: {
                        Text("Borrar historial")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .disabled(store.history.isEmpty)
                }
            }
            .confirmationDialog(
                "Borrar todo el historial?",
                isPresented: $confirmClearHistory,
                titleVisibility: .visible
            ) {
                Button("Borrar historial", role: .destructive) {
                    store.clearHistory()
                    store.flush()
                }
                Button("Cancelar", role: .cancel) { }
            } message: {
                Text("Se descartan las posiciones de reanudacion guardadas en este dispositivo. Tu cuenta de YouTube no se toca.")
            }
        }
        .tint(LumenTheme.accent)
    }

    // MARK: - Historial

    private var historyEntries: [LumenHistoryEntry] {
        Array(store.history.prefix(50))
    }

    private var historySubtitle: String? {
        guard !store.history.isEmpty else { return nil }
        if store.history.count > 50 {
            return "50 de \(store.history.count) videos"
        }
        return "\(store.history.count) videos"
    }

    private var historySection: some View {
        Section {
            if historyEntries.isEmpty {
                LumenEmptyState(
                    icon: "clock.arrow.circlepath",
                    title: "Sin historial",
                    message: store.settings.saveWatchHistory
                        ? "Los videos que abras aparecen aqui con el minuto exacto donde los dejaste."
                        : "El historial local esta desactivado en Ajustes: no se guarda ninguna posicion."
                )
                .listRowBackground(LumenTheme.surface)
            } else {
                ForEach(historyEntries) { entry in
                    historyRow(entry)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                store.removeHistory(videoId: entry.videoId)
                            } label: {
                                Label("Quitar", systemImage: "trash")
                            }
                        }
                }
            }
        } header: {
            LumenSectionHeader(title: "Historial", subtitle: historySubtitle)
                .textCase(nil)
        }
    }

    private func historyRow(_ entry: LumenHistoryEntry) -> some View {
        Button {
            state.open(
                videoId: entry.videoId,
                title: entry.title,
                channelName: entry.channelName,
                channelId: entry.channelId
            )
        } label: {
            HStack(alignment: .top, spacing: 10) {
                LumenThumbnail(
                    url: LumenURL.thumbnail(videoId: entry.videoId),
                    overlayText: LumenFormat.duration(entry.duration)
                )
                .frame(width: 120, height: 68)

                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(LumenTheme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let channel = entry.channelName, !channel.isEmpty {
                        Text(channel)
                            .font(.system(size: 12))
                            .foregroundStyle(LumenTheme.textSecondary)
                            .lineLimit(1)
                    }
                    LumenProgressLine(fraction: entry.progressFraction)
                    Text(LumenFormat.relative(entry.updatedAt))
                        .font(.system(size: 11))
                        .foregroundStyle(LumenTheme.textTertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .listRowBackground(LumenTheme.surface)
    }

    // MARK: - Guardados para luego

    private var watchLaterSubtitle: String? {
        store.watchLater.isEmpty ? nil : "\(store.watchLater.count) guardados"
    }

    private var watchLaterSection: some View {
        Section {
            if store.watchLater.isEmpty {
                LumenEmptyState(
                    icon: "bookmark",
                    title: "Nada guardado",
                    message: "Guarda un video para luego y aqui podras abrirlo o encolarlo con el resto."
                )
                .listRowBackground(LumenTheme.surface)
            } else {
                ForEach(store.watchLater) { item in
                    watchLaterRow(item)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                removeFromWatchLater(item)
                            } label: {
                                Label("Quitar", systemImage: "trash")
                            }
                        }
                }

                Button {
                    enqueueAllWatchLater()
                } label: {
                    Label("Encolar todos", systemImage: "text.badge.plus")
                        .font(.system(size: 13, weight: .semibold))
                }
                .listRowBackground(LumenTheme.surface)
            }
        } header: {
            LumenSectionHeader(title: "Guardados para luego", subtitle: watchLaterSubtitle)
                .textCase(nil)
        }
    }

    private func watchLaterRow(_ item: LumenQueueItem) -> some View {
        Button {
            state.open(videoId: item.videoId, title: item.title, channelName: item.channelName)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                LumenThumbnail(
                    url: LumenURL.thumbnail(videoId: item.videoId),
                    overlayText: item.durationSeconds.map { LumenFormat.duration($0) }
                )
                .frame(width: 120, height: 68)

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(LumenTheme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let channel = item.channelName, !channel.isEmpty {
                        Text(channel)
                            .font(.system(size: 12))
                            .foregroundStyle(LumenTheme.textSecondary)
                            .lineLimit(1)
                    }
                    Text("Guardado \(LumenFormat.relative(item.addedAt))")
                        .font(.system(size: 11))
                        .foregroundStyle(LumenTheme.textTertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .listRowBackground(LumenTheme.surface)
    }

    private func removeFromWatchLater(_ item: LumenQueueItem) {
        state.toggleWatchLater(
            LumenVideo(
                id: item.videoId,
                title: item.title,
                channelName: item.channelName,
                durationSeconds: item.durationSeconds,
                source: "watchlater"
            )
        )
    }

    private func enqueueAllWatchLater() {
        for item in store.watchLater {
            state.enqueue(
                LumenVideo(
                    id: item.videoId,
                    title: item.title,
                    channelName: item.channelName,
                    durationSeconds: item.durationSeconds,
                    source: "watchlater"
                )
            )
        }
    }

    // MARK: - Cola

    private var queueSection: some View {
        Section {
            if store.queue.isEmpty {
                LumenEmptyState(
                    icon: "text.badge.plus",
                    title: "Cola vacia",
                    message: "Encola videos desde el reproductor o con Encolar todos; se reproducen en orden."
                )
                .listRowBackground(LumenTheme.surface)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("\(store.queue.count) videos en espera")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(LumenTheme.textPrimary)
                    HStack(spacing: 18) {
                        Button {
                            state.isShowingQueue = true
                        } label: {
                            Label("Abrir cola", systemImage: "list.bullet")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        Button(role: .destructive) {
                            store.clearQueue()
                            store.flush()
                        } label: {
                            Label("Vaciar", systemImage: "trash")
                                .font(.system(size: 13, weight: .semibold))
                        }
                    }
                }
                .padding(.vertical, 4)
                .listRowBackground(LumenTheme.surface)
            }
        } header: {
            LumenSectionHeader(title: "En cola")
                .textCase(nil)
        }
    }

    // MARK: - Almacenamiento

    private var storageFact: String {
        "Historial, guardados, cola, suscripciones y ajustes viven en un JSON dentro de la app: \(store.subscriptions.count) canales, \(store.history.count) entradas de historial y \(store.queue.count) en cola."
    }

    private var storageSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(LumenFormat.bytes(store.storageBytes))
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(LumenTheme.textPrimary)
                Text(storageFact)
                    .font(.system(size: 12))
                    .foregroundStyle(LumenTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)
            .listRowBackground(LumenTheme.surface)
        } header: {
            LumenSectionHeader(title: "Almacenamiento local")
                .textCase(nil)
        } footer: {
            Text("Solo ocupa espacio en este dispositivo; nada se sube a un servidor.")
                .font(.system(size: 11))
                .foregroundStyle(LumenTheme.textTertiary)
        }
    }
}
