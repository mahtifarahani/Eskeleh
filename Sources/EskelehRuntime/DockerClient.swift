import Foundation
import Darwin
import EskelehModels

/// Lightweight HTTP/1.1 client over a Unix domain socket with strict timeout.
/// Connecting directly to the socket never spawns a subprocess and never launches a stopped OrbStack/Docker app.
enum DockerSocketClient {
    enum SocketError: Error {
        case unavailable
        case timeout
        case httpError(Int)
        case malformedResponse
    }

    static func get(socketPath: String, requestPath: String, timeoutSeconds: TimeInterval = 2.0) throws -> Data {
        guard FileManager.default.fileExists(atPath: socketPath) else {
            throw SocketError.unavailable
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw SocketError.unavailable
        }
        defer { Darwin.close(fd) }

        // Prevent SIGPIPE on write to closed socket
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        // Set non-blocking for connect with timeout
        let origFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxPathLen else {
            throw SocketError.unavailable
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for i in 0..<pathBytes.count {
                buf[i] = UInt8(bitPattern: pathBytes[i])
            }
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)

        let connectRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connectRC != 0 {
            if errno != EINPROGRESS {
                throw SocketError.unavailable
            }
            try waitForFD(fd: fd, events: Int16(POLLOUT), deadline: deadline)
            var sockErr: Int32 = 0
            var errLen = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockErr, &errLen)
            if sockErr != 0 {
                throw SocketError.unavailable
            }
        }

        // Send HTTP/1.1 GET request
        let request = "GET \(requestPath) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        let requestBytes = Array(request.utf8)
        var sent = 0
        while sent < requestBytes.count {
            try waitForFD(fd: fd, events: Int16(POLLOUT), deadline: deadline)
            let n = requestBytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.send(fd, base.advanced(by: sent), requestBytes.count - sent, 0)
            }
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                throw SocketError.unavailable
            }
            if n == 0 { break }
            sent += n
        }

        // Receive full response until EOF (Connection: close)
        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            try waitForFD(fd: fd, events: Int16(POLLIN), deadline: deadline)
            let n = Darwin.recv(fd, &buffer, buffer.count, 0)
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                throw SocketError.unavailable
            }
            if n == 0 { break }
            responseData.append(buffer, count: n)
            // Safety cap at 16 MB
            if responseData.count > 16_777_216 { break }
        }

        return try parseHTTPBody(responseData)
    }

    private static func waitForFD(fd: Int32, events: Int16, deadline: Date) throws {
        let remainingMs = Int32(max(0, deadline.timeIntervalSinceNow * 1000.0))
        if remainingMs <= 0 {
            throw SocketError.timeout
        }
        var pfd = pollfd(fd: fd, events: events, revents: 0)
        let rc = Darwin.poll(&pfd, 1, remainingMs)
        if rc == 0 {
            throw SocketError.timeout
        }
        if rc < 0 {
            throw SocketError.unavailable
        }
        if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 {
            throw SocketError.unavailable
        }
    }

    static func parseHTTPBody(_ raw: Data) throws -> Data {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let sepRange = raw.range(of: separator) else {
            throw SocketError.malformedResponse
        }

        let headerData = raw[raw.startIndex..<sepRange.lowerBound]
        let bodySlice = raw[sepRange.upperBound..<raw.endIndex]
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            throw SocketError.malformedResponse
        }

        let headerLines = headerText.components(separatedBy: "\r\n")
        if let statusLine = headerLines.first {
            let parts = statusLine.split(separator: " ")
            if parts.count >= 2, let code = Int(parts[1]), !(200...299).contains(code) {
                throw SocketError.httpError(code)
            }
        }

        let isChunked = headerLines.dropFirst().contains { line in
            let lower = line.lowercased()
            return lower.hasPrefix("transfer-encoding:") && lower.contains("chunked")
        }

        if isChunked {
            return decodeChunked(Data(bodySlice))
        }
        return Data(bodySlice)
    }

    private static func decodeChunked(_ data: Data) -> Data {
        var out = Data()
        var idx = data.startIndex
        let crlf = Data([0x0D, 0x0A])

        while idx < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: idx..<data.endIndex) else { break }
            let sizeLine = String(decoding: data[idx..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first
                .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
            guard let chunkSize = Int(sizeLine, radix: 16) else { break }
            idx = lineEnd.upperBound
            if chunkSize == 0 { break }
            let chunkEnd = data.index(idx, offsetBy: min(chunkSize, data.distance(from: idx, to: data.endIndex)))
            out.append(data[idx..<chunkEnd])
            idx = chunkEnd
            if data[idx...].starts(with: crlf) {
                idx = data.index(idx, offsetBy: 2)
            }
        }
        return out
    }
}

struct DockerPollResult: Sendable {
    var available: Bool
    var containers: [DockerContainer]
}

enum DockerClient {

    /// Resolves the Docker unix socket path from `DOCKER_HOST`, active Docker context, or well-known paths.
    /// Returns nil if `DOCKER_HOST` points to a remote non-unix endpoint.
    static func resolveUnixSocketPath(env: [String: String]) -> String? {
        if let dockerHost = env["DOCKER_HOST"], !dockerHost.isEmpty {
            if dockerHost.hasPrefix("unix://") {
                return String(dockerHost.dropFirst("unix://".count))
            }
            // Remote TCP/SSH host: caller will fall back to CLI
            return nil
        }

        // Inspect ~/.docker/config.json for currentContext
        let homes = SystemPaths.candidateHomeDirectories()
        for home in homes {
            let configPath = "\(home)/.docker/config.json"
            if let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let currentContext = json["currentContext"] as? String,
               !currentContext.isEmpty, currentContext != "default" {
                if let host = findContextHost(named: currentContext, dockerDir: "\(home)/.docker") {
                    if host.hasPrefix("unix://") {
                        return String(host.dropFirst("unix://".count))
                    }
                    return nil
                }
            }
        }

        // Standard socket paths (OrbStack + Docker Desktop + default symlink)
        var candidates: [String] = []
        for home in homes {
            candidates.append("\(home)/.orbstack/run/docker.sock")
        }
        candidates.append("/var/run/docker.sock")
        for home in homes {
            candidates.append("\(home)/.docker/run/docker.sock")
        }

        let fm = FileManager.default
        for path in candidates where fm.fileExists(atPath: path) {
            return path
        }
        return nil
    }

    private static func findContextHost(named contextName: String, dockerDir: String) -> String? {
        let metaDir = "\(dockerDir)/contexts/meta"
        guard let subdirs = try? FileManager.default.contentsOfDirectory(atPath: metaDir) else {
            return nil
        }
        for sub in subdirs {
            let metaFile = "\(metaDir)/\(sub)/meta.json"
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: metaFile)),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let name = json["Name"] as? String, name == contextName,
                  let endpoints = json["Endpoints"] as? [String: Any],
                  let dockerEp = endpoints["docker"] as? [String: Any],
                  let host = dockerEp["Host"] as? String else {
                continue
            }
            return host
        }
        return nil
    }

    /// Polls running, paused, and restarting containers in one cheap call with a 2 s timeout.
    /// Does NOT launch OrbStack when OrbStack is stopped.
    static func pollContainers(env: [String: String], timeout: TimeInterval = 2.0) -> DockerPollResult {
        if let socketPath = resolveUnixSocketPath(env: env) {
            // URL-encoded filter: {"status":["running","paused","restarting"]}
            let path = "/containers/json?all=1&filters=%7B%22status%22%3A%5B%22running%22%2C%22paused%22%2C%22restarting%22%5D%7D"
            do {
                let body = try DockerSocketClient.get(socketPath: socketPath, requestPath: path, timeoutSeconds: timeout)
                let containers = try ComposeOverrideGenerator.parseDockerAPIContainersJSON(body)
                return DockerPollResult(available: true, containers: containers)
            } catch {
                return DockerPollResult(available: false, containers: [])
            }
        }

        // Non-unix DOCKER_HOST fallback: use `docker ps` with a strict timeout
        guard let dockerPath = SystemPaths.findExecutable(named: "docker", env: env) else {
            return DockerPollResult(available: false, containers: [])
        }
        let result = runCommandSync(
            executable: dockerPath,
            arguments: ["ps", "-a", "--filter", "status=running", "--filter", "status=paused", "--filter", "status=restarting", "--format", "{{json .}}"],
            workingDirectory: nil,
            env: env,
            timeout: timeout
        )
        guard result.exitCode == 0 else {
            return DockerPollResult(available: false, containers: [])
        }
        let containers = ComposeOverrideGenerator.parseDockerPSLines(result.output)
        return DockerPollResult(available: true, containers: containers)
    }

    static func dockerExecutable(env: [String: String]) throws -> String {
        guard let path = SystemPaths.findExecutable(named: "docker", env: env) else {
            throw RunError.dockerUnavailable
        }
        return path
    }

    /// Ensures `DOCKER_CONFIG` points to a `.docker` directory that contains `cli-plugins`
    /// (needed when `HOME` differs from the user's real passwd home directory).
    static func dockerCommandEnv(from env: [String: String]) -> [String: String] {
        var result = env
        if result["DOCKER_CONFIG"] == nil {
            let fm = FileManager.default
            let currentHomePlugins = (result["HOME"] ?? NSHomeDirectory()) + "/.docker/cli-plugins"
            if !fm.fileExists(atPath: currentHomePlugins) {
                for home in SystemPaths.candidateHomeDirectories() {
                    let candidate = "\(home)/.docker"
                    if fm.fileExists(atPath: "\(candidate)/cli-plugins") {
                        result["DOCKER_CONFIG"] = candidate
                        break
                    }
                }
            }
        }
        return result
    }

    static func composeConfig(
        composeFiles: [String],
        workingDirectory: String,
        env: [String: String]
    ) async throws -> ComposeConfigInfo {
        let dockerPath = try dockerExecutable(env: env)
        let cmdEnv = dockerCommandEnv(from: env)
        var args = ["compose", "--project-directory", workingDirectory]
        for file in composeFiles {
            args.append(contentsOf: ["-f", file])
        }
        args.append(contentsOf: ["config", "--format", "json"])

        let res = await runCommandAsync(
            executable: dockerPath,
            arguments: args,
            workingDirectory: workingDirectory,
            env: cmdEnv,
            timeout: 15.0
        )
        guard res.exitCode == 0 else {
            let msg = Redactor.stripANSI(res.output).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RunError.commandFailed(msg.isEmpty ? "docker compose config failed." : msg)
        }
        guard let data = res.stdout.data(using: .utf8) else {
            throw RunError.commandFailed("Empty output from docker compose config.")
        }
        return try ComposeOverrideGenerator.parseComposeConfigJSON(data)
    }

    static func pauseContainers(_ ids: [String], env: [String: String]) async throws {
        guard !ids.isEmpty else { return }
        let dockerPath = try dockerExecutable(env: env)
        let res = await runCommandAsync(executable: dockerPath, arguments: ["pause"] + ids, workingDirectory: nil, env: dockerCommandEnv(from: env), timeout: 30.0)
        if res.exitCode != 0 {
            throw RunError.commandFailed(formatCommandError(res.output, fallback: "Failed to pause Docker containers."))
        }
    }

    static func unpauseContainers(_ ids: [String], env: [String: String]) async throws {
        guard !ids.isEmpty else { return }
        let dockerPath = try dockerExecutable(env: env)
        let res = await runCommandAsync(executable: dockerPath, arguments: ["unpause"] + ids, workingDirectory: nil, env: dockerCommandEnv(from: env), timeout: 30.0)
        if res.exitCode != 0 {
            throw RunError.commandFailed(formatCommandError(res.output, fallback: "Failed to resume Docker containers."))
        }
    }

    static func stopContainers(_ ids: [String], env: [String: String]) async throws {
        guard !ids.isEmpty else { return }
        let dockerPath = try dockerExecutable(env: env)
        let res = await runCommandAsync(executable: dockerPath, arguments: ["stop"] + ids, workingDirectory: nil, env: dockerCommandEnv(from: env), timeout: 60.0)
        if res.exitCode != 0 {
            throw RunError.commandFailed(formatCommandError(res.output, fallback: "Failed to stop Docker containers."))
        }
    }

    static func containerLogs(containers: [ContainerInfo], lines: Int, env: [String: String], maxBytes: Int = 262_144) async -> String? {
        guard !containers.isEmpty, let dockerPath = SystemPaths.findExecutable(named: "docker", env: env) else {
            return nil
        }
        let perContainerLines = max(1, lines)
        var sections: [String] = []
        var totalBytes = 0

        for container in containers {
            let res = await runCommandAsync(
                executable: dockerPath,
                arguments: ["logs", "--tail", String(perContainerLines), container.id],
                workingDirectory: nil,
                env: env,
                timeout: 10.0,
                maxOutputBytes: maxBytes
            )
            let text = res.output.trimmingCharacters(in: .newlines)
            guard !text.isEmpty else { continue }
            let chunk: String
            if containers.count > 1 {
                let label = container.service ?? container.name
                chunk = "=== \(label) ===\n\(text)"
            } else {
                chunk = text
            }
            totalBytes += chunk.utf8.count
            sections.append(chunk)
            if totalBytes >= maxBytes { break }
        }

        let combined = sections.joined(separator: "\n\n")
        if combined.utf8.count > maxBytes {
            return String(combined.suffix(maxBytes))
        }
        return combined
    }

    static func startDockerEngine(env: [String: String]) async throws {
        if let orbPath = SystemPaths.findExecutable(named: "orb", env: env) {
            let res = await runCommandAsync(executable: orbPath, arguments: ["start"], workingDirectory: nil, env: env, timeout: 60.0)
            if res.exitCode != 0 {
                throw RunError.commandFailed(formatCommandError(res.output, fallback: "Failed to start OrbStack."))
            }
            return
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: "/Applications/OrbStack.app") {
            let res = await runCommandAsync(executable: "/usr/bin/open", arguments: ["-a", "OrbStack"], workingDirectory: nil, env: env, timeout: 15.0)
            if res.exitCode != 0 {
                throw RunError.commandFailed("Failed to open OrbStack.")
            }
            return
        }
        if fm.fileExists(atPath: "/Applications/Docker.app") {
            let res = await runCommandAsync(executable: "/usr/bin/open", arguments: ["-a", "Docker"], workingDirectory: nil, env: env, timeout: 15.0)
            if res.exitCode != 0 {
                throw RunError.commandFailed("Failed to open Docker Desktop.")
            }
            return
        }

        throw RunError.dockerUnavailable
    }

    // MARK: - Subprocess Execution

    struct CommandOutput: Sendable {
        var exitCode: Int32
        var stdout: String
        var stderr: String
        var output: String {
            if stderr.isEmpty { return stdout }
            if stdout.isEmpty { return stderr }
            return stdout + "\n" + stderr
        }
    }

    static func runCommandAsync(
        executable: String,
        arguments: [String],
        workingDirectory: String?,
        env: [String: String],
        timeout: TimeInterval?,
        maxOutputBytes: Int = 512_000
    ) async -> CommandOutput {
        await Task.detached(priority: .userInitiated) {
            runCommandSync(
                executable: executable,
                arguments: arguments,
                workingDirectory: workingDirectory,
                env: env,
                timeout: timeout,
                maxOutputBytes: maxOutputBytes
            )
        }.value
    }

    static func runCommandSync(
        executable: String,
        arguments: [String],
        workingDirectory: String?,
        env: [String: String],
        timeout: TimeInterval?,
        maxOutputBytes: Int = 512_000
    ) -> CommandOutput {
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let devNull = FileHandle(forReadingAtPath: "/dev/null")
        defer { try? devNull?.close() }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.environment = env
        if let workingDirectory {
            proc.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        }
        proc.standardInput = devNull
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let group = DispatchGroup()
        let lock = NSLock()
        var outData = Data()
        var errData = Data()

        func drain(_ handle: FileHandle, into target: @escaping (Data) -> Void) {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                var collected = Data()
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    if collected.count < maxOutputBytes {
                        let remaining = maxOutputBytes - collected.count
                        collected.append(chunk.prefix(remaining))
                    }
                }
                try? handle.close()
                lock.lock()
                target(collected)
                lock.unlock()
                group.leave()
            }
        }

        drain(stdoutPipe.fileHandleForReading) { outData = $0 }
        drain(stderrPipe.fileHandleForReading) { errData = $0 }

        do {
            try proc.run()
        } catch {
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            _ = group.wait(timeout: .now() + 1.0)
            return CommandOutput(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        if let timeout {
            let deadline = Date().addingTimeInterval(timeout)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.03)
            }
            if proc.isRunning {
                proc.terminate()
                Thread.sleep(forTimeInterval: 0.2)
                if proc.isRunning {
                    kill(proc.processIdentifier, SIGKILL)
                }
            }
        }

        proc.waitUntilExit()
        _ = group.wait(timeout: .now() + 2.0)

        lock.lock()
        let finalOut = String(decoding: outData, as: UTF8.self)
        let finalErr = String(decoding: errData, as: UTF8.self)
        lock.unlock()

        return CommandOutput(exitCode: proc.terminationStatus, stdout: finalOut, stderr: finalErr)
    }

    private static func formatCommandError(_ raw: String, fallback: String) -> String {
        let stripped = Redactor.stripANSI(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.isEmpty { return fallback }
        return LogReader.tailLines(of: stripped, count: 15)
    }
}
