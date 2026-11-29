import SwiftUI
import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Theme

enum LumenTheme {
    static let background = Color(red: 0.028, green: 0.032, blue: 0.052)
    static let surface = Color(red: 0.075, green: 0.082, blue: 0.110)
    static let surfaceHigh = Color(red: 0.115, green: 0.125, blue: 0.160)
    static let accent = Color(red: 0.99, green: 0.23, blue: 0.20)
    static let accentSoft = Color(red: 0.99, green: 0.23, blue: 0.20).opacity(0.16)
    static let textPrimary = Color.white
    static let textSecondary = Color(white: 0.66)
    static let textTertiary = Color(white: 0.46)
    static let divider = Color(white: 0.20).opacity(0.55)
    static let corner: CGFloat = 12
    static let miniHeight: CGFloat = 56
}

// MARK: - Image cache

final class LumenImageCache {
    static let shared = LumenImageCache()

    private let cache = NSCache<NSString, UIImage>()
    private let session: URLSession
    private let lock = NSLock()

    init() {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(memoryCapacity: 24 * 1024 * 1024, diskCapacity: 160 * 1024 * 1024, diskPath: "lumen-images")
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        configuration.timeoutIntervalForRequest = 15
        session = URLSession(configuration: configuration)
        cache.countLimit = 240
    }

    func cached(_ url: URL) -> UIImage? {
        cache.object(forKey: url.absoluteString as NSString)
    }

    func image(for url: URL) async -> UIImage? {
        if let hit = cached(url) { return hit }
        do {
            let (data, _) = try await session.data(from: url)
            guard let image = UIImage(data: data) else { return nil }
            cache.setObject(image, forKey: url.absoluteString as NSString)
            return image
        } catch {
            return nil
        }
    }
}

// MARK: - Thumbnail

struct LumenThumbnail: View {
    let url: URL?
    var overlayText: String?
    var isLive: Bool
    var corner: CGFloat

    @State private var image: UIImage? = nil

    init(url: URL?, overlayText: String? = nil, isLive: Bool = false, corner: CGFloat = LumenTheme.corner) {
        self.url = url
        self.overlayText = overlayText
        self.isLive = isLive
        self.corner = corner
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(LumenTheme.surfaceHigh)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                Image(systemName: "play.rectangle")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(LumenTheme.textTertiary)
            }
            if isLive {
                Text("DIRECTO")
                    .font(.system(size: 9, weight: .heavy))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(LumenTheme.accent)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .padding(6)
            } else if let overlayText, !overlayText.isEmpty {
                Text(overlayText)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.78))
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .padding(6)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .task(id: url) {
            guard let url else { return }
            if let cached = LumenImageCache.shared.cached(url) {
                image = cached
                return
            }
            image = await LumenImageCache.shared.image(for: url)
        }
    }
}

// MARK: - Rows

struct LumenVideoRow: View {
    let video: LumenVideo
    var showChannel = true

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            LumenThumbnail(url: video.thumbnailURL, overlayText: video.durationLabel, isLive: video.isLive)
                .frame(width: 150, height: 84)
            VStack(alignment: .leading, spacing: 4) {
                Text(video.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(LumenTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if showChannel, let channel = video.channelName, !channel.isEmpty {
                    Text(channel)
                        .font(.system(size: 12))
                        .foregroundStyle(LumenTheme.textSecondary)
                        .lineLimit(1)
                }
                let meta = [video.viewCountText, video.publishedText]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                    .joined(separator: " - ")
                if !meta.isEmpty {
                    Text(meta)
                        .font(.system(size: 11))
                        .foregroundStyle(LumenTheme.textTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

struct LumenShortTile: View {
    let video: LumenVideo

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LumenThumbnail(url: video.thumbnailURL, overlayText: nil, corner: 14)
                .aspectRatio(9.0 / 16.0, contentMode: .fit)
            LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .center, endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            Text(video.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .padding(8)
        }
        .frame(width: 132)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Section header

struct LumenSectionHeader: View {
    let title: String
    var subtitle: String?
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(LumenTheme.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(LumenTheme.textTertiary)
                }
            }
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LumenTheme.accent)
            }
        }
        .padding(.top, 14)
        .padding(.bottom, 4)
    }
}

// MARK: - States

struct LumenEmptyState: View {
    let icon: String
    let title: String
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(LumenTheme.textTertiary)
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(LumenTheme.textPrimary)
                .multilineTextAlignment(.center)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(LumenTheme.textSecondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(LumenTheme.accentSoft)
                    .foregroundStyle(LumenTheme.accent)
                    .clipShape(Capsule())
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(28)
    }
}

struct LumenLoadingRow: View {
    var label = "Cargando"

    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
                .tint(LumenTheme.accent)
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(LumenTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
    }
}

// MARK: - Controls

struct LumenChip: View {
    let title: String
    var selected = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(selected ? LumenTheme.accent : LumenTheme.surfaceHigh)
                .foregroundStyle(selected ? .white : LumenTheme.textSecondary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

struct LumenIconButton: View {
    let systemName: String
    var size: CGFloat = 18
    var tint: Color = .white
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct LumenProgressLine: View {
    let fraction: Double
    var height: CGFloat = 3

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.white.opacity(0.20))
                Rectangle()
                    .fill(LumenTheme.accent)
                    .frame(width: max(0, min(1, fraction)) * geometry.size.width)
            }
        }
        .frame(height: height)
    }
}

// MARK: - Toast

struct LumenToast: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(LumenTheme.textPrimary)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(LumenTheme.surfaceHigh.opacity(0.96))
            .clipShape(Capsule())
            .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
    }
}

// MARK: - Row button wrapper

struct LumenPlainRowButton<Content: View>: View {
    let action: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        Button(action: action) {
            content
        }
        .buttonStyle(.plain)
    }
}
