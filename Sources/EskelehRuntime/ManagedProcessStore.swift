import Foundation
import Darwin
import EskelehModels

struct ManagedProcessRecord: Codable, Hashable, Sendable {
    var pid: Int32
    var startTime: ProcessStartTime
    var projectID: String
    var targetID: String
    var targetName: String
    var command: String
    var workingDirectory: String
    var logPath: String
    var startedAt: Date
    var requestedPort: Int?
}

final class ManagedProcessStore: @unchecked Sendable {
    private let fileURL: URL
    private let logsDirectory: URL

    init(supportDirectory: URL) {
        self.fileURL = supportDirectory.appendingPathComponent("managed-processes.json")
        self.logsDirectory = supportDirectory.appendingPathComponent("logs", isDirectory: true)
    }

    func ensureDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
    }

    func logURL(for targetID: String) -> URL {
        let hash = SystemPaths.stableHash(targetID)
        return logsDirectory.appendingPathComponent("\(hash).log")
    }

    func load() -> [ManagedProcessRecord] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([ManagedProcessRecord].self, from: data)) ?? []
    }

    func save(_ records: [ManagedProcessRecord]) {
        do {
            try ensureDirectories()
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(records)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Best-effort persistence; do not crash runtime
        }
    }
}

enum ProcessLauncher {
    struct SpawnResult: Sendable {
        var pid: Int32
        var startTime: ProcessStartTime?
    }

    /// Spawns `/bin/zsh -c <command>` in its own session/process group (`POSIX_SPAWN_SETSID`),
    /// closing inherited fds (`POSIX_SPAWN_CLOEXEC_DEFAULT`), stdin = `/dev/null`,
    /// stdout + stderr -> `logPath` (truncated).
    static func spawn(
        command: String,
        workingDirectory: String,
        logPath: String,
        environment: [String: String]
    ) throws -> SpawnResult {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: workingDirectory, isDirectory: &isDir), isDir.boolValue else {
            throw RunError.commandFailed("Working directory does not exist: \(workingDirectory)")
        }

        let logDir = (logPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw RunError.commandFailed("Failed to initialize spawn file actions.")
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        guard posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectory) == 0 else {
            throw RunError.commandFailed("Failed to set working directory for process.")
        }
        guard posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0 else {
            throw RunError.commandFailed("Failed to redirect stdin to /dev/null.")
        }
        guard posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, logPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644) == 0 else {
            throw RunError.commandFailed("Failed to open log file at \(logPath).")
        }
        guard posix_spawn_file_actions_adddup2(&fileActions, STDOUT_FILENO, STDERR_FILENO) == 0 else {
            throw RunError.commandFailed("Failed to redirect stderr to log file.")
        }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            throw RunError.commandFailed("Failed to initialize spawn attributes.")
        }
        defer { posix_spawnattr_destroy(&attr) }

        let flags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attr, flags) == 0 else {
            throw RunError.commandFailed("Failed to set spawn flags.")
        }

        let shellPath = "/bin/zsh"
        let argvStrings = [shellPath, "-c", command]
        let envStrings = environment.map { "\($0.key)=\($0.value)" }

        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgv.append(nil)
        defer {
            for ptr in cArgv { free(ptr) }
        }

        var cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        cEnvp.append(nil)
        defer {
            for ptr in cEnvp { free(ptr) }
        }

        var childPID: pid_t = 0
        let rc = posix_spawn(&childPID, shellPath, &fileActions, &attr, &cArgv, &cEnvp)
        guard rc == 0 else {
            let errStr = String(cString: strerror(rc))
            throw RunError.commandFailed("Failed to start process: \(errStr)")
        }

        let startTime = ProcessInspector.getStartTime(pid: childPID)
        return SpawnResult(pid: childPID, startTime: startTime)
    }

    /// Reaps a direct child process if it has exited. Returns exit status if reaped, nil if still running or not our child.
    static func reapIfExited(pid: Int32) -> Int32? {
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        guard result == pid else { return nil }
        // Decode POSIX wait status
        let sig = status & 0x7f
        if sig == 0 {
            // Normal exit: WEXITSTATUS
            return (status >> 8) & 0xff
        } else {
            // Terminated by signal
            return 128 + sig
        }
    }

    /// Sends a signal to the entire process tree rooted at `rootPID`, verifying start times right before every `kill`.
    static func signalTree(
        rootPID: Int32,
        expectedStartTime: ProcessStartTime?,
        signal: Int32
    ) throws {
        let selfPID = getpid()
        guard rootPID > 1 && rootPID != selfPID else {
            throw RunError.notAllowed("Refusing to signal this process.")
        }

        if let expectedStartTime {
            guard let actual = ProcessInspector.getStartTime(pid: rootPID), actual == expectedStartTime else {
                return
            }
        }

        let all = ProcessInspector.listAllBasicProcesses()
        guard let rootInfo = all[rootPID] else { return }
        if let expectedStartTime, rootInfo.startTime != expectedStartTime {
            return
        }

        let treePIDs = ProcessInspector.processTreePIDs(rootPID: rootPID, in: all)
        if treePIDs.contains(selfPID) {
            throw RunError.notAllowed("Refusing to signal a process tree containing Eskeleh.")
        }

        let targets: [(pid: Int32, startTime: ProcessStartTime)] = treePIDs.compactMap { pid in
            guard let info = all[pid] else { return nil }
            return (pid, info.startTime)
        }

        for target in targets {
            // Re-verify start time immediately before signalling so a reused PID is never hit
            guard let liveStart = ProcessInspector.getStartTime(pid: target.pid),
                  liveStart == target.startTime else {
                continue
            }
            _ = kill(target.pid, signal)
        }
    }

    /// Stops a process tree: SIGCONT (in case paused) + SIGTERM, waits up to `gracePeriod` (default 5 s),
    /// then sends SIGKILL to any survivors. Re-checks pid + start time before every signal.
    static func stopTree(
        rootPID: Int32,
        expectedStartTime: ProcessStartTime?,
        isDirectChild: Bool,
        gracePeriod: TimeInterval = 5.0
    ) async throws {
        let selfPID = getpid()
        guard rootPID > 1 && rootPID != selfPID else {
            throw RunError.notAllowed("Refusing to stop this process.")
        }

        if let expectedStartTime {
            guard let actual = ProcessInspector.getStartTime(pid: rootPID), actual == expectedStartTime else {
                return
            }
        }

        let initialAll = ProcessInspector.listAllBasicProcesses()
        guard let rootInfo = initialAll[rootPID] else { return }
        let rootStart = expectedStartTime ?? rootInfo.startTime
        guard rootInfo.startTime == rootStart else { return }

        let initialTree = ProcessInspector.processTreePIDs(rootPID: rootPID, in: initialAll)
        if initialTree.contains(selfPID) {
            throw RunError.notAllowed("Refusing to stop a process tree containing Eskeleh.")
        }

        var tracked: [Int32: ProcessStartTime] = [:]
        for pid in initialTree {
            if let info = initialAll[pid] {
                tracked[pid] = info.startTime
            }
        }

        // Send SIGCONT (in case any process in the tree was paused) then SIGTERM
        for (pid, st) in tracked {
            if ProcessInspector.getStartTime(pid: pid) == st {
                _ = kill(pid, SIGCONT)
            }
        }
        for (pid, st) in tracked {
            if ProcessInspector.getStartTime(pid: pid) == st {
                _ = kill(pid, SIGTERM)
            }
        }

        let deadline = Date().addingTimeInterval(gracePeriod)
        while Date() < deadline {
            if isDirectChild {
                _ = reapIfExited(pid: rootPID)
            }
            let survivors = aliveTrackedProcesses(rootPID: rootPID, rootStart: rootStart, tracked: &tracked, selfPID: selfPID)
            if survivors.isEmpty {
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000) // 50 ms
        }

        // Force kill any remaining processes in the tree
        let survivors = aliveTrackedProcesses(rootPID: rootPID, rootStart: rootStart, tracked: &tracked, selfPID: selfPID)
        for (pid, st) in survivors {
            if pid != selfPID, ProcessInspector.getStartTime(pid: pid) == st {
                _ = kill(pid, SIGKILL)
            }
        }

        // Brief reap loop for direct child so we don't leave a zombie
        if isDirectChild {
            let reapDeadline = Date().addingTimeInterval(0.5)
            while Date() < reapDeadline {
                if reapIfExited(pid: rootPID) != nil { break }
                if ProcessInspector.getStartTime(pid: rootPID) != rootStart { break }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
        }
    }

    private static func aliveTrackedProcesses(
        rootPID: Int32,
        rootStart: ProcessStartTime,
        tracked: inout [Int32: ProcessStartTime],
        selfPID: Int32
    ) -> [(Int32, ProcessStartTime)] {
        let currentAll = ProcessInspector.listAllBasicProcesses()

        // Include any new descendants spawned while shutting down
        if let liveRoot = currentAll[rootPID], liveRoot.startTime == rootStart {
            let currentTree = ProcessInspector.processTreePIDs(rootPID: rootPID, in: currentAll)
            for pid in currentTree where pid != selfPID {
                if let info = currentAll[pid], tracked[pid] == nil {
                    tracked[pid] = info.startTime
                }
            }
        }

        var survivors: [(Int32, ProcessStartTime)] = []
        for (pid, st) in tracked {
            if let info = currentAll[pid], info.startTime == st {
                // Ignore zombies (SZOMB = 5)
                if info.status != UInt32(SZOMB) {
                    survivors.append((pid, st))
                }
            }
        }
        return survivors
    }
}
