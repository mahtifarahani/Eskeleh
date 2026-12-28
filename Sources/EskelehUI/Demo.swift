import EskelehModels
import Foundation

public struct DemoDiscovery: ProjectDiscovering {
    public init() {}
    static let projects: [Project] = {
        let examples: [(String, Tech, Int)] = [
            ("bakery-web", .next, 3000), ("orchard-api", .docker, 8080), ("کتابخانه", .vite, 5173),
            ("atlas", .go, 8000), ("beacon", .python, 5000), ("citrus", .reactRouter, 5173),
            ("drift", .rust, 8081), ("field-notes", .node, 3001), ("gallery", .staticSite, 4000),
            ("harvest", .php, 8000), ("island", .swift, 8080), ("journal", .flutter, 7000),
            ("kitchen-inventory-management-dashboard", .vite, 5174), ("sketches", .unknown, 0),
        ]
        return examples.enumerated().map { i, item in
            let (name, tech, port) = item
            let path = "/Users/me/Projects/" + name
            let commands = [
                "pnpm run dev", "docker compose up -d", "npm run dev", "go run .", "python3 -m flask run",
                "npm run dev", "cargo run", "node index.js", "python3 -m http.server", "php artisan serve",
                "swift run", "flutter run", "npm run dev", "",
            ]
            let targets = (0..<(i == 13 ? 0 : i == 12 ? 12 : i % 3 == 0 ? 2 : 1)).map { n in
                let compose = i == 1 || n == 1
                return RunTarget(
                    id: path + "#" + String(n), name: compose ? "compose" : n == 0 ? "dev" : "app \(n) · dev",
                    kind: compose ? .compose(composeFile: path + "/compose.yml") : .local, workingDirectory: path,
                    command: compose ? "docker compose up -d" : commands[i], defaultPort: port,
                    portStrategy: i == 6
                        ? .unsupported(reason: "This command sets its own port.") : .environment("PORT"))
            }
            return Project(name: name, path: path, tech: tech, targets: targets, iconPath: logos[name])
        }
    }()
    public func discover(root: URL) async throws -> [Project] { Self.projects }
}
public actor DemoRuntime: RuntimeControlling {
    static let initial: [RunSession] = {
        var result = DemoDiscovery.projects.prefix(3).enumerated().map { i, p in
            session(p, p.targets[0], nil, paused: i == 2)
        }
        result[1].isManaged = false
        result.append(
            .init(
                id: "outside", name: "notebook", kind: .process(pid: 456), state: .running,
                workingDirectory: "/Users/me/Documents/lab", ports: [.init(hostPort: 8888, address: "*")]))
        result.append(
            .init(
                id: "db", name: "postgres", kind: .docker(composeProject: nil, containers: []), state: .running,
                ports: [.init(hostPort: 5432, address: "*"), .init(hostPort: 5433, address: "*")]))
        result.append(
            .init(id: "system", name: "Control Center", kind: .process(pid: 234), state: .running, isSystem: true))
        return result
    }()
    static func session(_ p: Project, _ t: RunTarget, _ port: Int?, paused: Bool = false) -> RunSession {
        var kind = SessionKind.process(pid: 123)
        let state: RunState = paused ? .paused : .running
        if case .compose = t.kind {
            kind = .docker(
                composeProject: p.name,
                containers: ["api", "cache"].map {
                    ContainerInfo(
                        id: $0, name: p.name + "-" + $0, service: $0, image: $0 + ":latest", state: state)
                })
        }
        return .init(
            id: "demo" + t.id, name: p.name, kind: kind, state: state, command: t.command,
            workingDirectory: t.workingDirectory,
            ports: [.init(hostPort: port ?? t.defaultPort ?? 3000, address: "*")], projectID: p.id, targetID: t.id,
            isManaged: true, startedAt: Date().addingTimeInterval(-1900))
    }
    var sessions = initial
    public init() {}
    public func snapshot(projects: [Project]) async -> RuntimeSnapshot {
        .init(sessions: sessions, dockerAvailable: true)
    }
    public func start(_ t: RunTarget, in p: Project, port: Int?) async throws {
        try await Task.sleep(for: .milliseconds(450))
        let value = port ?? t.defaultPort ?? 3000
        if let owner = sessions.first(where: { $0.ports.contains { $0.hostPort == value } }) {
            throw RunError.portInUse(port: value, by: owner.name)
        }
        sessions.append(Self.session(p, t, port))
    }
    public func stop(_ s: RunSession) async throws { sessions.removeAll { $0.id == s.id } }
    public func pause(_ s: RunSession) async throws {
        if let i = sessions.firstIndex(where: { $0.id == s.id }) { sessions[i].state = .paused }
    }
    public func resume(_ s: RunSession) async throws {
        if let i = sessions.firstIndex(where: { $0.id == s.id }) { sessions[i].state = .running }
    }
    public func logs(_ s: RunSession, lines: Int) async -> String? { "Ready in 420 ms\nGET / 200 · 28 ms" }
    public func startDockerEngine() async throws {}
}

extension DemoDiscovery {
    static let logos: [String: String] = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Eskeleh-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let marks = [
            "bakery-web":
                ##"<rect width="64" height="64" fill="#e56832"/><path fill="#fff7dc" d="M10 30q0-12 12-12 10-12 20 0 12 0 12 12l-4 16q-18 9-36 0z"/><path fill="none" stroke="#e56832" stroke-width="4" stroke-linecap="round" d="M24 24l-3 8m13-10-3 8m13-6-3 8"/>"##,
            "atlas": #"<path fill="white" d="M2 54L30 4l13 23-8 13-5-10-14 24zm23 0 20-25 17 25z"/>"#,
            "beacon": #"<path fill="black" d="M1 33L31 1l7 22 25 7-32 33-6-24z"/>"#,
        ]
        var result = [String: String]()
        for (name, mark) in marks {
            let file = dir.appendingPathComponent(name + ".svg")
            try? ("<svg xmlns='http://www.w3.org/2000/svg' width='64' height='64'>" + mark + "</svg>").write(
                to: file, atomically: true, encoding: .utf8)
            result[name] = file.path
        }
        return result
    }()
}
