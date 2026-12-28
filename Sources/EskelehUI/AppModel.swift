import AppKit
import EskelehModels
import Observation
import ServiceManagement

@Observable @MainActor public final class AppModel {
    let discovery: any ProjectDiscovering
    let runtime: any RuntimeControlling
    let demo: Bool
    var folder: String
    var projects = [Project]()
    var snapshot = RuntimeSnapshot(sessions: [], dockerAvailable: true)
    var count: Int { snapshot.sessions.filter { !$0.isSystem && $0.state == .running }.count }
    var loading = true
    var missing = false
    var open = false
    var running = false
    var settings = false
    var query = ""
    var selected: String?
    var expanded: String?
    var confirm: String?
    var busy = Set<String>()
    var errors = [String: String]()
    var suggestions = [String: Int]()
    var logs = [String: String]()
    var targets: [String: String]
    var ports: [String: String]
    var focus = 0
    var logos = [String: ProjectLogo]()
    var previewHover: String?
    var login = false
    var loginError = ""
    var unfolded = Set<String>()
    var tick: (() -> Void)?
    private var lastScan = Date.distantPast
    private var completed = Set<String>()
    private var polling = false
    private var pending = false
    private var scan = false

    public init(discovery: any ProjectDiscovering, runtime: any RuntimeControlling, demo: Bool = false) {
        self.discovery = discovery
        self.runtime = runtime
        self.demo = demo
        let prefs = UserDefaults.standard
        folder = demo ? "/Users/me/Projects" : prefs.string(forKey: "folder") ?? NSHomeDirectory() + "/Projects"
        targets = demo ? [:] : prefs.dictionary(forKey: "targets") as? [String: String] ?? [:]
        ports = demo ? [:] : prefs.dictionary(forKey: "ports") as? [String: String] ?? [:]
        login = !demo && SMAppService.mainApp.status == .enabled
    }

    func setLogin(_ on: Bool) {
        if demo {
            login = on
            return
        }
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            login = SMAppService.mainApp.status == .enabled
            loginError = on && !login ? "Approve Eskeleh in System Settings → Login Items." : ""
        } catch { loginError = error.localizedDescription }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let path = panel.url?.path {
            folder = path
            if !demo { UserDefaults.standard.set(path, forKey: "folder") }
            loading = true
            refresh(true)
        }
    }

    func refresh(_ rescan: Bool = false) {
        scan = scan || rescan || (open && -lastScan.timeIntervalSinceNow > 60)
        if polling {
            pending = true
            return
        }
        polling = true
        Task {
            repeat {
                pending = false
                if scan {
                    scan = false
                    let path = folder
                    do {
                        projects = try await discovery.discover(root: URL(fileURLWithPath: path))
                        missing = !demo && !FileManager.default.isReadableFile(atPath: path)
                    } catch {
                        missing = true
                        projects = []
                    }
                    lastScan = Date()
                    let paths = projects.compactMap { $0.iconPath }
                    Task { self.logos = await LogoStore.shared.load(paths) }
                    if path != folder { continue }
                }
                let finishing = completed
                snapshot = await runtime.snapshot(projects: projects)
                completed.subtract(finishing)
                busy.subtract(finishing)
                loading = false
                tick?()
                logs = logs.filter { $0.key == expanded }
                if open, let s = snapshot.sessions.first(where: { $0.id == expanded }), s.isManaged || s.docker {
                    logs[s.id] = await runtime.logs(s, lines: 8)
                }
            } while pending
            polling = false
        }
    }

    func target(_ p: Project) -> RunTarget? {
        p.targets.first { $0.id == targets[p.id] } ?? p.targets.first
    }
    func select(_ t: RunTarget, _ p: Project) {
        targets[p.id] = t.id
        if !demo { UserDefaults.standard.set(targets, forKey: "targets") }
        errors[p.id] = nil
    }
    func editPort(_ value: String, for t: RunTarget) {
        ports[t.id] = value
        if !demo && (value.isEmpty || (1...65535).contains(Int(value) ?? 0)) {
            var saved = UserDefaults.standard.dictionary(forKey: "ports") as? [String: String] ?? [:]
            saved[t.id] = value
            UserDefaults.standard.set(saved, forKey: "ports")
        }
    }
    func port(_ t: RunTarget) -> String {
        let fallback = t.defaultPort.map(String.init) ?? ""
        if case .unsupported = t.portStrategy { return fallback }
        return ports[t.id] ?? fallback
    }
    func perform(_ key: String, _ action: @escaping () async throws -> Void) {
        guard busy.insert(key).inserted else { return }
        errors[key] = nil
        suggestions[key] = nil
        confirm = nil
        Task {
            do { try await action() } catch {
                errors[key] = error.localizedDescription
                if case RunError.portInUse(let port, _) = error, port < 65535 {
                    let occupied = Set(snapshot.sessions.flatMap { $0.ports.map(\.hostPort) })
                    suggestions[key] = ((port + 1)...65535).first { !occupied.contains($0) }
                }
            }
            completed.insert(key)
            refresh()
        }
    }
    /// Stops the sessions side by side. One that fails shows its error on its own row.
    func stopAll(_ sessions: [RunSession]) {
        confirm = nil
        for (key, group) in Dictionary(grouping: sessions, by: { $0.projectID ?? $0.id }) {
            perform(key) { [runtime] in
                var failure: Error?
                for session in group {
                    do { try await runtime.stop(session) } catch { failure = error }
                }
                if let failure { throw failure }
            }
        }
    }
    func start(_ p: Project, _ t: RunTarget, replacing s: RunSession? = nil) {
        let value = port(t)
        guard value.isEmpty || (1...65535).contains(Int(value) ?? 0) else {
            suggestions[p.id] = nil
            errors[p.id] = "Enter a port from 1 to 65535."
            return
        }
        select(t, p)
        if let s, s.state != .failed, let port = Int(value) ?? t.defaultPort,
            let owner = snapshot.sessions.first(where: {
                $0.id != s.id && $0.ports.contains { $0.hostPort == port }
            })
        {
            perform(p.id) { throw RunError.portInUse(port: port, by: owner.name) }
            return
        }
        editPort(value, for: t)
        perform(p.id) { [self] in
            if let s, s.state != .failed { try await runtime.stop(s) }
            try await runtime.start(t, in: p, port: Int(value) == t.defaultPort ? nil : Int(value))
        }
    }
}
