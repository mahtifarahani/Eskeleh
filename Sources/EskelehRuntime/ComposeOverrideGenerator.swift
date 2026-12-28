import Foundation
import EskelehModels

struct DockerContainerPort: Hashable, Sendable {
    var hostPort: Int
    var containerPort: Int
    var address: String
    var protocolName: String
}

struct DockerContainer: Hashable, Sendable {
    var id: String
    var name: String
    var image: String
    var state: RunState
    var composeProject: String?
    var composeService: String?
    var composeWorkingDir: String?
    var composeConfigFiles: [String]
    var ports: [DockerContainerPort]
    var startedAt: Date?
}

struct ComposePublishedPort: Hashable, Sendable {
    var target: Int
    var published: String?
    var hostIP: String?
    var protocolName: String
    var mode: String?

    init(target: Int, published: String?, hostIP: String? = nil, protocolName: String = "tcp", mode: String? = nil) {
        self.target = target
        self.published = published
        self.hostIP = hostIP
        self.protocolName = protocolName
        self.mode = mode
    }
}

struct ComposeConfigInfo: Sendable {
    var projectName: String
    var servicePorts: [String: [ComposePublishedPort]]
}

enum ComposeOverrideGenerator {

    private static let defaultComposeFilenames: Set<String> = [
        "docker-compose.yml",
        "docker-compose.yaml",
        "compose.yml",
        "compose.yaml"
    ]

    /// Returns the list of `-f` compose files to pass to `docker compose`.
    /// When `baseFile` is one of the default filenames, automatically appends the matching
    /// override file (`docker-compose.override.yml`/`.yaml` or `compose.override.yml`/`.yaml`) if it exists.
    static func resolveComposeFiles(
        baseFile: String,
        workingDirectory: String,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> [String] {
        var files = [baseFile]
        let fileName = (baseFile as NSString).lastPathComponent
        guard defaultComposeFilenames.contains(fileName) else {
            return files
        }

        let candidates: [String]
        if fileName.hasPrefix("docker-compose.") {
            candidates = ["docker-compose.override.yml", "docker-compose.override.yaml"]
        } else {
            candidates = ["compose.override.yml", "compose.override.yaml"]
        }

        for candidate in candidates {
            let full = (workingDirectory as NSString).appendingPathComponent(candidate)
            if fileExists(full) {
                files.append(full)
                break
            }
        }
        return files
    }

    /// Parses the JSON output of `docker compose config --format json`.
    static func parseComposeConfigJSON(_ data: Data) throws -> ComposeConfigInfo {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RunError.commandFailed("Invalid JSON returned by docker compose config.")
        }
        let projectName = (root["name"] as? String) ?? ""
        var servicePorts: [String: [ComposePublishedPort]] = [:]

        if let services = root["services"] as? [String: Any] {
            for (serviceName, rawService) in services {
                guard let serviceDict = rawService as? [String: Any],
                      let rawPorts = serviceDict["ports"] as? [[String: Any]] else {
                    continue
                }
                var parsedPorts: [ComposePublishedPort] = []
                for p in rawPorts {
                    guard let target = intValue(p["target"]) else { continue }
                    let published: String?
                    if let pubStr = p["published"] as? String, !pubStr.isEmpty {
                        published = pubStr
                    } else if let pubInt = intValue(p["published"]) {
                        published = String(pubInt)
                    } else {
                        published = nil
                    }
                    let hostIP = (p["host_ip"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    let proto = (p["protocol"] as? String) ?? "tcp"
                    let mode = (p["mode"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    parsedPorts.append(ComposePublishedPort(
                        target: target,
                        published: published,
                        hostIP: hostIP,
                        protocolName: proto,
                        mode: mode
                    ))
                }
                servicePorts[serviceName] = parsedPorts
            }
        }

        return ComposeConfigInfo(projectName: projectName, servicePorts: servicePorts)
    }

    /// Generates a compose override YAML using `ports: !override` that remaps ONLY `targetContainerPort`
    /// to `newHostPort` while preserving all other published ports of `service`.
    static func generateOverrideYAML(
        service: String,
        targetContainerPort: Int,
        newHostPort: Int,
        existingPorts: [ComposePublishedPort]
    ) throws -> String {
        try PortValidator.validate(newHostPort)
        try PortValidator.validate(targetContainerPort)

        var outputPorts: [ComposePublishedPort] = []
        var replaced = false

        for port in existingPorts {
            if port.target == targetContainerPort && !replaced {
                outputPorts.append(ComposePublishedPort(
                    target: port.target,
                    published: String(newHostPort),
                    hostIP: port.hostIP,
                    protocolName: port.protocolName,
                    mode: port.mode
                ))
                replaced = true
            } else {
                outputPorts.append(port)
            }
        }

        if !replaced {
            outputPorts.append(ComposePublishedPort(
                target: targetContainerPort,
                published: String(newHostPort),
                hostIP: nil,
                protocolName: "tcp",
                mode: nil
            ))
        }

        var lines: [String] = []
        lines.append("services:")
        lines.append("  \(yamlQuoteIfNeeded(service)):")
        lines.append("    ports: !override")
        for p in outputPorts {
            lines.append("      - target: \(p.target)")
            if let published = p.published {
                lines.append("        published: \"\(published)\"")
            }
            if let hostIP = p.hostIP {
                lines.append("        host_ip: \"\(hostIP)\"")
            }
            lines.append("        protocol: \(p.protocolName)")
            if let mode = p.mode {
                lines.append("        mode: \(mode)")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// Parses Docker Engine HTTP API `/containers/json` response.
    static func parseDockerAPIContainersJSON(_ data: Data) throws -> [DockerContainer] {
        guard let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw RunError.commandFailed("Unexpected JSON from Docker Engine API.")
        }

        var result: [DockerContainer] = []
        result.reserveCapacity(array.count)

        for item in array {
            guard let fullID = item["Id"] as? String, !fullID.isEmpty else { continue }
            let rawState = (item["State"] as? String)?.lowercased() ?? ""
            guard let runState = mapDockerState(rawState) else { continue }

            let shortID = String(fullID.prefix(12))
            let names = (item["Names"] as? [String]) ?? []
            let cleanName = (names.first ?? shortID).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let image = (item["Image"] as? String) ?? ""
            let labels = (item["Labels"] as? [String: String]) ?? [:]

            let composeProject = labels["com.docker.compose.project"].flatMap { $0.isEmpty ? nil : $0 }
            let composeService = labels["com.docker.compose.service"].flatMap { $0.isEmpty ? nil : $0 }
            let composeWorkingDir = labels["com.docker.compose.project.working_dir"].flatMap { $0.isEmpty ? nil : $0 }
            let composeConfigFiles: [String] = (labels["com.docker.compose.project.config_files"] ?? "")
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }

            var ports: [DockerContainerPort] = []
            if let rawPorts = item["Ports"] as? [[String: Any]] {
                for p in rawPorts {
                    guard let pubPort = intValue(p["PublicPort"]), pubPort > 0,
                          let privPort = intValue(p["PrivatePort"]), privPort > 0 else {
                        continue
                    }
                    let ip = (p["IP"] as? String) ?? "0.0.0.0"
                    let normalizedIP = normalizeDockerIP(ip)
                    let proto = (p["Type"] as? String) ?? "tcp"
                    if proto == "tcp" {
                        ports.append(DockerContainerPort(
                            hostPort: pubPort,
                            containerPort: privPort,
                            address: normalizedIP,
                            protocolName: proto
                        ))
                    }
                }
            }

            let startedAt: Date? = intValue(item["Created"]).map { Date(timeIntervalSince1970: TimeInterval($0)) }

            result.append(DockerContainer(
                id: shortID,
                name: cleanName,
                image: image,
                state: runState,
                composeProject: composeProject,
                composeService: composeService,
                composeWorkingDir: composeWorkingDir,
                composeConfigFiles: composeConfigFiles,
                ports: ports,
                startedAt: startedAt
            ))
        }

        return result
    }

    /// Parses newline-delimited JSON from `docker ps --format '{{json .}}'` (CLI fallback).
    static func parseDockerPSLines(_ output: String) -> [DockerContainer] {
        var result: [DockerContainer] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            guard let id = obj["ID"] as? String, !id.isEmpty else { continue }
            let rawState = (obj["State"] as? String)?.lowercased() ?? ""
            guard let runState = mapDockerState(rawState) else { continue }

            let name = ((obj["Names"] as? String) ?? id).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let image = (obj["Image"] as? String) ?? ""
            let labelsStr = (obj["Labels"] as? String) ?? ""
            let labels = parseCommaLabels(labelsStr)

            let composeProject = labels["com.docker.compose.project"].flatMap { $0.isEmpty ? nil : $0 }
            let composeService = labels["com.docker.compose.service"].flatMap { $0.isEmpty ? nil : $0 }
            let composeWorkingDir = labels["com.docker.compose.project.working_dir"].flatMap { $0.isEmpty ? nil : $0 }
            let composeConfigFiles = (labels["com.docker.compose.project.config_files"] ?? "")
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }

            let portsStr = (obj["Ports"] as? String) ?? ""
            let ports = parseDockerPSPorts(portsStr)

            result.append(DockerContainer(
                id: String(id.prefix(12)),
                name: name,
                image: image,
                state: runState,
                composeProject: composeProject,
                composeService: composeService,
                composeWorkingDir: composeWorkingDir,
                composeConfigFiles: composeConfigFiles,
                ports: ports,
                startedAt: nil
            ))
        }
        return result
    }

    /// Parses `docker ps` Ports strings like `0.0.0.0:8080->80/tcp, [::]:8080->80/tcp, 127.0.0.1:5432->5432/tcp`.
    static func parseDockerPSPorts(_ raw: String) -> [DockerContainerPort] {
        var result: [DockerContainerPort] = []
        for entry in raw.split(separator: ",") {
            let trimmed = entry.trimmingCharacters(in: .whitespaces)
            guard let arrowRange = trimmed.range(of: "->") else { continue }
            let hostPart = String(trimmed[..<arrowRange.lowerBound])
            let containerPart = String(trimmed[arrowRange.upperBound...])

            let containerPieces = containerPart.split(separator: "/")
            guard let containerPortStr = containerPieces.first,
                  let containerPort = Int(containerPortStr) else { continue }
            let proto = containerPieces.count > 1 ? String(containerPieces[1]) : "tcp"
            guard proto == "tcp" else { continue }

            guard let lastColon = hostPart.lastIndex(of: ":") else { continue }
            let ipRaw = String(hostPart[..<lastColon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            let portStr = String(hostPart[hostPart.index(after: lastColon)...])
            guard let hostPort = Int(portStr), hostPort > 0 else { continue }

            result.append(DockerContainerPort(
                hostPort: hostPort,
                containerPort: containerPort,
                address: normalizeDockerIP(ipRaw),
                protocolName: proto
            ))
        }
        return result
    }

    static func combineContainerPorts(_ ports: [DockerContainerPort]) -> [PortBinding] {
        struct Key: Hashable {
            var hostPort: Int
            var containerPort: Int
        }
        var bestByKey: [Key: String] = [:]
        for p in ports {
            let key = Key(hostPort: p.hostPort, containerPort: p.containerPort)
            if let existing = bestByKey[key] {
                if addressPriority(p.address) > addressPriority(existing) {
                    bestByKey[key] = p.address
                }
            } else {
                bestByKey[key] = p.address
            }
        }
        return bestByKey.keys
            .sorted { ($0.hostPort, $0.containerPort) < ($1.hostPort, $1.containerPort) }
            .compactMap { key in
                guard let addr = bestByKey[key] else { return nil }
                return PortBinding(hostPort: key.hostPort, containerPort: key.containerPort, address: addr)
            }
    }

    // MARK: - Helpers

    private static func mapDockerState(_ raw: String) -> RunState? {
        switch raw {
        case "running": return .running
        case "paused": return .paused
        case "restarting": return .starting
        default: return nil
        }
    }

    private static func normalizeDockerIP(_ ip: String) -> String {
        switch ip {
        case "", "0.0.0.0", "::", "[::]": return "*"
        default: return ip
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

    private static func parseCommaLabels(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        guard !raw.isEmpty else { return result }
        for pair in raw.split(separator: ",") {
            if let eq = pair.firstIndex(of: "=") {
                let k = String(pair[..<eq])
                let v = String(pair[pair.index(after: eq)...])
                result[k] = v
            }
        }
        return result
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let n = any as? Int { return n }
        if let n = any as? Int64 { return Int(n) }
        if let n = any as? Double { return Int(n) }
        if let s = any as? String { return Int(s) }
        return nil
    }

    private static func yamlQuoteIfNeeded(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        if !value.isEmpty && value.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            return value
        }
        let escaped = value.replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
