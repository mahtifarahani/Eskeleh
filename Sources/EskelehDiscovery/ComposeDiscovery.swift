import EskelehModels
import Foundation

/// Discovers and parses Docker Compose files without any third-party YAML library.
enum ComposeDiscovery {
    struct PublishedPort: Equatable {
        let service: String
        let hostPort: Int
        let containerPort: Int
    }

    struct ServicePorts {
        let name: String
        let image: String?
        let ports: [PublishedPort]
    }

    /// Returns true for `docker-compose*.y*ml` and `compose*.y*ml`,
    /// excluding `*.override.*` and test/ci-only compose files.
    static func isComposeFilename(_ filename: String) -> Bool {
        let lower = filename.lowercased()
        guard lower.hasSuffix(".yml") || lower.hasSuffix(".yaml") else { return false }
        let prefix: String
        if lower.hasPrefix("docker-compose") {
            prefix = "docker-compose"
        } else if lower.hasPrefix("compose") {
            prefix = "compose"
        } else {
            return false
        }

        // Next char after prefix must be `.`, `-`, `_` (so `compose.yml` or `docker-compose.dev.yml` matches,
        // while `composer.yml` does not).
        let remainder = lower.dropFirst(prefix.count)
        guard let firstChar = remainder.first, firstChar == "." || firstChar == "-" || firstChar == "_" else {
            return false
        }

        if lower.contains(".override.") {
            return false
        }

        // Strip extension and prefix to inspect variant tokens.
        let withoutExt = lower.hasSuffix(".yaml")
            ? String(lower.dropLast(5))
            : String(lower.dropLast(4))
        let variantPart = String(withoutExt.dropFirst(prefix.count))
        if !variantPart.isEmpty {
            let tokens = variantPart
                .split { $0 == "." || $0 == "-" || $0 == "_" }
                .map(String.init)
                .filter { !$0.isEmpty }
            let excludedTokens: Set<String> = ["test", "tests", "ci"]
            if !tokens.isEmpty && tokens.allSatisfy({ excludedTokens.contains($0) }) {
                return false
            }
            if tokens.contains("override") {
                return false
            }
        }

        return true
    }

    /// Builds a `RunTarget` for a compose file.
    static func makeTarget(composeURL: URL, directory: URL, namePrefix: String?) -> RunTarget {
        let filename = composeURL.lastPathComponent
        let dirPath = directory.path
        let displayName = namePrefix.map { "\($0) · \(filename)" } ?? filename
        let id = "\(dirPath)#\(filename)"
        let command = "docker compose -f \(filename) up -d"

        let parsed = parseComposeFile(at: composeURL, directory: directory)
        if let primary = selectPrimaryPort(from: parsed) {
            return RunTarget(
                id: id,
                name: displayName,
                kind: .compose(composeFile: composeURL.path),
                workingDirectory: dirPath,
                command: command,
                defaultPort: primary.hostPort,
                portStrategy: .composeOverride(service: primary.service, containerPort: primary.containerPort)
            )
        } else {
            return RunTarget(
                id: id,
                name: displayName,
                kind: .compose(composeFile: composeURL.path),
                workingDirectory: dirPath,
                command: command,
                defaultPort: nil,
                portStrategy: .unsupported(reason: "No published ports found in this Compose file.")
            )
        }
    }

    /// Parses services and their published ports from a Compose YAML file.
    static func parseComposeFile(at fileURL: URL, directory: URL) -> [ServicePorts] {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return []
        }

        let envFileURL = directory.appendingPathComponent(".env")
        return parseComposeContent(content, envFileURL: envFileURL)
    }

    private struct RawLongPort {
        var target: String?
        var published: String?
        var proto: String?
    }

    static func parseComposeContent(_ content: String, envFileURL: URL?) -> [ServicePorts] {
        let rawLines = content.components(separatedBy: .newlines)

        // First pass: extract raw service structures (service name, image, raw short/long port items).
        enum RawPortItem {
            case short(String)
            case long(RawLongPort)
        }
        struct RawService {
            let name: String
            var image: String?
            var items: [RawPortItem] = []
        }

        var services: [RawService] = []
        var inServices = false
        var serviceIndent: Int?
        var currentServiceIndex: Int?
        var inPorts = false
        var portsKeyIndent = 0
        var activeLongPortIndex: Int?
        var activeLongItemIndent: Int?

        func flushLongPortIfNeeded() {
            activeLongPortIndex = nil
            activeLongItemIndent = nil
        }

        for rawLine in rawLines {
            let cleaned = stripYAMLComment(rawLine)
            let trimmed = cleaned.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            let indent = leadingSpaces(cleaned)

            // Top-level key
            if indent == 0 {
                flushLongPortIfNeeded()
                inPorts = false
                currentServiceIndex = nil
                if let key = extractYAMLKey(trimmed), key == "services" {
                    inServices = true
                    serviceIndent = nil
                } else {
                    inServices = false
                }
                continue
            }

            guard inServices else { continue }

            // Determine service indentation from the first child under `services:`
            if serviceIndent == nil {
                serviceIndent = indent
            }
            guard let svcIndent = serviceIndent else { continue }

            if indent == svcIndent {
                flushLongPortIfNeeded()
                inPorts = false
                if let svcName = extractYAMLKey(trimmed) {
                    services.append(RawService(name: svcName))
                    currentServiceIndex = services.count - 1
                } else {
                    currentServiceIndex = nil
                }
                continue
            }

            guard let svcIdx = currentServiceIndex, indent > svcIndent else { continue }

            // Check if we exited `ports:` section
            if inPorts {
                if indent < portsKeyIndent {
                    flushLongPortIfNeeded()
                    inPorts = false
                } else if indent == portsKeyIndent && !trimmed.hasPrefix("-") {
                    flushLongPortIfNeeded()
                    inPorts = false
                }
            }

            if inPorts {
                if trimmed.hasPrefix("-") {
                    flushLongPortIfNeeded()
                    let afterDash = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                    if afterDash.isEmpty {
                        // Long-syntax map starts on following indented lines
                        services[svcIdx].items.append(.long(RawLongPort()))
                        activeLongPortIndex = services[svcIdx].items.count - 1
                        activeLongItemIndent = indent
                    } else if let (k, v) = splitKeyValue(afterDash), isLongPortKey(k) {
                        var lp = RawLongPort()
                        applyLongPortField(&lp, key: k, value: v)
                        services[svcIdx].items.append(.long(lp))
                        activeLongPortIndex = services[svcIdx].items.count - 1
                        activeLongItemIndent = indent
                    } else {
                        services[svcIdx].items.append(.short(afterDash))
                    }
                    continue
                } else if let lpIdx = activeLongPortIndex,
                          let itemIndent = activeLongItemIndent,
                          indent > itemIndent,
                          let (k, v) = splitKeyValue(trimmed) {
                    if case .long(var lp) = services[svcIdx].items[lpIdx] {
                        applyLongPortField(&lp, key: k, value: v)
                        services[svcIdx].items[lpIdx] = .long(lp)
                    }
                    continue
                }
            }

            // Inside a service, check direct service properties (`image:`, `ports:`)
            if let (key, value) = splitKeyValue(trimmed) {
                if key == "image" && !value.isEmpty {
                    services[svcIdx].image = unquoteYAML(value)
                } else if key == "ports" {
                    inPorts = true
                    portsKeyIndent = indent
                    flushLongPortIfNeeded()
                    // Handle inline flow array: `ports: ["8080:80", "8081:81"]`
                    if value.hasPrefix("[") && value.hasSuffix("]") {
                        let inner = String(value.dropFirst().dropLast())
                        for part in splitFlowArray(inner) {
                            let item = part.trimmingCharacters(in: .whitespaces)
                            if !item.isEmpty {
                                services[svcIdx].items.append(.short(item))
                            }
                        }
                        inPorts = false
                    }
                }
            }
        }

        // Collect variable names referenced in port expressions so we only read those keys from .env.
        var referencedVars: Set<String> = []
        for svc in services {
            for item in svc.items {
                switch item {
                case .short(let raw):
                    collectVarNames(in: raw, into: &referencedVars)
                case .long(let lp):
                    if let t = lp.target { collectVarNames(in: t, into: &referencedVars) }
                    if let p = lp.published { collectVarNames(in: p, into: &referencedVars) }
                }
            }
        }

        let envValues: [String: String]
        if let envFileURL, !referencedVars.isEmpty {
            envValues = EnvReader.readValues(forKeys: referencedVars, inFile: envFileURL)
        } else {
            envValues = [:]
        }

        // Second pass: resolve variables and parse ports.
        return services.map { svc in
            var parsedPorts: [PublishedPort] = []
            for item in svc.items {
                switch item {
                case .short(let raw):
                    let unquoted = unquoteYAML(raw)
                    let resolved = expandEnvVars(unquoted, env: envValues)
                    if let (host, container) = parseShortPortSpec(resolved) {
                        parsedPorts.append(PublishedPort(service: svc.name, hostPort: host, containerPort: container))
                    }
                case .long(let lp):
                    if let proto = lp.proto?.lowercased(), proto == "udp" {
                        continue
                    }
                    guard let rawTarget = lp.target, let rawPublished = lp.published else { continue }
                    let resolvedTarget = expandEnvVars(unquoteYAML(rawTarget), env: envValues)
                    let resolvedPublished = expandEnvVars(unquoteYAML(rawPublished), env: envValues)
                    // Ignore ranges (contain "-")
                    if resolvedTarget.contains("-") || resolvedPublished.contains("-") { continue }
                    if let container = EnvReader.parseValidPort(resolvedTarget),
                       let host = EnvReader.parseValidPort(resolvedPublished) {
                        parsedPorts.append(PublishedPort(service: svc.name, hostPort: host, containerPort: container))
                    }
                }
            }
            return ServicePorts(name: svc.name, image: svc.image, ports: parsedPorts)
        }
    }

    /// Selects the primary published port, preferring web-looking services over neutral ones over databases.
    static func selectPrimaryPort(from services: [ServicePorts]) -> PublishedPort? {
        let withPorts = services.filter { !$0.ports.isEmpty }
        guard !withPorts.isEmpty else { return nil }

        let ranked = withPorts.enumerated().min { lhs, rhs in
            let lTier = serviceTier(name: lhs.element.name, image: lhs.element.image)
            let rTier = serviceTier(name: rhs.element.name, image: rhs.element.image)
            if lTier != rTier { return lTier < rTier }
            return lhs.offset < rhs.offset
        }
        return ranked?.element.ports.first
    }

    private static func serviceTier(name: String, image: String?) -> Int {
        let lowerName = name.lowercased()
        let lowerImage = (image ?? "").lowercased()
        let nameTokens = Set(lowerName.split { !$0.isLetter && !$0.isNumber }.map(String.init))

        let dbKeywords: Set<String> = [
            "db", "database", "postgres", "postgresql", "pg", "pgvector",
            "mysql", "mariadb", "mongo", "mongodb", "redis", "valkey",
            "memcached", "elastic", "elasticsearch", "opensearch",
            "rabbit", "rabbitmq", "kafka", "minio", "mail", "mailpit",
            "mailhog", "smtp", "zookeeper", "clickhouse", "influx",
            "influxdb", "cassandra", "cockroach", "mssql"
        ]

        let webKeywords: Set<String> = [
            "web", "app", "frontend", "front", "nginx", "panel", "api",
            "server", "backend", "proxy", "gateway", "caddy", "traefik",
            "ui", "site", "client", "admin", "portal", "dashboard", "www", "http"
        ]

        // Check database/infra first on both name and image so e.g. `app-db` is classified as DB.
        if !nameTokens.isDisjoint(with: dbKeywords) ||
           dbKeywords.contains(where: { lowerImage.contains($0) && $0.count >= 3 }) {
            return 2
        }

        if !nameTokens.isDisjoint(with: webKeywords) ||
           webKeywords.contains(where: { lowerName.contains($0) && $0.count >= 3 }) {
            return 0
        }

        return 1
    }

    // MARK: - Port spec parsing

    /// Parses short Compose port syntax after variable expansion:
    /// - `"8088:80"` -> (8088, 80)
    /// - `"127.0.0.1:8088:80"` -> (8088, 80)
    /// - `"[::1]:8088:80"` -> (8088, 80)
    /// - `"8088:80/tcp"` -> (8088, 80)
    /// Ignores `/udp`, port ranges (`8000-8010:80`), and container-only specs (`"80"`).
    static func parseShortPortSpec(_ spec: String) -> (host: Int, container: Int)? {
        var s = spec.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }

        // Handle protocol suffix
        if let slashIdx = s.lastIndex(of: "/") {
            let proto = s[s.index(after: slashIdx)...].lowercased()
            if proto == "udp" { return nil }
            if proto == "tcp" {
                s = String(s[..<slashIdx])
            } else {
                return nil
            }
        }

        // Strip bracketed IPv6 host prefix like `[::1]:`
        if s.hasPrefix("["), let closeBracket = s.firstIndex(of: "]") {
            let afterBracket = s.index(after: closeBracket)
            if afterBracket < s.endIndex && s[afterBracket] == ":" {
                s = String(s[s.index(after: afterBracket)...])
            } else {
                return nil
            }
        }

        let parts = s.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let hostStr: String
        let containerStr: String
        switch parts.count {
        case 2:
            hostStr = parts[0]
            containerStr = parts[1]
        case 3:
            // hostIP:hostPort:containerPort
            hostStr = parts[1]
            containerStr = parts[2]
        default:
            return nil
        }

        // Ignore ranges or empty host port
        if hostStr.isEmpty || containerStr.isEmpty || hostStr.contains("-") || containerStr.contains("-") {
            return nil
        }

        guard let host = EnvReader.parseValidPort(hostStr),
              let container = EnvReader.parseValidPort(containerStr) else {
            return nil
        }
        return (host, container)
    }

    // MARK: - Variable Expansion

    private static func collectVarNames(in text: String, into set: inout Set<String>) {
        // Match `${VAR...}` and `$VAR`
        var idx = text.startIndex
        while idx < text.endIndex {
            if text[idx] == "$" {
                let next = text.index(after: idx)
                guard next < text.endIndex else { break }
                if text[next] == "{" {
                    let start = text.index(after: next)
                    var cur = start
                    while cur < text.endIndex && (text[cur].isLetter || text[cur].isNumber || text[cur] == "_") {
                        cur = text.index(after: cur)
                    }
                    if cur > start {
                        set.insert(String(text[start..<cur]))
                    }
                    idx = cur
                    continue
                } else if text[next].isLetter || text[next] == "_" {
                    var cur = next
                    while cur < text.endIndex && (text[cur].isLetter || text[cur].isNumber || text[cur] == "_") {
                        cur = text.index(after: cur)
                    }
                    set.insert(String(text[next..<cur]))
                    idx = cur
                    continue
                }
            }
            idx = text.index(after: idx)
        }
    }

    /// Expands `${VAR:-default}`, `${VAR-default}`, `${VAR:?msg}`, `${VAR}`, and `$VAR`.
    static func expandEnvVars(_ text: String, env: [String: String]) -> String {
        var output = ""
        var idx = text.startIndex
        while idx < text.endIndex {
            if text[idx] == "$" {
                let next = text.index(after: idx)
                if next < text.endIndex && text[next] == "{" {
                    if let closeBrace = text[next...].firstIndex(of: "}") {
                        let expr = String(text[text.index(after: next)..<closeBrace])
                        output += evaluateBraceExpression(expr, env: env)
                        idx = text.index(after: closeBrace)
                        continue
                    }
                } else if next < text.endIndex && (text[next].isLetter || text[next] == "_") {
                    var cur = next
                    while cur < text.endIndex && (text[cur].isLetter || text[cur].isNumber || text[cur] == "_") {
                        cur = text.index(after: cur)
                    }
                    let varName = String(text[next..<cur])
                    output += env[varName] ?? ""
                    idx = cur
                    continue
                }
            }
            output.append(text[idx])
            idx = text.index(after: idx)
        }
        return output
    }

    private static func evaluateBraceExpression(_ expr: String, env: [String: String]) -> String {
        if let range = expr.range(of: ":-") {
            let name = String(expr[..<range.lowerBound])
            let fallback = String(expr[range.upperBound...])
            if let val = env[name], !val.isEmpty { return val }
            return fallback
        }
        if let range = expr.range(of: "-") {
            let name = String(expr[..<range.lowerBound])
            let fallback = String(expr[range.upperBound...])
            if let val = env[name] { return val }
            return fallback
        }
        if let range = expr.range(of: ":?") {
            let name = String(expr[..<range.lowerBound])
            return env[name] ?? ""
        }
        if let range = expr.range(of: "?") {
            let name = String(expr[..<range.lowerBound])
            return env[name] ?? ""
        }
        return env[expr] ?? ""
    }

    // MARK: - YAML Line Helpers

    private static func leadingSpaces(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 2 }
            else { break }
        }
        return count
    }

    private static func stripYAMLComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var prevWasSpace = true
        for (offset, ch) in line.enumerated() {
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch == "#" && !inSingle && !inDouble && prevWasSpace {
                return String(line.prefix(offset))
            }
            prevWasSpace = ch.isWhitespace
        }
        return line
    }

    private static func extractYAMLKey(_ trimmedLine: String) -> String? {
        guard let colon = trimmedLine.firstIndex(of: ":") else { return nil }
        let after = trimmedLine.index(after: colon)
        if after < trimmedLine.endIndex && !trimmedLine[after].isWhitespace {
            return nil
        }
        let key = trimmedLine[..<colon].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !key.hasPrefix("-") else { return nil }
        return unquoteYAML(key)
    }

    private static func splitKeyValue(_ trimmedLine: String) -> (String, String)? {
        guard let colon = trimmedLine.firstIndex(of: ":") else { return nil }
        let after = trimmedLine.index(after: colon)
        if after < trimmedLine.endIndex && !trimmedLine[after].isWhitespace {
            return nil
        }
        let key = unquoteYAML(trimmedLine[..<colon].trimmingCharacters(in: .whitespaces))
        guard !key.isEmpty else { return nil }
        let value = after < trimmedLine.endIndex
            ? trimmedLine[after...].trimmingCharacters(in: .whitespaces)
            : ""
        return (key, value)
    }

    private static func unquoteYAML(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 2,
           (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")) ||
           (trimmed.hasPrefix("'") && trimmed.hasSuffix("'")) {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func isLongPortKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        return lower == "target" || lower == "published" || lower == "protocol" ||
               lower == "host_ip" || lower == "mode" || lower == "name" || lower == "app_protocol"
    }

    private static func applyLongPortField(_ lp: inout RawLongPort, key: String, value: String) {
        switch key.lowercased() {
        case "target": lp.target = value
        case "published": lp.published = value
        case "protocol": lp.proto = unquoteYAML(value)
        default: break
        }
    }

    private static func splitFlowArray(_ inner: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        for ch in inner {
            if ch == "'" && !inDouble {
                inSingle.toggle()
                current.append(ch)
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
                current.append(ch)
            } else if ch == "," && !inSingle && !inDouble {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
