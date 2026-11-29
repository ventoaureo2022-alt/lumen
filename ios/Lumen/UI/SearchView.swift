import SwiftUI

// LUMEN - Hoja de busqueda: consulta, sugerencias, recientes, enlaces y resultados.

struct SearchView: View {
    private enum SearchFilter: String, CaseIterable {
        case all
        case videos
        case shorts

        var label: String {
            switch self {
            case .all:
                return "Todo"
            case .videos:
                return "Videos"
            case .shorts:
                return "Shorts"
            }
        }
    }

    @EnvironmentObject private var state: LumenAppState
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var lastSubmittedQuery = ""
    @State private var filter: SearchFilter = .all
    @State private var isLinkAlertPresented = false
    @State private var linkText = ""
    @State private var linkError: String? = nil
    @FocusState private var isQueryFocused: Bool

    init(initialQuery: String = "") {
        _query = State(initialValue: initialQuery)
        _lastSubmittedQuery = State(initialValue: initialQuery)
    }

    var body: some View {
        ZStack {
            LumenTheme.background.ignoresSafeArea()
            VStack(spacing: 0) {
                searchHeader
                content
            }
        }
        .onAppear {
            isQueryFocused = true
            if !query.isEmpty, state.searchResults.isEmpty, !state.isSearching {
                state.runSearch(query)
            }
        }
        .alert("Pega un enlace", isPresented: $isLinkAlertPresented) {
            TextField("https://youtube.com/watch?v=...", text: $linkText)
            Button("Abrir") {
                openPastedLink()
            }
            Button("Cancelar", role: .cancel) {
                linkText = ""
            }
        } message: {
            Text("Pega una URL de YouTube o el identificador de 11 caracteres del video.")
        }
    }

    // MARK: - Header

    private var searchHeader: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(LumenTheme.textSecondary)
                TextField("Buscar en YouTube", text: $query)
                    .focused($isQueryFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .submitLabel(.search)
                    .tint(LumenTheme.accent)
                    .foregroundStyle(LumenTheme.textPrimary)
                    .onSubmit {
                        submit(query)
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(LumenTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(LumenTheme.surfaceHigh)
            .clipShape(Capsule())

            Button("Cancelar") {
                dismiss()
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(LumenTheme.accent)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .onChange(of: query) { _, newValue in
            state.updateSuggestions(newValue)
        }
    }

    private func submit(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastSubmittedQuery = trimmed
        isQueryFocused = false
        state.runSearch(trimmed)
    }

    private func openPastedLink() {
        let text = linkText
        linkText = ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            linkError = "Pega un enlace de YouTube."
            return
        }
        state.openFromURL(text)
        if LumenURL.videoId(from: text) != nil {
            linkError = nil
            dismiss()
        } else {
            linkError = "Ese texto no contiene un video de YouTube valido."
        }
    }

    // MARK: - Derived state

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var showsSuggestions: Bool {
        guard !trimmedQuery.isEmpty else { return false }
        guard trimmedQuery != lastSubmittedQuery else { return false }
        return !state.suggestions.isEmpty
    }

    private var filteredResults: [LumenVideo] {
        switch filter {
        case .all:
            return state.searchResults
        case .videos:
            return state.searchResults.filter { !$0.isShort }
        case .shorts:
            return state.searchResults.filter { $0.isShort }
        }
    }

    private var shortResults: [LumenVideo] {
        state.searchResults.filter { $0.isShort }
    }

    // MARK: - Content switch

    @ViewBuilder
    private var content: some View {
        if trimmedQuery.isEmpty {
            idleContent
        } else if showsSuggestions {
            suggestionsContent
        } else {
            resultsContent
        }
    }

    // MARK: - Empty query

    private var idleContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if state.store.recentSearches.isEmpty {
                    LumenEmptyState(
                        icon: "magnifyingglass",
                        title: "Busca en YouTube",
                        message: "Escribe una busqueda o pega un enlace de YouTube.",
                        actionTitle: nil,
                        action: nil
                    )
                } else {
                    recentSearchesSection
                }
                if let message = linkError {
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(LumenTheme.accent)
                }
                pasteLinkRow
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var recentSearchesSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Busquedas recientes")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(LumenTheme.textPrimary)
                Spacer(minLength: 0)
                Button("Borrar") {
                    state.store.clearSearches()
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(LumenTheme.accent)
            }
            ForEach(state.store.recentSearches, id: \.self) { term in
                Button {
                    query = term
                    submit(term)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "clock")
                            .font(.system(size: 12))
                            .foregroundStyle(LumenTheme.textTertiary)
                        Text(term)
                            .font(.system(size: 13))
                            .foregroundStyle(LumenTheme.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var pasteLinkRow: some View {
        Button {
            linkError = nil
            isLinkAlertPresented = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "link")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(LumenTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pega un enlace")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(LumenTheme.textPrimary)
                    Text("Abre un video de YouTube directamente")
                        .font(.system(size: 11))
                        .foregroundStyle(LumenTheme.textTertiary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(LumenTheme.textTertiary)
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 12)
            .background(LumenTheme.surface)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Suggestions

    private var suggestionsContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(state.suggestions, id: \.self) { suggestion in
                    Button {
                        query = suggestion
                        submit(suggestion)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 12))
                                .foregroundStyle(LumenTheme.textTertiary)
                            Text(suggestion)
                                .font(.system(size: 14))
                                .foregroundStyle(LumenTheme.textPrimary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: - Results

    private var resultsContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if let error = state.searchError {
                    errorBanner(error)
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                }
                filterChips
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                if !shortResults.isEmpty {
                    shortsShelf
                        .padding(.top, 2)
                }
                resultsList
            }
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var filterChips: some View {
        HStack(spacing: 8) {
            ForEach(SearchFilter.allCases, id: \.rawValue) { item in
                LumenChip(title: item.label, selected: filter.rawValue == item.rawValue) {
                    filter = item
                }
            }
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(LumenTheme.accent)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(LumenTheme.textSecondary)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button("Reintentar") {
                submit(query)
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(LumenTheme.accent)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .background(LumenTheme.surface)
    }

    private var shortsShelf: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Shorts")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(LumenTheme.textPrimary)
                .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(shortResults) { video in
                        Button {
                            state.open(video, from: .search)
                        } label: {
                            LumenShortTile(video: video)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 2)
            }
        }
    }

    private var resultsList: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if filteredResults.isEmpty {
                if state.isSearching {
                    LumenLoadingRow(label: "Buscando")
                } else if state.searchError == nil {
                    LumenEmptyState(
                        icon: "magnifyingglass",
                        title: "Sin resultados",
                        message: "Prueba con otra busqueda o cambia el filtro.",
                        actionTitle: nil,
                        action: nil
                    )
                }
            } else {
                ForEach(filteredResults) { video in
                    resultRow(video)
                }
                if state.isSearching {
                    LumenLoadingRow(label: "Cargando mas resultados")
                }
            }
        }
    }

    private func resultRow(_ video: LumenVideo) -> some View {
        Button {
            state.open(video, from: .search)
        } label: {
            LumenVideoRow(video: video, showChannel: true)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .onAppear {
            if video.id == filteredResults.last?.id {
                state.loadMoreSearchResults()
            }
        }
    }
}
