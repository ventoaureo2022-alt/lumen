import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var model = LumenWebModel()
    @State private var expandedDragY: CGFloat = 0
    @State private var miniDragY: CGFloat = 0
    @State private var controlsVisible = true
    @State private var controlsHideWorkItem: DispatchWorkItem?
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var seekRippleText: String?
    @FocusState private var searchFieldFocused: Bool
    @Namespace private var dockNamespace

    private let obsidianBg = Color(red: 0.031, green: 0.035, blue: 0.055)
    private let coralStart = Color(red: 1.0, green: 0.37, blue: 0.23)
    private let coralEnd = Color(red: 1.0, green: 0.16, blue: 0.41)

    private func triggerLightHaptic() {
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.impactOccurred()
    }

    private func scheduleControlsAutoHide() {
        controlsHideWorkItem?.cancel()
        guard model.nativePlayer.isPlaying && !isScrubbing else { return }
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.24)) {
                controlsVisible = false
            }
        }
        controlsHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.4, execute: work)
    }

    private func showControlsTemporarily() {
        withAnimation(.easeOut(duration: 0.18)) {
            controlsVisible = true
        }
        scheduleControlsAutoHide()
    }

    private func triggerSeekRipple(_ text: String) {
        withAnimation(.spring(response: 0.22, dampingFraction: 0.8)) {
            seekRippleText = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
            withAnimation(.easeOut(duration: 0.2)) {
                if seekRippleText == text { seekRippleText = nil }
            }
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    var body: some View {
        ZStack(alignment: .top) {
            obsidianBg.ignoresSafeArea()

            GeometryReader { geo in
                let isPortrait = geo.size.height >= geo.size.width
                let isCompactWidth = geo.size.width <= 390 // Display Zoom / compact viewport detection
                let topBarHeight: CGFloat = isCompactWidth ? 46 : 50
                let dockHeight: CGFloat = isCompactWidth ? 58 : 62
                let miniHeight: CGFloat = 56
                let isFullscreen = model.nativePlayer.isFullscreen
                let isExpanded = model.nativePlayer.isVisible && !model.nativePlayer.isMinimized
                let isMini = model.nativePlayer.isVisible && model.nativePlayer.isMinimized && !model.isShortsRoute
                let showTopBar = !isExpanded && !model.isShortsRoute && !isFullscreen
                let showDock = !isExpanded && !isFullscreen

                let raw16x9 = (geo.size.width * 9.0 / 16.0).rounded()
                let maxInlineHeight = isPortrait ? min(raw16x9, (geo.size.height * 0.42).rounded()) : min(raw16x9, (geo.size.height * 0.58).rounded())
                let fullPlayerHeight: CGFloat = isFullscreen ? geo.size.height : maxInlineHeight
                let webTopInset: CGFloat = isExpanded ? fullPlayerHeight : (showTopBar ? topBarHeight : 0)
                let dockBottomPad: CGFloat = max(geo.safeAreaInsets.bottom, 10)
                let totalBottomDockInset: CGFloat = (showDock ? (dockHeight + dockBottomPad + 10) : geo.safeAreaInsets.bottom) + (isMini ? (miniHeight + 10) : 0)
                let miniWidth = geo.size.width - (isCompactWidth ? 24 : 32)

                ZStack(alignment: .top) {
                    // 1. WebView strictly framed below TopBar or Expanded Player (zero dead gap!)
                    YouTubeWebView(model: model)
                        .padding(.top, isFullscreen ? 0 : webTopInset)
                        .opacity(isFullscreen ? 0 : 1)
                        .clipped()
                        .ignoresSafeArea(edges: [.bottom])

                    // 2. Native Apple Liquid Glass Lumen Top Header (Zero YouTube / Premium branding)
                    if showTopBar {
                        VStack(spacing: 0) {
                            lumenTopBar(height: topBarHeight, isCompact: isCompactWidth)
                            if model.isSearchActive && !model.searchSuggestions.isEmpty {
                                searchSuggestionsDropdown(width: geo.size.width)
                            }
                        }
                        .zIndex(40)
                    }

                    // 3. SINGLE PERSISTENT NATIVE AVPlayerLayer (Expanded, Fullscreen, or Mini-Player)
                    if model.nativePlayer.isVisible && (!model.isShortsRoute || isExpanded) {
                        VStack(spacing: 0) {
                            if isMini {
                                Spacer(minLength: 0)
                            }

                            ZStack {
                                // Mini-player Liquid Glass card shell
                                if isMini {
                                    miniPlayerShell(width: miniWidth, height: miniHeight)
                                }

                                // Persistent clipped AVPlayerLayer surface (never detaches on PiP return)
                                NativeAVPlayerView(
                                    controller: model.nativePlayer,
                                    autoPiP: model.autoPiPEnabled
                                )
                                .frame(
                                    width: isMini ? 68 : geo.size.width,
                                    height: isMini ? 38 : fullPlayerHeight
                                )
                                .clipShape(RoundedRectangle(cornerRadius: isMini ? 10 : 0, style: .continuous))
                                .offset(x: isMini ? -(miniWidth / 2) + 44 : 0)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if isMini {
                                        triggerLightHaptic()
                                        model.nativePlayer.expandFromMini()
                                    } else {
                                        if controlsVisible {
                                            withAnimation(.easeOut(duration: 0.2)) { controlsVisible = false }
                                        } else {
                                            showControlsTemporarily()
                                        }
                                    }
                                }

                                // Expanded / Fullscreen custom Apple Liquid Glass player controls
                                if isExpanded {
                                    expandedPlayerOverlay(
                                        width: geo.size.width,
                                        height: fullPlayerHeight,
                                        isCompact: isCompactWidth,
                                        isFullscreen: isFullscreen
                                    )
                                }

                                // Loading / Buffering spinner
                                if isExpanded && (model.nativePlayer.isLoading || model.nativePlayer.isBuffering) {
                                    ZStack {
                                        if model.nativePlayer.isLoading {
                                            Color.black.opacity(0.68)
                                        }
                                        ProgressView()
                                            .tint(coralStart)
                                            .scaleEffect(1.15)
                                    }
                                    .frame(width: geo.size.width, height: fullPlayerHeight)
                                    .allowsHitTesting(false)
                                }
                            }
                            .frame(
                                width: isMini ? miniWidth : geo.size.width,
                                height: isMini ? miniHeight : fullPlayerHeight
                            )
                            .clipped()
                            .offset(y: isExpanded ? (isFullscreen ? 0 : expandedDragY) : miniDragY)
                            .scaleEffect(
                                (isExpanded && !isFullscreen)
                                    ? max(0.92, 1.0 - (expandedDragY / 1600.0))
                                    : 1.0
                            )
                            .opacity(
                                isMini
                                    ? max(0.2, 1.0 - (max(0, miniDragY) / 110.0))
                                    : 1.0
                            )
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 18, coordinateSpace: .local)
                                    .onChanged { value in
                                        guard !isScrubbing && !isFullscreen else { return }
                                        let dx = value.translation.width
                                        let dy = value.translation.height
                                        if isExpanded {
                                            if dy > 0 && abs(dy) > abs(dx) {
                                                expandedDragY = min(dy * 0.65, 140)
                                            }
                                        } else if isMini {
                                            if abs(dy) > abs(dx) {
                                                miniDragY = dy > 0 ? min(dy, 110) : max(dy * 0.4, -36)
                                            }
                                        }
                                    }
                                    .onEnded { value in
                                        guard !isScrubbing && !isFullscreen else { return }
                                        let dx = value.translation.width
                                        let dy = value.translation.height
                                        let predictedY = value.predictedEndTranslation.height

                                        if isExpanded {
                                            let swipedDown = (dy > 56 || predictedY > 110) && abs(dy) > abs(dx)
                                            let edgeSwipeBack = value.startLocation.x < 34 && dx > 55 && abs(dx) > abs(dy)
                                            withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86)) {
                                                expandedDragY = 0
                                            }
                                            if swipedDown || edgeSwipeBack {
                                                triggerLightHaptic()
                                                model.minimizeToHome()
                                            }
                                        } else if isMini {
                                            if (dy > 42 || predictedY > 80) && abs(dy) > abs(dx) {
                                                triggerLightHaptic()
                                                withAnimation(.easeOut(duration: 0.16)) { miniDragY = 120 }
                                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                                                    miniDragY = 0
                                                    model.nativePlayer.close()
                                                }
                                            } else if (dy < -32 || predictedY < -65) && abs(dy) > abs(dx) {
                                                triggerLightHaptic()
                                                withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86)) {
                                                    miniDragY = 0
                                                }
                                                model.nativePlayer.expandFromMini()
                                            } else {
                                                withAnimation(.interactiveSpring(response: 0.26, dampingFraction: 0.85)) {
                                                    miniDragY = 0
                                                }
                                            }
                                        }
                                    }
                            )
                            // Stacked cleanly ABOVE the floating Liquid Glass Dock (zero overlap!)
                            .padding(.bottom, isMini ? (dockHeight + dockBottomPad + 12) : 0)

                            if isExpanded {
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
                                width: geo.size.width - (isCompactWidth ? 24 : 32),
                                height: dockHeight,
                                isCompact: isCompactWidth
                            )
                            .padding(.bottom, dockBottomPad)
                        }
                        .ignoresSafeArea(edges: [.bottom])
                        .zIndex(45)
                    }

                    // 5. Subtle Liquid Glass Toast
                    if let toast = model.toastMessage {
                        Text(toast)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                            .padding(.top, showTopBar ? topBarHeight + 8 : 10)
                            .transition(.move(edge: .top).combined(with: .opacity))
                            .zIndex(95)
                    }
                }
                .onAppear {
                    model.syncLayoutMetrics(safeBottom: geo.safeAreaInsets.bottom, dockInset: totalBottomDockInset)
                }
                .onChange(of: totalBottomDockInset) { newVal in
                    model.syncLayoutMetrics(safeBottom: geo.safeAreaInsets.bottom, dockInset: newVal)
                }
                .onChange(of: geo.size) { _ in
                    model.syncLayoutMetrics(safeBottom: geo.safeAreaInsets.bottom, dockInset: totalBottomDockInset)
                }
                .onChange(of: model.nativePlayer.isPlaying) { playing in
                    if playing { scheduleControlsAutoHide() }
                }
                .onChange(of: model.nativePlayer.currentVideoId) { _ in
                    showControlsTemporarily()
                }
            }
        }
        .statusBarHidden(model.nativePlayer.isFullscreen)
        .sheet(isPresented: $model.showSettingsSheet) {
            SettingsSheet(model: model)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Native Liquid Glass Top Header (Lumen Identity)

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
                        .autocorrectionDisabled(false)
                        .focused($searchFieldFocused)
                        .onChange(of: model.searchQuery) { q in
                            model.updateSearchSuggestions(for: q)
                        }
                        .onSubmit {
                            triggerLightHaptic()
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
                    triggerLightHaptic()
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
                        triggerLightHaptic()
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

                // Pure Lumen Brand Prism + Wordmark
                Button {
                    triggerLightHaptic()
                    model.selectTab(.home)
                } label: {
                    HStack(spacing: 8) {
                        LumenPrismMark()
                            .frame(width: 24, height: 24)
                        Text("Lumen")
                            .font(.system(size: isCompact ? 18 : 20, weight: .bold, design: .rounded))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [.white, Color.white.opacity(0.86)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .tracking(-0.3)
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                // Native Search button
                Button {
                    triggerLightHaptic()
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                        model.isSearchActive = true
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        searchFieldFocused = true
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white.opacity(0.92))
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 0.8))
                }
                .accessibilityLabel("Buscar")

                // Native Lumen Settings sliders button
                Button {
                    triggerLightHaptic()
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
        .padding(.horizontal, isCompact ? 12 : 16)
        .frame(height: height)
        .background(
            ZStack {
                obsidianBg.opacity(0.72)
                Rectangle().fill(.ultraThinMaterial)
            }
        )
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 0.5)
        }
    }

    @ViewBuilder
    private func searchSuggestionsDropdown(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.searchSuggestions, id: \.self) { suggestion in
                Button {
                    triggerLightHaptic()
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

    // MARK: - Expanded / Fullscreen Custom Liquid Glass Player Controls

    @ViewBuilder
    private func expandedPlayerOverlay(width: CGFloat, height: CGFloat, isCompact: Bool, isFullscreen: Bool) -> some View {
        ZStack {
            // Double-tap left/right seek zones (-10s / +10s)
            HStack(spacing: 0) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        triggerLightHaptic()
                        model.nativePlayer.seekBy(-10)
                        triggerSeekRipple("-10s")
                    }
                    .onTapGesture {
                        if controlsVisible {
                            withAnimation(.easeOut(duration: 0.2)) { controlsVisible = false }
                        } else {
                            showControlsTemporarily()
                        }
                    }

                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        triggerLightHaptic()
                        model.nativePlayer.seekBy(10)
                        triggerSeekRipple("+10s")
                    }
                    .onTapGesture {
                        if controlsVisible {
                            withAnimation(.easeOut(duration: 0.2)) { controlsVisible = false }
                        } else {
                            showControlsTemporarily()
                        }
                    }
            }

            if let ripple = seekRippleText {
                Text(ripple)
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.24), lineWidth: 0.8))
                    .transition(.scale.combined(with: .opacity))
            }

            if controlsVisible {
                VStack(spacing: 0) {
                    // Top Controls Row: Minimize, PiP, AirPlay, Real Quality Badge Menu
                    HStack(spacing: 8) {
                        Button {
                            triggerLightHaptic()
                            if isFullscreen {
                                model.nativePlayer.setFullscreen(false)
                            } else {
                                model.minimizeToHome()
                            }
                        } label: {
                            Image(systemName: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "chevron.down")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 32, height: 32)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.8))
                        }

                        if model.nativePlayer.isPiPSupported {
                            Button {
                                triggerLightHaptic()
                                model.nativePlayer.startPictureInPicture()
                            } label: {
                                Image(systemName: "pip.enter")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 32, height: 32)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.8))
                            }
                            .accessibilityLabel("Picture in Picture")
                        }

                        Spacer()

                        AirPlayButton()
                            .frame(width: 32, height: 32)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.8))

                        // Quality Selector Menu (Real synced badge: 360p / 480p / 720p / 1080p)
                        Menu {
                            Section("Calidad de vídeo (H.264 / HEVC)") {
                                ForEach(model.nativePlayer.availableQualities) { quality in
                                    Button {
                                        triggerLightHaptic()
                                        model.preferredQuality = quality
                                        showControlsTemporarily()
                                    } label: {
                                        if model.preferredQuality == quality {
                                            Label(quality.displayName, systemImage: "checkmark")
                                        } else {
                                            Text(quality.displayName)
                                        }
                                    }
                                }
                            }
                            Divider()
                            Button {
                                model.showSettingsSheet = true
                            } label: {
                                Label("Ajustes de Lumen", systemImage: "slider.horizontal.3")
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "gearshape.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                Text(model.nativePlayer.activeQualityBadge)
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.24), lineWidth: 0.8))
                        }
                        .accessibilityLabel("Selector de calidad")
                    }
                    .padding(.horizontal, isFullscreen ? 20 : 10)
                    .padding(.top, isFullscreen ? 18 : 10)

                    Spacer()

                    // Center Transport Row (-10s, Play/Pause, +10s)
                    HStack(spacing: isCompact ? 26 : 34) {
                        Button {
                            triggerLightHaptic()
                            model.nativePlayer.seekBy(-10)
                            showControlsTemporarily()
                        } label: {
                            Image(systemName: "gobackward.10")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 42, height: 42)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.8))
                        }

                        Button {
                            triggerLightHaptic()
                            model.nativePlayer.togglePlayPause()
                            showControlsTemporarily()
                        } label: {
                            Image(systemName: model.nativePlayer.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 24, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 54, height: 54)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.28), lineWidth: 1))
                        }

                        Button {
                            triggerLightHaptic()
                            model.nativePlayer.seekBy(10)
                            showControlsTemporarily()
                        } label: {
                            Image(systemName: "goforward.10")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 42, height: 42)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.8))
                        }
                    }

                    Spacer()

                    // Bottom Scrubber & Fullscreen Row
                    HStack(spacing: 8) {
                        Text(formatTime(isScrubbing ? scrubValue : model.nativePlayer.currentTime))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.92))
                            .frame(minWidth: 36, alignment: .leading)

                        Slider(
                            value: Binding(
                                get: { isScrubbing ? scrubValue : model.nativePlayer.currentTime },
                                set: { newVal in scrubValue = newVal }
                            ),
                            in: 0...max(model.nativePlayer.duration, 1),
                            onEditingChanged: { editing in
                                isScrubbing = editing
                                if editing {
                                    controlsHideWorkItem?.cancel()
                                    scrubValue = model.nativePlayer.currentTime
                                } else {
                                    model.nativePlayer.seek(to: scrubValue)
                                    scheduleControlsAutoHide()
                                }
                            }
                        )
                        .tint(coralStart)

                        Text(formatTime(model.nativePlayer.duration))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.75))
                            .frame(minWidth: 36, alignment: .trailing)

                        Button {
                            triggerLightHaptic()
                            model.nativePlayer.setFullscreen(!isFullscreen)
                            showControlsTemporarily()
                        } label: {
                            Image(systemName: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 30, height: 30)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.8))
                        }
                    }
                    .padding(.horizontal, isFullscreen ? 20 : 10)
                    .padding(.bottom, isFullscreen ? 20 : 8)
                }
                .background(
                    LinearGradient(
                        colors: [
                            Color.black.opacity(0.55),
                            Color.black.opacity(0.14),
                            Color.black.opacity(0.62)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .transition(.opacity)
            }
        }
        .frame(width: width, height: height)
    }

    // MARK: - Redesigned Floating Liquid Glass Mini-Player

    @ViewBuilder
    private func miniPlayerShell(width: CGFloat, height: CGFloat) -> some View {
        let progress: CGFloat = model.nativePlayer.duration > 0
            ? CGFloat(min(1, max(0, model.nativePlayer.currentTime / model.nativePlayer.duration)))
            : 0

        ZStack(alignment: .bottomLeading) {
            HStack(spacing: 10) {
                Color.clear
                    .frame(width: 68, height: 38)

                VStack(alignment: .leading, spacing: 2) {
                    Text(model.nativePlayer.currentTitle.isEmpty ? "Reproduciendo..." : model.nativePlayer.currentTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Text(model.nativePlayer.currentAuthor)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(.white.opacity(0.68))
                            .lineLimit(1)
                        Text("• \(model.nativePlayer.activeQualityBadge)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundColor(coralStart)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    triggerLightHaptic()
                    model.nativePlayer.expandFromMini()
                }

                Button {
                    triggerLightHaptic()
                    model.nativePlayer.togglePlayPause()
                } label: {
                    Image(systemName: model.nativePlayer.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 32, height: 32)
                        .background(Color.white.opacity(0.10), in: Circle())
                }

                Button {
                    triggerLightHaptic()
                    model.nativePlayer.close()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundColor(.white.opacity(0.78))
                        .frame(width: 28, height: 28)
                }
            }
            .padding(.horizontal, 10)
            .frame(width: width, height: height)

            // Coral playback progress hairline
            Rectangle()
                .fill(LinearGradient(colors: [coralStart, coralEnd], startPoint: .leading, endPoint: .trailing))
                .frame(width: max(0, width * progress), height: 2.5)
        }
        .frame(width: width, height: height)
        .background(
            ZStack {
                obsidianBg.opacity(0.55)
                RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.ultraThinMaterial)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.28), Color.white.opacity(0.08)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.9
                )
        )
        .shadow(color: .black.opacity(0.5), radius: 16, y: 8)
    }

    // MARK: - Native Apple Liquid Glass Floating Navigation Dock

    @ViewBuilder
    private func liquidGlassDock(width: CGFloat, height: CGFloat, isCompact: Bool) -> some View {
        HStack(spacing: isCompact ? 2 : 6) {
            ForEach(LumenTab.allCases) { tab in
                let isSelected = (model.activeTab == tab)
                Button {
                    triggerLightHaptic()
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
                                    : AnyShapeStyle(Color.white.opacity(0.72))
                            )
                        Text(tab.title)
                            .font(.system(size: isCompact ? 9.5 : 10.5, weight: isSelected ? .bold : .medium, design: .rounded))
                            .foregroundColor(isSelected ? .white : .white.opacity(0.65))
                            .lineLimit(1)
                            .minimumScaleFactor(0.78)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: height - 10)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(Color.white.opacity(0.11))
                                .overlay(
                                    Capsule().stroke(
                                        LinearGradient(
                                            colors: [coralStart.opacity(0.45), Color.white.opacity(0.12)],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        ),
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
                obsidianBg.opacity(0.48)
                Capsule().fill(.ultraThinMaterial)
            }
        )
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.32), Color.white.opacity(0.07)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: .black.opacity(0.55), radius: 22, y: 10)
    }
}

// MARK: - Geometric Lumen Prism Brand Mark (Matches AppIcon)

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
                        ForEach(VideoQuality.allCases) { q in
                            Text(q.displayName).tag(q)
                        }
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
                    Text("Lumen iOS v2.0 • Motor Liquid Glass nativo")
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 6)
                }
            }
            .navigationTitle("Lumen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Listo") { dismiss() }
                        .fontWeight(.semibold)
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
