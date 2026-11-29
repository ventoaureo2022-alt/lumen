import Foundation

/// Thin async HTTP layer with real timing + diagnostics. No third-party code.
final class LumenHTTP {

    struct Reply {
        let status: Int
        let data: Data
        let latencyMS: Int
        let url: URL

        var text: String {
            String(data: data, encoding: .utf8) ?? ""
        }

        func json() throws -> LumenJSON {
            do {
                return try LumenJSON.parse(data)
            } catch {
                throw LumenError.parse("JSON invalido (\(data.count) bytes)")
            }
        }
    }

    static let shared = LumenHTTP()

    private let session: URLSession
    private let diag: LumenDiag

    init(diag: LumenDiag = .shared) {
        self.diag = diag
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
    }

    // MARK: requests

    func postJSON(_ url: URL, body: Any, headers: [String: String], label: String) async throws -> Reply {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
        } catch {
            throw LumenError.parse("cuerpo no serializable")
        }
        return try await perform(request, label: label)
    }

    func get(_ url: URL, headers: [String: String] = [:], label: String = "GET") async throws -> Reply {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        return try await perform(request, label: label)
    }

    func text(_ url: URL, headers: [String: String] = [:], label: String = "TEXT") async throws -> String {
        try await get(url, headers: headers, label: label).text
    }

    // MARK: core

    private func perform(_ request: URLRequest, label: String) async throws -> Reply {
        let started = Date()
        diag.bump { $0.networkRequests += 1 }
        do {
            let (data, response) = try await session.data(for: request)
            let latency = Int(Date().timeIntervalSince(started) * 1000)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            diag.bump {
                $0.lastLatencyMS = latency
                if status >= 400 { $0.networkFailures += 1 }
            }
            diag.log("net", "\(label) \(status) \(latency)ms \(data.count)B \(request.url?.host ?? "")")
            if status == 403 || status == 410 {
                throw LumenError.expired
            }
            if status >= 400 {
                let snippet = String(data: data.prefix(220), encoding: .utf8)?
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "  ", with: " ") ?? ""
                diag.log("net", "\(label) cuerpo del error: \(snippet)", isError: true)
                throw LumenError.http(status: status, url: request.url?.absoluteString ?? "")
            }
            return Reply(status: status, data: data, latencyMS: latency, url: request.url ?? URL(string: "https://invalid")!)
        } catch let error as LumenError {
            throw error
        } catch {
            diag.bump { $0.networkFailures += 1 }
            let message = (error as NSError).localizedDescription
            diag.log("net", "\(label) fallo: \(message)", isError: true)
            throw LumenError.network(message)
        }
    }
}

// MARK: - Shared constants

enum LumenClients {
    static let webUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    static let iosUserAgent = "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)"
    static let androidUserAgent = "com.google.android.youtube/20.10.38 (Linux; U; Android 14; en_US) gzip"

    static let webAPIKey = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"
    static let iosAPIKey = "AIzaSyB-63vPrdThhKuerbB2N_l7Kwwcxj6yUAc"
    static let androidAPIKey = "AIzaSyA8eiZmM1FaDVjRy-df2KTyQ_vz_yYM39w"

    static let webVersion = "2.20250312.04.00"
    static let iosVersion = "20.10.4"
    static let androidVersion = "20.10.38"

    static var acceptLanguage: String { "en-US,en;q=0.9" }
}
