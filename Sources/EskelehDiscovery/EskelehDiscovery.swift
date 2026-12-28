import EskelehModels
import Foundation

public struct ProjectDiscovery: ProjectDiscovering {
    private static let maxWalkDepth = 3
    private static let maxConcurrency = 16

    private static let skippedDirectoryNames: Set<String> = [
        "node_modules", "dist", "build", ".next", ".git",
        "vendor", "target", "Pods", "ios", "android",
        "__pycache__", "DerivedData", "coverage", "storybook-static"
    ]

    public init() {}

    public func discover(root: URL) async throws -> [Project] {
        let fm = FileManager.default
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL

        let entries = try fm.contentsOfDirectory(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )

        var projectDirs: [(name: String, resolvedURL: URL)] = []
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix(".") || name == "node_modules" { continue }

            let resolved = entry.resolvingSymlinksInPath().standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            projectDirs.append((name: name, resolvedURL: resolved))
        }

        // Scan projects concurrently with bounded parallelism.
        var projects: [Project] = []
        projects.reserveCapacity(projectDirs.count)

        await withTaskGroup(of: Project.self) { group in
            var iterator = projectDirs.makeIterator()
            for _ in 0..<min(Self.maxConcurrency, projectDirs.count) {
                if let item = iterator.next() {
                    group.addTask {
                        Self.scanProject(name: item.name, rootURL: item.resolvedURL)
                    }
                }
            }

            while let project = await group.next() {
                projects.append(project)
                if let item = iterator.next() {
                    group.addTask {
                        Self.scanProject(name: item.name, rootURL: item.resolvedURL)
                    }
                }
            }
        }

        projects.sort { lhs, rhs in
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.name < rhs.name
        }

        return projects
    }

    // MARK: - Single Project Scan

    private struct WalkedDirectory {
        let url: URL
        let relativePath: String
        let depth: Int
        let fileNames: Set<String>
    }

    private struct RankedTarget {
        let target: RunTarget
        let groupPriority: Int
        let depth: Int
        let subPriority: Int
        let sortKey: String
    }

    private static func scanProject(name: String, rootURL: URL) -> Project {
        let walked = walkDirectories(root: rootURL, maxDepth: maxWalkDepth)

        // Pass 1: parse all package.json files so workspace filters can resolve one level.
        var nodePackages: [NodePackageInfo] = []
        var workspaceByName: [String: NodePackageInfo] = [:]
        var workspaceByRelPath: [String: NodePackageInfo] = [:]
        var rootPackageManager: PackageManager?

        for dir in walked {
            if dir.fileNames.contains("package.json") {
                let pkgURL = dir.url.appendingPathComponent("package.json")
                if let info = NodeDiscovery.parsePackageJSON(
                    at: pkgURL,
                    directory: dir.url,
                    projectRoot: rootURL,
                    depth: dir.depth
                ) {
                    nodePackages.append(info)
                    if let pkgName = info.name, !pkgName.isEmpty {
                        workspaceByName[pkgName] = info
                    }
                    if !info.relativePath.isEmpty {
                        workspaceByRelPath[info.relativePath] = info
                    }
                    if dir.depth == 0 {
                        rootPackageManager = info.packageManagerField
                    }
                }
            }
        }

        // Collect all nested directory leaf names that will produce targets so we can
        // use short prefixes ("panel · dev") when unique, and relative paths when colliding.
        var leafCount: [String: Int] = [:]
        for dir in walked where dir.depth > 0 {
            let hasRunnableCandidate =
                dir.fileNames.contains("package.json") ||
                dir.fileNames.contains("go.mod") ||
                dir.fileNames.contains("manage.py") ||
                dir.fileNames.contains("Cargo.toml") ||
                dir.fileNames.contains("artisan") ||
                dir.fileNames.contains(where: { ComposeDiscovery.isComposeFilename($0) })
            if hasRunnableCandidate {
                leafCount[dir.url.lastPathComponent, default: 0] += 1
            }
        }

        func prefix(for dir: WalkedDirectory) -> String? {
            guard dir.depth > 0 else { return nil }
            let leaf = dir.url.lastPathComponent
            if (leafCount[leaf] ?? 0) <= 1 {
                return leaf
            }
            return dir.relativePath
        }

        let dirByPath = Dictionary(uniqueKeysWithValues: walked.map { ($0.url.path, $0) })

        var rankedTargets: [RankedTarget] = []

        // 1. Node targets
        for pkg in nodePackages {
            guard let dir = dirByPath[pkg.directory.path] else { continue }
            let namePrefix = prefix(for: dir)
            let built = NodeDiscovery.buildTargets(
                for: pkg,
                projectRoot: rootURL,
                rootPackageManager: rootPackageManager,
                workspaceByName: workspaceByName,
                workspaceByRelPath: workspaceByRelPath,
                namePrefix: namePrefix
            )

            for item in built {
                let scriptRank = NodeDiscovery.scriptRank(item.scriptName)
                let isPrimaryScript = scriptRank <= 3 // dev, start:dev, develop, serve
                let groupPriority: Int
                if item.depth == 0 {
                    groupPriority = isPrimaryScript ? 0 : 1
                } else {
                    groupPriority = isPrimaryScript ? 3 : 4
                }
                let pathPriority = nestedPathPriority(item.relativePath)
                rankedTargets.append(RankedTarget(
                    target: item.target,
                    groupPriority: groupPriority,
                    depth: item.depth,
                    subPriority: pathPriority * 10 + scriptRank,
                    sortKey: item.target.name.lowercased()
                ))
            }
        }

        // 2. Other runnables (Python, Go, Rust, Laravel) & Compose files
        var composeFileCount = 0
        for dir in walked {
            let namePrefix = prefix(for: dir)

            let others = OtherRunnablesDiscovery.discover(
                in: dir.url,
                depth: dir.depth,
                namePrefix: namePrefix,
                fileNames: dir.fileNames
            )
            for t in others {
                rankedTargets.append(RankedTarget(
                    target: t,
                    groupPriority: dir.depth == 0 ? 2 : 5,
                    depth: dir.depth,
                    subPriority: 0,
                    sortKey: t.name.lowercased()
                ))
            }

            let composeNames = dir.fileNames
                .filter { ComposeDiscovery.isComposeFilename($0) }
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

            for fname in composeNames {
                composeFileCount += 1
                let composeURL = dir.url.appendingPathComponent(fname)
                let target = ComposeDiscovery.makeTarget(
                    composeURL: composeURL,
                    directory: dir.url,
                    namePrefix: namePrefix
                )
                let isDevCompose = fname.lowercased().contains("dev")
                rankedTargets.append(RankedTarget(
                    target: target,
                    groupPriority: 6,
                    depth: dir.depth,
                    subPriority: isDevCompose ? 0 : 1,
                    sortKey: target.name.lowercased()
                ))
            }
        }

        // Sort targets: best default first
        rankedTargets.sort { lhs, rhs in
            if lhs.groupPriority != rhs.groupPriority { return lhs.groupPriority < rhs.groupPriority }
            if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
            if lhs.subPriority != rhs.subPriority { return lhs.subPriority < rhs.subPriority }
            if lhs.sortKey != rhs.sortKey { return lhs.sortKey < rhs.sortKey }
            return lhs.target.id < rhs.target.id
        }

        // Guarantee unique target IDs
        var seenIDs: Set<String> = []
        var finalTargets: [RunTarget] = []
        finalTargets.reserveCapacity(rankedTargets.count)
        for item in rankedTargets {
            if seenIDs.insert(item.target.id).inserted {
                finalTargets.append(item.target)
            }
        }

        let tech = detectTech(
            walked: walked,
            nodePackages: nodePackages,
            hasCompose: composeFileCount > 0,
            rootURL: rootURL
        )

        // Look at the root first, then the apps inside it; never at docs or component previews.
        let manifests: Set<String> = ["package.json", "Cargo.toml", "go.mod", "composer.json", "pubspec.yaml", "index.html"]
        let packages = walked
            .filter { $0.depth == 0 || !$0.fileNames.isDisjoint(with: manifests) }
            .filter { !$0.relativePath.lowercased().contains("storybook") }
            .sorted { ($0.depth, $0.relativePath) < ($1.depth, $1.relativePath) }
            .map(\.url)

        return Project(
            name: name,
            path: rootURL.path,
            tech: tech,
            targets: finalTargets,
            iconPath: ProjectIcon.find(in: packages)
        )
    }

    private static func nestedPathPriority(_ relativePath: String) -> Int {
        let lower = relativePath.lowercased()
        if lower.hasPrefix("apps/") || lower == "frontend" || lower == "web" || lower == "app" || lower == "panel" {
            return 0
        }
        if lower.hasPrefix("packages/") || lower.hasPrefix("libs/") {
            return 2
        }
        return 1
    }

    // MARK: - Bounded Directory Walk

    private static func walkDirectories(root: URL, maxDepth: Int) -> [WalkedDirectory] {
        let fm = FileManager.default
        var visited: Set<String> = [root.path]
        var result: [WalkedDirectory] = []
        var queue: [(url: URL, relPath: String, depth: Int)] = [(root, "", 0)]
        var head = 0

        while head < queue.count {
            let current = queue[head]
            head += 1

            guard let contents = try? fm.contentsOfDirectory(
                at: current.url,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            var fileNames: Set<String> = []
            var subdirs: [(url: URL, name: String)] = []

            for item in contents {
                let name = item.lastPathComponent
                if name.hasPrefix(".") { continue }

                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                let isSymlink = values?.isSymbolicLink ?? false
                var isDirectory = values?.isDirectory ?? false

                var resolvedURL = item
                if isSymlink {
                    resolvedURL = item.resolvingSymlinksInPath().standardizedFileURL
                    var isDirObjC: ObjCBool = false
                    if fm.fileExists(atPath: resolvedURL.path, isDirectory: &isDirObjC) {
                        isDirectory = isDirObjC.boolValue
                    } else {
                        // Broken symlink: skip
                        continue
                    }
                }

                fileNames.insert(name)

                if isDirectory && current.depth < maxDepth {
                    if !skippedDirectoryNames.contains(name) {
                        subdirs.append((url: resolvedURL, name: name))
                    }
                }
            }

            result.append(WalkedDirectory(
                url: current.url,
                relativePath: current.relPath,
                depth: current.depth,
                fileNames: fileNames
            ))

            for sub in subdirs {
                guard visited.insert(sub.url.path).inserted else { continue }
                let childRel = current.relPath.isEmpty ? sub.name : "\(current.relPath)/\(sub.name)"
                queue.append((url: sub.url, relPath: childRel, depth: current.depth + 1))
            }
        }

        return result
    }

    // MARK: - Tech Detection

    private static func detectTech(
        walked: [WalkedDirectory],
        nodePackages: [NodePackageInfo],
        hasCompose: Bool,
        rootURL: URL
    ) -> Tech {
        let rootDir = walked.first { $0.depth == 0 }
        let rootFiles = rootDir?.fileNames ?? []
        let allDeps = nodePackages.reduce(into: Set<String>()) { $0.formUnion($1.allDependencies) }
        let rootPkg = nodePackages.first { $0.depth == 0 }
        let fm = FileManager.default

        // Tauri
        if allDeps.contains("@tauri-apps/cli") || allDeps.contains("@tauri-apps/api") ||
           fm.fileExists(atPath: rootURL.appendingPathComponent("src-tauri/tauri.conf.json").path) {
            return .tauri
        }

        // Turborepo (monorepo orchestrator at root)
        if rootFiles.contains("turbo.json") || (rootPkg?.allDependencies.contains("turbo") == true) {
            return .turbo
        }

        // Specific JS/TS frameworks (root first, then nested)
        if let rootTech = jsFrameworkTech(for: rootPkg, files: rootFiles) {
            return rootTech
        }

        // Non-JS root technologies
        if rootFiles.contains("pubspec.yaml") {
            let pubspec = (try? String(contentsOf: rootURL.appendingPathComponent("pubspec.yaml"), encoding: .utf8)) ?? ""
            if pubspec.contains("flutter") {
                return .flutter
            }
        }
        if rootFiles.contains("Package.swift") ||
           rootFiles.contains(where: { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }) {
            return .swift
        }
        if rootFiles.contains("go.mod") { return .go }
        if rootFiles.contains("Cargo.toml") { return .rust }
        if rootFiles.contains("manage.py") || rootFiles.contains("pyproject.toml") ||
           rootFiles.contains("requirements.txt") || rootFiles.contains("Pipfile") {
            return .python
        }
        if rootFiles.contains("artisan") || rootFiles.contains("composer.json") {
            return .php
        }

        // Check nested packages for most specific framework
        if allDeps.contains("expo") { return .expo }
        if allDeps.contains("next") { return .next }
        if allDeps.contains("@nestjs/core") { return .nest }
        if allDeps.contains("@react-router/dev") || allDeps.contains("@react-router/serve") {
            return .reactRouter
        }
        if allDeps.contains("vite") || walked.contains(where: { dir in
            dir.fileNames.contains(where: { $0.hasPrefix("vite.config.") })
        }) {
            return .vite
        }

        // Check nested non-JS technologies
        if walked.contains(where: { $0.fileNames.contains("go.mod") }) { return .go }
        if walked.contains(where: { $0.fileNames.contains("Cargo.toml") && $0.url.lastPathComponent != "src-tauri" }) {
            return .rust
        }
        if walked.contains(where: { $0.fileNames.contains("manage.py") || $0.fileNames.contains("pyproject.toml") }) {
            return .python
        }
        if walked.contains(where: { $0.fileNames.contains("artisan") || $0.fileNames.contains("composer.json") }) {
            return .php
        }
        if walked.contains(where: { $0.fileNames.contains("Package.swift") }) { return .swift }

        // Generic JS runtime (Bun vs Node)
        if rootFiles.contains("bun.lock") || rootFiles.contains("bun.lockb") || rootFiles.contains("bunfig.toml") {
            return .bun
        }
        if !nodePackages.isEmpty {
            return .node
        }

        // Compose / Dockerfile only
        if hasCompose || rootFiles.contains("Dockerfile") || walked.contains(where: { $0.fileNames.contains("Dockerfile") }) {
            return .docker
        }

        // Static site
        if rootFiles.contains("index.html") {
            return .staticSite
        }

        return .unknown
    }

    private static func jsFrameworkTech(for pkg: NodePackageInfo?, files: Set<String>) -> Tech? {
        guard let pkg else {
            if files.contains(where: { $0.hasPrefix("vite.config.") }) {
                return .vite
            }
            return nil
        }
        let deps = pkg.allDependencies
        if deps.contains("expo") { return .expo }
        if deps.contains("next") { return .next }
        if deps.contains("@nestjs/core") { return .nest }
        if deps.contains("@react-router/dev") || deps.contains("@react-router/serve") {
            return .reactRouter
        }
        if deps.contains("vite") || files.contains(where: { $0.hasPrefix("vite.config.") }) {
            return .vite
        }
        return nil
    }
}
