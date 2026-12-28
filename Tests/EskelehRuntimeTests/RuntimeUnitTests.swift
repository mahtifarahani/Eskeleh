import XCTest
@testable import EskelehRuntime
import EskelehModels

final class RuntimeUnitTests: XCTestCase {

    // MARK: - Path Boundary Matching

    func testPathBoundaryMatching() {
        XCTAssertTrue(PathMatcher.isPath("/workspace/acme-web", inside: "/workspace/acme-web"))
        XCTAssertTrue(PathMatcher.isPath("/workspace/acme-web/packages/ui", inside: "/workspace/acme-web"))
        XCTAssertFalse(PathMatcher.isPath("/workspace/acme-website", inside: "/workspace/acme-web"))
        XCTAssertFalse(PathMatcher.isPath("/workspace/acme-web-v2/src", inside: "/workspace/acme-web"))
    }

    func testLongestMatchingProject() {
        let parent = Project(name: "monorepo", path: "/workspace/monorepo", tech: .turbo, targets: [])
        let nested = Project(name: "web", path: "/workspace/monorepo/apps/web", tech: .next, targets: [])
        let sibling = Project(name: "website", path: "/workspace/monorepo/apps/website", tech: .vite, targets: [])

        let projects = [parent, nested, sibling]

        XCTAssertEqual(PathMatcher.longestMatchingProject(for: "/workspace/monorepo/apps/web/src", in: projects)?.id, nested.id)
        XCTAssertEqual(PathMatcher.longestMatchingProject(for: "/workspace/monorepo/apps/website", in: projects)?.id, sibling.id)
        XCTAssertEqual(PathMatcher.longestMatchingProject(for: "/workspace/monorepo/packages/shared", in: projects)?.id, parent.id)
        XCTAssertNil(PathMatcher.longestMatchingProject(for: "/workspace/other", in: projects))
    }

    // MARK: - Port Validation & Local Strategy

    func testPortValidation() {
        XCTAssertNoThrow(try PortValidator.validate(1))
        XCTAssertNoThrow(try PortValidator.validate(3000))
        XCTAssertNoThrow(try PortValidator.validate(65535))

        XCTAssertThrowsError(try PortValidator.validate(0))
        XCTAssertThrowsError(try PortValidator.validate(-42))
        XCTAssertThrowsError(try PortValidator.validate(65536))
    }

    func testLocalPortStrategies() throws {
        let baseEnv = ["PATH": "/usr/bin:/bin"]

        let envResult = try PortValidator.applyLocalPortStrategy(
            command: "pnpm run dev",
            strategy: .environment("PORT"),
            port: 4100,
            baseEnv: baseEnv
        )
        XCTAssertEqual(envResult.command, "pnpm run dev")
        XCTAssertEqual(envResult.env["PORT"], "4100")

        let envTemplateResult = try PortValidator.applyLocalPortStrategy(
            command: "go run .",
            strategy: .environment("HTTP_ADDR=:{port}"),
            port: 4000,
            baseEnv: baseEnv
        )
        XCTAssertEqual(envTemplateResult.command, "go run .")
        XCTAssertEqual(envTemplateResult.env["HTTP_ADDR"], ":4000")

        let argResult = try PortValidator.applyLocalPortStrategy(
            command: "vite",
            strategy: .appendArgument(" --port {port}"),
            port: 5175,
            baseEnv: baseEnv
        )
        XCTAssertEqual(argResult.command, "vite --port 5175")

        // Nil port leaves command untouched even if strategy is unsupported
        let defaultResult = try PortValidator.applyLocalPortStrategy(
            command: "custom-server",
            strategy: .unsupported(reason: "Hardcoded port"),
            port: nil,
            baseEnv: baseEnv
        )
        XCTAssertEqual(defaultResult.command, "custom-server")

        // Explicit port with unsupported throws portNotChangeable
        XCTAssertThrowsError(try PortValidator.applyLocalPortStrategy(
            command: "custom-server",
            strategy: .unsupported(reason: "Hardcoded port"),
            port: 8080,
            baseEnv: baseEnv
        )) { error in
            XCTAssertEqual(error as? RunError, .portNotChangeable(reason: "Hardcoded port"))
        }
    }

    // MARK: - Redaction & ANSI Stripping

    func testArgumentRedaction() {
        let args = [
            "node", "server.js",
            "--api-key=super-secret-123",
            "--token", "tok_live_abc",
            "DB_PASSWORD=hunter2",
            "--url=postgres://admin:topsecret@localhost:5432/app",
            "--port", "3000",
            "--hotkey=cmd+k"
        ]
        let redacted = Redactor.redactArguments(args)
        XCTAssertEqual(redacted, [
            "node", "server.js",
            "--api-key=[REDACTED]",
            "--token", "[REDACTED]",
            "DB_PASSWORD=[REDACTED]",
            "--url=postgres://admin:[REDACTED]@localhost:5432/app",
            "--port", "3000",
            "--hotkey=cmd+k"
        ])
    }

    func testStripANSI() {
        let colored = "\u{1B}[31mError:\u{1B}[0m failed on port \u{1B}[1;33m3000\u{1B}[0m"
        XCTAssertEqual(Redactor.stripANSI(colored), "Error: failed on port 3000")
    }

    // MARK: - Compose File Resolution & Override Generation

    func testResolveComposeFilesWithDefaultOverride() {
        let existing: Set<String> = [
            "/workspace/demo/docker-compose.yml",
            "/workspace/demo/docker-compose.override.yml"
        ]
        let files = ComposeOverrideGenerator.resolveComposeFiles(
            baseFile: "/workspace/demo/docker-compose.yml",
            workingDirectory: "/workspace/demo",
            fileExists: { existing.contains($0) }
        )
        XCTAssertEqual(files, [
            "/workspace/demo/docker-compose.yml",
            "/workspace/demo/docker-compose.override.yml"
        ])

        // Non-default filename must NOT auto-add override
        let customFiles = ComposeOverrideGenerator.resolveComposeFiles(
            baseFile: "/workspace/demo/docker-compose.dev.yml",
            workingDirectory: "/workspace/demo",
            fileExists: { existing.contains($0) }
        )
        XCTAssertEqual(customFiles, ["/workspace/demo/docker-compose.dev.yml"])
    }

    func testComposeConfigParsingAndOverrideGeneration() throws {
        let json = """
        {
          "name": "acme-stack",
          "services": {
            "web": {
              "ports": [
                { "mode": "ingress", "target": 3000, "published": "3000", "protocol": "tcp" },
                { "mode": "ingress", "target": 9229, "published": "9229", "host_ip": "127.0.0.1", "protocol": "tcp" }
              ]
            }
          }
        }
        """
        let config = try ComposeOverrideGenerator.parseComposeConfigJSON(Data(json.utf8))
        XCTAssertEqual(config.projectName, "acme-stack")
        XCTAssertEqual(config.servicePorts["web"]?.count, 2)

        let yaml = try ComposeOverrideGenerator.generateOverrideYAML(
            service: "web",
            targetContainerPort: 3000,
            newHostPort: 4500,
            existingPorts: config.servicePorts["web"] ?? []
        )

        XCTAssertTrue(yaml.contains("ports: !override"))
        XCTAssertTrue(yaml.contains("target: 3000"))
        XCTAssertTrue(yaml.contains("published: \"4500\""))
        // Other published port must be preserved
        XCTAssertTrue(yaml.contains("target: 9229"))
        XCTAssertTrue(yaml.contains("published: \"9229\""))
        XCTAssertTrue(yaml.contains("host_ip: \"127.0.0.1\""))
    }

    // MARK: - Docker Container Parsing

    func testDockerAPIContainerParsing() throws {
        let json = """
        [
          {
            "Id": "abcdef1234567890fedcba",
            "Names": ["/acme-api-1"],
            "Image": "acme/api:latest",
            "State": "running",
            "Created": 1735000000,
            "Ports": [
              { "IP": "0.0.0.0", "PrivatePort": 8080, "PublicPort": 18080, "Type": "tcp" },
              { "IP": "::", "PrivatePort": 8080, "PublicPort": 18080, "Type": "tcp" }
            ],
            "Labels": {
              "com.docker.compose.project": "acme",
              "com.docker.compose.service": "api",
              "com.docker.compose.project.working_dir": "/workspace/acme",
              "com.docker.compose.project.config_files": "/workspace/acme/docker-compose.yml"
            }
          },
          {
            "Id": "11112222333344445555",
            "Names": ["/standalone-cache"],
            "Image": "redis:7",
            "State": "paused",
            "Created": 1735000100,
            "Ports": [
              { "IP": "127.0.0.1", "PrivatePort": 6379, "PublicPort": 6379, "Type": "tcp" }
            ],
            "Labels": {}
          },
          {
            "Id": "99998888777766665555",
            "Names": ["/exited-job"],
            "Image": "alpine:latest",
            "State": "exited",
            "Created": 1735000200,
            "Ports": [],
            "Labels": {}
          }
        ]
        """

        let containers = try ComposeOverrideGenerator.parseDockerAPIContainersJSON(Data(json.utf8))
        XCTAssertEqual(containers.count, 2)

        let api = containers[0]
        XCTAssertEqual(api.id, "abcdef123456")
        XCTAssertEqual(api.name, "acme-api-1")
        XCTAssertEqual(api.state, .running)
        XCTAssertEqual(api.composeProject, "acme")
        XCTAssertEqual(api.composeService, "api")
        XCTAssertEqual(api.composeWorkingDir, "/workspace/acme")
        XCTAssertEqual(api.composeConfigFiles, ["/workspace/acme/docker-compose.yml"])

        let combined = ComposeOverrideGenerator.combineContainerPorts(api.ports)
        XCTAssertEqual(combined, [PortBinding(hostPort: 18080, containerPort: 8080, address: "*")])

        let cache = containers[1]
        XCTAssertEqual(cache.state, .paused)
        XCTAssertNil(cache.composeProject)
    }

    func testDockerPSLineParsing() {
        let line = """
        {"ID":"abc123def456","Names":"demo-web-1","Image":"nginx:alpine","State":"running","Ports":"0.0.0.0:8088->80/tcp, [::]:8088->80/tcp","Labels":"com.docker.compose.project=demo,com.docker.compose.service=web"}
        """
        let containers = ComposeOverrideGenerator.parseDockerPSLines(line)
        XCTAssertEqual(containers.count, 1)
        XCTAssertEqual(containers[0].composeProject, "demo")
        XCTAssertEqual(containers[0].composeService, "web")
        let ports = ComposeOverrideGenerator.combineContainerPorts(containers[0].ports)
        XCTAssertEqual(ports, [PortBinding(hostPort: 8088, containerPort: 80, address: "*")])
    }

    // MARK: - Nice Names & Port Deduplication & Shell Env Parsing

    func testNiceNameDerivation() {
        XCTAssertEqual(
            ProcessInspector.deriveNiceName(
                comm: "node",
                executablePath: "/usr/local/bin/node",
                args: ["node", "/workspace/app/node_modules/.bin/vite", "--port", "5173"]
            ),
            "vite"
        )
        XCTAssertEqual(
            ProcessInspector.deriveNiceName(
                comm: "node",
                executablePath: "/usr/local/bin/node",
                args: ["node", "/workspace/app/node_modules/.bin/../vite/bin/vite.js", "--port", "5173"]
            ),
            "vite"
        )
        XCTAssertEqual(
            ProcessInspector.deriveNiceName(
                comm: "node",
                executablePath: "/usr/local/bin/node",
                args: ["node", "/workspace/app/node_modules/next/dist/bin/next", "dev"]
            ),
            "next dev"
        )
        XCTAssertEqual(
            ProcessInspector.deriveNiceName(
                comm: "python3",
                executablePath: "/usr/bin/python3",
                args: ["python3", "-m", "http.server", "8000"]
            ),
            "http.server"
        )
        XCTAssertEqual(
            ProcessInspector.deriveNiceName(
                comm: "bun",
                executablePath: "/opt/homebrew/bin/bun",
                args: ["bun", "run", "dev"]
            ),
            "bun dev"
        )
    }

    func testCombineLocalPorts() {
        let sockets = [
            ListeningSocket(hostPort: 3000, address: "::1"),
            ListeningSocket(hostPort: 3000, address: "127.0.0.1"),
            ListeningSocket(hostPort: 8080, address: "*"),
            ListeningSocket(hostPort: 8080, address: "127.0.0.1")
        ]
        let combined = ProcessInspector.combinePorts(sockets)
        XCTAssertEqual(combined, [
            PortBinding(hostPort: 3000, containerPort: nil, address: "127.0.0.1"),
            PortBinding(hostPort: 8080, containerPort: nil, address: "*")
        ])
    }

    func testMarkedEnvParsing() {
        let raw = Data("motd noise\n__START__FOO=bar\0PATH=/opt/homebrew/bin:/usr/bin\0__END__trailing".utf8)
        let parsed = ShellEnvironmentProvider.parseMarkedEnv(raw, startMarker: "__START__", endMarker: "__END__")
        XCTAssertEqual(parsed?["FOO"], "bar")
        XCTAssertEqual(parsed?["PATH"], "/opt/homebrew/bin:/usr/bin")
    }

    func testOnlyKnownRunnersAreClimbedAndAgentsAreProtected() {
        XCTAssertTrue(ProcessInspector.isRunner(executablePath: "/opt/node/bin/node", comm: "node"))
        XCTAssertTrue(ProcessInspector.isRunner(executablePath: "/bin/zsh", comm: "zsh"))
        XCTAssertFalse(ProcessInspector.isRunner(executablePath: "/Users/me/.local/bin/agy", comm: "agy"))
        XCTAssertFalse(ProcessInspector.isRunner(executablePath: "/Users/me/bin/unknown-tool", comm: "unknown-tool"))
        XCTAssertTrue(ProcessInspector.isAgent(executablePath: "/Users/me/.local/bin/agy", comm: "agy"))
        XCTAssertTrue(ProcessInspector.isShellOrContainerBoundary(pid: 500, executablePath: "/Users/me/.local/bin/agy", comm: "agy", args: ["agy"]))
    }
}
