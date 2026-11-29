import Foundation
import AVFoundation

/// Builds the actual `AVPlayerItem` for a plan. Three real paths, in order of quality:
/// HLS (rewritten) -> progressive H.264+AAC composition -> legacy muxed MP4.
/// AVFoundation only (no UIKit) so CI can exercise it on the host.
final class LumenItemBuilder {

    struct Built {
        let item: AVPlayerItem
        let asset: AVAsset
        let route: String
        let heights: [Int]
    }

    private let diag: LumenDiag
    private let http: LumenHTTP
    private let server: LumenPlaylistServer?
    private var publishedIDs: [String] = []

    init(diag: LumenDiag = .shared, http: LumenHTTP = .shared, server: LumenPlaylistServer? = nil) {
        self.diag = diag
        self.http = http
        self.server = server
    }

    func build(plan: LumenPlaybackPlan, quality: LumenQuality, resumeAt: Double = 0) async throws -> Built {
        switch plan.kind {
        case let .hls(masterURL):
            return try await buildHLS(plan: plan, masterURL: masterURL, quality: quality)
        case let .adaptive(videoURL, audioURL):
            return try await buildAdaptive(plan: plan, videoURL: videoURL, audioURL: audioURL)
        case let .muxed(url):
            let asset = AVURLAsset(url: url)
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 0
            diag.log("item", "ruta muxed itag directa para \(plan.videoId)")
            return Built(item: item, asset: asset, route: "muxed", heights: plan.availableHeights)
        }
    }

    func teardown() {
        if let server {
            for id in publishedIDs { server.retire(id: id) }
        }
        publishedIDs.removeAll()
    }

    // MARK: HLS

    private func buildHLS(plan: LumenPlaybackPlan, masterURL: URL, quality: LumenQuality) async throws -> Built {
        let master: String
        do {
            master = try await http.text(masterURL, headers: ["User-Agent": LumenClients.webUserAgent], label: "hls-master")
        } catch {
            diag.log("item", "no se pudo leer el master HLS: \(error.localizedDescription)", isError: true)
            let asset = AVURLAsset(url: masterURL)
            return Built(item: AVPlayerItem(asset: asset), asset: asset, route: "hls-direct", heights: plan.availableHeights)
        }

        let rewrite = LumenHLSRewriter.rewrite(master: master, pinnedHeight: quality.pinnedHeight, baseURL: masterURL)
        guard let rewrite else {
            diag.log("item", "el master HLS no tiene variantes H.264; se usa el original", isError: true)
            let asset = AVURLAsset(url: masterURL)
            return Built(item: AVPlayerItem(asset: asset), asset: asset, route: "hls-raw", heights: plan.availableHeights)
        }

        let playlistID = "\(plan.videoId)-\(quality.rawValue)"
        if let server, let localURL = server.publish(id: playlistID, playlist: rewrite.playlist) {
            publishedIDs.append(playlistID)
            let asset = AVURLAsset(url: localURL)
            let item = AVPlayerItem(asset: asset)
            diag.log("item", "HLS reescrito: \(rewrite.keptHeights) alturas, \(rewrite.droppedVariants) variantes fuera (vp9/av1), audio=\(rewrite.audioGroups)")
            return Built(item: item, asset: asset, route: "hls-rewritten", heights: rewrite.keptHeights)
        }

        // Fallback without the loopback server: play the original master.
        let asset = AVURLAsset(url: masterURL)
        let item = AVPlayerItem(asset: asset)
        diag.log("item", "servidor local no disponible; master HLS original", isError: true)
        return Built(item: item, asset: asset, route: "hls-fallback", heights: rewrite.keptHeights)
    }

    // MARK: progressive composition

    private func buildAdaptive(plan: LumenPlaybackPlan, videoURL: URL, audioURL: URL?) async throws -> Built {
        let videoAsset = AVURLAsset(url: videoURL)
        let duration: CMTime
        do {
            duration = try await videoAsset.load(.duration)
        } catch {
            throw LumenError.unsupported("no se pudo leer el video progresivo: \(error.localizedDescription)")
        }
        guard duration.isValid, duration.seconds > 0 else {
            throw LumenError.unsupported("duracion de video invalida")
        }
        let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw LumenError.unsupported("el formato elegido no tiene pista de video")
        }

        let composition = AVMutableComposition()
        guard let compositionVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw LumenError.unsupported("no se pudo crear la pista de video")
        }
        try compositionVideo.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: videoTrack, at: .zero)
        let transform = try await videoTrack.load(.preferredTransform)
        compositionVideo.preferredTransform = transform

        var audioNote = "sin audio"
        if let audioURL {
            let audioAsset = AVURLAsset(url: audioURL)
            do {
                let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
                if let audioTrack = audioTracks.first {
                    let audioDuration = try await audioAsset.load(.duration)
                    if let compositionAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                        let usable = CMTimeMinimum(duration, audioDuration.isValid ? audioDuration : duration)
                        try compositionAudio.insertTimeRange(CMTimeRange(start: .zero, duration: usable), of: audioTrack, at: .zero)
                        audioNote = "audio \(String(format: "%.1f", usable.seconds))s"
                    }
                }
            } catch {
                diag.log("item", "audio progresivo no disponible: \(error.localizedDescription)", isError: true)
            }
        }

        let item = await AVPlayerItem(asset: composition)
        item.preferredForwardBufferDuration = 0
        let height = plan.availableHeights.last ?? 0
        diag.log("item", "composicion H.264 \(height)p (\(audioNote))")
        return Built(item: item, asset: composition, route: "adaptive-composition", heights: plan.availableHeights)
    }
}
