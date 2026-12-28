import Foundation
import Darwin
import EskelehModels

struct ProcessStartTime: Codable, Hashable, Sendable {
    var sec: UInt64
    var usec: UInt64
}

struct BasicProcessInfo: Sendable {
    var pid: Int32
    var ppid: Int32
    var status: UInt32
    var comm: String
    var startTime: ProcessStartTime

    var isStopped: Bool {
        status == UInt32(SSTOP)
    }

    var startedAt: Date {
        Date(timeIntervalSince1970: TimeInterval(startTime.sec) + TimeInterval(startTime.usec) / 1_000_000.0)
    }
}

struct ListeningSocket: Hashable, Sendable {
    var hostPort: Int
    var address: String
}

struct InspectedProcess: Sendable {
    var basic: BasicProcessInfo
    var executablePath: String?
    var cwd: String?
    var args: [String]
    var listeningSockets: [ListeningSocket]

    var pid: Int32 { basic.pid }
    var ppid: Int32 { basic.ppid }
}

enum ProcessInspector {

    // MARK: - Low-level libproc / sysctl wrappers

    static func listAllBasicProcesses() -> [Int32: BasicProcessInfo] {
        // proc_listallpids returns the NUMBER of PIDs (not bytes).
        let estimatedCount = Int(proc_listallpids(nil, 0))
        guard estimatedCount > 0 else { return [:] }
        let capacity = max(estimatedCount + 256, 1024)
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualCount = Int(pids.withUnsafeMutableBytes { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            return proc_listallpids(base, Int32(buf.count))
        })
        guard actualCount > 0 else { return [:] }
        let count = min(actualCount, pids.count)

        var result: [Int32: BasicProcessInfo] = [:]
        result.reserveCapacity(count)
        for i in 0..<count {
            let pid = pids[i]
            if pid <= 0 { continue }
            if let info = getBSDInfo(pid: pid) {
                result[pid] = info
            }
        }
        return result
    }

    static func getBSDInfo(pid: Int32) -> BasicProcessInfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard ret == size else { return nil }

        let name = extractCString(info.pbi_name)
        let comm = name.isEmpty ? extractCString(info.pbi_comm) : name

        return BasicProcessInfo(
            pid: Int32(info.pbi_pid),
            ppid: Int32(info.pbi_ppid),
            status: info.pbi_status,
            comm: comm,
            startTime: ProcessStartTime(sec: info.pbi_start_tvsec, usec: info.pbi_start_tvusec)
        )
    }

    static func getStartTime(pid: Int32) -> ProcessStartTime? {
        getBSDInfo(pid: pid)?.startTime
    }

    static func getExecutablePath(pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let ret = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard ret > 0 else { return nil }
        return String(cString: buf)
    }

    static func getWorkingDirectory(pid: Int32) -> String? {
        var vinfo = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let ret = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vinfo, size)
        guard ret == size else { return nil }
        let path = extractCString(vinfo.pvi_cdir.vip_path)
        return path.isEmpty ? nil : path
    }

    static func getProcessArgs(pid: Int32) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: size_t = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return []
        }
        // Cap at 1 MB to avoid pathological allocations
        let cappedSize = min(size, 1_048_576)
        var buffer = [UInt8](repeating: 0, count: cappedSize)
        var readSize = cappedSize
        guard sysctl(&mib, 3, &buffer, &readSize, nil, 0) == 0, readSize > MemoryLayout<Int32>.size else {
            return []
        }

        let argc: Int32 = buffer.withUnsafeBytes { raw in
            raw.load(as: Int32.self)
        }
        guard argc > 0, argc < 4096 else { return [] }

        var idx = MemoryLayout<Int32>.size
        // Skip exec_path (null-terminated)
        while idx < readSize && buffer[idx] != 0 {
            idx += 1
        }
        // Skip trailing null padding bytes after exec_path
        while idx < readSize && buffer[idx] == 0 {
            idx += 1
        }

        var args: [String] = []
        args.reserveCapacity(Int(argc))
        for _ in 0..<argc {
            guard idx < readSize else { break }
            let start = idx
            while idx < readSize && buffer[idx] != 0 {
                idx += 1
            }
            let slice = buffer[start..<idx]
            args.append(String(decoding: slice, as: UTF8.self))
            idx += 1 // skip null terminator
        }
        return args
    }

    static func getListeningTCPSockets(pid: Int32) -> [ListeningSocket] {
        let bufferSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufferSize > 0 else { return [] }

        let fdSize = MemoryLayout<proc_fdinfo>.size
        let capacity = Int(bufferSize) / fdSize + 8
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let actualBytes = fds.withUnsafeMutableBytes { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            return proc_pidinfo(pid, PROC_PIDLISTFDS, 0, base, Int32(buf.count))
        }
        guard actualBytes > 0 else { return [] }
        let count = Int(actualBytes) / fdSize

        var sockets: [ListeningSocket] = []
        let sockInfoSize = Int32(MemoryLayout<socket_fdinfo>.size)

        for i in 0..<count {
            let fd = fds[i]
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { continue }

            var sinfo = socket_fdinfo()
            let ret = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &sinfo, sockInfoSize)
            guard ret == sockInfoSize else { continue }
            guard sinfo.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }

            let tcp = sinfo.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { continue }

            let rawPort = UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)
            let hostPort = Int(UInt16(bigEndian: rawPort))
            guard hostPort > 0 else { continue }

            let address = formatSocketAddress(family: sinfo.psi.soi_family, ini: tcp.tcpsi_ini)
            sockets.append(ListeningSocket(hostPort: hostPort, address: address))
        }
        return sockets
    }

    private static func formatSocketAddress(family: Int32, ini: in_sockinfo) -> String {
        if family == AF_INET {
            var addr = ini.insi_laddr.ina_46.i46a_addr4
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                let str = String(cString: buf)
                return str == "0.0.0.0" ? "*" : str
            }
            return "*"
        } else if family == AF_INET6 {
            var addr = ini.insi_laddr.ina_6
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                let str = String(cString: buf)
                if str == "::" { return "*" }
                if str.hasPrefix("::ffff:") {
                    let mapped = String(str.dropFirst(7))
                    return mapped == "0.0.0.0" ? "*" : mapped
                }
                return str
            }
            return "*"
        }
        return "*"
    }

    private static func extractCString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw -> String in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return "" }
            let len = strnlen(ptr, raw.count)
            let bytes = raw.prefix(len)
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    // MARK: - Tree & Port Helpers

    /// Returns `rootPID` followed by all its descendant PIDs found in `all`.
    static func processTreePIDs(rootPID: Int32, in all: [Int32: BasicProcessInfo]) -> [Int32] {
        var childrenByParent: [Int32: [Int32]] = [:]
        for (pid, info) in all {
            childrenByParent[info.ppid, default: []].append(pid)
        }
        var result: [Int32] = []
        var visited: Set<Int32> = []
        var queue: [Int32] = [rootPID]
        var idx = 0
        while idx < queue.count {
            let current = queue[idx]
            idx += 1
            guard visited.insert(current).inserted else { continue }
            if all[current] != nil {
                result.append(current)
            }
            if let children = childrenByParent[current] {
                for child in children {
                    if !visited.contains(child) {
                        queue.append(child)
                    }
                }
            }
        }
        return result
    }

    /// Combines IPv4/IPv6 duplicates on the same `hostPort`, preferring "*" > "127.0.0.1" > other > "::1".
    static func combinePorts(_ sockets: [ListeningSocket]) -> [PortBinding] {
        var bestByPort: [Int: String] = [:]
        for sock in sockets {
            if let existing = bestByPort[sock.hostPort] {
                if addressPriority(sock.address) > addressPriority(existing) {
                    bestByPort[sock.hostPort] = sock.address
                }
            } else {
                bestByPort[sock.hostPort] = sock.address
            }
        }
        return bestByPort.keys.sorted().compactMap { port in
            guard let addr = bestByPort[port] else { return nil }
            return PortBinding(hostPort: port, containerPort: nil, address: addr)
        }
    }

    private static func addressPriority(_ address: String) -> Int {
        switch address {
        case "*": return 4
        case "127.0.0.1": return 3
        case "::1": return 1
        default: return 2
        }
    }

    // MARK: - Classification & Naming

    private static func isDeveloperRuntimePath(_ path: String) -> Bool {
        path.contains("/Xcode.app/Contents/Developer/") ||
        path.contains("/CommandLineTools/") ||
        path.contains("Python.framework/")
    }

    static func isSystemProcess(executablePath: String?, comm: String, args: [String]) -> Bool {
        let candidatePaths = [executablePath, args.first].compactMap { $0 }
        for path in candidatePaths {
            if isDeveloperRuntimePath(path) {
                return false
            }
            if path.hasPrefix("/System/") ||
               path.hasPrefix("/usr/libexec/") ||
               path.hasPrefix("/usr/sbin/") ||
               path.hasPrefix("/sbin/") ||
               path.hasPrefix("/Library/Apple/") {
                return true
            }
            if path.lowercased().contains(".app/contents/") {
                return true
            }
        }
        let systemComms: Set<String> = [
            "launchd", "ControlCenter", "rapportd", "AirPlayXPCHelper",
            "mDNSResponder", "sharingd", "remotepairingd", "identityservicesd",
            "apsd", "cloudd", "WindowServer", "loginwindow",
            "Google Chrome", "Safari", "Raycast", "OrbStack Helper"
        ]
        if systemComms.contains(comm) {
            return true
        }
        return false
    }

    static func isOrbStackHelper(executablePath: String?, comm: String, args: [String]) -> Bool {
        let lowerComm = comm.lowercased()
        let lowerPath = (executablePath ?? "").lowercased()
        if lowerPath.contains("orbstack") || lowerComm.contains("orbstack") {
            return true
        }
        if lowerPath.contains("com.docker.backend") || lowerPath.contains("vpnkit") {
            return true
        }
        return false
    }

    /// AI coding agents. They often start dev servers, and must survive when such a server is stopped.
    static let agentNames: Set<String> = [
        "claude", "codex", "aider", "copilot", "antigravity", "agy", "gemini", "opencode", "goose", "amp", "crush", "droid"
    ]

    static func isAgent(executablePath: String?, comm: String) -> Bool {
        agentNames.contains(comm.lowercased())
            || agentNames.contains(((executablePath ?? "") as NSString).lastPathComponent.lowercased())
    }

    /// Runners that wrap a dev server. Only these are climbed when looking for the root of a server Eskeleh
    /// did not start, so an unknown parent is never paused or stopped along with it.
    private static let runnerNames: Set<String> = [
        "node", "npm", "npx", "pnpm", "yarn", "corepack", "bun", "bunx", "deno", "turbo", "nx", "tsx", "nodemon", "esbuild",
        "sh", "bash", "zsh", "dash", "make", "gmake", "just", "task", "env", "dotenv", "time",
        "go", "air", "cargo", "cargo-watch", "python", "uv", "poetry", "pipenv", "uvicorn", "gunicorn", "flask",
        "ruby", "bundle", "rails", "foreman", "overmind", "php", "composer", "java", "gradle", "mvn", "dotnet",
    ]

    static func isRunner(executablePath: String?, comm: String) -> Bool {
        [comm, ((executablePath ?? "") as NSString).lastPathComponent].contains { raw in
            let name = raw.lowercased()
            return runnerNames.contains(name) || name.hasPrefix("python3") || name.hasPrefix("node-v")
        }
    }

    /// Processes that must NEVER become the root PID of an external project session.
    static func isShellOrContainerBoundary(pid: Int32, executablePath: String?, comm: String, args: [String]) -> Bool {
        if pid <= 1 { return true }
        let lowerComm = comm.lowercased()
        let lowerPath = (executablePath ?? "").lowercased()
        let baseExec = (executablePath as NSString?)?.lastPathComponent.lowercased() ?? lowerComm

        // GUI apps, terminals, IDEs (excluding developer CLI runtimes inside Xcode.app/Contents/Developer or Python.framework)
        let isDevRuntime = executablePath.map { isDeveloperRuntimePath($0) } ?? false
        if !isDevRuntime && (lowerPath.contains(".app/contents/") || lowerPath.hasPrefix("/system/") || lowerPath.hasPrefix("/usr/libexec/")) {
            return true
        }

        // Terminal multiplexers, ssh, login, editors, AI agents
        let boundaryNames: Set<String> = [
            "launchd", "login", "sshd", "tmux", "screen",
            "terminal", "iterm2", "ghostty", "warp", "alacritty", "kitty", "wezterm-gui", "wezterm",
            "code", "code helper", "cursor", "zed", "xcode", "electron",
            "t3-code", "t3code"
        ]
        if agentNames.contains(lowerComm) || agentNames.contains(baseExec) { return true }
        if boundaryNames.contains(lowerComm) || boundaryNames.contains(baseExec) {
            return true
        }

        // Interactive / login shells (e.g., `-zsh`, `zsh`, `zsh -l`, `bash -i`),
        // but NOT non-interactive `sh -c <cmd>` or `zsh -c <cmd>` which are part of a script tree.
        let shellNames: Set<String> = ["zsh", "-zsh", "bash", "-bash", "sh", "-sh", "fish", "-fish", "tcsh", "csh", "dash", "ksh"]
        if shellNames.contains(lowerComm) || shellNames.contains(baseExec) {
            let isNonInteractiveCmd = args.dropFirst().contains { arg in
                arg == "-c" || arg == "-lc" || arg == "-ic" || arg == "-ilc"
            }
            if !isNonInteractiveCmd {
                return true
            }
        }

        // Also check if a node/bun process is running a known AI agent CLI
        if ["node", "bun", "deno"].contains(baseExec) {
            let joined = args.dropFirst().prefix(3).joined(separator: " ").lowercased()
            let agentMarkers = ["@anthropic-ai/claude-code", "claude-code", "@openai/codex", "/codex", "antigravity", "t3-code"]
            if agentMarkers.contains(where: { joined.contains($0) }) {
                return true
            }
        }

        return false
    }

    static func deriveNiceName(comm: String, executablePath: String?, args: [String]) -> String {
        let baseExec = (executablePath as NSString?)?.lastPathComponent ?? comm
        let lowerExec = baseExec.lowercased()

        // Python: python3 -m http.server 8000 -> "http.server", python3 app.py -> "app.py"
        if lowerExec == "python" || lowerExec.hasPrefix("python3") || lowerExec.hasPrefix("python2") {
            let tail = Array(args.dropFirst())
            var i = 0
            while i < tail.count {
                let arg = tail[i]
                if arg == "-m", i + 1 < tail.count {
                    return tail[i + 1]
                }
                if arg == "-c" {
                    return "python"
                }
                if arg.hasPrefix("-") {
                    i += 1
                    continue
                }
                let scriptName = (arg as NSString).lastPathComponent
                if scriptName == "manage.py", i + 1 < tail.count {
                    return "django \(tail[i + 1])"
                }
                return scriptName.isEmpty ? baseExec : scriptName
            }
            return baseExec
        }

        // Node / Bun / Deno / tsx
        if ["node", "bun", "deno", "tsx", "ts-node"].contains(lowerExec) {
            if let nice = deriveJSRuntimeName(runtime: lowerExec, args: Array(args.dropFirst())) {
                return nice
            }
            return baseExec
        }

        // Java: java -jar foo.jar -> "foo"
        if lowerExec == "java" {
            let tail = Array(args.dropFirst())
            if let jarIdx = tail.firstIndex(of: "-jar"), jarIdx + 1 < tail.count {
                let jarName = (tail[jarIdx + 1] as NSString).lastPathComponent
                return jarName.hasSuffix(".jar") ? String(jarName.dropLast(4)) : jarName
            }
        }

        // Ruby / PHP
        if lowerExec == "ruby" || lowerExec == "php" {
            if let firstScript = args.dropFirst().first(where: { !$0.hasPrefix("-") }) {
                let name = (firstScript as NSString).lastPathComponent
                if !name.isEmpty { return name }
            }
        }

        // If comm looks truncated (15-16 chars) and executable basename is fuller, use basename
        if !baseExec.isEmpty && baseExec.count > comm.count && baseExec.hasPrefix(comm) {
            return baseExec
        }
        return comm.isEmpty ? baseExec : comm
    }

    private static func deriveJSRuntimeName(runtime: String, args: [String]) -> String? {
        let subcommands: Set<String> = ["dev", "start", "serve", "preview", "watch", "run", "build"]
        let flagsWithValue: Set<String> = [
            "-r", "--require", "--import", "--loader", "--experimental-loader",
            "-e", "--eval", "-p", "--print", "--conditions", "-C", "--env-file", "--cwd"
        ]

        var i = 0
        while i < args.count {
            let arg = args[i]
            if flagsWithValue.contains(arg) {
                i += 2
                continue
            }
            if arg.hasPrefix("-") {
                i += 1
                continue
            }

            // Found the primary script/subcommand
            let nextArg = (i + 1 < args.count) ? args[i + 1] : nil

            // e.g. `bun run dev` or `deno task dev`
            if (arg == "run" || arg == "task"), let script = nextArg, !script.hasPrefix("-") {
                return "\(runtime) \(script)"
            }

            // Check node_modules/.bin/<tool> (handling symlinks like node_modules/.bin/../vite/bin/vite.js)
            if let range = arg.range(of: "node_modules/.bin/") {
                let tail = String(arg[range.upperBound...])
                let tool = tail.contains("/")
                    ? stripJSExtension((tail as NSString).lastPathComponent)
                    : stripJSExtension(tail)
                if let next = nextArg, subcommands.contains(next) {
                    return "\(tool) \(next)"
                }
                return tool
            }

            // Check node_modules/<pkg>/...
            if let range = arg.range(of: "node_modules/") {
                let remainder = String(arg[range.upperBound...])
                let parts = remainder.split(separator: "/").map(String.init)
                let pkgName: String
                if parts.first?.hasPrefix("@") == true, parts.count >= 2 {
                    pkgName = parts[1]
                } else if let first = parts.first {
                    pkgName = first
                } else {
                    pkgName = (arg as NSString).lastPathComponent
                }
                let cleaned = stripJSExtension(pkgName)
                if let next = nextArg, subcommands.contains(next) {
                    return "\(cleaned) \(next)"
                }
                return cleaned
            }

            // Generic local script
            let fileName = (arg as NSString).lastPathComponent
            let cleaned = stripJSExtension(fileName)
            if ["index", "main", "server", "cli", "bin"].contains(cleaned.lowercased()) {
                let parent = ((arg as NSString).deletingLastPathComponent as NSString).lastPathComponent
                if !parent.isEmpty && parent != "." && parent != "dist" && parent != "build" && parent != "src" {
                    return parent
                }
            }
            if let next = nextArg, subcommands.contains(next), !cleaned.contains(".") {
                return "\(cleaned) \(next)"
            }
            return cleaned.isEmpty ? nil : cleaned
        }
        return nil
    }

    private static func stripJSExtension(_ name: String) -> String {
        for ext in [".mjs", ".cjs", ".js", ".ts", ".mts", ".cts"] {
            if name.hasSuffix(ext) {
                return String(name.dropLast(ext.count))
            }
        }
        return name
    }

    // MARK: - Snapshot Inspection

    struct RawProcessSnapshot: Sendable {
        var allBasic: [Int32: BasicProcessInfo]
        var detailed: [Int32: InspectedProcess]
        var listeningPIDs: [Int32]
    }

    /// Fast full-machine process & listening-socket inspection.
    /// Only fetches expensive info (cwd, args, execPath) for listening processes, their ancestors, and `extraPIDs`.
    static func captureSnapshot(extraPIDs: Set<Int32> = []) -> RawProcessSnapshot {
        let allBasic = listAllBasicProcesses()

        // Pass 1: find all processes with listening TCP sockets
        var socketsByPID: [Int32: [ListeningSocket]] = [:]
        var listeningPIDs: [Int32] = []

        for (pid, _) in allBasic {
            let sockets = getListeningTCPSockets(pid: pid)
            if !sockets.isEmpty {
                socketsByPID[pid] = sockets
                listeningPIDs.append(pid)
            }
        }

        // Collect all PIDs that need detailed inspection:
        // listening processes + their ancestor chains + extraPIDs (managed roots & their descendants)
        var pidsToInspect: Set<Int32> = extraPIDs
        for pid in listeningPIDs {
            var current = pid
            var depth = 0
            while current > 1 && depth < 32 {
                if !pidsToInspect.insert(current).inserted {
                    break
                }
                guard let info = allBasic[current] else { break }
                current = info.ppid
                depth += 1
            }
        }

        var detailed: [Int32: InspectedProcess] = [:]
        detailed.reserveCapacity(pidsToInspect.count)
        for pid in pidsToInspect {
            guard let basic = allBasic[pid] else { continue }
            let execPath = getExecutablePath(pid: pid)
            let cwd = getWorkingDirectory(pid: pid)
            let args = getProcessArgs(pid: pid)
            let sockets = socketsByPID[pid] ?? []
            detailed[pid] = InspectedProcess(
                basic: basic,
                executablePath: execPath,
                cwd: cwd,
                args: args,
                listeningSockets: sockets
            )
        }

        return RawProcessSnapshot(allBasic: allBasic, detailed: detailed, listeningPIDs: listeningPIDs)
    }
}
