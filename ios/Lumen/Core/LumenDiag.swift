import Foundation
#if canImport(Combine)
import Combine
#endif

/// Real, in-app diagnostic log. Everything the app claims about the network or the
/// player can be inspected here; nothing is decorative.
final class LumenDiag: ObservableObject {

    struct Entry: Identifiable, Hashable {
        let id = UUID()
        let date: Date
        let category: String
        let message: String
        let isError: Bool

        var timeLabel: String {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            return formatter.string(from: date)
        }
    }

    struct Metrics: Equatable {
        var networkRequests = 0
        var networkFailures = 0
        var playerExtractions = 0
        var hlsPlans = 0
        var adaptivePlans = 0
        var muxedPlans = 0
        var retries = 0
        var stallRecoveries = 0
        var pipStarts = 0
        var lastLatencyMS: Int = 0
        var bytesStreamed: Int64 = 0
    }

    static let shared = LumenDiag()

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var metrics = Metrics()

    private let lock = NSLock()
    private var buffer: [Entry] = []
    private let capacity = 400
    private let enabled: Bool

    init(enabled: Bool = true) {
        self.enabled = enabled
    }

    func log(_ category: String, _ message: String, isError: Bool = false) {
        guard enabled else { return }
        lock.lock()
        buffer.insert(Entry(date: Date(), category: category, message: message, isError: isError), at: 0)
        if buffer.count > capacity { buffer.removeLast(buffer.count - capacity) }
        let snapshot = buffer
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.entries = snapshot
        }
    }

    func bump(_ update: (inout Metrics) -> Void) {
        lock.lock()
        update(&metrics)
        let snapshot = metrics
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.metrics = snapshot
        }
    }

    func clear() {
        lock.lock()
        buffer.removeAll()
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.entries = []
            self?.metrics = Metrics()
        }
    }

    func export(build: String = LumenBuild.buildNumber) -> String {
        lock.lock()
        let snapshot = buffer
        let snapshotMetrics = metrics
        lock.unlock()
        var lines: [String] = []
        lines.append("LUMEN build \(build) - \(Date())")
        lines.append("metrics: requests=\(snapshotMetrics.networkRequests) failures=\(snapshotMetrics.networkFailures) extractions=\(snapshotMetrics.playerExtractions) hls=\(snapshotMetrics.hlsPlans) adaptive=\(snapshotMetrics.adaptivePlans) muxed=\(snapshotMetrics.muxedPlans) retries=\(snapshotMetrics.retries) stalls=\(snapshotMetrics.stallRecoveries) pip=\(snapshotMetrics.pipStarts) latency=\(snapshotMetrics.lastLatencyMS)ms")
        for entry in snapshot {
            let flag = entry.isError ? "ERROR" : "info "
            lines.append("\(entry.timeLabel) \(flag) [\(entry.category)] \(entry.message)")
        }
        return lines.joined(separator: "\n")
    }
}
