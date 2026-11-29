import Foundation

// A tiny, forgiving JSON tree wrapper. YouTube payloads change shape constantly,
// so every parser walks by key name instead of relying on fixed paths.
enum LumenJSONError: Error {
    case invalidData
    case notAnObject
}

struct LumenJSON: CustomStringConvertible {
    let raw: Any

    init(_ raw: Any) {
        self.raw = raw
    }

    static func parse(_ data: Data) throws -> LumenJSON {
        let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return LumenJSON(object)
    }

    static func parse(_ string: String) throws -> LumenJSON {
        guard let data = string.data(using: .utf8) else { throw LumenJSONError.invalidData }
        return try parse(data)
    }

    // MARK: primitive access

    var isNull: Bool { raw is NSNull }

    var objectValue: [String: Any]? { raw as? [String: Any] }
    var arrayValue: [Any]? { raw as? [Any] }

    var stringValue: String? {
        if let s = raw as? String { return s }
        return nil
    }

    var intValue: Int? {
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String { return Int(s) }
        return nil
    }

    var doubleValue: Double? {
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String { return Double(s) }
        return nil
    }

    var boolValue: Bool? {
        if let n = raw as? NSNumber { return n.boolValue }
        if let b = raw as? Bool { return b }
        return nil
    }

    // MARK: keyed access

    subscript(key: String) -> LumenJSON? {
        guard let dict = objectValue, let value = dict[key] else { return nil }
        return LumenJSON(value)
    }

    func string(_ key: String) -> String? {
        self[key]?.stringValue
    }

    func number(_ key: String) -> Double? {
        self[key]?.doubleValue
    }

    func int(_ key: String) -> Int? {
        self[key]?.intValue
    }

    func bool(_ key: String) -> Bool? {
        self[key]?.boolValue
    }

    func array(_ key: String) -> [LumenJSON]? {
        self[key]?.arrayValue?.map { LumenJSON($0) }
    }

    func dict(_ key: String) -> LumenJSON? {
        guard self[key]?.objectValue != nil else { return nil }
        return self[key]
    }

    /// "a.b.c" path access, returns nil when any hop is missing.
    func path(_ dotted: String) -> LumenJSON? {
        var current: LumenJSON? = self
        for component in dotted.split(separator: ".").map(String.init) {
            guard let node = current else { return nil }
            current = node[component]
        }
        return current
    }

    func pathString(_ dotted: String) -> String? {
        path(dotted)?.stringValue
    }

    // MARK: tolerant recursive search

    /// Depth-first search for every value stored under `key` (objects, arrays or scalars).
    func findAll(_ key: String, limit: Int = 4000) -> [LumenJSON] {
        var results: [LumenJSON] = []
        var stack: [Any] = [raw]
        var visited = 0
        while let node = stack.popLast() {
            visited += 1
            if visited > 200_000 { break }
            if let dict = node as? [String: Any] {
                for (k, v) in dict {
                    if k == key {
                        results.append(LumenJSON(v))
                        if results.count >= limit { return results }
                    }
                    if v is [String: Any] || v is [Any] {
                        stack.append(v)
                    }
                }
            } else if let arr = node as? [Any] {
                for v in arr where v is [String: Any] || v is [Any] {
                    stack.append(v)
                }
            }
        }
        return results
    }

    func firstString(keys: [String]) -> String? {
        for key in keys {
            if let value = string(key), !value.isEmpty { return value }
        }
        return nil
    }

    /// Collects every string anywhere below this node that matches the regex.
    func collectStrings(matching pattern: String, limit: Int = 40) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var results: [String] = []
        var stack: [Any] = [raw]
        var visited = 0
        while let node = stack.popLast() {
            visited += 1
            if visited > 60_000 { break }
            if let dict = node as? [String: Any] {
                for value in dict.values {
                    if let s = value as? String {
                        let range = NSRange(s.startIndex..., in: s)
                        if regex.firstMatch(in: s, range: range) != nil {
                            results.append(s)
                            if results.count >= limit { return results }
                        }
                    } else if value is [String: Any] || value is [Any] {
                        stack.append(value)
                    }
                }
            } else if let arr = node as? [Any] {
                for value in arr {
                    if let s = value as? String {
                        let range = NSRange(s.startIndex..., in: s)
                        if regex.firstMatch(in: s, range: range) != nil {
                            results.append(s)
                            if results.count >= limit { return results }
                        }
                    } else if value is [String: Any] || value is [Any] {
                        stack.append(value)
                    }
                }
            }
        }
        return results
    }

    /// Every object in the tree that owns `key`, returned as the value of that key.
    func findAllObjects(underKeys keys: Set<String>, limit: Int = 300) -> [(key: String, node: LumenJSON)] {
        var results: [(String, LumenJSON)] = []
        var stack: [Any] = [raw]
        var visited = 0
        while let node = stack.popLast() {
            visited += 1
            if visited > 300_000 { break }
            if let dict = node as? [String: Any] {
                for (k, v) in dict {
                    if keys.contains(k), v is [String: Any] {
                        results.append((k, LumenJSON(v)))
                        if results.count >= limit { return results }
                    }
                    if v is [String: Any] || v is [Any] { stack.append(v) }
                }
            } else if let arr = node as? [Any] {
                for v in arr where v is [String: Any] || v is [Any] { stack.append(v) }
            }
        }
        return results
    }

    var description: String {
        guard JSONSerialization.isValidJSONObject(raw),
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let text = String(data: data, encoding: .utf8) else {
            return "<\(type(of: raw))>"
        }
        return text
    }
}
