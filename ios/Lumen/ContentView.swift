import SwiftUI
import UIKit

// MARK: - Authoritative UIKit Window Safe Area Bridge (Never Zeroed by SwiftUI .ignoresSafeArea())

private enum SafeAreaMetrics {
    static func windowSafeAreaInsets() -> EdgeInsets {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            if let key = scene.windows.first(where: { $0.isKeyWindow }) {
                let i = key.safeAreaInsets
                return EdgeInsets(top: i.top, leading: i.left, bottom: i.bottom, trailing: i.right)
            }
            if let first = scene.windows.first {
                let i = first.safeAreaInsets
                return EdgeInsets(top: i.top, leading: i.left, bottom: i.bottom, trailing: i.right)
            }
        }
        return EdgeInsets()
    }
}

private struct SafeAreaObserverView: UIViewRepresentable {
    @Binding var insets: EdgeInsets

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onInsetsChanged = { newInsets in
            DispatchQueue.main.async {
                if self.insets != newInsets {
                    self.insets = newInsets
                }
            }
        }
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        var onInsetsChanged: ((EdgeInsets) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportCurrentInsets()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            reportCurrentInsets()
        }

        func reportCurrentInsets() {
            let src = window?.safeAreaInsets ?? safeAreaInsets
            onInsetsChanged?(EdgeInsets(top: src.top, leading: src.left, bottom: src.bottom, trailing: src.right))
        }
    }
}

// MARK: - Main ContentView

struct ContentView: View {
    @StateObject private var model = LumenWebModel()
    @State private var observedSafeInsets: EdgeInsets = SafeAreaMetrics.windowSafeAreaInsets()
    @State private var lastPortraitSafeTop: CGFloat = 0
    @State private var lastPortraitSafeBottom: CGFloat = 0
    @FocusState private var searchFieldFocused: Bool
    @Namespace private var dockNamespace

    private let obsidianBg = Color(red: 0.031, green: 0.035, blue: 0.055)
    private let coralStart = Color(red: 1.0, green: 0.37, blue: 0.23)
    private let coralEnd = Color(red: 1.0, green: 0.16, blue: 0.41)

    private func haptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    var body: some View {
        GeometryReader { geo in
            let screenW = geo.size.width
            let screenH = geo.size.height
            let isPortrait = screenH >= screenW
            let isCompactWidth = screenW <= 390 // Display Zoom (375x812) vs Standard Pro Max (440x956)

            // Authoritative UIWindow safe area insets (NEVER zeroed by .ignoresSafeArea())
            let liveWin = SafeAreaMetrics.windowSafeAreaInsets()
            let rawTop = max(observedSafeInsets.top, liveWin.top)
            let rawBottom = max(observedSafeInsets.bottom, liveWin.bottom)
            let rawLeading = max(observedSafeInsets.leading, liveWin.leading)
            let rawTrailing = max(observedSafeInsets.trailing, liveWin.trailing)

            // Guarantee portrait safeTop NEVER collapses to 0 during fullscreen->portrait rotation frames
            let safeTop: CGFloat = isPortrait
                ? (rawTop > 0 ? rawTop : (lastPortraitSafeTop > 0 ? lastPortraitSafeTop : 54))
                : rawTop
            let safeBottom: CGFloat = isPortrait
                ? (rawBottom > 0 ? rawBottom : (lastPortraitSafeBottom > 0 ? lastPortraitSafeBottom : 34))
                : rawBottom

            let resolvedSafeInsets = EdgeInsets(
                top: safeTop,
                leading: rawLeading,
                bottom: safeBottom,
                trailing: rawTrailing
            )

            let topBarHeight: CGFloat = isCompactWidth ? 46 : 50
            let dockHeight: CGFloat = isCompactWidth ? 58 : 62
            let miniHeight: CGFloat = 58

            let playerState = model.playerManager.state
            let isFullscreen = (playerState == .fullscreen)
            let isExpandedSurface = model.playerManager.showsExpandedSurface
            let isMini = (playerState == .mini) && !model.isShortsRoute
            let showTopBar = !isExpandedSurface && !model.isShortsRoute
            let showDock = !isExpandedSurface

            // Strict 16:9 inline video geometry positioned strictly BELOW safeTop (Dynamic Island / Status Bar)
            let raw16x9 = (screenW * 9.0 / 16.0).rounded()
            let inlineHeight = isPortrait
                ? min(raw16x9, ((screenH - safeTop) * 0.42).rounded())
                : min(raw16x9, ((screenH - safeTop) * 0.56).rounded())

            let webTopInset: CGFloat = {
                if isFullscreen { return 0 }
                if isExpandedSurface { return safeTop + inlineHeight }
                if showTopBar { return safeTop + topBarHeight }
                return safeTop
            }()

            let dockBottomPad: CGFloat = max(safeBottom, 12)
            let dockTotalOffset: CGFloat = dockHeight + dockBottomPad + 10
            let totalBottomWebInset: CGFloat = (showDock ? dockTotalOffset : safeBottom) + (isMini ? (miniHeight + 10) : 0)

            ZStack(alignment: .top) {
                obsidianBg

                // 1. WebView (Feed / Video Detail below Safe Area + Inline Player / Shorts)
                YouTubeWebView(model: model)
                    .padding(.top, webTopInset)
                    .opacity(isFullscreen ? 0 : 1)
                    .clipped()

                // 2. Native Apple Liquid Glass Lumen Top Header (strictly below Dynamic Island)
                if showTopBar {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: safeTop)
                        lumenTopBar(height: topBarHeight, isCompact: isCompactWidth)
                        if model.isSearchActive && !model.searchSuggestions.isEmpty {
                            searchSuggestionsDropdown(width: screenW)
                        }
                    }
                    .zIndex(40)
                }

                // 3. Single Persistent LumenNativePlayer (Expanded below Safe Area / Fullscreen / Mini)
                if model.playerManager.isVisible && (!model.isShortsRoute || isExpandedSurface) {
                    VStack(spacing: 0) {
                        if isExpandedSurface && !isFullscreen {
                            Color.clear.frame(height: safeTop)
                        }
                        if isMini {
                            Spacer(minLength: 0)
                        }

                        LumenNativePlayer(
                            model: model,
                            manager: model.playerManager,
                            screenSize: CGSize(width: screenW, height: screenH),
                            safeInsets: resolvedSafeInsets,
                            inlineHeight: inlineHeight,
                            dockTotalBottomOffset: dockTotalOffset,
                            isCompactWidth: isCompactWidth
                        )

                        if isExpandedSurface && !isFullscreen {
                            Spacer(minLength: 0)
                        }
                    }
                    .zIndex(isFullscreen ? 90 : 50)
                }

                // 4. Native Apple Liquid Glass Floating Bottom Dock
                if showDock {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        liquidGlassDock(
                            width: screenW - (isCompactWidth ? 24 : 32),
                            height: dockHeight,
                            isCompact: isCompactWidth
                        )
                        .padding(.bottom, dockBottomPad)
                    }
                    .zIndex(45)
                }

                // 5. Liquid Glass Toast (Always strictly below Dynamic Island / top safe inset)
                if let toast = model.toastMessage {
                    Text(toast)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.20), lineWidth: 0.9))
                        .shadow(color: .black.opacity(0.38), radius: 10, y: 4)
                        .padding(.top, isFullscreen ? 26 : (safeTop + (showTopBar ? topBarHeight + 8 : 10)))
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .zIndex(95)
                }
            }
            .background(SafeAreaObserverView(insets: $observedSafeInsets))
            .onAppear {
                if isPortrait && rawTop > 0 { lastPortraitSafeTop = rawTop }
                if isPortrait && rawBottom > 0 { lastPortraitSafeBottom = rawBottom }
                model.syncLayoutMetrics(safeBottom: safeBottom, dockInset: totalBottomWebInset)
            }
            .onChange(of: observedSafeInsets) { newVal in
                if isPortrait && newVal.top > 0 { lastPortraitSafeTop = newVal.top }
                if isPortrait && newVal.bottom > 0 { lastPortraitSafeBottom = newVal.bottom }
                model.syncLayoutMetrics(safeBottom: safeBottom, dockInset: totalBottomWebInset)
            }
            .onChange(of: totalBottomWebInset) { newVal in
                model.syncLayoutMetrics(safeBottom: safeBottom, dockInset: newVal)
            }
            .onChange(of: geo.size) { _ in
                if isPortrait && rawTop > 0 { lastPortraitSafeTop = rawTop }
                if isPortrait && rawBottom > 0 { lastPortraitSafeBottom = rawBottom }
                model.syncLayoutMetrics(safeBottom: safeBottom, dockInset: totalBottomWebInset)
            }
        }
        .ignoresSafeArea()
        .statusBarHidden(model.playerManager.isFullscreen)
        .sheet(isPresented: $model.showSettingsSheet) {
            SettingsSheet(model: model)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Native Liquid Glass Top Header

    @ViewBuilder
    private func lumenTopBar(height: CGFloat, isCompact: Bool) -> some View {
        HStack(spacing: 10) {
            if model.isSearchActive {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white.opacity(0.65))

                    TextField("Buscar en Lumen...", text: $model.searchQuery)
                        .font(.system(size: isCompact ? 14 : 15, weight: .medium))
                        .foregroundColor(.white)
                        .submitLabel(.search)
                        .focused($searchFieldFocused)
                        .onChange(of: model.searchQuery) { q in model.updateSearchSuggestions(for: q) }
                        .onSubmit {
                            haptic()
                            model.submitSearch(model.searchQuery)
                        }

                    if !model.searchQuery.isEmpty {
                        Button {
                            model.searchQuery = ""
                            model.searchSuggestions = []
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundColor(.white.opacity(0.55))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.8))

                Button("Cancelar") {
                    haptic()
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
                        model.isSearchActive = false
                        model.searchSuggestions = []
                        searchFieldFocused = false
                    }
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(coralStart)
            } else {
                if !model.isRootTabRoute && model.canGoBack {
                    Button {
                        haptic()
                        model.goBack()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 0.8))
                    }
                }

                Button {
                    haptic()
                    model.selectTab(.home)
                } label: {
                    HStack(spacing: 8) {
                        LumenPrismMark().frame(width: 24, height: 24)
                        Text("Lumen")
                            .font(.system(size: isCompact ? 18 : 20, weight: .bold, design: .rounded))
                            .foregroundStyle(
                                LinearGradient(colors: [.white, Color.white.opacity(0.88)], startPoint: .top, endPoint: .bottom)
                            )
                            .tracking(-0.3)
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                Button {
                    haptic()
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) { model.isSearchActive = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { searchFieldFocused = true }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white.opacity(0.92))
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 0.8))
                }
                .accessibilityLabel("Buscar")

                Button {
                    haptic()
                    model.showSettingsSheet = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(
                            LinearGradient(colors: [coralStart, coralEnd], startPoint: .topLeading, endPoint: .bottomTrailing)
                        )
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 0.8))
                }
                .accessibilityLabel("Ajustes de Lumen")
            }
        }
        .padding(.horizontal, isCompact ? 14 : 18)
        .frame(height: height)
        .background(
            ZStack {
                obsidianBg.opacity(0.76)
                Rectangle().fill(.ultraThinMaterial)
            }
        )
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.5)
        }
    }

    @ViewBuilder
    private func searchSuggestionsDropdown(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.searchSuggestions, id: \.self) { suggestion in
                Button {
                    haptic()
                    searchFieldFocused = false
                    model.submitSearch(suggestion)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.5))
                        Text(suggestion)
                            .font(.system(size: 14.5, weight: .medium))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "arrow.up.left")
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.38))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                }
                .buttonStyle(.plain)
                if suggestion != model.searchSuggestions.last {
                    Divider().background(Color.white.opacity(0.08))
                }
            }
        }
        .frame(width: width - 24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.5), radius: 18, y: 10)
        .padding(.top, 6)
    }

    // MARK: - Native Apple Liquid Glass Floating Navigation Dock

    @ViewBuilder
    private func liquidGlassDock(width: CGFloat, height: CGFloat, isCompact: Bool) -> some View {
        HStack(spacing: isCompact ? 2 : 6) {
            ForEach(LumenTab.allCases) { tab in
                let isSelected = (model.activeTab == tab)
                Button {
                    haptic()
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                        model.selectTab(tab)
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: isSelected ? tab.activeIcon : tab.icon)
                            .font(.system(size: isCompact ? 17 : 18.5, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(
                                isSelected
                                    ? AnyShapeStyle(LinearGradient(colors: [coralStart, coralEnd], startPoint: .topLeading, endPoint: .bottomTrailing))
                                    : AnyShapeStyle(Color.white.opacity(0.74))
                            )
                        Text(tab.title)
                            .font(.system(size: isCompact ? 9.5 : 10.5, weight: isSelected ? .bold : .medium, design: .rounded))
                            .foregroundColor(isSelected ? .white : .white.opacity(0.68))
                            .lineLimit(1)
                            .minimumScaleFactor(0.78)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: height - 10)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(Color.white.opacity(0.12))
                                .overlay(
                                    Capsule().stroke(
                                        LinearGradient(colors: [coralStart.opacity(0.48), Color.white.opacity(0.12)], startPoint: .top, endPoint: .bottom),
                                        lineWidth: 0.8
                                    )
                                )
                                .matchedGeometryEffect(id: "lumenDockActivePill", in: dockNamespace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
            }
        }
        .padding(.horizontal, 6)
        .frame(width: width, height: height)
        .background(
            ZStack {
                obsidianBg.opacity(0.52)
                Capsule().fill(.ultraThinMaterial)
            }
        )
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(
                    LinearGradient(colors: [Color.white.opacity(0.32), Color.white.opacity(0.08)], startPoint: .top, endPoint: .bottom),
                    lineWidth: 1
                )
        )
        .shadow(color: .black.opacity(0.55), radius: 22, y: 10)
    }
}

// MARK: - Geometric Lumen Prism Brand Mark

struct LumenPrismMark: View {
    private let coralStart = Color(red: 1.0, green: 0.42, blue: 0.29)
    private let coralEnd = Color(red: 0.96, green: 0.14, blue: 0.40)

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.16, green: 0.08, blue: 0.11), Color(red: 0.06, green: 0.07, blue: 0.11)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(Color.white.opacity(0.18), lineWidth: 0.7)
                )

            GeometryReader { g in
                let w = g.size.width
                let h = g.size.height
                Path { p in
                    p.move(to: CGPoint(x: w * 0.50, y: h * 0.18))
                    p.addLine(to: CGPoint(x: w * 0.82, y: h * 0.78))
                    p.addLine(to: CGPoint(x: w * 0.18, y: h * 0.78))
                    p.closeSubpath()
                }
                .fill(LinearGradient(colors: [coralStart, coralEnd], startPoint: .top, endPoint: .bottomTrailing))
            }
        }
    }
}

// MARK: - Native Settings Sheet

struct SettingsSheet: View {
    @ObservedObject var model: LumenWebModel
    @Environment(\.dismiss) private var dismiss

    private let speeds: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        NavigationStack {
            List {
                Section("Calidad y rendimiento (H.264 / HEVC)") {
                    Picker("Calidad por defecto", selection: Binding(
                        get: { model.preferredQuality },
                        set: { model.preferredQuality = $0 }
                    )) {
                        ForEach(VideoQuality.allCases) { q in Text(q.displayName).tag(q) }
                    }
                    .pickerStyle(.navigationLink)
                }

                Section("Reproducción y PiP") {
                    Toggle("PiP automático al salir de la app", isOn: $model.autoPiPEnabled)
                        .onChange(of: model.autoPiPEnabled) { _ in model.syncConfig() }

                    Toggle("Audio con pantalla bloqueada", isOn: $model.backgroundAudioEnabled)
                        .onChange(of: model.backgroundAudioEnabled) { _ in model.syncConfig() }
                }

                Section("Bloqueo de anuncios") {
                    Toggle("Bloqueador de anuncios y rastreadores", isOn: $model.adBlockEnabled)
                        .onChange(of: model.adBlockEnabled) { _ in
                            model.syncConfig()
                            model.reload()
                        }

                    Toggle("SponsorBlock (saltar patrocinadores)", isOn: $model.sponsorBlockEnabled)
                        .onChange(of: model.sponsorBlockEnabled) { _ in model.syncConfig() }
                }

                Section("Velocidad") {
                    Picker("Velocidad", selection: $model.playbackRate) {
                        ForEach(speeds, id: \.self) { s in
                            Text(s == 1.0 ? "1x" : "\(String(format: "%g", s))x").tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: model.playbackRate) { _ in model.syncConfig() }
                }

                Section("Temporizador de apagado") {
                    HStack(spacing: 8) {
                        timerButton("Off", minutes: 0)
                        timerButton("15m", minutes: 15)
                        timerButton("30m", minutes: 30)
                        timerButton("60m", minutes: 60)
                    }
                }

                Section {
                    Button {
                        model.reload()
                        dismiss()
                    } label: {
                        Label("Recargar Lumen", systemImage: "arrow.clockwise")
                    }

                    Button(role: .destructive) {
                        model.clearCacheAndReload()
                        dismiss()
                    } label: {
                        Label("Limpiar caché (mantiene tu cuenta)", systemImage: "trash")
                    }
                } footer: {
                    Text("Lumen iOS v3.1 • 120Hz LumenNativePlayer Engine")
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 6)
                }
            }
            .navigationTitle("Lumen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Listo") { dismiss() }.fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func timerButton(_ title: String, minutes: Int) -> some View {
        Button(title) {
            model.setSleepTimer(minutes: minutes)
            dismiss()
        }
        .buttonStyle(.bordered)
        .frame(maxWidth: .infinity)
    }
}
