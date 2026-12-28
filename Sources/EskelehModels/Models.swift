import Foundation

/// What a project is built with. Drives the icon shown next to it.
public enum Tech: String, Codable, Sendable, CaseIterable {
    case next, vite, nest, expo, reactRouter, tauri, turbo, node, bun
    case docker, go, rust, python, php, swift, flutter, staticSite, unknown
}

/// How a different port can be given to a target WITHOUT editing the project's files.
public enum PortStrategy: Codable, Hashable, Sendable {
    /// Set this environment variable, e.g. "PORT". May carry a value template: "HTTP_ADDR=:{port}".
    case environment(String)
    /// Append to the command. "{port}" is replaced, e.g. " --port {port}" or " -- --port {port}".
    case appendArgument(String)
    /// Remap one published compose port through a generated override file.
    case composeOverride(service: String, containerPort: Int)
    /// Cannot be changed from outside. The UI disables the port field and shows the reason.
    case unsupported(reason: String)
}

public enum TargetKind: Codable, Hashable, Sendable {
    /// Runs `RunTarget.command` in a shell on the Mac.
    case local
    /// `docker compose -f <composeFile> up -d`. Absolute path.
    case compose(composeFile: String)
}

/// One thing that can be started in a project: a dev script or a compose file.
public struct RunTarget: Identifiable, Codable, Hashable, Sendable {
    /// Stable across scans: "<workingDirectory>#<script name or compose filename>".
    public var id: String
    /// Short label, e.g. "dev", "panel · dev", "docker-compose.dev.yml".
    public var name: String
    public var kind: TargetKind
    /// Absolute.
    public var workingDirectory: String
    /// Exact shell command, e.g. "pnpm run dev". For compose, a readable equivalent for display.
    public var command: String
    /// Port it uses when nothing is overridden, if it can be determined.
    public var defaultPort: Int?
    public var portStrategy: PortStrategy
    /// What a package script really runs, e.g. "vite --mode demo". Shown to tell similar targets apart.
    public var script: String?

    public init(id: String, name: String, kind: TargetKind, workingDirectory: String, command: String, defaultPort: Int?, portStrategy: PortStrategy, script: String? = nil) {
        self.script = script
        self.id = id; self.name = name; self.kind = kind; self.workingDirectory = workingDirectory
        self.command = command; self.defaultPort = defaultPort; self.portStrategy = portStrategy
    }
}

public struct Project: Identifiable, Codable, Hashable, Sendable {
    /// Absolute path, symlinks resolved.
    public var id: String { path }
    public var name: String
    public var path: String
    public var tech: Tech
    /// Best default first. May be empty (nothing runnable was found).
    public var targets: [RunTarget]
    /// The project's own favicon, app icon or logo. Absolute path to png, svg, ico, icns, jpg or webp.
    public var iconPath: String?

    public init(name: String, path: String, tech: Tech, targets: [RunTarget], iconPath: String? = nil) {
        self.name = name; self.path = path; self.tech = tech; self.targets = targets; self.iconPath = iconPath
    }
}

public enum RunState: String, Codable, Sendable { case starting, running, paused, failed }

public struct PortBinding: Codable, Hashable, Sendable {
    /// Port on the Mac.
    public var hostPort: Int
    /// Port inside the container, for Docker.
    public var containerPort: Int?
    /// "127.0.0.1", "*", "::1"
    public var address: String
    public init(hostPort: Int, containerPort: Int? = nil, address: String) {
        self.hostPort = hostPort; self.containerPort = containerPort; self.address = address
    }
}

public struct ContainerInfo: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var service: String?
    public var image: String
    public var state: RunState
    public init(id: String, name: String, service: String?, image: String, state: RunState) {
        self.id = id; self.name = name; self.service = service; self.image = image; self.state = state
    }
}

public enum SessionKind: Codable, Hashable, Sendable {
    /// Local process tree. `pid` is its root.
    case process(pid: Int32)
    /// A whole compose project, or one standalone container (composeProject == nil).
    case docker(composeProject: String?, containers: [ContainerInfo])
}

/// Something that is running (or paused, or just failed) right now.
public struct RunSession: Identifiable, Codable, Hashable, Sendable {
    /// Stable while it lives: "pid:<pid>", "compose:<project>", "container:<id>", "failed:<target id>".
    public var id: String
    public var name: String
    public var kind: SessionKind
    public var state: RunState
    public var command: String?
    /// Where it runs. Absolute.
    public var workingDirectory: String?
    public var ports: [PortBinding]
    /// Set when it belongs to a discovered project.
    public var projectID: String?
    /// Set when it matches one of that project's targets.
    public var targetID: String?
    /// True when Eskeleh started it; false when it was found already running.
    public var isManaged: Bool
    /// True for macOS services and desktop apps (ControlCenter, Chrome...). Shown separately, no stop button.
    public var isSystem: Bool
    public var startedAt: Date?
    /// Last output lines when state == .failed.
    public var failureMessage: String?

    public init(id: String, name: String, kind: SessionKind, state: RunState, command: String? = nil, workingDirectory: String? = nil, ports: [PortBinding] = [], projectID: String? = nil, targetID: String? = nil, isManaged: Bool = false, isSystem: Bool = false, startedAt: Date? = nil, failureMessage: String? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.state = state; self.command = command
        self.workingDirectory = workingDirectory; self.ports = ports; self.projectID = projectID; self.targetID = targetID
        self.isManaged = isManaged; self.isSystem = isSystem; self.startedAt = startedAt; self.failureMessage = failureMessage
    }
}

public struct RuntimeSnapshot: Sendable, Equatable {
    public var sessions: [RunSession]
    /// False when the Docker/OrbStack engine is not reachable.
    public var dockerAvailable: Bool
    public init(sessions: [RunSession], dockerAvailable: Bool) {
        self.sessions = sessions; self.dockerAvailable = dockerAvailable
    }
}

public enum RunError: LocalizedError, Sendable, Equatable {
    case portInUse(port: Int, by: String)
    case portNotChangeable(reason: String)
    case dockerUnavailable
    case notAllowed(String)
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .portInUse(port, by): "Port \(port) is already used by \(by)."
        case let .portNotChangeable(reason): reason
        case .dockerUnavailable: "Docker isn't running. Open OrbStack and try again."
        case let .notAllowed(message), let .commandFailed(message): message
        }
    }
}

public protocol ProjectDiscovering: Sendable {
    /// Immediate subfolders of `root`. Read-only. Never runs project code.
    func discover(root: URL) async throws -> [Project]
}

public protocol RuntimeControlling: Sendable {
    /// Everything running now. Called every ~2 s; must stay cheap.
    func snapshot(projects: [Project]) async -> RuntimeSnapshot
    /// `port` nil = the target's own default. Throws RunError.
    func start(_ target: RunTarget, in project: Project, port: Int?) async throws
    func pause(_ session: RunSession) async throws
    func resume(_ session: RunSession) async throws
    func stop(_ session: RunSession) async throws
    /// Last `lines` lines of output. nil when unavailable (a process Eskeleh did not start).
    func logs(_ session: RunSession, lines: Int) async -> String?
    func startDockerEngine() async throws
}
