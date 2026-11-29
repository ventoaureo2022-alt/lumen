import SwiftUI
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Entry point

@main
struct LumenApp: App {
    @StateObject private var state = LumenAppState()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
                .preferredColorScheme(.dark)
                .onAppear { state.bootstrap() }
                .onChange(of: scenePhase) { _, newPhase in
                    state.scenePhaseChanged(newPhase)
                }
        }
    }
}

// MARK: - Immortal video surface

#if canImport(UIKit)
final class LumenSurfaceView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) {
        fatalError("not supported")
    }
}

struct LumenVideoSurface: UIViewRepresentable {
    let engine: LumenPlayerEngine

    func makeUIView(context: Context) -> LumenSurfaceView {
        let view = LumenSurfaceView()
        view.playerLayer.player = engine.player
        engine.attach(layer: view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: LumenSurfaceView, context: Context) {
        if uiView.playerLayer.player !== engine.player {
            uiView.playerLayer.player = engine.player
        }
        engine.attach(layer: uiView.playerLayer)
    }
}
#endif

// MARK: - Root

struct RootView: View {
    @EnvironmentObject private var state: LumenAppState

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                LumenTheme.background
                    .ignoresSafeArea()

                tabs

                if state.playerMode == .full {
                    Color.black
                        .ignoresSafeArea()
                    videoSurface(size: geometry.size)
                        .zIndex(1)
                    PlayerScreenView()
                        .zIndex(2)
                } else {
                    videoSurface(size: CGSize(width: 2, height: 2))
                        .opacity(0.01)
                        .allowsHitTesting(false)
                        .zIndex(-1)
                }

                if let toast = state.toast {
                    VStack {
                        Spacer()
                        LumenToast(message: toast)
                            .padding(.bottom, state.playerMode == .mini ? 96 : 32)
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                    .zIndex(5)
                }
            }
        }
        .animation(.easeInOut(duration: 0.22), value: state.playerMode)
        .sheet(item: $state.currentChannel, onDismiss: { state.closeChannel() }) { channel in
            ChannelView(channel: channel)
                .environmentObject(state)
        }
    }

    private var tabs: some View {
        TabView(selection: $state.selectedTab) {
            HomeView()
                .tag(0)
                .tabItem { Label("Inicio", systemImage: "house.fill") }
            ShortsView()
                .tag(1)
                .tabItem { Label("Shorts", systemImage: "bolt.fill") }
            SubscriptionsView()
                .tag(2)
                .tabItem { Label("Suscripciones", systemImage: "square.stack.fill") }
            LibraryView()
                .tag(3)
                .tabItem { Label("Biblioteca", systemImage: "books.vertical.fill") }
            SettingsView()
                .tag(4)
                .tabItem { Label("Ajustes", systemImage: "gearshape.fill") }
        }
        .tint(LumenTheme.accent)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if state.playerMode == .mini {
                MiniPlayerBar()
            }
        }
        .sheet(isPresented: $state.isShowingQueue) {
            QueueSheetView()
                .environmentObject(state)
        }
    }

    @ViewBuilder
    private func videoSurface(size: CGSize) -> some View {
        #if canImport(UIKit)
        LumenVideoSurface(engine: state.engine)
            .frame(width: max(1, size.width), height: max(1, size.height))
        #endif
    }
}
