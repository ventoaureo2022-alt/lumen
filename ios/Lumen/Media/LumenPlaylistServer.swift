import Foundation
#if canImport(Network)
import Network

/// A loopback HTTP server that only serves rewritten HLS master playlists.
/// Segments and media playlists are fetched by AVPlayer directly from googlevideo,
/// so this stays tiny (one small response per video) and never proxies media bytes.
final class LumenPlaylistServer {

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.lumen.playlist.server")
    private let routeLock = NSLock()
    private var routes: [String: String] = [:]
    private(set) var port: UInt16 = 0
    private let diag: LumenDiag

    init(diag: LumenDiag = .shared) {
        self.diag = diag
    }

    var isRunning: Bool { listener != nil && port > 0 }

    @discardableResult
    func start() -> Bool {
        if isRunning { return true }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.acceptLocalOnly = true
        do {
            let listener = try NWListener(using: parameters, on: .any)
            self.listener = listener
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.port = listener.port?.rawValue ?? 0
                    ready.signal()
                case .failed:
                    self?.diag.log("hls", "servidor local fallo: \(String(describing: state))", isError: true)
                    ready.signal()
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: queue)
            _ = ready.wait(timeout: .now() + 3)
            if port > 0 {
                diag.log("hls", "servidor de playlists escuchando en 127.0.0.1:\(port)")
                return true
            }
            stop()
            return false
        } catch {
            diag.log("hls", "no se pudo abrir el servidor local: \(error.localizedDescription)", isError: true)
            listener = nil
            return false
        }
    }

    func publish(id: String, playlist: String) -> URL? {
        guard start() else { return nil }
        routeLock.lock()
        routes[id] = playlist
        routeLock.unlock()
        return URL(string: "http://127.0.0.1:\(port)/\(id).m3u8")
    }

    func retire(id: String) {
        routeLock.lock()
        routes.removeValue(forKey: id)
        routeLock.unlock()
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
        routeLock.lock()
        routes.removeAll()
        routeLock.unlock()
    }

    // MARK: request handling

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, accumulated: Data())
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = accumulated
            if let data { buffer.append(data) }
            if let error {
                self.diag.log("hls", "conexion local con error: \(error.localizedDescription)")
                connection.cancel()
                return
            }
            if let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(data: buffer.subdata(in: 0..<headerEnd.lowerBound), encoding: .utf8) ?? ""
                self.respond(connection, requestHead: head)
                return
            }
            if isComplete || buffer.count > 65_536 {
                connection.cancel()
                return
            }
            self.receive(connection, accumulated: buffer)
        }
    }

    private func respond(_ connection: NWConnection, requestHead: String) {
        let firstLine = requestHead.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let path = parts.count > 1 ? String(parts[1]) : "/"
        let id = path
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: ".m3u8", with: "")

        routeLock.lock()
        let playlist = routes[id]
        routeLock.unlock()

        let body: Data
        let status: String
        if let playlist, let encoded = playlist.data(using: .utf8) {
            body = encoded
            status = "200 OK"
            diag.log("hls", "playlist servida (\(body.count)B) para \(id)")
        } else {
            body = Data("not found".utf8)
            status = "404 Not Found"
        }

        var response = "HTTP/1.1 \(status)\r\n"
        response += "Content-Type: application/vnd.apple.mpegurl\r\n"
        response += "Content-Length: \(body.count)\r\n"
        response += "Cache-Control: no-store\r\n"
        response += "Connection: close\r\n"
        response += "\r\n"
        var payload = Data(response.utf8)
        payload.append(body)

        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
#endif
