import Foundation
import Darwin

/// Captures the user's login + interactive shell environment once and caches it.
/// Never logs environment values.
actor ShellEnvironmentProvider {
    private var cached: [String: String]?

    func environment() async -> [String: String] {
        if let cached {
            return cached
        }
        let env = await Task.detached(priority: .userInitiated) {
            Self.captureEnvironment()
        }.value
        cached = env
        return env
    }

    private static func fallbackPaths() -> [String] {
        var paths = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/local/sbin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        for home in SystemPaths.candidateHomeDirectories() {
            paths.append("\(home)/.orbstack/bin")
            paths.append("\(home)/.bun/bin")
            paths.append("\(home)/.local/bin")
            paths.append("\(home)/.cargo/bin")
        }
        return paths
    }

    private static func mergeCommonPaths(into env: inout [String: String]) {
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        var merged = existing
        for p in fallbackPaths() where !merged.contains(p) {
            merged.append(p)
        }
        env["PATH"] = merged.joined(separator: ":")
    }

    private static func captureEnvironment() -> [String: String] {
        var fallback = ProcessInfo.processInfo.environment
        mergeCommonPaths(into: &fallback)

        let shellPath: String = {
            if let sh = ProcessInfo.processInfo.environment["SHELL"], !sh.isEmpty,
               FileManager.default.isExecutableFile(atPath: sh) {
                return sh
            }
            if let pw = getpwuid(getuid()), let shPtr = pw.pointee.pw_shell {
                let sh = String(cString: shPtr)
                if !sh.isEmpty && FileManager.default.isExecutableFile(atPath: sh) {
                    return sh
                }
            }
            return "/bin/zsh"
        }()

        let startMarker = "__BANDAR_ENV_START_\(UUID().uuidString)__"
        let endMarker = "__BANDAR_ENV_END_\(UUID().uuidString)__"
        let command = "printf '%s' '\(startMarker)'; /usr/bin/env -0; printf '%s' '\(endMarker)'"

        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else {
            return fallback
        }
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]

        // Non-blocking read end
        let origFlags = fcntl(readFD, F_GETFL, 0)
        _ = fcntl(readFD, F_SETFL, origFlags | O_NONBLOCK)

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            Darwin.close(readFD)
            Darwin.close(writeFD)
            return fallback
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, writeFD, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            Darwin.close(readFD)
            Darwin.close(writeFD)
            return fallback
        }
        defer { posix_spawnattr_destroy(&attr) }

        // POSIX_SPAWN_SETSID detaches from any controlling tty so `-i` never stops on SIGTTIN/SIGTTOU
        let flags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        posix_spawnattr_setflags(&attr, flags)

        let argvStrings = [shellPath, "-ilc", command]
        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgv.append(nil)
        defer { for ptr in cArgv { free(ptr) } }

        let envStrings = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
        var cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        cEnvp.append(nil)
        defer { for ptr in cEnvp { free(ptr) } }

        var childPID: pid_t = 0
        let rc = posix_spawn(&childPID, shellPath, &fileActions, &attr, &cArgv, &cEnvp)
        Darwin.close(writeFD)
        guard rc == 0 else {
            Darwin.close(readFD)
            return fallback
        }

        defer {
            Darwin.close(readFD)
        }

        let endBytes = Data(endMarker.utf8)
        var captured = Data()
        var buf = [UInt8](repeating: 0, count: 16_384)
        let deadline = Date().addingTimeInterval(10.0)

        while Date() < deadline {
            let remainingMs = Int32(max(10, min(200, deadline.timeIntervalSinceNow * 1000.0)))
            var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let prc = Darwin.poll(&pfd, 1, remainingMs)
            if prc > 0 {
                let n = Darwin.read(readFD, &buf, buf.count)
                if n > 0 {
                    captured.append(buf, count: n)
                    // Stop reading as soon as we have the end marker (avoids waiting on any backgrounded rc child)
                    if captured.range(of: endBytes) != nil {
                        break
                    }
                } else if n == 0 {
                    break
                }
            } else if prc < 0 && errno != EINTR {
                break
            }
        }

        // Reap or terminate child process
        var status: Int32 = 0
        let reapDeadline = Date().addingTimeInterval(0.3)
        var reaped = false
        while Date() < reapDeadline {
            if waitpid(childPID, &status, WNOHANG) == childPID {
                reaped = true
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        if !reaped {
            _ = kill(-childPID, SIGTERM)
            _ = kill(childPID, SIGTERM)
            Thread.sleep(forTimeInterval: 0.1)
            if waitpid(childPID, &status, WNOHANG) != childPID {
                _ = kill(-childPID, SIGKILL)
                _ = kill(childPID, SIGKILL)
                _ = waitpid(childPID, &status, 0)
            }
        }

        guard let parsed = parseMarkedEnv(captured, startMarker: startMarker, endMarker: endMarker), !parsed.isEmpty else {
            return fallback
        }

        var result = parsed
        mergeCommonPaths(into: &result)
        return result
    }

    static func parseMarkedEnv(_ data: Data, startMarker: String, endMarker: String) -> [String: String]? {
        let startBytes = Data(startMarker.utf8)
        let endBytes = Data(endMarker.utf8)
        guard let startRange = data.range(of: startBytes),
              let endRange = data.range(of: endBytes, in: startRange.upperBound..<data.endIndex) else {
            return nil
        }

        let slice = data[startRange.upperBound..<endRange.lowerBound]
        var env: [String: String] = [:]
        var cursor = slice.startIndex

        while cursor < slice.endIndex {
            let nextNull = slice[cursor...].firstIndex(of: 0) ?? slice.endIndex
            let entryData = slice[cursor..<nextNull]
            if let entry = String(data: entryData, encoding: .utf8),
               let eqIndex = entry.firstIndex(of: "=") {
                let key = String(entry[..<eqIndex])
                let value = String(entry[entry.index(after: eqIndex)...])
                if !key.isEmpty {
                    env[key] = value
                }
            }
            if nextNull < slice.endIndex {
                cursor = slice.index(after: nextNull)
            } else {
                break
            }
        }
        return env
    }
}
