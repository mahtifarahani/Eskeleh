import Foundation
import Darwin
import CryptoKit
import EskelehModels

// MARK: - Path Matching

enum PathMatcher {
    /// Resolves symlinks (best-effort) and strips trailing slashes (except root "/").
    static func normalize(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
        var standardized = url.standardizedFileURL.path
        while standardized.count > 1 && standardized.hasSuffix("/") {
            standardized.removeLast()
        }
        return standardized
    }

    /// Returns true if `path` equals `root` or is strictly inside `root` respecting path boundaries.
    /// e.g. `/a/web` matches `/a/web` and `/a/web/app`, but NOT `/a/website`.
    static func isPath(_ path: String, inside root: String) -> Bool {
        let normPath = normalize(path)
        let normRoot = normalize(root)
        guard !normPath.isEmpty, !normRoot.isEmpty else { return false }
        if normPath == normRoot { return true }
        if normRoot == "/" { return normPath.hasPrefix("/") }
        return normPath.hasPrefix(normRoot + "/")
    }

    /// Finds the project with the longest matching root path containing `path`.
    static func longestMatchingProject(for path: String, in projects: [Project]) -> Project? {
        let normPath = normalize(path)
        guard !normPath.isEmpty else { return nil }
        var best: (project: Project, length: Int)?
        for project in projects {
            let normProj = normalize(project.path)
            if normPath == normProj || (normProj == "/" ? normPath.hasPrefix("/") : normPath.hasPrefix(normProj + "/")) {
                let len = normProj.count
                if best == nil || len > best!.length {
                    best = (project, len)
                }
            }
        }
        return best?.project
    }
}

// MARK: - Secret Redaction & ANSI Stripping

enum Redactor {
    private static let sensitiveKeyFragments: [String] = [
        "token", "secret", "password", "passwd", "pwd",
        "apikey", "api_key", "api-key", "key", "auth", "credential", "bearer"
    ]

    /// Keys that contain "key" or "auth" etc. as a substring but are NOT secrets (e.g., `--keyfile` still redact, `--keyboard` don't).
    private static let nonSecretExactFlags: Set<String> = [
        "hotkey", "shortcut", "keyboard", "keybindings", "monkey"
    ]

    private static func isSensitiveKey(_ rawKey: String) -> Bool {
        let trimmed = rawKey.trimmingCharacters(in: CharacterSet(charactersIn: "-")).lowercased()
        guard !trimmed.isEmpty else { return false }
        if nonSecretExactFlags.contains(trimmed) { return false }
        for fragment in sensitiveKeyFragments {
            if trimmed.contains(fragment) {
                return true
            }
        }
        return false
    }

    /// Redacts credentials embedded in URLs like `https://user:pass@host` or `postgres://user:secret@host/db`.
    private static func redactURLCredentials(in value: String) -> String {
        guard let schemeRange = value.range(of: "://"),
              let atRange = value.range(of: "@", range: schemeRange.upperBound..<value.endIndex) else {
            return value
        }
        let authorityUserInfo = value[schemeRange.upperBound..<atRange.lowerBound]
        if authorityUserInfo.contains("/") {
            return value
        }
        if let colonIndex = authorityUserInfo.firstIndex(of: ":") {
            let user = authorityUserInfo[authorityUserInfo.startIndex..<colonIndex]
            return String(value[..<schemeRange.upperBound]) + String(user) + ":[REDACTED]" + String(value[atRange.lowerBound...])
        }
        return value
    }

    /// Redacts secret values from an argv array and joins into a displayable command string.
    static func redactArguments(_ args: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(args.count)
        var redactNext = false

        for arg in args {
            if redactNext {
                result.append("[REDACTED]")
                redactNext = false
                continue
            }

            // Check KEY=VALUE or --flag=value
            if let eqIdx = arg.firstIndex(of: "=") {
                let key = String(arg[..<eqIdx])
                if isSensitiveKey(key) {
                    result.append("\(key)=[REDACTED]")
                    continue
                }
                let val = String(arg[arg.index(after: eqIdx)...])
                let redactedVal = redactURLCredentials(in: val)
                if redactedVal != val {
                    result.append("\(key)=\(redactedVal)")
                    continue
                }
            }

            // Check --flag value or -flag value
            if arg.hasPrefix("-") && !arg.contains("=") && isSensitiveKey(arg) {
                result.append(arg)
                redactNext = true
                continue
            }

            result.append(redactURLCredentials(in: arg))
        }
        return result
    }

    static func redactCommandLine(_ args: [String]) -> String {
        redactArguments(args).joined(separator: " ")
    }

    /// Strips ANSI escape sequences (CSI, OSC, and simple 2-byte ESC codes) from log output.
    static func stripANSI(_ text: String) -> String {
        guard text.contains("\u{1B}") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if ch == "\u{1B}" {
                let next = text.index(after: i)
                guard next < text.endIndex else { break }
                let code = text[next]
                if code == "[" {
                    // CSI sequence: ESC [ ... final byte in 0x40...0x7E
                    var j = text.index(after: next)
                    while j < text.endIndex {
                        if let ascii = text[j].asciiValue, ascii >= 0x40 && ascii <= 0x7E {
                            j = text.index(after: j)
                            break
                        }
                        j = text.index(after: j)
                    }
                    i = j
                    continue
                } else if code == "]" {
                    // OSC sequence: ESC ] ... BEL or ST (ESC \)
                    var j = text.index(after: next)
                    while j < text.endIndex {
                        if text[j] == "\u{07}" {
                            j = text.index(after: j)
                            break
                        }
                        if text[j] == "\u{1B}" {
                            let afterEsc = text.index(after: j)
                            if afterEsc < text.endIndex && text[afterEsc] == "\\" {
                                j = text.index(after: afterEsc)
                                break
                            }
                        }
                        j = text.index(after: j)
                    }
                    i = j
                    continue
                } else {
                    // 2-byte escape sequence
                    i = text.index(after: next)
                    continue
                }
            }
            out.append(ch)
            i = text.index(after: i)
        }
        return out
    }
}

// MARK: - Port Validation & Local Strategy

enum PortValidator {
    static func validate(_ port: Int) throws {
        guard (1...65535).contains(port) else {
            throw RunError.commandFailed("Invalid port \(port): must be between 1 and 65535.")
        }
    }

    static func applyLocalPortStrategy(
        command: String,
        strategy: PortStrategy,
        port: Int?,
        baseEnv: [String: String]
    ) throws -> (command: String, env: [String: String]) {
        guard let port else {
            return (command, baseEnv)
        }
        try validate(port)
        var env = baseEnv
        switch strategy {
        case let .environment(spec):
            if let eqIdx = spec.firstIndex(of: "=") {
                let varName = String(spec[..<eqIdx])
                let template = String(spec[spec.index(after: eqIdx)...])
                env[varName] = template.replacingOccurrences(of: "{port}", with: String(port))
            } else {
                env[spec] = String(port)
            }
            return (command, env)
        case let .appendArgument(template):
            let suffix = template.replacingOccurrences(of: "{port}", with: String(port))
            return (command + suffix, env)
        case .composeOverride:
            throw RunError.portNotChangeable(reason: "Compose port override cannot be used with a local target.")
        case let .unsupported(reason):
            throw RunError.portNotChangeable(reason: reason)
        }
    }
}

// MARK: - Log Reader

enum LogReader {
    /// Reads at most the last `maxBytes` of `url`, strips ANSI if requested, and returns the last `lines` lines.
    static func readTail(from url: URL, lines: Int, maxBytes: Int = 262_144, stripANSI: Bool = false) -> String? {
        guard lines > 0 else { return "" }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
        } catch {
            return nil
        }

        if fileSize == 0 { return "" }

        let readOffset = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
        do {
            try handle.seek(toOffset: readOffset)
            guard let data = try handle.readToEnd() else { return "" }
            var text = String(decoding: data, as: UTF8.self)
            if stripANSI {
                text = Redactor.stripANSI(text)
            }
            return tailLines(of: text, count: lines)
        } catch {
            return nil
        }
    }

    static func tailLines(of text: String, count: Int) -> String {
        guard count > 0 else { return "" }
        var allLines = text.components(separatedBy: .newlines)
        while allLines.last?.isEmpty == true {
            allLines.removeLast()
        }
        if allLines.count <= count {
            return allLines.joined(separator: "\n")
        }
        return allLines.suffix(count).joined(separator: "\n")
    }
}

// MARK: - Home Directory & Executable Locator

enum SystemPaths {
    /// Returns both the real passwd home directory and current `HOME` (deduplicated), real home first.
    static func candidateHomeDirectories() -> [String] {
        var homes: [String] = []
        if let pw = getpwuid(getuid()), let dirPtr = pw.pointee.pw_dir {
            let realHome = String(cString: dirPtr)
            if !realHome.isEmpty {
                homes.append(realHome)
            }
        }
        let envHome = NSHomeDirectory()
        if !envHome.isEmpty && !homes.contains(envHome) {
            homes.append(envHome)
        }
        return homes
    }

    static func defaultSupportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Eskeleh", isDirectory: true)
    }

    static func stableHash(_ string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func findExecutable(named name: String, env: [String: String]) -> String? {
        var searchDirs: [String] = []
        if let pathVal = env["PATH"] {
            searchDirs.append(contentsOf: pathVal.split(separator: ":").map(String.init))
        }
        let extraDirs = [
            "/usr/local/bin",
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/bin",
            "/bin"
        ] + candidateHomeDirectories().map { "\($0)/.orbstack/bin" }
        for dir in extraDirs where !searchDirs.contains(dir) {
            searchDirs.append(dir)
        }
        let fm = FileManager.default
        for dir in searchDirs {
            let full = (dir as NSString).appendingPathComponent(name)
            if fm.isExecutableFile(atPath: full) {
                return full
            }
        }
        return nil
    }
}
