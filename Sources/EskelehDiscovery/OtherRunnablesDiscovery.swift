import EskelehModels
import Foundation

/// Discovers simple non-JS runnables: Python (Django manage.py), Go, Rust, and Laravel/PHP.
enum OtherRunnablesDiscovery {
    struct Entry {
        let target: RunTarget
        let isRoot: Bool
        let depth: Int
    }

    static func discover(
        in directory: URL,
        depth: Int,
        namePrefix: String?,
        fileNames: Set<String>
    ) -> [RunTarget] {
        var targets: [RunTarget] = []
        let dirPath = directory.path

        // 1. Python (Django manage.py)
        if fileNames.contains("manage.py") {
            let manageURL = directory.appendingPathComponent("manage.py")
            if let text = try? String(contentsOf: manageURL, encoding: .utf8),
               text.localizedCaseInsensitiveContains("django") {
                let label = namePrefix.map { "\($0) · runserver" } ?? "runserver"
                targets.append(RunTarget(
                    id: "\(dirPath)#manage.py:runserver",
                    name: label,
                    kind: .local,
                    workingDirectory: dirPath,
                    command: "python3 manage.py runserver",
                    defaultPort: 8000,
                    portStrategy: .appendArgument(" {port}")
                ))
            }
        }

        // 2. Go (go.mod + main.go or cmd/*/main.go)
        if fileNames.contains("go.mod") {
            targets.append(contentsOf: discoverGo(in: directory, namePrefix: namePrefix, fileNames: fileNames))
        }

        // 3. Rust (Cargo.toml with a binary, excluding Tauri's src-tauri)
        if fileNames.contains("Cargo.toml"), directory.lastPathComponent != "src-tauri" {
            if let rustTarget = discoverRust(in: directory, namePrefix: namePrefix) {
                targets.append(rustTarget)
            }
        }

        // 4. Laravel / PHP artisan
        if fileNames.contains("artisan") && fileNames.contains("composer.json") {
            let label = namePrefix.map { "\($0) · artisan serve" } ?? "artisan serve"
            targets.append(RunTarget(
                id: "\(dirPath)#artisan:serve",
                name: label,
                kind: .local,
                workingDirectory: dirPath,
                command: "php artisan serve",
                defaultPort: 8000,
                portStrategy: .appendArgument(" --port={port}")
            ))
        }

        return targets
    }

    private static func discoverGo(
        in directory: URL,
        namePrefix: String?,
        fileNames: Set<String>
    ) -> [RunTarget] {
        var results: [RunTarget] = []
        let dirPath = directory.path
        let fm = FileManager.default

        if fileNames.contains("main.go") {
            let mainURL = directory.appendingPathComponent("main.go")
            let port = goPort(main: mainURL, module: directory, command: nil)
            let label = namePrefix.map { "\($0) · go run" } ?? "go run"
            results.append(RunTarget(
                id: "\(dirPath)#go:main",
                name: label,
                kind: .local,
                workingDirectory: dirPath,
                command: "go run .",
                defaultPort: port.defaultPort,
                portStrategy: port.strategy
            ))
        }

        if fileNames.contains("cmd") {
            let cmdDir = directory.appendingPathComponent("cmd")
            if let subEntries = try? fm.contentsOfDirectory(
                at: cmdDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                let sorted = subEntries.sorted {
                    $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
                }
                for sub in sorted {
                    guard (try? sub.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                    let mainGo = sub.appendingPathComponent("main.go")
                    guard fm.fileExists(atPath: mainGo.path) else { continue }
                    let cmdName = sub.lastPathComponent
                    let port = goPort(main: mainGo, module: directory, command: cmdName)
                    let label = namePrefix.map { "\($0) · \(cmdName)" } ?? cmdName
                    results.append(RunTarget(
                        id: "\(dirPath)#go:cmd/\(cmdName)",
                        name: label,
                        kind: .local,
                        workingDirectory: dirPath,
                        command: "go run ./cmd/\(cmdName)",
                        defaultPort: port.defaultPort,
                        portStrategy: port.strategy
                    ))
                }
            }
        }

        return results
    }

    private static func discoverRust(in directory: URL, namePrefix: String?) -> RunTarget? {
        let fm = FileManager.default
        let mainRS = directory.appendingPathComponent("src/main.rs")
        let hasMainRS = fm.fileExists(atPath: mainRS.path)
        let cargoURL = directory.appendingPathComponent("Cargo.toml")
        let cargoText = (try? String(contentsOf: cargoURL, encoding: .utf8)) ?? ""
        let hasBinSection = cargoText.contains("[[bin]]")

        guard hasMainRS || hasBinSection else { return nil }

        let readsPort = hasMainRS && fileReadsRustPort(mainRS)
        let dirPath = directory.path
        let label = namePrefix.map { "\($0) · cargo run" } ?? "cargo run"
        return RunTarget(
            id: "\(dirPath)#cargo:run",
            name: label,
            kind: .local,
            workingDirectory: dirPath,
            command: "cargo run",
            defaultPort: nil,
            portStrategy: readsPort
                ? .environment("PORT")
                : .unsupported(reason: "Could not confirm this Rust binary reads the PORT environment variable.")
        )
    }

    private static func goPort(main: URL, module: URL, command: String?) -> (defaultPort: Int?, strategy: PortStrategy) {
        let text = (try? String(contentsOf: main, encoding: .utf8)) ?? ""
        var listenCalls = ["ListenAndServe", "net.Listen", ".Listen(", "\"PORT\""]
        if text.contains("gin-gonic") { listenCalls.append(".Run(") }
        if text.contains("labstack/echo") { listenCalls.append(".Start(") }
        let listens = listenCalls.contains { text.contains($0) }
        guard listens else {
            return (nil, .unsupported(reason: "This command doesn't seem to open a port."))
        }
        guard let variable = ServerPortVariable.inGoSource(of: module, command: command) else {
            return (nil, .unsupported(reason: "This server doesn't read its port from an environment variable."))
        }
        return (variable.defaultPort(in: module), variable.strategy)
    }

    private static func fileReadsRustPort(_ url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return text.contains("var(\"PORT\")") || text.contains("var_os(\"PORT\")")
    }
}
