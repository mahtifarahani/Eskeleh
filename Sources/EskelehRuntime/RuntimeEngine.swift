import Foundation
import Darwin
import EskelehModels

public final class RuntimeEngine: RuntimeControlling, @unchecked Sendable {
    private let core: RuntimeCore

    public init(supportDirectory: URL? = nil) {
        let dir = supportDirectory ?? SystemPaths.defaultSupportDirectory()
        self.core = RuntimeCore(supportDirectory: dir)
    }

    public func snapshot(projects: [Project]) async -> RuntimeSnapshot {
        await core.snapshot(projects: projects)
    }

    public func start(_ target: RunTarget, in project: Project, port: Int?) async throws {
        try await core.start(target, in: project, port: port)
    }

    public func pause(_ session: RunSession) async throws {
        try await core.pause(session)
    }

    public func resume(_ session: RunSession) async throws {
        try await core.resume(session)
    }

    public func stop(_ session: RunSession) async throws {
        try await core.stop(session)
    }

    public func logs(_ session: RunSession, lines: Int) async -> String? {
        await core.logs(session, lines: lines)
    }

    public func startDockerEngine() async throws {
        try await core.startDockerEngine()
    }
}

// MARK: - Internal Actor Core

private actor RuntimeCore {
    struct ManagedState: Sendable {
        var record: ManagedProcessRecord
        var isDirectChild: Bool
        var isPaused: Bool
    }

    struct PendingComposeStart: Sendable {
        var targetID: String
        var projectID: String
        var targetName: String
        var composeProjectName: String
        var command: String
        var workingDirectory: String
        var startedAt: Date
    }

    private let supportDirectory: URL
    private let store: ManagedProcessStore
    private let shellEnv = ShellEnvironmentProvider()

    private var didAdopt = false
    private var managedProcesses: [Int32: ManagedState] = [:]
    private var stoppingPIDs: Set<Int32> = []
    private var externalStartTimes: [Int32: ProcessStartTime] = [:]
    private var failedSessions: [String: RunSession] = [:] // keyed by targetID
    private var failedLogPaths: [String: String] = [:]     // keyed by targetID
    private var pendingComposeStarts: [String: PendingComposeStart] = [:] // keyed by targetID
    private var managedComposeProjects: Set<String> = []

    init(supportDirectory: URL) {
        self.supportDirectory = supportDirectory
        self.store = ManagedProcessStore(supportDirectory: supportDirectory)
    }

    private func adoptPersistedProcessesIfNeeded() {
        guard !didAdopt else { return }
        didAdopt = true
        let persisted = store.load()
        guard !persisted.isEmpty else { return }

        var aliveRecords: [ManagedProcessRecord] = []
        for rec in persisted {
            if let liveInfo = ProcessInspector.getBSDInfo(pid: rec.pid),
               liveInfo.startTime == rec.startTime,
               liveInfo.status != UInt32(SZOMB) {
                managedProcesses[rec.pid] = ManagedState(
                    record: rec,
                    isDirectChild: false,
                    isPaused: liveInfo.isStopped
                )
                aliveRecords.append(rec)
            }
        }
        if aliveRecords.count != persisted.count {
            store.save(aliveRecords)
        }
    }

    private func persistManagedProcesses() {
        let records = managedProcesses.values.map(\.record)
        store.save(records)
    }

    // MARK: - Snapshot

    func snapshot(projects: [Project]) async -> RuntimeSnapshot {
        adoptPersistedProcessesIfNeeded()

        // Reap any direct children that already exited before inspecting
        let exitedDirect = reapDirectManagedChildren()
        if !exitedDirect.isEmpty {
            handleExitedManagedProcesses(exitedDirect)
        }

        let managedRoots = Set(managedProcesses.keys)
        let env = await shellEnv.environment()

        // Run process inspection and Docker polling concurrently off the actor / main thread
        async let procSnapTask = Task.detached(priority: .userInitiated) {
            Self.captureProcessesIncludingManagedTrees(managedRoots: managedRoots)
        }.value

        async let dockerPollTask = Task.detached(priority: .userInitiated) {
            DockerClient.pollContainers(env: env, timeout: 2.0)
        }.value

        let rawProc = await procSnapTask
        let dockerPoll = await dockerPollTask

        // Re-check managed processes against the freshly captured process table
        var sessions: [RunSession] = []
        var claimedPIDs: Set<Int32> = []
        var newlyExited: [(ManagedState, Int32?)] = []
        let now = Date()

        for (pid, state) in managedProcesses {
            let liveInfo = rawProc.allBasic[pid]
            let isAlive = liveInfo != nil && liveInfo?.startTime == state.record.startTime && liveInfo?.status != UInt32(SZOMB)

            if !isAlive {
                let code = state.isDirectChild ? ProcessLauncher.reapIfExited(pid: pid) : nil
                newlyExited.append((state, code))
                continue
            }

            let treePIDs = ProcessInspector.processTreePIDs(rootPID: pid, in: rawProc.allBasic)
            claimedPIDs.formUnion(treePIDs)

            var treeSockets: [ListeningSocket] = []
            var allStopped = true
            for treePID in treePIDs {
                if let detailed = rawProc.detailed[treePID] {
                    treeSockets.append(contentsOf: detailed.listeningSockets)
                }
                if let basic = rawProc.allBasic[treePID], basic.status != UInt32(SZOMB), !basic.isStopped {
                    allStopped = false
                }
            }

            let ports = ProcessInspector.combinePorts(treeSockets)
            let runState: RunState
            if state.isPaused || allStopped {
                runState = .paused
            } else if !ports.isEmpty || now.timeIntervalSince(state.record.startedAt) >= 60.0 {
                runState = .running
            } else {
                runState = .starting
            }

            let redactedCmd = Redactor.redactCommandLine(["/bin/zsh", "-c", state.record.command])
            sessions.append(RunSession(
                id: "pid:\(pid)",
                name: state.record.targetName,
                kind: .process(pid: pid),
                state: runState,
                command: redactedCmd,
                workingDirectory: state.record.workingDirectory,
                ports: ports,
                projectID: state.record.projectID,
                targetID: state.record.targetID,
                isManaged: true,
                isSystem: false,
                startedAt: state.record.startedAt
            ))
        }

        if !newlyExited.isEmpty {
            handleExitedManagedProcesses(newlyExited)
        }

        // Build Docker sessions and collect container-published host ports
        var dockerPublishedPorts: Set<Int> = []
        var activeComposeProjects: Set<String> = []
        var activeTargetIDs: Set<String> = Set(sessions.compactMap(\.targetID))

        if dockerPoll.available {
            let dockerSessions = buildDockerSessions(
                containers: dockerPoll.containers,
                projects: projects,
                publishedPortsOut: &dockerPublishedPorts,
                composeProjectsOut: &activeComposeProjects
            )
            for s in dockerSessions {
                if let tid = s.targetID { activeTargetIDs.insert(tid) }
                sessions.append(s)
            }
        }

        // Merge pending compose starts (only when real containers haven't appeared yet)
        for (_, pending) in pendingComposeStarts {
            if activeComposeProjects.contains(pending.composeProjectName) || activeTargetIDs.contains(pending.targetID) {
                continue
            }
            activeTargetIDs.insert(pending.targetID)
            sessions.append(RunSession(
                id: "compose:\(pending.composeProjectName)",
                name: pending.composeProjectName,
                kind: .docker(composeProject: pending.composeProjectName, containers: []),
                state: .starting,
                command: pending.command,
                workingDirectory: pending.workingDirectory,
                ports: [],
                projectID: pending.projectID,
                targetID: pending.targetID,
                isManaged: true,
                isSystem: false,
                startedAt: pending.startedAt
            ))
        }

        // Build external local process sessions
        let externalSessions = buildExternalProcessSessions(
            rawProc: rawProc,
            claimedPIDs: claimedPIDs,
            dockerPublishedPorts: dockerPublishedPorts,
            projects: projects
        )
        for s in externalSessions {
            if let tid = s.targetID { activeTargetIDs.insert(tid) }
            sessions.append(s)
        }

        // Append failed sessions that haven't been replaced by a live session
        for (targetID, failed) in failedSessions {
            if !activeTargetIDs.contains(targetID) {
                sessions.append(failed)
            }
        }

        sessions.sort { a, b in
            if a.isSystem != b.isSystem { return !a.isSystem }
            if a.isManaged != b.isManaged { return a.isManaged }
            if a.name.localizedCaseInsensitiveCompare(b.name) != .orderedSame {
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
            return a.id < b.id
        }

        return RuntimeSnapshot(sessions: sessions, dockerAvailable: dockerPoll.available)
    }

    private static func captureProcessesIncludingManagedTrees(managedRoots: Set<Int32>) -> ProcessInspector.RawProcessSnapshot {
        if managedRoots.isEmpty {
            return ProcessInspector.captureSnapshot(extraPIDs: [])
        }
        // First get all basic processes to find managed descendants, then capture detailed snapshot
        let allBasic = ProcessInspector.listAllBasicProcesses()
        var extraPIDs: Set<Int32> = managedRoots
        for root in managedRoots {
            extraPIDs.formUnion(ProcessInspector.processTreePIDs(rootPID: root, in: allBasic))
        }
        return ProcessInspector.captureSnapshot(extraPIDs: extraPIDs)
    }

    private func reapDirectManagedChildren() -> [(ManagedState, Int32?)] {
        var exited: [(ManagedState, Int32?)] = []
        for (pid, state) in managedProcesses where state.isDirectChild {
            if let code = ProcessLauncher.reapIfExited(pid: pid) {
                exited.append((state, code))
            }
        }
        return exited
    }

    private func handleExitedManagedProcesses(_ exited: [(ManagedState, Int32?)]) {
        let now = Date()
        for (state, exitCode) in exited {
            let pid = state.record.pid
            managedProcesses.removeValue(forKey: pid)

            // If we intentionally stopped it, do not report as failed
            if stoppingPIDs.contains(pid) {
                continue
            }

            let elapsed = now.timeIntervalSince(state.record.startedAt)
            let isNonZero = (exitCode ?? 0) != 0
            let exitedTooFast = elapsed < 5.0

            if isNonZero || exitedTooFast {
                let logURL = URL(fileURLWithPath: state.record.logPath)
                let tail = LogReader.readTail(from: logURL, lines: 15, stripANSI: true)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackMsg: String
                if let code = exitCode {
                    fallbackMsg = "Process exited with code \(code)."
                } else {
                    fallbackMsg = "Process exited unexpectedly."
                }
                let message = (tail?.isEmpty == false) ? tail : fallbackMsg

                let failed = RunSession(
                    id: "failed:\(state.record.targetID)",
                    name: state.record.targetName,
                    kind: .process(pid: pid),
                    state: .failed,
                    command: Redactor.redactCommandLine(["/bin/zsh", "-c", state.record.command]),
                    workingDirectory: state.record.workingDirectory,
                    ports: [],
                    projectID: state.record.projectID,
                    targetID: state.record.targetID,
                    isManaged: true,
                    isSystem: false,
                    startedAt: state.record.startedAt,
                    failureMessage: message
                )
                failedSessions[state.record.targetID] = failed
                failedLogPaths[state.record.targetID] = state.record.logPath
            }
        }
        persistManagedProcesses()
    }

    // MARK: - Docker Session Building

    private func buildDockerSessions(
        containers: [DockerContainer],
        projects: [Project],
        publishedPortsOut: inout Set<Int>,
        composeProjectsOut: inout Set<String>
    ) -> [RunSession] {
        var composeGroups: [String: [DockerContainer]] = [:]
        var standalone: [DockerContainer] = []

        for c in containers {
            for p in c.ports {
                publishedPortsOut.insert(p.hostPort)
            }
            if let proj = c.composeProject {
                composeGroups[proj, default: []].append(c)
                composeProjectsOut.insert(proj)
            } else {
                standalone.append(c)
            }
        }

        var result: [RunSession] = []

        for (composeName, group) in composeGroups {
            let infos = group.map { c in
                ContainerInfo(id: c.id, name: c.name, service: c.composeService, image: c.image, state: c.state)
            }
            let groupState: RunState
            if group.allSatisfy({ $0.state == .paused }) {
                groupState = .paused
            } else if group.allSatisfy({ $0.state == .starting }) {
                groupState = .starting
            } else {
                groupState = .running
            }

            let allPorts = group.flatMap(\.ports)
            let combinedPorts = ComposeOverrideGenerator.combineContainerPorts(allPorts)
            let workingDir = group.compactMap(\.composeWorkingDir).first
            let configFiles = Array(Set(group.flatMap(\.composeConfigFiles)))
            let startedAt = group.compactMap(\.startedAt).min()

            let matched = matchDockerProjectAndTarget(
                workingDir: workingDir,
                configFiles: configFiles,
                projects: projects
            )

            result.append(RunSession(
                id: "compose:\(composeName)",
                name: composeName,
                kind: .docker(composeProject: composeName, containers: infos),
                state: groupState,
                command: matched.target?.command,
                workingDirectory: workingDir,
                ports: combinedPorts,
                projectID: matched.project?.id,
                targetID: matched.target?.id,
                isManaged: managedComposeProjects.contains(composeName),
                isSystem: false,
                startedAt: startedAt
            ))
        }

        for c in standalone {
            let info = ContainerInfo(id: c.id, name: c.name, service: nil, image: c.image, state: c.state)
            let combinedPorts = ComposeOverrideGenerator.combineContainerPorts(c.ports)
            result.append(RunSession(
                id: "container:\(c.id)",
                name: c.name,
                kind: .docker(composeProject: nil, containers: [info]),
                state: c.state,
                command: nil,
                workingDirectory: nil,
                ports: combinedPorts,
                projectID: nil,
                targetID: nil,
                isManaged: false,
                isSystem: false,
                startedAt: c.startedAt
            ))
        }

        return result
    }

    private func matchDockerProjectAndTarget(
        workingDir: String?,
        configFiles: [String],
        projects: [Project]
    ) -> (project: Project?, target: RunTarget?) {
        var matchedProject: Project?
        if let wd = workingDir {
            matchedProject = PathMatcher.longestMatchingProject(for: wd, in: projects)
        }
        if matchedProject == nil {
            for cfg in configFiles {
                let parent = (cfg as NSString).deletingLastPathComponent
                if let p = PathMatcher.longestMatchingProject(for: parent, in: projects) {
                    matchedProject = p
                    break
                }
            }
        }
        guard let project = matchedProject else {
            return (nil, nil)
        }

        let normConfigs = Set(configFiles.map { PathMatcher.normalize($0) })
        let composeTargets = project.targets.filter {
            if case .compose = $0.kind { return true }
            return false
        }

        // Exact compose file match
        for target in composeTargets {
            if case let .compose(composeFile) = target.kind {
                if normConfigs.contains(PathMatcher.normalize(composeFile)) {
                    return (project, target)
                }
            }
        }

        // Fallback: unique compose target matching working directory
        if let wd = workingDir {
            let normWD = PathMatcher.normalize(wd)
            let wdMatches = composeTargets.filter { PathMatcher.normalize($0.workingDirectory) == normWD }
            if wdMatches.count == 1 {
                return (project, wdMatches[0])
            }
        }

        return (project, nil)
    }

    // MARK: - External Process Session Building

    private struct ExternalGroup {
        var rootPID: Int32
        var rootProc: InspectedProcess
        var listeners: [InspectedProcess]
        var sockets: [ListeningSocket]
        var project: Project?
        var chain: [InspectedProcess]
    }

    private func buildExternalProcessSessions(
        rawProc: ProcessInspector.RawProcessSnapshot,
        claimedPIDs: Set<Int32>,
        dockerPublishedPorts: Set<Int>,
        projects: [Project]
    ) -> [RunSession] {
        var groupsByRoot: [Int32: ExternalGroup] = [:]

        for pid in rawProc.listeningPIDs {
            if claimedPIDs.contains(pid) { continue }
            guard let listener = rawProc.detailed[pid] else { continue }

            var sockets = listener.listeningSockets
            if ProcessInspector.isOrbStackHelper(
                executablePath: listener.executablePath,
                comm: listener.basic.comm,
                args: listener.args
            ) {
                sockets = sockets.filter { !dockerPublishedPorts.contains($0.hostPort) }
                if sockets.isEmpty { continue }
            }

            let resolution = resolveExternalRootAndProject(
                listener: listener,
                rawProc: rawProc,
                projects: projects
            )

            if var existing = groupsByRoot[resolution.rootPID] {
                existing.listeners.append(listener)
                existing.sockets.append(contentsOf: sockets)
                if existing.project == nil {
                    existing.project = resolution.project
                }
                groupsByRoot[resolution.rootPID] = existing
            } else {
                groupsByRoot[resolution.rootPID] = ExternalGroup(
                    rootPID: resolution.rootPID,
                    rootProc: resolution.rootProc,
                    listeners: [listener],
                    sockets: sockets,
                    project: resolution.project,
                    chain: resolution.chain
                )
            }
        }

        var sessions: [RunSession] = []
        var newExternalStartTimes: [Int32: ProcessStartTime] = [:]

        for (rootPID, group) in groupsByRoot {
            let combinedPorts = ProcessInspector.combinePorts(group.sockets)
            guard !combinedPorts.isEmpty else { continue }

            newExternalStartTimes[rootPID] = group.rootProc.basic.startTime

            let primaryListener = group.listeners.first ?? group.rootProc
            let niceName = ProcessInspector.deriveNiceName(
                comm: primaryListener.basic.comm,
                executablePath: primaryListener.executablePath,
                args: primaryListener.args
            )

            let displayArgs = group.rootProc.args.isEmpty ? primaryListener.args : group.rootProc.args
            let command = displayArgs.isEmpty ? nil : Redactor.redactCommandLine(displayArgs)
            let cwd = group.rootProc.cwd ?? primaryListener.cwd

            let isSystem = ProcessInspector.isSystemProcess(
                executablePath: group.rootProc.executablePath,
                comm: group.rootProc.basic.comm,
                args: group.rootProc.args
            ) || ProcessInspector.isSystemProcess(
                executablePath: primaryListener.executablePath,
                comm: primaryListener.basic.comm,
                args: primaryListener.args
            ) || ProcessInspector.isAgent(
                executablePath: group.rootProc.executablePath,
                comm: group.rootProc.basic.comm
            )

            let allStopped = group.rootProc.basic.isStopped && group.listeners.allSatisfy(\.basic.isStopped)
            let state: RunState = allStopped ? .paused : .running

            let matchedTargetID: String?
            if let project = group.project {
                matchedTargetID = matchLocalTarget(project: project, chain: group.chain, listeners: group.listeners)
            } else {
                matchedTargetID = nil
            }

            sessions.append(RunSession(
                id: "pid:\(rootPID)",
                name: niceName,
                kind: .process(pid: rootPID),
                state: state,
                command: command,
                workingDirectory: cwd,
                ports: combinedPorts,
                projectID: isSystem ? nil : group.project?.id,
                targetID: matchedTargetID,
                isManaged: false,
                isSystem: isSystem,
                startedAt: group.rootProc.basic.startedAt
            ))
        }

        externalStartTimes = newExternalStartTimes
        return sessions
    }

    private func resolveExternalRootAndProject(
        listener: InspectedProcess,
        rawProc: ProcessInspector.RawProcessSnapshot,
        projects: [Project]
    ) -> (rootPID: Int32, rootProc: InspectedProcess, project: Project?, chain: [InspectedProcess]) {
        // Build ancestor chain starting at listener, stopping before any boundary process
        var chain: [InspectedProcess] = [listener]

        let listenerIsBoundary = ProcessInspector.isShellOrContainerBoundary(
            pid: listener.pid,
            executablePath: listener.executablePath,
            comm: listener.basic.comm,
            args: listener.args
        )

        if !listenerIsBoundary {
            var currentPPID = listener.ppid
            var depth = 0
            while currentPPID > 1 && depth < 32 {
                guard let parent = rawProc.detailed[currentPPID] else { break }
                guard ProcessInspector.isRunner(executablePath: parent.executablePath, comm: parent.basic.comm) else { break }
                if ProcessInspector.isShellOrContainerBoundary(
                    pid: parent.pid,
                    executablePath: parent.executablePath,
                    comm: parent.basic.comm,
                    args: parent.args
                ) {
                    break
                }
                chain.append(parent)
                currentPPID = parent.ppid
                depth += 1
            }
        }

        // Find matching project from listener upward
        var matchedProject: Project?
        for proc in chain {
            if let cwd = proc.cwd, let proj = PathMatcher.longestMatchingProject(for: cwd, in: projects) {
                matchedProject = proj
                break
            }
        }

        if let project = matchedProject {
            // Root is the topmost ancestor in the non-boundary chain that still belongs to the project
            // (its cwd is inside the project, or it's a command runner whose args reference the project)
            var rootProc = listener
            for candidate in chain {
                if let cwd = candidate.cwd, PathMatcher.isPath(cwd, inside: project.path) {
                    rootProc = candidate
                }
            }
            return (rootProc.pid, rootProc, project, chain)
        } else {
            let rootProc = chain.last ?? listener
            return (rootProc.pid, rootProc, nil, chain)
        }
    }

    private func matchLocalTarget(
        project: Project,
        chain: [InspectedProcess],
        listeners: [InspectedProcess]
    ) -> String? {
        let localTargets = project.targets.filter {
            if case .local = $0.kind { return true }
            return false
        }
        guard !localTargets.isEmpty else { return nil }

        let allProcs = chain + listeners
        let procCWDs = Set(allProcs.compactMap(\.cwd).map { PathMatcher.normalize($0) })
        let procCmds = allProcs.map { $0.args.joined(separator: " ").lowercased() }

        var best: (id: String, score: Int)?
        var tied = false

        for target in localTargets {
            let normTargetWD = PathMatcher.normalize(target.workingDirectory)
            let wdMatches = procCWDs.contains(normTargetWD)
            guard wdMatches else { continue }

            let lowerTargetCmd = target.command.lowercased().trimmingCharacters(in: .whitespaces)
            var score = 0

            // Strong match: exact command appears in an ancestor's args (e.g. `pnpm run dev`)
            if !lowerTargetCmd.isEmpty && procCmds.contains(where: { $0.contains(lowerTargetCmd) }) {
                score += 10
            } else {
                // Token overlap check (e.g. `pnpm dev` vs `pnpm run dev`, or target name `dev` in `npm run dev`)
                let tokens = lowerTargetCmd.split(separator: " ").map(String.init).filter { $0 != "run" }
                if tokens.count >= 2 && procCmds.contains(where: { cmd in tokens.allSatisfy { cmd.contains($0) } }) {
                    score += 6
                }
            }

            if score > 0 {
                if let currentBest = best {
                    if score > currentBest.score {
                        best = (target.id, score)
                        tied = false
                    } else if score == currentBest.score {
                        tied = true
                    }
                } else {
                    best = (target.id, score)
                }
            }
        }

        if tied { return nil }
        return best?.id
    }

    // MARK: - Start

    func start(_ target: RunTarget, in project: Project, port: Int?) async throws {
        adoptPersistedProcessesIfNeeded()

        if let port {
            try PortValidator.validate(port)
        }

        // Clear any previous failed state for this target
        failedSessions.removeValue(forKey: target.id)
        failedLogPaths.removeValue(forKey: target.id)

        // Check current state: refuse duplicate target start and check port availability
        let currentSnapshot = await snapshot(projects: [project])

        for session in currentSnapshot.sessions where session.state != .failed {
            if session.targetID == target.id {
                throw RunError.commandFailed("Target '\(target.name)' is already running.")
            }
        }

        if let wantedPort = port ?? target.defaultPort {
            try PortValidator.validate(wantedPort)
            for session in currentSnapshot.sessions where session.state != .failed {
                if session.ports.contains(where: { $0.hostPort == wantedPort }) {
                    throw RunError.portInUse(port: wantedPort, by: session.name)
                }
            }
        }

        let env = await shellEnv.environment()

        switch target.kind {
        case .local:
            try startLocalTarget(target, in: project, port: port, baseEnv: env)
        case let .compose(composeFile):
            guard currentSnapshot.dockerAvailable else {
                throw RunError.dockerUnavailable
            }
            try await startComposeTarget(target, composeFile: composeFile, in: project, port: port, env: env)
        }
    }

    private func startLocalTarget(
        _ target: RunTarget,
        in project: Project,
        port: Int?,
        baseEnv: [String: String]
    ) throws {
        let (finalCommand, finalEnv) = try PortValidator.applyLocalPortStrategy(
            command: target.command,
            strategy: target.portStrategy,
            port: port,
            baseEnv: baseEnv
        )

        try store.ensureDirectories()
        let logURL = store.logURL(for: target.id)

        let spawned = try ProcessLauncher.spawn(
            command: finalCommand,
            workingDirectory: target.workingDirectory,
            logPath: logURL.path,
            environment: finalEnv
        )

        let startTime = spawned.startTime ?? ProcessStartTime(sec: 0, usec: 0)
        let record = ManagedProcessRecord(
            pid: spawned.pid,
            startTime: startTime,
            projectID: project.id,
            targetID: target.id,
            targetName: target.name,
            command: finalCommand,
            workingDirectory: target.workingDirectory,
            logPath: logURL.path,
            startedAt: Date(),
            requestedPort: port ?? target.defaultPort
        )

        managedProcesses[spawned.pid] = ManagedState(
            record: record,
            isDirectChild: true,
            isPaused: false
        )
        persistManagedProcesses()
    }

    private func startComposeTarget(
        _ target: RunTarget,
        composeFile: String,
        in project: Project,
        port: Int?,
        env: [String: String]
    ) async throws {
        let dockerPath = try DockerClient.dockerExecutable(env: env)
        var composeFiles = ComposeOverrideGenerator.resolveComposeFiles(
            baseFile: composeFile,
            workingDirectory: target.workingDirectory
        )

        let configInfo = try await DockerClient.composeConfig(
            composeFiles: composeFiles,
            workingDirectory: target.workingDirectory,
            env: env
        )
        let projectName = configInfo.projectName.isEmpty
            ? URL(fileURLWithPath: target.workingDirectory).lastPathComponent.lowercased()
            : configInfo.projectName

        if let port {
            switch target.portStrategy {
            case let .composeOverride(service, containerPort):
                let existingPorts = configInfo.servicePorts[service] ?? []
                let overrideYAML = try ComposeOverrideGenerator.generateOverrideYAML(
                    service: service,
                    targetContainerPort: containerPort,
                    newHostPort: port,
                    existingPorts: existingPorts
                )
                let overridesDir = supportDirectory.appendingPathComponent("overrides", isDirectory: true)
                try FileManager.default.createDirectory(at: overridesDir, withIntermediateDirectories: true)
                let overrideFile = overridesDir.appendingPathComponent("\(SystemPaths.stableHash(target.id)).yml")
                try overrideYAML.write(to: overrideFile, atomically: true, encoding: .utf8)
                composeFiles.append(overrideFile.path)
            case let .unsupported(reason):
                throw RunError.portNotChangeable(reason: reason)
            case .environment, .appendArgument:
                throw RunError.portNotChangeable(reason: "Local port override cannot be used with a compose target.")
            }
        }

        var args = [
            "compose",
            "--project-name", projectName,
            "--project-directory", target.workingDirectory
        ]
        for file in composeFiles {
            args.append(contentsOf: ["-f", file])
        }
        args.append(contentsOf: ["up", "-d"])

        let pending = PendingComposeStart(
            targetID: target.id,
            projectID: project.id,
            targetName: target.name,
            composeProjectName: projectName,
            command: target.command,
            workingDirectory: target.workingDirectory,
            startedAt: Date()
        )
        pendingComposeStarts[target.id] = pending
        managedComposeProjects.insert(projectName)

        let workingDirectory = target.workingDirectory
        let cmdEnv = DockerClient.dockerCommandEnv(from: env)
        Task { [weak self] in
            let res = await DockerClient.runCommandAsync(
                executable: dockerPath,
                arguments: args,
                workingDirectory: workingDirectory,
                env: cmdEnv,
                timeout: nil
            )
            await self?.finishPendingComposeStart(pending: pending, result: res)
        }
    }

    private func finishPendingComposeStart(pending: PendingComposeStart, result: DockerClient.CommandOutput) {
        pendingComposeStarts.removeValue(forKey: pending.targetID)
        if result.exitCode != 0 {
            let stripped = Redactor.stripANSI(result.output).trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = stripped.isEmpty
                ? "docker compose up failed with exit code \(result.exitCode)."
                : LogReader.tailLines(of: stripped, count: 15)
            failedSessions[pending.targetID] = RunSession(
                id: "failed:\(pending.targetID)",
                name: pending.targetName,
                kind: .docker(composeProject: pending.composeProjectName, containers: []),
                state: .failed,
                command: pending.command,
                workingDirectory: pending.workingDirectory,
                ports: [],
                projectID: pending.projectID,
                targetID: pending.targetID,
                isManaged: true,
                isSystem: false,
                startedAt: pending.startedAt,
                failureMessage: tail
            )
        }
    }

    // MARK: - Pause / Resume / Stop

    func pause(_ session: RunSession) async throws {
        adoptPersistedProcessesIfNeeded()

        if session.state == .failed || session.id.hasPrefix("failed:") {
            throw RunError.notAllowed("Cannot pause a failed session.")
        }
        if session.isSystem {
            throw RunError.notAllowed("Cannot pause system process '\(session.name)'.")
        }

        switch session.kind {
        case let .process(pid):
            try validateProcessControllable(pid: pid, name: session.name)
            let expectedStart = managedProcesses[pid]?.record.startTime ?? externalStartTimes[pid]
            try ProcessLauncher.signalTree(rootPID: pid, expectedStartTime: expectedStart, signal: SIGSTOP)
            if var state = managedProcesses[pid] {
                state.isPaused = true
                managedProcesses[pid] = state
            }
        case let .docker(_, containers):
            let env = await shellEnv.environment()
            try await DockerClient.pauseContainers(containers.map(\.id), env: env)
        }
    }

    func resume(_ session: RunSession) async throws {
        adoptPersistedProcessesIfNeeded()

        if session.state == .failed || session.id.hasPrefix("failed:") {
            throw RunError.notAllowed("Cannot resume a failed session.")
        }
        if session.isSystem {
            throw RunError.notAllowed("Cannot resume system process '\(session.name)'.")
        }

        switch session.kind {
        case let .process(pid):
            try validateProcessControllable(pid: pid, name: session.name)
            let expectedStart = managedProcesses[pid]?.record.startTime ?? externalStartTimes[pid]
            try ProcessLauncher.signalTree(rootPID: pid, expectedStartTime: expectedStart, signal: SIGCONT)
            if var state = managedProcesses[pid] {
                state.isPaused = false
                managedProcesses[pid] = state
            }
        case let .docker(_, containers):
            let env = await shellEnv.environment()
            try await DockerClient.unpauseContainers(containers.map(\.id), env: env)
        }
    }

    func stop(_ session: RunSession) async throws {
        adoptPersistedProcessesIfNeeded()

        // Stopping a failed session dismisses it
        if session.state == .failed || session.id.hasPrefix("failed:") {
            if let tid = session.targetID {
                failedSessions.removeValue(forKey: tid)
                failedLogPaths.removeValue(forKey: tid)
            } else if session.id.hasPrefix("failed:") {
                let tid = String(session.id.dropFirst("failed:".count))
                failedSessions.removeValue(forKey: tid)
                failedLogPaths.removeValue(forKey: tid)
            }
            return
        }

        if session.isSystem {
            throw RunError.notAllowed("Cannot stop system process '\(session.name)'.")
        }

        switch session.kind {
        case let .process(pid):
            try validateProcessControllable(pid: pid, name: session.name)
            let managed = managedProcesses[pid]
            let expectedStart = managed?.record.startTime ?? externalStartTimes[pid]
            let isDirectChild = managed?.isDirectChild ?? false

            stoppingPIDs.insert(pid)
            defer { stoppingPIDs.remove(pid) }

            try await ProcessLauncher.stopTree(
                rootPID: pid,
                expectedStartTime: expectedStart,
                isDirectChild: isDirectChild
            )

            if managed != nil {
                managedProcesses.removeValue(forKey: pid)
                persistManagedProcesses()
            }
            externalStartTimes.removeValue(forKey: pid)

        case let .docker(_, containers):
            if containers.isEmpty, let tid = session.targetID {
                pendingComposeStarts.removeValue(forKey: tid)
                return
            }
            let env = await shellEnv.environment()
            try await DockerClient.stopContainers(containers.map(\.id), env: env)
        }
    }

    private func validateProcessControllable(pid: Int32, name: String) throws {
        if pid <= 1 || pid == getpid() {
            throw RunError.notAllowed("Cannot control '\(name)'.")
        }
        // Processes started and managed by Eskeleh itself are always controllable
        if managedProcesses[pid] != nil {
            return
        }
        let execPath = ProcessInspector.getExecutablePath(pid: pid)
        let comm = ProcessInspector.getBSDInfo(pid: pid)?.comm ?? name
        let args = ProcessInspector.getProcessArgs(pid: pid)
        if ProcessInspector.isSystemProcess(executablePath: execPath, comm: comm, args: args) {
            throw RunError.notAllowed("Cannot control system process '\(name)'.")
        }
    }

    // MARK: - Logs & Docker Engine

    func logs(_ session: RunSession, lines: Int) async -> String? {
        adoptPersistedProcessesIfNeeded()

        if session.state == .failed || session.id.hasPrefix("failed:") {
            if let tid = session.targetID, let path = failedLogPaths[tid] {
                return LogReader.readTail(from: URL(fileURLWithPath: path), lines: lines)
            }
            return session.failureMessage
        }

        switch session.kind {
        case let .process(pid):
            if let state = managedProcesses[pid] {
                return LogReader.readTail(from: URL(fileURLWithPath: state.record.logPath), lines: lines)
            }
            if session.isManaged, let tid = session.targetID {
                let url = store.logURL(for: tid)
                if FileManager.default.fileExists(atPath: url.path) {
                    return LogReader.readTail(from: url, lines: lines)
                }
            }
            return nil

        case let .docker(_, containers):
            let env = await shellEnv.environment()
            return await DockerClient.containerLogs(containers: containers, lines: lines, env: env)
        }
    }

    func startDockerEngine() async throws {
        let env = await shellEnv.environment()
        try await DockerClient.startDockerEngine(env: env)
    }
}
