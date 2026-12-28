import XCTest
import Darwin
@testable import EskelehRuntime
import EskelehModels

final class RuntimeIntegrationTests: XCTestCase {

    private func makeTempDir(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    /// Finds an available ephemeral TCP port on localhost by briefly binding port 0.
    private func allocateFreePort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        XCTAssertEqual(nameRC, 0)
        return Int(UInt16(bigEndian: boundAddr.sin_port))
    }

    private func waitForSession(
        in engine: RuntimeEngine,
        projects: [Project],
        timeout: TimeInterval = 10.0,
        predicate: (RunSession) -> Bool
    ) async -> RunSession? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let snap = await engine.snapshot(projects: projects)
            if let match = snap.sessions.first(where: predicate) {
                return match
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return nil
    }

    // MARK: - Local Process Lifecycle: Start, Port Override, Pause, Resume, Re-adopt, Stop

    func testLocalProcessFullLifecycleAndReadoption() async throws {
        let supportDir = try makeTempDir(prefix: "eskeleh-support")
        let projectDir = try makeTempDir(prefix: "eskeleh-demo-site")
        defer {
            try? FileManager.default.removeItem(at: supportDir)
            try? FileManager.default.removeItem(at: projectDir)
        }

        let port1 = try allocateFreePort()
        let port2 = try allocateFreePort()

        let target = RunTarget(
            id: "\(projectDir.path)#serve",
            name: "serve",
            kind: .local,
            workingDirectory: projectDir.path,
            command: "python3 -u -m http.server --bind 127.0.0.1",
            defaultPort: port1,
            portStrategy: .appendArgument(" {port}")
        )
        let project = Project(name: "demo-site", path: projectDir.path, tech: .python, targets: [target])

        let engine1 = RuntimeEngine(supportDirectory: supportDir)
        var startedSession: RunSession?
        defer {
            if let s = startedSession, case let .process(pid) = s.kind {
                try? ProcessLauncher.signalTree(rootPID: pid, expectedStartTime: nil, signal: SIGKILL)
            }
        }

        // 1. Start with explicit port1
        try await engine1.start(target, in: project, port: port1)

        let running = await waitForSession(in: engine1, projects: [project]) {
            $0.targetID == target.id && $0.state == .running && $0.ports.contains(where: { $0.hostPort == port1 })
        }
        let session = try XCTUnwrap(running, "Expected managed python http.server to reach .running on port \(port1)")
        startedSession = session
        XCTAssertTrue(session.isManaged)
        XCTAssertEqual(session.projectID, project.id)
        XCTAssertFalse(session.isSystem)

        // Duplicate start of same target must fail
        do {
            try await engine1.start(target, in: project, port: port2)
            XCTFail("Expected duplicate target start to throw")
        } catch is RunError {
            // expected
        }

        // Starting a different target on the same occupied port must throw portInUse
        let conflictingTarget = RunTarget(
            id: "\(projectDir.path)#other",
            name: "other",
            kind: .local,
            workingDirectory: projectDir.path,
            command: "python3 -u -m http.server --bind 127.0.0.1",
            defaultPort: port1,
            portStrategy: .appendArgument(" {port}")
        )
        do {
            try await engine1.start(conflictingTarget, in: project, port: port1)
            XCTFail("Expected portInUse error")
        } catch let RunError.portInUse(conflictPort, owner) {
            XCTAssertEqual(conflictPort, port1)
            XCTAssertFalse(owner.isEmpty)
        }

        // Logs must be available for managed process
        let logOutput = await engine1.logs(session, lines: 20)
        XCTAssertNotNil(logOutput)

        // 2. Pause & verify .paused
        try await engine1.pause(session)
        let paused = await waitForSession(in: engine1, projects: [project]) {
            $0.id == session.id && $0.state == .paused
        }
        XCTAssertNotNil(paused, "Expected session to become .paused")

        // 3. Resume & verify .running
        try await engine1.resume(session)
        let resumed = await waitForSession(in: engine1, projects: [project]) {
            $0.id == session.id && $0.state == .running
        }
        XCTAssertNotNil(resumed, "Expected session to resume to .running")

        // 4. Re-adoption via a brand-new RuntimeEngine instance sharing supportDir
        let engine2 = RuntimeEngine(supportDirectory: supportDir)
        let adoptedSnap = await engine2.snapshot(projects: [project])
        let adopted = try XCTUnwrap(adoptedSnap.sessions.first(where: { $0.id == session.id }))
        XCTAssertTrue(adopted.isManaged)
        XCTAssertEqual(adopted.targetID, target.id)
        XCTAssertEqual(adopted.projectID, project.id)
        XCTAssertEqual(adopted.state, .running)

        // 5. Stop via the re-adopted engine
        try await engine2.stop(adopted)
        startedSession = nil

        let afterStop = await engine2.snapshot(projects: [project])
        XCTAssertFalse(afterStop.sessions.contains(where: { $0.id == session.id }))

        // 6. Start again with a different port (port2)
        try await engine2.start(target, in: project, port: port2)
        let runningPort2 = await waitForSession(in: engine2, projects: [project]) {
            $0.targetID == target.id && $0.state == .running && $0.ports.contains(where: { $0.hostPort == port2 })
        }
        let session2 = try XCTUnwrap(runningPort2, "Expected server to start on overridden port \(port2)")
        startedSession = session2

        try await engine2.stop(session2)
        startedSession = nil
    }

    // MARK: - Process Tree Pause / Resume / Stop

    func testProcessTreeWithChildAndGrandchild() async throws {
        let supportDir = try makeTempDir(prefix: "eskeleh-tree-support")
        let projectDir = try makeTempDir(prefix: "eskeleh-tree-proj")
        defer {
            try? FileManager.default.removeItem(at: supportDir)
            try? FileManager.default.removeItem(at: projectDir)
        }

        let port = try allocateFreePort()
        // Spawns a background sleep child AND a python http.server child under the root zsh
        let target = RunTarget(
            id: "\(projectDir.path)#tree",
            name: "tree-dev",
            kind: .local,
            workingDirectory: projectDir.path,
            command: "sleep 120 & python3 -u -m http.server --bind 127.0.0.1 \(port); wait",
            defaultPort: port,
            portStrategy: .unsupported(reason: "Fixed test port")
        )
        let project = Project(name: "tree-proj", path: projectDir.path, tech: .python, targets: [target])
        let engine = RuntimeEngine(supportDirectory: supportDir)

        try await engine.start(target, in: project, port: nil)
        let running = await waitForSession(in: engine, projects: [project]) {
            $0.targetID == target.id && $0.state == .running
        }
        let session = try XCTUnwrap(running)
        guard case let .process(rootPID) = session.kind else {
            return XCTFail("Expected process session")
        }

        // Capture full tree PIDs (root + python + sleep)
        let allBefore = ProcessInspector.listAllBasicProcesses()
        let treePIDs = ProcessInspector.processTreePIDs(rootPID: rootPID, in: allBefore)
        XCTAssertGreaterThanOrEqual(treePIDs.count, 2, "Expected root shell plus child processes in tree")

        // Pause should stop EVERY process in the tree
        try await engine.pause(session)
        let allPaused = ProcessInspector.listAllBasicProcesses()
        for pid in treePIDs {
            if let info = allPaused[pid] {
                XCTAssertTrue(info.isStopped, "Expected descendant pid \(pid) to be SIGSTOP'd")
            }
        }

        // Resume should wake EVERY process in the tree
        try await engine.resume(session)
        try? await Task.sleep(nanoseconds: 100_000_000)
        let allResumed = ProcessInspector.listAllBasicProcesses()
        for pid in treePIDs {
            if let info = allResumed[pid] {
                XCTAssertFalse(info.isStopped, "Expected descendant pid \(pid) to be resumed")
            }
        }

        // Stop should terminate EVERY process in the tree
        try await engine.stop(session)
        let allAfter = ProcessInspector.listAllBasicProcesses()
        for pid in treePIDs {
            if let before = allBefore[pid], let after = allAfter[pid] {
                XCTAssertNotEqual(before.startTime, after.startTime, "Expected descendant pid \(pid) to be terminated")
            }
        }
    }

    // MARK: - Failure Reporting & Dismissal

    func testFailedProcessReportingAndDismissal() async throws {
        let supportDir = try makeTempDir(prefix: "eskeleh-fail-support")
        let projectDir = try makeTempDir(prefix: "eskeleh-fail-proj")
        defer {
            try? FileManager.default.removeItem(at: supportDir)
            try? FileManager.default.removeItem(at: projectDir)
        }

        let target = RunTarget(
            id: "\(projectDir.path)#crash",
            name: "crash",
            kind: .local,
            workingDirectory: projectDir.path,
            command: "printf '\\033[31mboom: missing config\\033[0m\\n' >&2; exit 42",
            defaultPort: nil,
            portStrategy: .unsupported(reason: "N/A")
        )
        let project = Project(name: "fail-proj", path: projectDir.path, tech: .unknown, targets: [target])
        let engine = RuntimeEngine(supportDirectory: supportDir)

        try await engine.start(target, in: project, port: nil)

        let failed = await waitForSession(in: engine, projects: [project], timeout: 5.0) {
            $0.id == "failed:\(target.id)" && $0.state == .failed
        }
        let failedSession = try XCTUnwrap(failed, "Expected .failed session after non-zero exit")
        XCTAssertTrue(failedSession.failureMessage?.contains("boom: missing config") == true)
        XCTAssertFalse(failedSession.failureMessage?.contains("\u{1B}") == true, "ANSI codes should be stripped")

        // Calling stop on a failed session dismisses it
        try await engine.stop(failedSession)
        let afterDismiss = await engine.snapshot(projects: [project])
        XCTAssertFalse(afterDismiss.sessions.contains(where: { $0.id == "failed:\(target.id)" }))
    }

    // MARK: - Safety Guards

    func testCannotControlSystemOrSelfProcess() async throws {
        let supportDir = try makeTempDir(prefix: "eskeleh-guard-support")
        defer { try? FileManager.default.removeItem(at: supportDir) }
        let engine = RuntimeEngine(supportDirectory: supportDir)

        let systemSession = RunSession(
            id: "pid:1",
            name: "launchd",
            kind: .process(pid: 1),
            state: .running,
            isSystem: true
        )
        do {
            try await engine.stop(systemSession)
            XCTFail("Expected notAllowed for system session")
        } catch RunError.notAllowed {
            // expected
        }

        let selfSession = RunSession(
            id: "pid:\(getpid())",
            name: "test-runner",
            kind: .process(pid: getpid()),
            state: .running,
            isSystem: false
        )
        do {
            try await engine.pause(selfSession)
            XCTFail("Expected notAllowed for own process")
        } catch RunError.notAllowed {
            // expected
        }
    }

    // MARK: - Docker Compose Lifecycle (Throwaway Project using local alpine:latest)

    func testDockerComposeLifecycleAndPortOverride() async throws {
        let supportDir = try makeTempDir(prefix: "eskeleh-docker-support")
        let projectDir = try makeTempDir(prefix: "eskeleh-docker-proj")
        defer {
            try? FileManager.default.removeItem(at: supportDir)
            try? FileManager.default.removeItem(at: projectDir)
        }

        let engine = RuntimeEngine(supportDirectory: supportDir)
        let initialSnap = await engine.snapshot(projects: [])
        guard initialSnap.dockerAvailable else {
            throw XCTSkip("Docker engine is not running; skipping Docker integration test.")
        }

        let composeProjectName = "eskeleh-test-\(UUID().uuidString.prefix(8).lowercased())"
        let defaultHostPort = try allocateFreePort()
        let secondaryHostPort = try allocateFreePort()
        let overrideHostPort = try allocateFreePort()

        let composeFile = projectDir.appendingPathComponent("docker-compose.yml")
        let composeYAML = """
        name: \(composeProjectName)
        services:
          echo:
            image: alpine:latest
            command: ["sh", "-c", "echo eskeleh-ready && nc -lk -p 8080 -e /bin/true & nc -lk -p 9090 -e /bin/true"]
            ports:
              - "\(defaultHostPort):8080"
              - "\(secondaryHostPort):9090"
        """
        try composeYAML.write(to: composeFile, atomically: true, encoding: .utf8)

        let target = RunTarget(
            id: "\(projectDir.path)#docker-compose.yml",
            name: "docker-compose.yml",
            kind: .compose(composeFile: composeFile.path),
            workingDirectory: projectDir.path,
            command: "docker compose up -d",
            defaultPort: defaultHostPort,
            portStrategy: .composeOverride(service: "echo", containerPort: 8080)
        )
        let project = Project(name: "demo-compose", path: projectDir.path, tech: .docker, targets: [target])

        // Always clean up ONLY our throwaway compose project
        defer {
            let env = DockerClient.dockerCommandEnv(from: ProcessInfo.processInfo.environment)
            if let dockerPath = SystemPaths.findExecutable(named: "docker", env: env) {
                _ = DockerClient.runCommandSync(
                    executable: dockerPath,
                    arguments: ["compose", "--project-name", composeProjectName, "-f", composeFile.path, "down", "--remove-orphans"],
                    workingDirectory: projectDir.path,
                    env: env,
                    timeout: 30.0
                )
            }
        }

        // 1. Start with port override on containerPort 8080 -> overrideHostPort
        try await engine.start(target, in: project, port: overrideHostPort)

        let running = await waitForSession(in: engine, projects: [project], timeout: 30.0) {
            $0.id == "compose:\(composeProjectName)" && $0.state == .running
        }
        let session = try XCTUnwrap(running, "Expected throwaway compose project to reach .running")
        XCTAssertEqual(session.projectID, project.id)
        XCTAssertEqual(session.targetID, target.id)
        XCTAssertTrue(session.isManaged)

        // Verify override remapped 8080 -> overrideHostPort AND kept 9090 -> secondaryHostPort
        XCTAssertTrue(session.ports.contains(where: { $0.hostPort == overrideHostPort && $0.containerPort == 8080 }))
        XCTAssertTrue(session.ports.contains(where: { $0.hostPort == secondaryHostPort && $0.containerPort == 9090 }))

        // Verify portInUse names the compose project (not OrbStack Helper)
        let localConflict = RunTarget(
            id: "\(projectDir.path)#conflict",
            name: "conflict",
            kind: .local,
            workingDirectory: projectDir.path,
            command: "python3 -m http.server \(overrideHostPort)",
            defaultPort: overrideHostPort,
            portStrategy: .unsupported(reason: "test")
        )
        do {
            try await engine.start(localConflict, in: project, port: nil)
            XCTFail("Expected portInUse for Docker-published port")
        } catch let RunError.portInUse(port, owner) {
            XCTAssertEqual(port, overrideHostPort)
            XCTAssertEqual(owner, composeProjectName)
        }

        // Verify logs work for container
        let logs = await engine.logs(session, lines: 20)
        XCTAssertTrue(logs?.contains("eskeleh-ready") == true)

        // 2. Pause -> verify .paused
        try await engine.pause(session)
        let paused = await waitForSession(in: engine, projects: [project], timeout: 10.0) {
            $0.id == "compose:\(composeProjectName)" && $0.state == .paused
        }
        XCTAssertNotNil(paused, "Expected compose session to become .paused")

        // 3. Resume -> verify .running
        try await engine.resume(session)
        let resumed = await waitForSession(in: engine, projects: [project], timeout: 10.0) {
            $0.id == "compose:\(composeProjectName)" && $0.state == .running
        }
        XCTAssertNotNil(resumed, "Expected compose session to resume to .running")

        // 4. Stop -> verify container stops (not removed!)
        try await engine.stop(session)
        let afterStop = await engine.snapshot(projects: [project])
        XCTAssertFalse(afterStop.sessions.contains(where: { $0.id == "compose:\(composeProjectName)" }))

        // Confirm container still exists in exited state (proves `docker stop`, NOT `docker compose down`)
        let env = ProcessInfo.processInfo.environment
        if let dockerPath = SystemPaths.findExecutable(named: "docker", env: env) {
            let psAll = DockerClient.runCommandSync(
                executable: dockerPath,
                arguments: ["ps", "-a", "--filter", "label=com.docker.compose.project=\(composeProjectName)", "--format", "{{.State}}"],
                workingDirectory: nil,
                env: env,
                timeout: 10.0
            )
            XCTAssertTrue(psAll.output.contains("exited"), "Container should remain exited, not removed by stop()")
        }
    }
}
