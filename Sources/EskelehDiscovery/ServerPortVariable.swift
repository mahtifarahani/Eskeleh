import EskelehModels
import Foundation

/// Finds the environment variable a backend reads its listening port from, such as
/// `process.env.APP_PORT ?? 8080` or `env("HTTP_ADDR", ":8080")`.
struct ServerPortVariable: Equatable {
    var name: String
    /// True for "host:port" style variables, which take ":8080" rather than "8080".
    var isAddress: Bool
    var fallbackPort: Int?

    var strategy: PortStrategy { .environment(isAddress ? "\(name)=:{port}" : name) }

    func defaultPort(in directory: URL) -> Int? {
        for file in [".env.local", ".env.development", ".env"] {
            guard let raw = EnvReader.readValue(forKey: name, inFile: directory.appendingPathComponent(file)) else { continue }
            let port = raw.split(separator: ":").last.map(String.init) ?? raw
            if let value = EnvReader.parseValidPort(port) { return value }
        }
        return fallbackPort
    }

    /// Variables that are clearly the server's own port, never REDIS_PORT or SMTP_PORT.
    private static let prefixes = ["", "APP_", "HTTP_", "SERVER_", "API_", "WEB_", "LISTEN_"]

    static func inNodeSource(of directory: URL) -> ServerPortVariable? {
        let sources = configFiles(under: directory.appendingPathComponent("src"), extensions: ["ts", "js"]) {
            $0.lastPathComponent.hasPrefix("main.") || $0.pathComponents.contains("config") || $0.lastPathComponent.contains("config")
        }
        let names = prefixes.map { $0 + "PORT" }.joined(separator: "|")
        let read = #"\benv\.("# + names + #")\b"#
        // Prefer the place that also states the default.
        return firstMatch(in: sources, pattern: read + #"[^\n;]*?(?:\|\||\?\?)\s*['"]?(\d{2,5})\b"#)
            ?? firstMatch(in: sources, pattern: read)
    }

    /// `command` is the folder name under cmd/, which some projects use as a prefix (MYAPP_ADDR).
    static func inGoSource(of directory: URL, command: String?) -> ServerPortVariable? {
        let extra = command.map { [$0.uppercased().replacingOccurrences(of: "-", with: "_") + "_"] } ?? []
        let names = (prefixes + extra).flatMap { [$0 + "PORT", $0 + "ADDR"] }.joined(separator: "|")
        let sources = configFiles(under: directory, extensions: ["go"]) {
            !$0.lastPathComponent.hasSuffix("_test.go")
                && ($0.lastPathComponent == "main.go" || $0.pathComponents.contains("config") || $0.lastPathComponent.contains("config"))
        }
        // Prefer a match that carries its default over a bare os.Getenv.
        return firstMatch(in: sources, pattern: #""("# + names + #")"\s*,\s*"[^":\s]*:?(\d{2,5})""#)
            ?? firstMatch(in: sources, pattern: #"Getenv\("("# + names + #")"\)"#)
    }

    private static func firstMatch(in files: [URL], pattern: String) -> ServerPortVariable? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        for file in files {
            guard let text = try? String(contentsOf: file, encoding: .utf8),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let nameRange = Range(match.range(at: 1), in: text) else { continue }
            let name = String(text[nameRange])
            var port: Int?
            if match.numberOfRanges > 2, let range = Range(match.range(at: 2), in: text) {
                port = EnvReader.parseValidPort(String(text[range]))
            }
            return ServerPortVariable(name: name, isAddress: name.hasSuffix("ADDR"), fallbackPort: port)
        }
        return nil
    }

    private static func configFiles(under root: URL, extensions: Set<String>, where include: (URL) -> Bool) -> [URL] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var files: [URL] = []
        var visited = 0
        for case let url as URL in walker {
            visited += 1
            if visited > 3000 { break }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if walker.level >= 4 || ["node_modules", "vendor", "dist", "generated"].contains(url.lastPathComponent) { walker.skipDescendants() }
            } else if extensions.contains(url.pathExtension), include(url) {
                files.append(url)
            }
        }
        return files.sorted { $0.path < $1.path }
    }
}
