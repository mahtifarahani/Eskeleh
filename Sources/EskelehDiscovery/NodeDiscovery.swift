import EskelehModels
import Foundation

/// Package manager used to invoke `package.json` scripts.
enum PackageManager: String {
    case pnpm
    case yarn
    case bun
    case npm

    func runCommand(script: String) -> String {
        "\(rawValue) run \(script)"
    }

    /// Argument template appended to `runCommand` to override the port for tools
    /// that accept `--port <port>` directly.
    /// npm requires ` -- ` to forward arguments to the script, whereas pnpm, yarn, and bun
    /// forward arguments directly (and pnpm passes a literal `--` through).
    var portFlagTemplate: String {
        switch self {
        case .npm: " -- --port {port}"
        case .pnpm, .yarn, .bun: " --port {port}"
        }
    }
}

/// Parsed metadata from a single `package.json`.
struct NodePackageInfo {
    let directory: URL
    let relativePath: String
    let depth: Int
    let name: String?
    let packageManagerField: PackageManager?
    let scripts: [String: String]
    let allDependencies: Set<String>
}

enum NodeDiscovery {
    // MARK: - Parsing package.json

    static func parsePackageJSON(at fileURL: URL, directory: URL, projectRoot: URL, depth: Int) -> NodePackageInfo? {
        guard let data = try? Data(contentsOf: fileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let name = json["name"] as? String
        let pmField = parsePackageManagerField(json["packageManager"] as? String)

        var scripts: [String: String] = [:]
        if let rawScripts = json["scripts"] as? [String: Any] {
            for (k, v) in rawScripts {
                if let str = v as? String {
                    scripts[k] = str
                }
            }
        }

        var deps: Set<String> = []
        for key in ["dependencies", "devDependencies", "peerDependencies"] {
            if let dict = json[key] as? [String: Any] {
                for depName in dict.keys {
                    deps.insert(depName)
                }
            }
        }

        let relPath: String
        if directory.path == projectRoot.path {
            relPath = ""
        } else if directory.path.hasPrefix(projectRoot.path + "/") {
            relPath = String(directory.path.dropFirst(projectRoot.path.count + 1))
        } else {
            relPath = directory.lastPathComponent
        }

        return NodePackageInfo(
            directory: directory,
            relativePath: relPath,
            depth: depth,
            name: name,
            packageManagerField: pmField,
            scripts: scripts,
            allDependencies: deps
        )
    }

    static func parsePackageManagerField(_ raw: String?) -> PackageManager? {
        guard let raw else { return nil }
        let lower = raw.lowercased().trimmingCharacters(in: .whitespaces)
        let tool = lower.split(separator: "@", maxSplits: 1).first.map(String.init) ?? lower
        switch tool {
        case "pnpm": return .pnpm
        case "yarn": return .yarn
        case "bun": return .bun
        case "npm": return .npm
        default: return nil
        }
    }

    /// Resolves package manager: `packageManager` field, then nearest lockfile walking up to `projectRoot`,
    /// then root's `packageManager` field, defaulting to `.npm`.
    static func detectPackageManager(
        for package: NodePackageInfo,
        projectRoot: URL,
        rootPackageManager: PackageManager?
    ) -> PackageManager {
        if let explicit = package.packageManagerField {
            return explicit
        }

        let fm = FileManager.default
        var current = package.directory
        let rootPath = projectRoot.path

        while true {
            if fm.fileExists(atPath: current.appendingPathComponent("pnpm-lock.yaml").path) {
                return .pnpm
            }
            if fm.fileExists(atPath: current.appendingPathComponent("yarn.lock").path) {
                return .yarn
            }
            if fm.fileExists(atPath: current.appendingPathComponent("bun.lock").path) ||
               fm.fileExists(atPath: current.appendingPathComponent("bun.lockb").path) {
                return .bun
            }
            if fm.fileExists(atPath: current.appendingPathComponent("package-lock.json").path) {
                return .npm
            }

            if current.path == rootPath || current.path == "/" {
                break
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }

        return rootPackageManager ?? .npm
    }

    // MARK: - Script Filtering

    private static let excludedScriptTokens: Set<String> = [
        "build", "release", "migrate", "migration", "lint", "test", "tests",
        "spec", "e2e", "codegen", "gen", "generate", "typecheck", "check",
        "format", "fmt", "clean", "install", "prepare", "publish", "deploy",
        "docker", "seed", "prisma", "db", "studio", "analyze", "coverage",
        "cov", "debug", "prod", "production", "preview", "ci", "knip", "husky",
        "storybook-build", "build-storybook"
    ]

    static func selectDevScripts(from scripts: [String: String]) -> [(name: String, body: String)] {
        let hasPrimaryDev = scripts["dev"] != nil || scripts["start:dev"] != nil

        var selected: [(name: String, body: String)] = []
        for (name, body) in scripts {
            guard isDevServerScript(name: name, body: body, hasPrimaryDev: hasPrimaryDev) else {
                continue
            }
            selected.append((name, body))
        }

        // Deterministic order within a single package.json
        selected.sort { lhs, rhs in
            let lRank = scriptRank(lhs.name)
            let rRank = scriptRank(rhs.name)
            if lRank != rRank { return lRank < rRank }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return selected
    }

    static func scriptRank(_ name: String) -> Int {
        switch name.lowercased() {
        case "dev": return 0
        case "start:dev": return 1
        case "develop": return 2
        case "serve": return 3
        case "start": return 4
        default: return 5
        }
    }

    static func isDevServerScript(name: String, body: String, hasPrimaryDev: Bool) -> Bool {
        let lower = name.lowercased()
        let trimmedBody = body.trimmingCharacters(in: .whitespaces)
        guard !trimmedBody.isEmpty else { return false }

        // Reject npm lifecycle hooks (`pre*` / `post*`, e.g. `predev`, `prestart:dev`, `poststart`)
        if lower.hasPrefix("pre") || lower.hasPrefix("post") {
            let afterPre = lower.hasPrefix("pre") ? String(lower.dropFirst(3)) : String(lower.dropFirst(4))
            if afterPre == "dev" || afterPre == "start" || afterPre.hasPrefix("dev:") || afterPre.hasPrefix("start:") ||
               afterPre == "serve" || afterPre.hasPrefix("serve:") || afterPre == "develop" {
                return false
            }
        }

        // Drop start / start:prod / start:debug when package already has `dev` or `start:dev`
        if hasPrimaryDev {
            if lower == "start" || lower == "start:prod" || lower == "start:debug" {
                return false
            }
        }

        // Reject look-alikes by token in name
        let tokens = lower.split { $0 == ":" || $0 == "-" || $0 == "_" || $0 == "." }.map(String.init)
        for token in tokens {
            if excludedScriptTokens.contains(token) {
                return false
            }
        }

        // Reject if body is clearly a non-server command
        let lowerBody = trimmedBody.lowercased()
        if lowerBody.contains("build-storybook") ||
           lowerBody.contains("storybook build") ||
           lowerBody.contains("prisma migrate") ||
           lowerBody.contains("semantic-release") {
            return false
        }

        // Match exact dev server script names
        if lower == "dev" || lower == "start:dev" || lower == "develop" || lower == "serve" {
            return true
        }
        if lower == "start" {
            return !hasPrimaryDev
        }

        // Match `dev:panel`, `panel:dev`, `dev-web`, `web-dev`, `serve:*`, `*:serve`
        if lower.hasPrefix("dev:") || lower.hasSuffix(":dev") ||
           lower.hasPrefix("dev-") || lower.hasSuffix("-dev") ||
           lower.hasPrefix("serve:") || lower.hasSuffix(":serve") {
            return true
        }

        return false
    }

    // MARK: - Target Construction

    struct TargetBuildResult {
        let target: RunTarget
        let scriptName: String
        let depth: Int
        let relativePath: String
    }

    static func buildTargets(
        for package: NodePackageInfo,
        projectRoot: URL,
        rootPackageManager: PackageManager?,
        workspaceByName: [String: NodePackageInfo],
        workspaceByRelPath: [String: NodePackageInfo],
        namePrefix: String?
    ) -> [TargetBuildResult] {
        let pm = detectPackageManager(
            for: package,
            projectRoot: projectRoot,
            rootPackageManager: rootPackageManager
        )
        let devScripts = selectDevScripts(from: package.scripts)
        guard !devScripts.isEmpty else { return [] }

        return devScripts.map { (scriptName, scriptBody) in
            let analysis = analyzeScript(
                body: scriptBody,
                package: package,
                pm: pm,
                workspaceByName: workspaceByName,
                workspaceByRelPath: workspaceByRelPath,
                allowIndirection: true
            )

            let displayName = namePrefix.map { "\($0) · \(scriptName)" } ?? scriptName
            let target = RunTarget(
                id: "\(package.directory.path)#\(scriptName)",
                name: displayName,
                kind: .local,
                workingDirectory: package.directory.path,
                command: pm.runCommand(script: scriptName),
                defaultPort: analysis.defaultPort,
                portStrategy: analysis.portStrategy,
                script: scriptBody
            )
            return TargetBuildResult(
                target: target,
                scriptName: scriptName,
                depth: package.depth,
                relativePath: package.relativePath
            )
        }
    }

    // MARK: - Script Analysis (Port & Strategy)

    struct ScriptAnalysis {
        let defaultPort: Int?
        let portStrategy: PortStrategy
    }

    static func analyzeScript(
        body: String,
        package: NodePackageInfo,
        pm: PackageManager,
        workspaceByName: [String: NodePackageInfo],
        workspaceByRelPath: [String: NodePackageInfo],
        allowIndirection: Bool
    ) -> ScriptAnalysis {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)

        // Split on `&&` outside quotes; inspect the last segment in the chain.
        let segments = splitShellChain(trimmed)
        let lastSegment = segments.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? trimmed

        let scriptPort = extractPortFromScript(lastSegment) ?? extractPortFromScript(trimmed)
        let tokens = tokenizeShellCommand(lastSegment)
        let (envVarsInCmd, cmdTokens) = stripLeadingEnvAssignments(tokens)
        let envPort = envVarsInCmd["PORT"].flatMap(EnvReader.parseValidPort)
        let explicitPort = scriptPort ?? envPort

        guard let first = cmdTokens.first else {
            return ScriptAnalysis(
                defaultPort: explicitPort ?? EnvReader.readPort(in: package.directory),
                portStrategy: .unsupported(reason: "Could not determine how to pass a port to this script.")
            )
        }

        let lowerFirst = first.lowercased()

        // 1. Multi-process wrappers
        if lowerFirst == "concurrently" || lowerFirst == "npm-run-all" || lowerFirst == "run-p" ||
           lowerFirst == "parallelshell" || lowerFirst == "mprocs" || lowerFirst == "foreman" ||
           lowerFirst == "overmind" || lowerFirst == "honcho" {
            return ScriptAnalysis(
                defaultPort: explicitPort,
                portStrategy: .unsupported(reason: "This script starts several processes at once. Start one of them instead.")
            )
        }

        if lowerFirst == "turbo" || lowerFirst == "lerna" ||
           (lowerFirst == "nx" && cmdTokens.dropFirst().first?.lowercased() == "run-many") {
            return ScriptAnalysis(
                defaultPort: explicitPort,
                portStrategy: .unsupported(reason: "This script starts several apps at once. Start one of them instead.")
            )
        }

        // 2. Unwrap runner prefixes like `npx`, `bunx`, `cross-env`, `dotenv`
        let effectiveTokens = unwrapRunnerPrefixes(cmdTokens)
        guard let tool = effectiveTokens.first?.lowercased() else {
            return ScriptAnalysis(
                defaultPort: explicitPort ?? EnvReader.readPort(in: package.directory),
                portStrategy: .unsupported(reason: "Could not determine how to pass a port to this script.")
            )
        }

        // 3. Indirection: `pnpm --filter <pkg> <script>` or calling another script in the same package
        if allowIndirection && (tool == "pnpm" || tool == "yarn" || tool == "bun" || tool == "npm") {
            if let resolved = resolveOneLevel(
                tool: tool,
                args: Array(effectiveTokens.dropFirst()),
                outerPM: pm,
                explicitPort: explicitPort,
                package: package,
                workspaceByName: workspaceByName,
                workspaceByRelPath: workspaceByRelPath
            ) {
                return resolved
            }
        }

        // 4. Direct framework CLIs
        if tool == "next" {
            let sub = effectiveTokens.dropFirst().first?.lowercased()
            if sub == nil || sub == "dev" || sub == "start" {
                let port = explicitPort ?? EnvReader.readPort(in: package.directory) ?? 3000
                return ScriptAnalysis(
                    defaultPort: port,
                    portStrategy: .appendArgument(pm.portFlagTemplate)
                )
            }
        }

        if tool == "vite" {
            let sub = effectiveTokens.dropFirst().first?.lowercased()
            if sub == nil || sub == "dev" || sub == "serve" || sub?.hasPrefix("-") == true {
                let port = explicitPort
                    ?? parseViteConfigPort(in: package.directory)
                    ?? EnvReader.readPort(in: package.directory)
                    ?? 5173
                return ScriptAnalysis(
                    defaultPort: port,
                    portStrategy: .appendArgument(pm.portFlagTemplate)
                )
            }
        }

        if tool == "react-router" {
            let sub = effectiveTokens.dropFirst().first?.lowercased()
            if sub == "dev" {
                let port = explicitPort
                    ?? parseViteConfigPort(in: package.directory)
                    ?? EnvReader.readPort(in: package.directory)
                    ?? 5173
                return ScriptAnalysis(
                    defaultPort: port,
                    portStrategy: .appendArgument(pm.portFlagTemplate)
                )
            }
        }

        if tool == "expo" {
            let sub = effectiveTokens.dropFirst().first?.lowercased()
            if sub == nil || sub == "start" || sub?.hasPrefix("-") == true {
                let port = explicitPort ?? EnvReader.readPort(in: package.directory) ?? 8081
                return ScriptAnalysis(
                    defaultPort: port,
                    portStrategy: .appendArgument(pm.portFlagTemplate)
                )
            }
        }

        // 5. NestJS
        if tool == "nest" || package.allDependencies.contains("@nestjs/core") && isNodeRunner(tool) {
            let nestInfo = inspectNestSource(in: package.directory)
            let variable = nestInfo.readsPortEnv ? nil : ServerPortVariable.inNodeSource(of: package.directory)
            if let variable {
                return ScriptAnalysis(
                    defaultPort: explicitPort ?? variable.defaultPort(in: package.directory) ?? nestInfo.literalPort,
                    portStrategy: variable.strategy
                )
            }
            let port = explicitPort
                ?? EnvReader.readPort(in: package.directory)
                ?? nestInfo.literalPort
                ?? 3000
            let strategy: PortStrategy = nestInfo.readsPortEnv
                ? .environment("PORT")
                : .unsupported(reason: "This app doesn't read its port from an environment variable.")
            return ScriptAnalysis(defaultPort: port, portStrategy: strategy)
        }

        if tool == "storybook" || tool == "start-storybook" {
            return ScriptAnalysis(defaultPort: explicitPort ?? 6006, portStrategy: .appendArgument(pm.portFlagTemplate))
        }

        // 6. Plain Node / Bun / tsx / ts-node / nodemon
        if isNodeRunner(tool) {
            let entryFile = findNodeEntryFile(tokens: effectiveTokens, in: package.directory)
            let nodeInfo = entryFile.map(inspectNodeEntryFile) ?? (readsPortEnv: false, literalPort: nil)
            let port = explicitPort
                ?? EnvReader.readPort(in: package.directory)
                ?? nodeInfo.literalPort
            let strategy: PortStrategy = nodeInfo.readsPortEnv
                ? .environment("PORT")
                : .unsupported(reason: "Could not confirm this server reads the PORT environment variable.")
            return ScriptAnalysis(defaultPort: port, portStrategy: strategy)
        }

        // Fallback
        return ScriptAnalysis(
            defaultPort: explicitPort ?? EnvReader.readPort(in: package.directory),
            portStrategy: .unsupported(reason: "Port override is not supported for this script.")
        )
    }

    private static func isNodeRunner(_ tool: String) -> Bool {
        tool == "node" || tool == "tsx" || tool == "ts-node" || tool == "ts-node-dev" ||
        tool == "nodemon" || tool == "bun" || tool == "deno"
    }

    private static func resolveOneLevel(
        tool: String,
        args: [String],
        outerPM: PackageManager,
        explicitPort: Int?,
        package: NodePackageInfo,
        workspaceByName: [String: NodePackageInfo],
        workspaceByRelPath: [String: NodePackageInfo]
    ) -> ScriptAnalysis? {
        guard !args.isEmpty else { return nil }

        // Check for recursive / multi-workspace runs
        if args.contains("-r") || args.contains("--recursive") || args.first == "workspaces" {
            return ScriptAnalysis(
                defaultPort: explicitPort,
                portStrategy: .unsupported(reason: "This script starts several apps at once. Start one of them instead.")
            )
        }

        // Check for `pnpm --filter <target> [run] <script>`
        if tool == "pnpm" {
            var filters: [String] = []
            var remaining: [String] = []
            var i = 0
            while i < args.count {
                let arg = args[i]
                if arg == "--filter" || arg == "-F" {
                    if i + 1 < args.count {
                        filters.append(args[i + 1])
                        i += 2
                        continue
                    }
                } else if arg.hasPrefix("--filter=") {
                    filters.append(String(arg.dropFirst("--filter=".count)))
                    i += 1
                    continue
                } else if arg.hasPrefix("-F=") {
                    filters.append(String(arg.dropFirst("-F=".count)))
                    i += 1
                    continue
                }
                remaining.append(arg)
                i += 1
            }

            if !filters.isEmpty {
                if filters.count > 1 || filters[0].contains("*") || filters[0].contains("...") || filters[0].hasPrefix("!") {
                    return ScriptAnalysis(
                        defaultPort: explicitPort,
                        portStrategy: .unsupported(reason: "This script starts several apps at once. Start one of them instead.")
                    )
                }

                let selector = filters[0]
                let cleanRemaining = remaining.first == "run" ? Array(remaining.dropFirst()) : remaining
                guard let targetScriptName = cleanRemaining.first else { return nil }

                let normalizedSelector = selector.hasPrefix("./") ? String(selector.dropFirst(2)) : selector
                let targetPkg = workspaceByName[selector]
                    ?? workspaceByRelPath[normalizedSelector]

                guard let targetPkg, let targetScriptBody = targetPkg.scripts[targetScriptName] else {
                    return ScriptAnalysis(
                        defaultPort: explicitPort,
                        portStrategy: .unsupported(reason: "Could not resolve the workspace package for this script.")
                    )
                }

                let inner = analyzeScript(
                    body: targetScriptBody,
                    package: targetPkg,
                    pm: outerPM,
                    workspaceByName: workspaceByName,
                    workspaceByRelPath: workspaceByRelPath,
                    allowIndirection: false
                )

                let finalPort = explicitPort ?? inner.defaultPort
                switch inner.portStrategy {
                case .environment(let key):
                    return ScriptAnalysis(defaultPort: finalPort, portStrategy: .environment(key))
                case .appendArgument:
                    // `pnpm run <script> --port <p>` -> `pnpm --filter <pkg> <subScript> --port <p>` forwards args directly
                    if outerPM == .pnpm {
                        return ScriptAnalysis(
                            defaultPort: finalPort,
                            portStrategy: .appendArgument(outerPM.portFlagTemplate)
                        )
                    } else {
                        return ScriptAnalysis(
                            defaultPort: finalPort,
                            portStrategy: .unsupported(reason: "This script wraps a filtered pnpm command and cannot safely forward a port flag.")
                        )
                    }
                case .composeOverride, .unsupported:
                    return ScriptAnalysis(defaultPort: finalPort, portStrategy: inner.portStrategy)
                }
            }
        }

        // Same-package script indirection: e.g. `pnpm vite:dev`, `pnpm run vite:dev`, `yarn dev:web`, `npm run serve`
        let innerScriptName: String?
        if args.first == "run" {
            innerScriptName = args.dropFirst().first
        } else if tool != "npm" {
            // pnpm/yarn/bun allow `pnpm <script>` without `run`
            innerScriptName = args.first
        } else {
            innerScriptName = nil
        }

        guard let targetName = innerScriptName,
              let innerBody = package.scripts[targetName] else {
            return nil
        }

        let inner = analyzeScript(
            body: innerBody,
            package: package,
            pm: outerPM,
            workspaceByName: workspaceByName,
            workspaceByRelPath: workspaceByRelPath,
            allowIndirection: false
        )
        let finalPort = explicitPort ?? inner.defaultPort

        switch inner.portStrategy {
        case .environment(let key):
            return ScriptAnalysis(defaultPort: finalPort, portStrategy: .environment(key))
        case .appendArgument:
            // Safe when neither outer nor inner is `npm` (npm strips `--` on the first hop).
            if outerPM != .npm && tool != "npm" {
                return ScriptAnalysis(
                    defaultPort: finalPort,
                    portStrategy: .appendArgument(outerPM.portFlagTemplate)
                )
            }
            return ScriptAnalysis(
                defaultPort: finalPort,
                portStrategy: .unsupported(reason: "This script delegates to another npm script and cannot safely forward a port flag.")
            )
        case .composeOverride, .unsupported:
            return ScriptAnalysis(defaultPort: finalPort, portStrategy: inner.portStrategy)
        }
    }

    // MARK: - Port Parsing Helpers

    static func extractPortFromScript(_ script: String) -> Int? {
        let tokens = tokenizeShellCommand(script)
        for (idx, token) in tokens.enumerated() {
            if token == "-p" || token == "--port" {
                if idx + 1 < tokens.count, let port = EnvReader.parseValidPort(tokens[idx + 1]) {
                    return port
                }
            } else if token.hasPrefix("--port=") {
                if let port = EnvReader.parseValidPort(String(token.dropFirst("--port=".count))) {
                    return port
                }
            } else if token.hasPrefix("-p=") {
                if let port = EnvReader.parseValidPort(String(token.dropFirst("-p=".count))) {
                    return port
                }
            } else if token.hasPrefix("PORT=") {
                if let port = EnvReader.parseValidPort(String(token.dropFirst("PORT=".count))) {
                    return port
                }
            }
        }
        return nil
    }

    /// Parses `server: { ... port: <number> ... }` from `vite.config.*`.
    static func parseViteConfigPort(in directory: URL) -> Int? {
        let names = ["vite.config.ts", "vite.config.mts", "vite.config.js", "vite.config.mjs", "vite.config.cjs"]
        for name in names {
            let url = directory.appendingPathComponent(name)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            if let port = extractViteServerPort(from: text) {
                return port
            }
        }
        return nil
    }

    static func extractViteServerPort(from source: String) -> Int? {
        let stripped = stripJSComments(source)
        // Find `server` followed by `:` and `{`
        guard let regex = try? NSRegularExpression(pattern: #"\bserver\s*:\s*\{"#) else { return nil }
        let nsRange = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
        let matches = regex.matches(in: stripped, range: nsRange)

        for match in matches {
            guard let matchRange = Range(match.range, in: stripped) else { continue }
            // Brace-balance from the `{` at the end of matchRange
            var depth = 1
            var cursor = matchRange.upperBound
            let blockStart = cursor
            while cursor < stripped.endIndex && depth > 0 {
                let ch = stripped[cursor]
                if ch == "{" { depth += 1 }
                else if ch == "}" { depth -= 1 }
                if depth > 0 {
                    cursor = stripped.index(after: cursor)
                }
            }
            let block = String(stripped[blockStart..<cursor])
            // Search only at depth 0 inside `server: { ... }` so we skip nested `proxy: { ... }`
            let topLevelBlock = extractTopLevelBraceText(block)
            if let portRegex = try? NSRegularExpression(pattern: #"\bport\s*:\s*(\d{2,5})\b"#),
               let portMatch = portRegex.firstMatch(in: topLevelBlock, range: NSRange(topLevelBlock.startIndex..<topLevelBlock.endIndex, in: topLevelBlock)),
               let numRange = Range(portMatch.range(at: 1), in: topLevelBlock),
               let port = EnvReader.parseValidPort(String(topLevelBlock[numRange])) {
                return port
            }
        }
        return nil
    }

    private static func extractTopLevelBraceText(_ text: String) -> String {
        var out = ""
        var depth = 0
        for ch in text {
            if ch == "{" { depth += 1 }
            else if ch == "}" { depth = max(0, depth - 1) }
            else if depth == 0 { out.append(ch) }
        }
        return out
    }

    // MARK: - Nest & Plain Node Source Inspection

    static func inspectNestSource(in directory: URL) -> (readsPortEnv: Bool, literalPort: Int?) {
        let mainCandidates = [
            directory.appendingPathComponent("src/main.ts"),
            directory.appendingPathComponent("src/main.js"),
            directory.appendingPathComponent("main.ts"),
            directory.appendingPathComponent("main.js")
        ]

        var readsPort = false
        var literalPort: Int?

        for url in mainCandidates {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let clean = stripJSComments(text)
            if sourceReadsPortEnv(clean) || sourceReadsConfigServicePort(clean) {
                readsPort = true
            }
            if literalPort == nil {
                literalPort = extractListenOrFallbackPort(from: clean)
            }
            break
        }

        // Also check common config files if main.ts didn't directly reference PORT
        if !readsPort {
            let configCandidates = [
                "src/config/configuration.ts",
                "src/config/app.config.ts",
                "src/config/config.ts",
                "src/config.ts",
                "src/common/config/config.loader.ts",
                "src/common/config/configuration.ts"
            ]
            for rel in configCandidates {
                let url = directory.appendingPathComponent(rel)
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let clean = stripJSComments(text)
                if sourceReadsPortEnv(clean) {
                    readsPort = true
                    if literalPort == nil {
                        literalPort = extractPortEnvFallback(from: clean)
                    }
                    break
                }
            }
        }

        return (readsPort, literalPort)
    }

    private static func findNodeEntryFile(tokens: [String], in directory: URL) -> URL? {
        let fm = FileManager.default
        // Scan args after the runner (skip flags starting with `-`)
        var skipNext = false
        let flagsWithValue: Set<String> = ["-r", "--require", "--import", "--env-file", "-e", "--eval", "--tsconfig", "--watch-path"]
        for arg in tokens.dropFirst() {
            if skipNext {
                skipNext = false
                continue
            }
            if flagsWithValue.contains(arg) {
                skipNext = true
                continue
            }
            if arg.hasPrefix("-") { continue }
            if arg == "watch" || arg == "run" { continue }

            let candidate = directory.appendingPathComponent(arg)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                return candidate
            }
            // Try adding .js / .ts
            for ext in ["ts", "js", "mjs", "cjs"] {
                let withExt = directory.appendingPathComponent("\(arg).\(ext)")
                if fm.fileExists(atPath: withExt.path, isDirectory: &isDir), !isDir.boolValue {
                    return withExt
                }
            }
        }
        return nil
    }

    private static func inspectNodeEntryFile(_ url: URL) -> (readsPortEnv: Bool, literalPort: Int?) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return (false, nil)
        }
        let clean = stripJSComments(text)
        let readsPort = sourceReadsPortEnv(clean)
        let literalPort = extractListenOrFallbackPort(from: clean)
        return (readsPort, literalPort)
    }

    static func sourceReadsPortEnv(_ source: String) -> Bool {
        let patterns = [
            #"process\.env\.PORT\b"#,
            #"process\.env\[['"]PORT['"]\]"#,
            #"Bun\.env\.PORT\b"#,
            #"Bun\.env\[['"]PORT['"]\]"#,
            #"Deno\.env\.get\(['"]PORT['"]\)"#
        ]
        let nsRange = NSRange(source.startIndex..<source.endIndex, in: source)
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               regex.firstMatch(in: source, range: nsRange) != nil {
                return true
            }
        }
        return false
    }

    static func sourceReadsConfigServicePort(_ source: String) -> Bool {
        let patterns = [
            #"\bconfig(?:Service)?\.get(?:<[^>]+>)?\(\s*['"]PORT['"]"#,
            #"\bconfig(?:Service)?\.getOrThrow(?:<[^>]+>)?\(\s*['"]PORT['"]"#
        ]
        let nsRange = NSRange(source.startIndex..<source.endIndex, in: source)
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               regex.firstMatch(in: source, range: nsRange) != nil {
                return true
            }
        }
        return false
    }

    private static func extractPortEnvFallback(from source: String) -> Int? {
        let patterns = [
            #"process\.env\.PORT\s*(?:\?\?|\|\|)\s*['"]?(\d{2,5})['"]?"#,
            #"Bun\.env\.PORT\s*(?:\?\?|\|\|)\s*['"]?(\d{2,5})['"]?"#,
            #"get(?:<[^>]+>)?\(\s*['"]PORT['"]\s*,\s*['"]?(\d{2,5})['"]?\s*\)"#,
            #"get(?:<[^>]+>)?\(\s*['"]PORT['"]\s*\)\s*(?:\?\?|\|\|)\s*['"]?(\d{2,5})['"]?"#
        ]
        let nsRange = NSRange(source.startIndex..<source.endIndex, in: source)
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: source, range: nsRange),
               let r = Range(match.range(at: 1), in: source),
               let port = EnvReader.parseValidPort(String(source[r])) {
                return port
            }
        }
        return nil
    }

    private static func extractListenOrFallbackPort(from source: String) -> Int? {
        if let fallback = extractPortEnvFallback(from: source) {
            return fallback
        }
        let pattern = #"\.listen\(\s*(\d{2,5})\b"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..<source.endIndex, in: source)),
           let r = Range(match.range(at: 1), in: source),
           let port = EnvReader.parseValidPort(String(source[r])) {
            return port
        }
        return nil
    }

    // MARK: - Shell & JS Tokenization Helpers

    static func splitShellChain(_ command: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var idx = command.startIndex

        while idx < command.endIndex {
            let ch = command[idx]
            if ch == "'" && !inDouble {
                inSingle.toggle()
                current.append(ch)
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
                current.append(ch)
            } else if !inSingle && !inDouble && ch == "&" {
                let next = command.index(after: idx)
                if next < command.endIndex && command[next] == "&" {
                    segments.append(current)
                    current = ""
                    idx = command.index(after: next)
                    continue
                }
                current.append(ch)
            } else {
                current.append(ch)
            }
            idx = command.index(after: idx)
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            segments.append(current)
        }
        return segments
    }

    static func tokenizeShellCommand(_ command: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false

        for ch in command {
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch.isWhitespace && !inSingle && !inDouble {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func stripLeadingEnvAssignments(_ tokens: [String]) -> ([String: String], [String]) {
        var env: [String: String] = [:]
        var idx = 0
        while idx < tokens.count {
            let token = tokens[idx]
            if let eq = token.firstIndex(of: "="), eq != token.startIndex {
                let key = String(token[..<eq])
                if key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                    env[key] = String(token[token.index(after: eq)...])
                    idx += 1
                    continue
                }
            }
            break
        }
        return (env, Array(tokens.dropFirst(idx)))
    }

    private static func unwrapRunnerPrefixes(_ tokens: [String]) -> [String] {
        var cur = tokens
        while let first = cur.first?.lowercased() {
            if first == "cross-env" {
                cur = Array(cur.dropFirst())
                let (_, rest) = stripLeadingEnvAssignments(cur)
                cur = rest
            } else if first == "npx" || first == "bunx" {
                cur = Array(cur.dropFirst())
                while cur.first?.hasPrefix("-") == true {
                    cur = Array(cur.dropFirst())
                }
            } else if (first == "pnpm" || first == "yarn" || first == "bun") &&
                      cur.dropFirst().first?.lowercased() == "exec" {
                cur = Array(cur.dropFirst(2))
            } else if first == "dotenv" {
                if let sep = cur.firstIndex(of: "--") {
                    cur = Array(cur.suffix(from: cur.index(after: sep)))
                } else {
                    break
                }
            } else {
                break
            }
        }
        return cur
    }

    private static func stripJSComments(_ source: String) -> String {
        var result = ""
        var idx = source.startIndex
        var inSingle = false
        var inDouble = false
        var inTemplate = false

        while idx < source.endIndex {
            let ch = source[idx]
            let next = source.index(after: idx)

            if inSingle {
                result.append(ch)
                if ch == "\\" && next < source.endIndex {
                    result.append(source[next])
                    idx = source.index(after: next)
                    continue
                }
                if ch == "'" { inSingle = false }
                idx = next
                continue
            }
            if inDouble {
                result.append(ch)
                if ch == "\\" && next < source.endIndex {
                    result.append(source[next])
                    idx = source.index(after: next)
                    continue
                }
                if ch == "\"" { inDouble = false }
                idx = next
                continue
            }
            if inTemplate {
                result.append(ch)
                if ch == "\\" && next < source.endIndex {
                    result.append(source[next])
                    idx = source.index(after: next)
                    continue
                }
                if ch == "`" { inTemplate = false }
                idx = next
                continue
            }

            if ch == "'" { inSingle = true; result.append(ch); idx = next; continue }
            if ch == "\"" { inDouble = true; result.append(ch); idx = next; continue }
            if ch == "`" { inTemplate = true; result.append(ch); idx = next; continue }

            if ch == "/" && next < source.endIndex {
                let nextCh = source[next]
                if nextCh == "/" {
                    // Skip until newline
                    var cur = source.index(after: next)
                    while cur < source.endIndex && source[cur] != "\n" {
                        cur = source.index(after: cur)
                    }
                    idx = cur
                    continue
                } else if nextCh == "*" {
                    var cur = source.index(after: next)
                    while cur < source.endIndex {
                        let c2 = source.index(after: cur)
                        if source[cur] == "*" && c2 < source.endIndex && source[c2] == "/" {
                            cur = source.index(after: c2)
                            break
                        }
                        cur = c2
                    }
                    idx = cur
                    continue
                }
            }

            result.append(ch)
            idx = next
        }
        return result
    }
}
