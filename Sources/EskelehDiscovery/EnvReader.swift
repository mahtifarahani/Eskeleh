import Foundation

/// Minimal, read-only `.env` reader that extracts only explicitly requested keys
/// (e.g. `PORT` or a variable referenced in a compose `ports:` entry) and never
/// returns, stores, or logs other keys.
enum EnvReader {
    /// Reads `PORT` from `.env.local`, `.env.development`, or `.env` in `directory`.
    /// Higher-priority dev overrides (`.env.local`, then `.env.development`, then `.env`) win.
    static func readPort(in directory: URL) -> Int? {
        let candidates = [".env.local", ".env.development", ".env"]
        for name in candidates {
            let fileURL = directory.appendingPathComponent(name)
            if let raw = readValue(forKey: "PORT", inFile: fileURL),
               let port = parseValidPort(raw) {
                return port
            }
        }
        return nil
    }

    static func readValue(forKey key: String, inFile fileURL: URL) -> String? {
        readValues(forKeys: [key], inFile: fileURL)[key]
    }

    /// Reads only the values for `keys` from `fileURL`. Ignores all other entries.
    static func readValues(forKeys keys: Set<String>, inFile fileURL: URL) -> [String: String] {
        guard !keys.isEmpty else { return [:] }
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return [:]
        }
        var result: [String: String] = [:]
        for rawLine in content.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") {
                line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            }
            guard let eqIndex = line.firstIndex(of: "=") else { continue }
            let key = line[..<eqIndex].trimmingCharacters(in: .whitespaces)
            guard keys.contains(key) else { continue }
            let rawValue = String(line[line.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
            result[key] = unquoteEnvValue(rawValue)
        }
        return result
    }

    private static func unquoteEnvValue(_ raw: String) -> String {
        if raw.count >= 2,
           (raw.hasPrefix("\"") && raw.hasSuffix("\"")) ||
           (raw.hasPrefix("'") && raw.hasSuffix("'")) {
            return String(raw.dropFirst().dropLast())
        }
        // For unquoted values, strip trailing inline comments (` #...`).
        if let hashIndex = raw.firstIndex(of: "#") {
            if hashIndex == raw.startIndex {
                return ""
            }
            let prev = raw[raw.index(before: hashIndex)]
            if prev.isWhitespace {
                return raw[..<hashIndex].trimmingCharacters(in: .whitespaces)
            }
        }
        return raw
    }

    static func parseValidPort(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard let value = Int(trimmed), (1...65535).contains(value) else { return nil }
        return value
    }
}
