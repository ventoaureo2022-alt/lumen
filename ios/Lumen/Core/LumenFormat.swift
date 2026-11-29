import Foundation

// Pure formatting / parsing helpers. Foundation only (host-testable).
enum LumenFormat {

    // MARK: durations

    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    /// Parses "1:02:03", "12:34" or "3 minutes, 54 seconds" / "45 seconds".
    static func parseDuration(_ text: String?) -> Double? {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.contains(":") {
            let parts = raw.split(separator: ":").map(String.init)
            guard (2...3).contains(parts.count) else { return nil }
            var values: [Double] = []
            for part in parts {
                let digits = part.filter { $0.isNumber }
                guard let v = Double(digits) else { return nil }
                values.append(v)
            }
            if values.count == 2 { return values[0] * 60 + values[1] }
            if values.count == 3 { return values[0] * 3600 + values[1] * 60 + values[2] }
            return nil
        }
        // Accessibility style: "3 minutes, 54 seconds" / "1 hour, 2 minutes, 3 seconds"
        var total: Double = 0
        var matched = false
        let scanner = Scanner(string: raw)
        scanner.charactersToBeSkipped = CharacterSet(charactersIn: " ,")
        while !scanner.isAtEnd {
            guard let number = scanner.scanDouble() else {
                _ = scanner.scanCharacter()
                continue
            }
            let unit = (scanner.scanCharacters(from: .letters) ?? "").lowercased()
            if unit.hasPrefix("hour") {
                total += number * 3600
                matched = true
            } else if unit.hasPrefix("min") {
                total += number * 60
                matched = true
            } else if unit.hasPrefix("sec") {
                total += number
                matched = true
            }
        }
        return matched ? total : nil
    }

    // MARK: numbers

    static func views(_ text: String?) -> String {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return "" }
        return raw
            .replacingOccurrences(of: " views", with: "")
            .replacingOccurrences(of: " view", with: "")
            .replacingOccurrences(of: "visualizaciones", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    static func shortHost(_ urlString: String) -> String {
        guard let host = URL(string: urlString)?.host else { return urlString }
        return host
    }

    static func bytes(_ value: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: value)
    }

    static func megabytes(from bytes: Int64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
    }

    static func relative(_ date: Date, now: Date = Date()) -> String {
        let delta = max(0, now.timeIntervalSince(date))
        if delta < 60 { return "ahora" }
        let minutes = Int(delta / 60)
        if minutes < 60 { return "hace \(minutes) min" }
        let hours = minutes / 60
        if hours < 24 { return "hace \(hours) h" }
        let days = hours / 24
        if days < 7 { return "hace \(days) d" }
        let weeks = days / 7
        if weeks < 5 { return "hace \(weeks) sem" }
        let months = days / 30
        if months < 12 { return "hace \(months) meses" }
        return "hace \(months / 12) anos"
    }

    // MARK: dates from YouTube payloads

    private static let isoFormatters: [ISO8601DateFormatter] = {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return [withFraction, plain]
    }()

    static func isoDate(_ text: String?) -> Date? {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        for formatter in isoFormatters {
            if let date = formatter.date(from: raw) { return date }
        }
        let fallback = DateFormatter()
        fallback.locale = Locale(identifier: "en_US_POSIX")
        fallback.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        return fallback.date(from: raw)
    }
}

// MARK: - Small text utilities used by the parsers

enum LumenText {
    static func collapse(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Joins all `runs[].text` strings found in a runs container.
    static func runsText(_ json: LumenJSON?) -> String? {
        guard let json else { return nil }
        if let simple = json.string("simpleText") { return simple }
        guard let runs = json.array("runs") else { return nil }
        let parts = runs.compactMap { $0.string("text") }
        let joined = parts.joined()
        return joined.isEmpty ? nil : joined
    }

    static func firstMatch(_ pattern: String, in text: String, group: Int = 1) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > group else { return nil }
        guard let r = Range(match.range(at: group), in: text) else { return nil }
        return String(text[r])
    }

    static func isLikelyShort(duration: Double?, isVerticalSource: Bool) -> Bool {
        if isVerticalSource { return true }
        if let d = duration, d > 0, d <= 62 { return true }
        return false
    }

    /// Extracts a balanced `{...}` JSON object that follows `marker` inside an HTML page
    /// (used for `ytInitialData` when the InnerTube JSON endpoints are blocked).
    static func extractJSONObject(in text: String, after marker: String) -> String? {
        guard let markerRange = text.range(of: marker) else { return nil }
        guard let openIndex = text[markerRange.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var index = openIndex
        while index < text.endIndex {
            let character = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else if character == "\"" {
                inString = true
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    return String(text[openIndex...index])
                }
            }
            index = text.index(after: index)
        }
        return nil
    }
}
