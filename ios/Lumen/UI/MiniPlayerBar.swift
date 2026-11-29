import SwiftUI

// MARK: - Mini player

/// Compact bar shown above the tab bar while a video is playing in mini mode.
struct MiniPlayerBar: View {
    @EnvironmentObject private var state: LumenAppState

    init() {}

    var body: some View {
        LumenMiniPlayerContent(state: state, engine: state.engine)
    }
}

// MARK: - Content

struct LumenMiniPlayerContent: View {
    @ObservedObject var state: LumenAppState
    @ObservedObject var engine: LumenPlayerEngine

    private var video: LumenVideo? {
        state.presentedVideo ?? engine.video
    }

    private var title: String {
        video?.title ?? "Sin reproduccion"
    }

    private var subtitle: String {
        if let channel = video?.channelName, !channel.isEmpty {
            return channel
        }
        return engine.qualityLabel
    }

    private var thumbnailOverlay: String? {
        guard let video, !video.isLive else { return nil }
        guard let duration = video.durationSeconds, duration > 0 else { return nil }
        return LumenFormat.duration(duration)
    }

    private var progressFraction: Double {
        guard engine.duration > 0 else { return 0 }
        return min(1, max(0, engine.currentTime / engine.duration))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                expandButton
                if engine.isPiPActive {
                    pipIndicator
                }
                playPauseButton
                closeButton
            }
            .padding(.leading, 10)
            .padding(.trailing, 2)
            .frame(height: 64)

            LumenProgressLine(fraction: progressFraction, height: 2)
        }
        .background(LumenTheme.surfaceHigh)
    }

    private var expandButton: some View {
        Button(action: {
            state.expandPlayer()
        }) {
            expandButtonLabel
        }
        .buttonStyle(.plain)
    }

    private var expandButtonLabel: some View {
        HStack(spacing: 10) {
            LumenThumbnail(
                url: video?.thumbnailURL,
                overlayText: thumbnailOverlay,
                isLive: video?.isLive ?? false,
                corner: 8
            )
            .frame(width: 96, height: 54)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(LumenTheme.textPrimary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(LumenTheme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private var pipIndicator: some View {
        Image(systemName: "pip.fill")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(LumenTheme.accent)
            .accessibilityLabel(Text("PiP activo"))
    }

    private var playPauseButton: some View {
        LumenIconButton(
            systemName: engine.isPlaying ? "pause.fill" : "play.fill",
            size: 16,
            tint: LumenTheme.textPrimary
        ) {
            state.toggleMiniPlayerPlayback()
        }
        .accessibilityLabel(Text(engine.isPlaying ? "Pausa" : "Reproducir"))
    }

    private var closeButton: some View {
        LumenIconButton(systemName: "xmark", size: 13, tint: LumenTheme.textSecondary) {
            state.closePlayer()
        }
        .accessibilityLabel(Text("Cerrar reproductor"))
    }
}
