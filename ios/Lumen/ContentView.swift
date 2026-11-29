import SwiftUI
import UIKit

// MARK: - Helper to Read Real UIWindow Safe Area Insets for Landscape Fullscreen HUD Padding

private enum WindowSafeInsets {
    static func current() -> EdgeInsets {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            if let win = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first {
                let i = win.safeAreaInsets
                // UIKit reports zeros until the window is attached (seen at launch). Falling back to
                // the documented 18 Pro Max geometry keeps the player below the Dynamic Island.
                if i.top > 0 || i.bottom > 0 {
                    return EdgeInsets(top: i.top, leading: i.left, bottom: i.bottom, trailing: i.right)
                }
                break
            }
        }
        let height = UIScreen.main.bounds.height
        let width = UIScreen.main.bounds.width
        let isZoom = min(width, height) <= 390
        return EdgeInsets(top: isZoom ? 54 : 62, leading: 0, bottom: 34, trailing: 0)
    }
}

// MARK: - Main ContentView (Hardware-Native Safe Area — Physically IMPOSSIBLE to Overlap Dynamic Island / Clock / Battery)

struct ContentView: View {
    @StateObject private var model = LumenWebModel()
    @ObservedObject private var engine = LumenPlaybackEngine.shared
    @ObservedObject private var localStore = LumenLocalStore.shared
    @FocusState private var searchFieldFocused: Bool
    @Namespace private var dockNamespace
    /// Once a video has been opened the player layer stays mounted forever (opacity 0 when hidden)
    /// so the WKWebView is never moved between containers.
    @State private var playerMounted = false

    private let obsidianBg = Color(red: 0.031, green: 0.035, blue: 0.055)
    private let coralStart = Color(red: 1.0, green: 0.37, blue: 0.23)
    private let coralEnd = Color(red: 1.0, green: 0.16, blue: 0.41)

    private func haptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    var body: some View {
        ZStack {
            // Pure obsidian background fills behind Dynamic Island & Home Indicator.
            // Only this backstop and the fullscreen canvas (layer 2) may ignore the safe area;
            // every layout container below strictly respects it.
            obsidianBg.ignoresSafeArea()

            // SINGLE PLAYER INSTANCE (host + HUD). Mounted once and never unmounted: reparenting a
            // WKWebView between containers corrupts UIKit's gesture graph and makes PiP abort with
            // "Invalid parameter not satisfying: targetNode". Only its frame/position changes.
            if playerMounted {
                GeometryReader { winGeo in
                    let w = winGeo.size.width
                    let h = winGeo.size.height
                    let insets = WindowSafeInsets.current()
                    let safeW = max(1, w - insets.leading - insets.trailing)
                    let safeH = max(1, h - insets.top - insets.bottom)
                    let compactW = safeW <= 390
                    let inlineH = min((safeW * 9.0 / 16.0).rounded(), (safeH * 0.42).rounded())
                    let dockH: CGFloat = compactW ? 58 : 62
                    let dockOffset: CGFloat = dockH + 8 + 10
                    let miniW = max(260, safeW - (compactW ? 24 : 32))
                    let miniH: CGFloat = 58
                    let rect: CGRect = {
                        if engine.isFullscreen { return CGRect(x: 0, y: 0, width: w, height: h) }
                        if engine.isMini {
                            return CGRect(x: insets.leading + (safeW - miniW) / 2,
                                          y: insets.top + safeH - dockOffset - miniH,
                                          width: miniW,
                                          height: miniH)
                        }
                        return CGRect(x: insets.leading, y: insets.top, width: safeW, height: inlineH)
                    }()
                    // Shorts plays inside the browse WebView, so the root player stays invisible there
                    // unless the user is explicitly in the expanded/fullscreen surface.
                    // While the floating window owns the video the overlay stays MOUNTED at the same
                    // frame (never resized, never reparented) but transparent: moving the WKWebView
                    // while WebKit hands the decoded frames to PiP is what made the transition stutter.
                    let playerVisible = engine.isVisible && engine.mode != .pip
                        && (!model.isShortsRoute || engine.showsExpandedSurface)
                    LumenPlayerView(
                        model: model,
                        engine: engine,
                        localStore: localStore,
                        containerSize: engine.isFullscreen ? CGSize(width: w, height: h) : CGSize(width: safeW, height: safeH),
                        fullscreenSafeInsets: insets,
                        inlineHeight: engine.isFullscreen ? h : inlineH,
                        dockTotalBottomOffset: 0,
                        isCompactWidth: compactW
                    )
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .opacity(playerVisible ? 1 : 0)
                    .allowsHitTesting(playerVisible)
                    .onChange(of: engine.mode) { mode in
                        LumenDiag.log("player rect \(Int(rect.width))x\(Int(rect.height)) @\(Int(rect.minX)),\(Int(rect.minY)) mode=\(mode.rawValue) insets=\(Int(insets.top))/\(Int(insets.bottom))")
                    }
                }
                .ignoresSafeArea()
                .zIndex(60)
            }

            // LAYER 1: Portrait / Normal App Workspace — NATIVELY RESPECTS HARDWARE SAFE AREA (NO .ignoresSafeArea()!)
            // iOS guarantees y = 0 here is strictly BELOW the clock, Dynamic Island, and battery on every iPhone.
            GeometryReader { safeGeo in
                let safeW = safeGeo.size.width
                let safeH = safeGeo.size.height
                let isCompactWidth = safeW <= 390 // Display Zoom (375pt) vs Standard Pro Max (440pt)

                let topBarHeight: CGFloat = isCompactWidth ? 46 : 50
                let dockHeight: CGFloat = isCompactWidth ? 58 : 62
                let miniHeight: CGFloat = 58

                let isFullscreen = engine.isFullscreen
                let isExpandedSurface = engine.showsExpandedSurface && !isFullscreen
                let isMini = engine.isMini && !model.isShortsRoute
                let showTopBar = !engine.showsExpandedSurface && !model.isShortsRoute
                let showDock = !engine.showsExpandedSurface

                // Strict 16:9 inline video geometry positioned strictly inside Safe Area
                let raw16x9 = (safeW * 9.0 / 16.0).rounded()
                let inlineHeight = min(raw16x9, (safeH * 0.42).rounded())

                let webTopInset: CGFloat = {
                    if isExpandedSurface { return inlineHeight }
                    if showTopBar { return topBarHeight }
                    return 0
                }()

                let dockBottomPad: CGFloat = 8
                let dockTotalOffset: CGFloat = dockHeight + dockBottomPad + 10
                let totalBottomWebInset: CGFloat = (showDock ? dockTotalOffset : 0) + (isMini ? (miniHeight + 10) : 0)

                ZStack(alignment: .top) {
                    // 1. WebView (Feed / Search / Full Video Detail below Safe Area + TopBar/Inline Player / Shorts)
                    YouTubeWebView(model: model)
                        .padding(.top, webTopInset)
                        .clipped()
                        .opacity(model.showsNativeLocalTab ? 0 : 1)
                        .allowsHitTesting(!model.showsNativeLocalTab)

                    // 1B. 100% Native Local Suscripciones & Biblioteca Views (Zero Google OAuth Login!)
                    if model.showsNativeLocalTab {
                        Group {
                            if model.activeTab == .subscriptions {
                                LumenSubscriptionsView(
                                    store: localStore,
                                    model: model,
                                    bottomInset: totalBottomWebInset
                                )
                            } else {
                                LumenLibraryView(
                                    store: localStore,
                                    model: model,
                                    bottomInset: totalBottomWebInset
                                )
                            }
                        }
                        .padding(.top, topBarHeight)
                        .zIndex(20)
                    }

                    // 2. Global Left-Edge Swipe-Back Detector (Works on Native Tabs, Search & Detail!)
                    if !isExpandedSurface && (model.showsNativeLocalTab || model.isSearchActive) {
                        HStack(spacing: 0) {
                            LumenEdgeBackDetector {
                                model.goBack()
                            }
                            .frame(width: 24)
                            Spacer(minLength: 0)
                        }
                        .zIndex(35)
                    }

                    // 3. Native Apple Liquid Glass Lumen Top Header (strictly below Dynamic Island!)
                    if showTopBar {
                        VStack(spacing: 0) {
                            lumenTopBar(height: topBarHeight, isCompact: isCompactWidth)
                            if model.isSearchActive && !model.searchSuggestions.isEmpty {
                                searchSuggestionsDropdown(width: safeW)
                            }
                        }
                        .zIndex(40)
                    }

                    // 4. (Player removed from Layer 1: the single player instance lives at the root
                    //     of this ZStack so the WKWebView is never reparented between containers.)

                    // 5. Native Apple Liquid Glass Floating Bottom Dock
                    if showDock {
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            liquidGlassDock(
                                width: safeW - (isCompactWidth ? 24 : 32),
                                height: dockHeight,
                                isCompact: isCompactWidth
                            )
                            .padding(.bottom, dockBottomPad)
                        }
                        .zIndex(45)
                    }

                    // (The single toast lives at the root level, LAYER 2 below.)
                }
                .onAppear {
                    let sb = WindowSafeInsets.current().bottom
                    model.syncLayoutMetrics(safeBottom: sb, dockInset: totalBottomWebInset + sb)
                }
                .onChange(of: totalBottomWebInset) { newVal in
                    let sb = WindowSafeInsets.current().bottom
                    model.syncLayoutMetrics(safeBottom: sb, dockInset: newVal + sb)
                }
                .onChange(of: safeGeo.size) { _ in
                    let sb = WindowSafeInsets.current().bottom
                    model.syncLayoutMetrics(safeBottom: sb, dockInset: totalBottomWebInset + sb)
                }
            }
            .opacity(engine.isFullscreen ? 0 : 1)
            .allowsHitTesting(!engine.isFullscreen)

            // LAYER 2: a single root-level toast that stays above the player (whose own zIndex is 60).
            if let toast = model.toastMessage {
                GeometryReader { tGeo in
                    let insets = WindowSafeInsets.current()
                    let safeW = max(1, tGeo.size.width - insets.leading - insets.trailing)
                    let safeH = max(1, tGeo.size.height - insets.top - insets.bottom)
                    let inlineH = min((safeW * 9.0 / 16.0).rounded(), (safeH * 0.42).rounded())
                    let topPad: CGFloat = engine.isFullscreen
                        ? 26
                        : (engine.showsExpandedSurface ? insets.top + inlineH + 8 : insets.top + 58)
                    VStack(spacing: 0) {
                        toastPill(toast)
                            .padding(.top, topPad)
                        Spacer(minLength: 0)
                    }
                    .frame(width: tGeo.size.width, height: tGeo.size.height)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .zIndex(95)
            }
        }
        .statusBarHidden(engine.isFullscreen)
        .onChange(of: engine.isVisible) { visible in
            if visible, !playerMounted { playerMounted = true }
        }
        .onAppear { LumenPerf.markFirstFrame() }
        .sheet(isPresented: $model.showSettingsSheet) {
            SettingsSheet(model: model, localStore: localStore)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $model.showAccountSheet) {
            LumenAccountView(
                onSignedIn: {
                    model.handleSignedIn()
                    // Close the sheet once the session is confirmed so the personalised home shows up.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        model.showAccountSheet = false
                    }
                },
                onCancel: { model.showAccountSheet = false }
            )
        }
    }

    @ViewBuilder
    private func toastPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.20), lineWidth: 0.9))
            .shadow(color: .black.opacity(0.38), radius: 10, y: 4)
            .transition(.move(edge: .top).combined(with: .opacity))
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
                obsidianBg.opacity(0.78)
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
                obsidianBg.opacity(0.55)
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
    /// Real bundle version, so the installed build is never ambiguous.
    private static var appVersionString: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "v\(v) (build \(b))"
    }
    @ObservedObject var model: LumenWebModel
    @ObservedObject var localStore: LumenLocalStore
    @Environment(\.dismiss) private var dismiss
    @State private var showQueueSheet = false

    private let speeds: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    private func premiumStatus(_ name: String, _ status: String, _ icon: String, _ color: Color) -> some View {
        HStack {
            Label(name, systemImage: icon)
            Spacer()
            Text(status)
                .font(.caption.weight(.semibold))
                .foregroundColor(color)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Calidad de vídeo (arranque en 720p)") {
                    Picker("Calidad preferida", selection: Binding(
                        get: { model.preferredQuality },
                        set: { model.preferredQuality = $0 }
                    )) {
                        ForEach(LumenQuality.allCases) { q in Text(q.displayName).tag(q) }
                    }
                    .pickerStyle(.navigationLink)
                }

                Section("Reproducción y Segundo Plano") {
                    Toggle("Audio del navegador en segundo plano", isOn: $model.backgroundAudioEnabled)
                        .onChange(of: model.backgroundAudioEnabled) { _ in model.syncConfig() }

                    Text("Gestos: toque = controles | doble toque = +/-10 s | manten pulsado = 2x | desliza arriba = pantalla completa | desliza abajo = PiP (si no esta disponible, minimiza; en pantalla completa sale de ella)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section("Bloqueo de anuncios y privacidad") {
                    Toggle("Bloqueador nativo WKContentRuleList", isOn: $model.adBlockEnabled)
                        .onChange(of: model.adBlockEnabled) { _ in
                            model.syncConfig()
                            model.reload()
                        }

                    Toggle("SponsorBlock (saltar patrocinadores)", isOn: $model.sponsorBlockEnabled)
                        .onChange(of: model.sponsorBlockEnabled) { _ in model.syncConfig() }
                }

                Section {
                    premiumStatus("Sin anuncios", "Activa", "rectangle.slash", .green)
                    premiumStatus("PiP (deslizar abajo)", "Activa", "pip", .green)
                    premiumStatus("Capítulos del creador", "Activa", "list.bullet", .green)
                    premiumStatus("SponsorBlock", "Activa", "forward.end.alt", .green)
                    premiumStatus("Velocidad 0.75x-2x", "Activa", "speedometer", .green)
                    premiumStatus("Audio en segundo plano sin PiP", "Sin verificar", "music.note", .orange)
                    premiumStatus("Historial local de videos (no Shorts)", "Activa", "clock.arrow.circlepath", .green)
                    premiumStatus("Suscripciones e historial de YouTube", "Según Google", "person.crop.circle", .orange)
                    premiumStatus("1080p sin límite (bitrate Premium)", "No disponible", "lock.fill", .red)
                    premiumStatus("Descargas offline", "No disponible", "arrow.down.circle", .red)
                } header: {
                    Text("Funciones Premium (estado real)")
                } footer: {
                    Text("Activa = funciona hoy · Sin verificar = implementada pero no probada en tu iPhone · Según Google = el login dentro de la app puede estar bloqueado por Google · No disponible = límite de YouTube Premium/DRM en una app web.")
                        .font(.caption2)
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
                    if model.sleepRemainingSeconds > 0 {
                        Text("Se pausara en \(model.sleepRemainingSeconds / 60):\(String(format: "%02d", model.sleepRemainingSeconds % 60))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    HStack(spacing: 8) {
                        timerButton("Off", minutes: 0)
                        timerButton("15m", minutes: 15)
                        timerButton("30m", minutes: 30)
                        timerButton("60m", minutes: 60)
                    }
                }

                Section("Biblioteca local (sin login de Google)") {
                    HStack {
                        Text("Historial guardado")
                        Spacer()
                        Text("\(localStore.history.count) vídeos").foregroundColor(.secondary)
                    }
                    HStack {
                        Text("Canales suscritos")
                        Spacer()
                        Text("\(localStore.subscriptions.count) canales").foregroundColor(.secondary)
                    }
                    Button {
                        if let json = localStore.exportJSONString() {
                            UIPasteboard.general.string = json
                            model.showToast("Copia JSON copiada al portapapeles")
                        }
                    } label: {
                        Label("Copiar copia de seguridad (JSON)", systemImage: "doc.on.doc")
                    }
                }

                Section("Cola de reproducción") {
                    HStack {
                        Label("Vídeos en cola", systemImage: "list.and.film")
                        Spacer()
                        Text("\(localStore.queue.count)").foregroundColor(.secondary)
                    }
                    Button {
                        let e = LumenPlaybackEngine.shared
                        if let vid = e.currentVideoId, !vid.isEmpty {
                            localStore.enqueue(videoId: vid, title: e.currentTitle, channelName: e.currentAuthor, channelId: e.currentChannelId)
                            model.showToast("Añadido a la cola")
                        } else {
                            model.showToast("No hay ningún vídeo abierto")
                        }
                    } label: {
                        Label("Añadir vídeo actual a la cola", systemImage: "plus.circle")
                    }
                    Button {
                        showQueueSheet = true
                    } label: {
                        Label("Ver cola", systemImage: "list.bullet")
                    }
                    if !localStore.queue.isEmpty {
                        Button(role: .destructive) {
                            localStore.clearQueue()
                        } label: {
                            Label("Vaciar cola", systemImage: "trash")
                        }
                    }
                }

                Section(header: Text("Cuenta de Google")) {
                    HStack {
                        Label(model.isSignedIn ? "Sesión iniciada" : "Sin sesión",
                              systemImage: model.isSignedIn ? "person.crop.circle.badge.checkmark" : "person.crop.circle")
                        Spacer()
                        if model.isSignedIn {
                            Button("Cerrar sesión") { model.signOutOfGoogle() }
                                .buttonStyle(.borderless)
                        } else {
                            Button("Iniciar sesión") {
                                // Only one sheet can be presented at a time: close Settings first.
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                    model.showAccountSheet = true
                                }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Text("El login usa el navegador integrado. Google puede bloquearlo dentro de apps; si no aparecen tus datos, la sesión no llegó a YouTube.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("Lumen " + Self.appVersionString)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                Section {
                    // In-memory playback diagnostics: copy the ring buffer or wipe it.
                    HStack(spacing: 12) {
                        Label("Diagnóstico de reproducción", systemImage: "stethoscope")
                        Spacer(minLength: 4)
                        Button("Copiar") {
                            UIPasteboard.general.string = LumenDiag.snapshot()
                            model.showToast("Diagnóstico copiado")
                        }
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Copiar diagnóstico de reproducción")

                        Button("Limpiar") {
                            LumenDiag.clear()
                        }
                        .font(.footnote)
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Limpiar diagnóstico de reproducción")
                    }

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
                        Label("Limpiar caché web", systemImage: "trash")
                    }
                } footer: {
                    Text("Lumen " + Self.appVersionString + " • LumenEmbedEngine + Biblioteca Local")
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
        .sheet(isPresented: $showQueueSheet) { LumenQueueSheet(model: model) }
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

// MARK: - Manual Play Queue Sheet

struct LumenQueueSheet: View {
    let model: LumenWebModel
    @ObservedObject var store = LumenLocalStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if store.queue.isEmpty {
                    Text("La cola está vacía. Abre un vídeo y pulsa 'Añadir vídeo actual a la cola' en Ajustes.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(store.queue) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.subheadline)
                                    .lineLimit(2)
                                Text(item.channelName)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button {
                                model.openLocalVideo(
                                    videoId: item.videoId,
                                    title: item.title,
                                    channelName: item.channelName,
                                    channelId: item.channelId
                                )
                                store.removeFromQueue(videoId: item.videoId)
                                model.showSettingsSheet = false
                                dismiss()
                            } label: {
                                Image(systemName: "play.circle.fill")
                                    .font(.title2)
                                    .foregroundColor(.orange)
                            }
                        }
                    }
                    .onDelete { offsets in
                        let ids = offsets.map { store.queue[$0].videoId }
                        for id in ids { store.removeFromQueue(videoId: id) }
                    }
                }
            }
            .navigationTitle("Cola de reproducción")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Hecho") { dismiss() }
                }
                if !store.queue.isEmpty {
                    ToolbarItem(placement: .destructiveAction) {
                        Button("Vaciar", role: .destructive) { store.clearQueue() }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
