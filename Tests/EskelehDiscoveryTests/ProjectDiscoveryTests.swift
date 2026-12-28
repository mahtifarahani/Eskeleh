import EskelehDiscovery
import EskelehModels
import Foundation
import XCTest

final class ProjectDiscoveryTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("EskelehDiscoveryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRoot = base.resolvingSymlinksInPath()
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    // MARK: - Helpers

    private func writeFile(_ relativePath: String, content: String) throws {
        let url = tempRoot.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private func makeDir(_ relativePath: String) throws {
        let url = tempRoot.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    // MARK: - Tests

    func testImmediateSubfoldersSkippingSortingAndTolerance() async throws {
        try makeDir("zeta-empty")
        try makeDir("Alpha-Web")
        try makeDir("beta-broken")
        try makeDir(".hidden-repo")
        try makeDir("node_modules")
        try writeFile("loose-file.txt", content: "ignore me")

        // Broken JSON & broken YAML & broken symlink & symlink cycle
        try writeFile("beta-broken/package.json", content: "{ not valid json")
        try writeFile("beta-broken/docker-compose.yml", content: "services:\n  :::broken:::\n")
        try FileManager.default.createSymbolicLink(
            at: tempRoot.appendingPathComponent("beta-broken/dangling-link"),
            withDestinationURL: tempRoot.appendingPathComponent("does-not-exist")
        )
        try FileManager.default.createSymbolicLink(
            at: tempRoot.appendingPathComponent("beta-broken/loop-link"),
            withDestinationURL: tempRoot.appendingPathComponent("beta-broken")
        )

        let projects = try await ProjectDiscovery().discover(root: tempRoot)
        XCTAssertEqual(projects.map(\.name), ["Alpha-Web", "beta-broken", "zeta-empty"])

        let empty = try XCTUnwrap(projects.first { $0.name == "zeta-empty" })
        XCTAssertEqual(empty.targets, [])
        XCTAssertEqual(empty.tech, .unknown)
    }

    func testPackageManagerDetectionAndPortFlagSyntax() async throws {
        // 1. Explicit packageManager field (pnpm)
        try writeFile("acme-pnpm/package.json", content: """
        {
          "name": "acme-pnpm",
          "packageManager": "pnpm@10.0.0",
          "scripts": { "dev": "vite" },
          "devDependencies": { "vite": "^6.0.0" }
        }
        """)

        // 2. Lockfile walk-up from nested package (yarn)
        try writeFile("acme-yarn/yarn.lock", content: "")
        try writeFile("acme-yarn/apps/web/package.json", content: """
        {
          "name": "web",
          "scripts": { "dev": "next dev" },
          "dependencies": { "next": "^15.0.0" }
        }
        """)

        // 3. Bun lockfile
        try writeFile("acme-bun/bun.lock", content: "")
        try writeFile("acme-bun/package.json", content: """
        {
          "name": "acme-bun",
          "scripts": { "dev": "vite" },
          "devDependencies": { "vite": "^6.0.0" }
        }
        """)

        // 4. Default npm (no packageManager, no lockfile)
        try writeFile("acme-npm/package.json", content: """
        {
          "name": "acme-npm",
          "scripts": { "dev": "vite" },
          "devDependencies": { "vite": "^6.0.0" }
        }
        """)

        let projects = try await ProjectDiscovery().discover(root: tempRoot)
        let byName = Dictionary(uniqueKeysWithValues: projects.map { ($0.name, $0) })

        let pnpmTarget = try XCTUnwrap(byName["acme-pnpm"]?.targets.first)
        XCTAssertEqual(pnpmTarget.command, "pnpm run dev")
        XCTAssertEqual(pnpmTarget.portStrategy, .appendArgument(" --port {port}"))

        let yarnTarget = try XCTUnwrap(byName["acme-yarn"]?.targets.first)
        XCTAssertEqual(yarnTarget.command, "yarn run dev")
        XCTAssertEqual(yarnTarget.portStrategy, .appendArgument(" --port {port}"))

        let bunTarget = try XCTUnwrap(byName["acme-bun"]?.targets.first)
        XCTAssertEqual(bunTarget.command, "bun run dev")
        XCTAssertEqual(bunTarget.portStrategy, .appendArgument(" --port {port}"))

        let npmTarget = try XCTUnwrap(byName["acme-npm"]?.targets.first)
        XCTAssertEqual(npmTarget.command, "npm run dev")
        XCTAssertEqual(npmTarget.portStrategy, .appendArgument(" -- --port {port}"))
    }

    func testScriptFilteringAndLookAlikeExclusions() async throws {
        try writeFile("acme-scripts/pnpm-lock.yaml", content: "")
        try writeFile("acme-scripts/package.json", content: """
        {
          "name": "acme-scripts",
          "scripts": {
            "dev": "next dev",
            "dev:admin": "vite --port 5200",
            "panel:dev": "vite",
            "start": "next start",
            "start:prod": "node dist/main.js",
            "start:debug": "nest start --debug",
            "predev": "node scripts/check.js",
            "prestart:dev": "node scripts/check.js",
            "release:development": "semantic-release",
            "prisma:migrate:dev": "prisma migrate dev",
            "build:dev": "vite build --mode development",
            "lint:dev": "eslint .",
            "test:dev": "vitest",
            "codegen:dev": "graphql-codegen",
            "storybook:build": "storybook build"
          },
          "dependencies": { "next": "^15.0.0" }
        }
        """)

        // Package without `dev` or `start:dev` keeps `start`
        try writeFile("acme-start-only/package.json", content: """
        {
          "name": "acme-start-only",
          "scripts": {
            "start": "expo start"
          },
          "dependencies": { "expo": "^52.0.0" }
        }
        """)

        let projects = try await ProjectDiscovery().discover(root: tempRoot)
        let byName = Dictionary(uniqueKeysWithValues: projects.map { ($0.name, $0) })

        let scriptNames = byName["acme-scripts"]?.targets.map(\.name) ?? []
        XCTAssertEqual(Set(scriptNames), Set(["dev", "dev:admin", "panel:dev"]))
        XCTAssertEqual(scriptNames.first, "dev")

        let expoProject = try XCTUnwrap(byName["acme-start-only"])
        XCTAssertEqual(expoProject.tech, .expo)
        XCTAssertEqual(expoProject.targets.map(\.name), ["start"])
        XCTAssertEqual(expoProject.targets.first?.defaultPort, 8081)
    }

    func testDefaultPortPrecedenceViteConfigEnvNestAndPlainNode() async throws {
        // 1. Script flag beats vite.config.ts beats .env
        try writeFile("acme-vite/pnpm-lock.yaml", content: "")
        try writeFile("acme-vite/package.json", content: """
        {
          "name": "acme-vite",
          "scripts": {
            "dev": "vite --port 5274 --strictPort",
            "dev:cfg": "vite"
          },
          "devDependencies": { "vite": "^6.0.0" }
        }
        """)
        try writeFile("acme-vite/vite.config.ts", content: """
        export default defineConfig({
          preview: { port: 9999 },
          server: {
            // port: 1111,
            proxy: { '/api': { port: 2222 } },
            port: 5273,
          },
        })
        """)
        try writeFile("acme-vite/.env", content: "SECRET_TOKEN=do_not_leak\nPORT=4444\n")

        // 2. && chain ending in next dev
        try writeFile("acme-next-chain/pnpm-lock.yaml", content: "")
        try writeFile("acme-next-chain/package.json", content: """
        {
          "name": "acme-next-chain",
          "scripts": {
            "dev": "node scripts/copy-sw.mjs && next dev -p 8088",
            "dev:badchain": "next dev && echo done"
          },
          "dependencies": { "next": "^15.0.0" }
        }
        """)

        // 3. NestJS reading process.env.PORT
        try writeFile("acme-nest-env/pnpm-lock.yaml", content: "")
        try writeFile("acme-nest-env/package.json", content: """
        {
          "name": "acme-nest-env",
          "scripts": { "start:dev": "nest start --watch" },
          "dependencies": { "@nestjs/core": "^10.0.0" }
        }
        """)
        try writeFile("acme-nest-env/src/main.ts", content: """
        async function bootstrap() {
          const app = await NestFactory.create(AppModule);
          await app.listen(process.env.PORT ?? 4100);
        }
        """)

        // 4. NestJS reading APP_PORT instead of PORT
        try writeFile("acme-nest-custom/pnpm-lock.yaml", content: "")
        try writeFile("acme-nest-custom/package.json", content: """
        {
          "name": "acme-nest-custom",
          "scripts": { "start:dev": "nest start --watch" },
          "dependencies": { "@nestjs/core": "^10.0.0" }
        }
        """)
        try writeFile("acme-nest-custom/src/main.ts", content: """
        async function bootstrap() {
          const app = await NestFactory.create(AppModule);
          await app.listen(process.env.APP_PORT ?? 4200);
        }
        """)

        // 5. Plain node reading PORT vs not reading PORT
        try writeFile("acme-node/package.json", content: """
        {
          "name": "acme-node",
          "scripts": {
            "dev": "node server.js",
            "serve:static": "node static.js"
          }
        }
        """)
        try writeFile("acme-node/server.js", content: "const port = process.env.PORT || 3456; server.listen(port);")
        try writeFile("acme-node/static.js", content: "server.listen(3001);")

        let projects = try await ProjectDiscovery().discover(root: tempRoot)
        let byName = Dictionary(uniqueKeysWithValues: projects.map { ($0.name, $0) })

        let viteTargets = Dictionary(uniqueKeysWithValues: (byName["acme-vite"]?.targets ?? []).map { ($0.name, $0) })
        XCTAssertEqual(viteTargets["dev"]?.defaultPort, 5274)
        XCTAssertEqual(viteTargets["dev:cfg"]?.defaultPort, 5273)

        let nextTargets = Dictionary(uniqueKeysWithValues: (byName["acme-next-chain"]?.targets ?? []).map { ($0.name, $0) })
        XCTAssertEqual(nextTargets["dev"]?.defaultPort, 8088)
        XCTAssertEqual(nextTargets["dev"]?.portStrategy, .appendArgument(" --port {port}"))
        if case .unsupported = nextTargets["dev:badchain"]?.portStrategy {
            // expected
        } else {
            XCTFail("Expected unsupported strategy for && chain whose last command is not a server")
        }

        let nestEnv = try XCTUnwrap(byName["acme-nest-env"]?.targets.first)
        XCTAssertEqual(byName["acme-nest-env"]?.tech, .nest)
        XCTAssertEqual(nestEnv.defaultPort, 4100)
        XCTAssertEqual(nestEnv.portStrategy, .environment("PORT"))

        let nestCustom = try XCTUnwrap(byName["acme-nest-custom"]?.targets.first)
        XCTAssertEqual(nestCustom.defaultPort, 4200)
        XCTAssertEqual(nestCustom.portStrategy, .environment("APP_PORT"))

        let nodeTargets = Dictionary(uniqueKeysWithValues: (byName["acme-node"]?.targets ?? []).map { ($0.name, $0) })
        XCTAssertEqual(nodeTargets["dev"]?.defaultPort, 3456)
        XCTAssertEqual(nodeTargets["dev"]?.portStrategy, .environment("PORT"))
        XCTAssertEqual(nodeTargets["serve:static"]?.defaultPort, 3001)
        if case .unsupported = nodeTargets["serve:static"]?.portStrategy {
            // expected
        } else {
            XCTFail("Expected unsupported strategy for plain node script not reading PORT")
        }
    }

    func testMonorepoWrappersAndOneLevelResolution() async throws {
        // 1. Turbo monorepo with workspace apps
        try writeFile("starter-turbo/pnpm-lock.yaml", content: "")
        try writeFile("starter-turbo/turbo.json", content: "{}")
        try writeFile("starter-turbo/package.json", content: """
        {
          "name": "starter-turbo",
          "scripts": { "dev": "turbo run dev" },
          "devDependencies": { "turbo": "^2.0.0" }
        }
        """)
        try writeFile("starter-turbo/apps/demo/package.json", content: """
        {
          "name": "@starter/demo",
          "scripts": { "dev": "vite" },
          "devDependencies": { "vite": "^6.0.0" }
        }
        """)

        // 2. pnpm --filter one-level resolution + concurrently unsupported
        try writeFile("starter-ws/pnpm-lock.yaml", content: "")
        try writeFile("starter-ws/package.json", content: """
        {
          "name": "starter-ws",
          "scripts": {
            "dev": "pnpm --filter @starter/panel dev",
            "dev:all": "concurrently 'pnpm --filter @starter/panel dev' 'pnpm --filter @starter/web dev'",
            "dev:glob": "pnpm --filter './apps/*' dev"
          }
        }
        """)
        try writeFile("starter-ws/apps/panel/package.json", content: """
        {
          "name": "@starter/panel",
          "scripts": { "dev": "vite" },
          "devDependencies": { "vite": "^6.0.0" }
        }
        """)
        try writeFile("starter-ws/apps/panel/vite.config.ts", content: "export default { server: { port: 5188 } }")

        let projects = try await ProjectDiscovery().discover(root: tempRoot)
        let byName = Dictionary(uniqueKeysWithValues: projects.map { ($0.name, $0) })

        let turbo = try XCTUnwrap(byName["starter-turbo"])
        XCTAssertEqual(turbo.tech, .turbo)
        XCTAssertEqual(turbo.targets.map(\.name), ["dev", "demo · dev"])
        if case .unsupported = turbo.targets[0].portStrategy {} else {
            XCTFail("Expected turbo run dev to be unsupported")
        }
        XCTAssertEqual(turbo.targets[1].defaultPort, 5173)
        XCTAssertEqual(turbo.targets[1].portStrategy, .appendArgument(" --port {port}"))

        let wsTargets = Dictionary(uniqueKeysWithValues: (byName["starter-ws"]?.targets ?? []).map { ($0.name, $0) })
        XCTAssertEqual(wsTargets["dev"]?.defaultPort, 5188)
        XCTAssertEqual(wsTargets["dev"]?.portStrategy, .appendArgument(" --port {port}"))
        if case .unsupported = wsTargets["dev:all"]?.portStrategy {} else {
            XCTFail("Expected concurrently to be unsupported")
        }
        if case .unsupported = wsTargets["dev:glob"]?.portStrategy {} else {
            XCTFail("Expected wildcard pnpm --filter to be unsupported")
        }
    }

    func testComposeDiscoveryParsingAndServicePreference() async throws {
        // 1. Compose-only project with web + db + env var + comments + ranges + udp + skipped files
        try writeFile("acme-stack/.env", content: "WEB_PORT=8099\nDB_PASS=secret\n")
        try writeFile("acme-stack/docker-compose.yml", content: """
        services:
          db:
            image: postgres:16
            ports:
              - "127.0.0.1:5432:5432"
          dns:
            image: coredns/coredns
            ports:
              - "53:53/udp"
              - "8000-8010:8000-8010"
          web:
            image: nginx:alpine
            ports:
              - "${BIND_IP:-0.0.0.0}:${WEB_PORT:-8080}:80" # web port
        """)
        try writeFile("acme-stack/docker-compose.override.yml", content: "services:\n  web:\n    ports: ['9000:80']\n")
        try writeFile("acme-stack/docker-compose.test.yml", content: "services:\n  web:\n    ports: ['9001:80']\n")
        try writeFile("acme-stack/compose.ci.yaml", content: "services:\n  web:\n    ports: ['9002:80']\n")

        // 2. Long syntax + fallback default when .env missing
        try writeFile("acme-long/compose.yaml", content: """
        services:
          api:
            image: node:22
            ports:
              - target: 3000
                published: "${API_PORT:-4050}"
                protocol: tcp
        """)

        // 3. No published ports
        try writeFile("acme-worker/docker-compose.yml", content: """
        services:
          worker:
            image: alpine
            command: sleep infinity
        """)

        let projects = try await ProjectDiscovery().discover(root: tempRoot)
        let byName = Dictionary(uniqueKeysWithValues: projects.map { ($0.name, $0) })

        let stack = try XCTUnwrap(byName["acme-stack"])
        XCTAssertEqual(stack.tech, .docker)
        XCTAssertEqual(stack.targets.count, 1)
        let stackTarget = try XCTUnwrap(stack.targets.first)
        XCTAssertEqual(stackTarget.name, "docker-compose.yml")
        XCTAssertEqual(stackTarget.defaultPort, 8099)
        XCTAssertEqual(stackTarget.portStrategy, .composeOverride(service: "web", containerPort: 80))

        let longTarget = try XCTUnwrap(byName["acme-long"]?.targets.first)
        XCTAssertEqual(longTarget.defaultPort, 4050)
        XCTAssertEqual(longTarget.portStrategy, .composeOverride(service: "api", containerPort: 3000))

        let workerTarget = try XCTUnwrap(byName["acme-worker"]?.targets.first)
        XCTAssertNil(workerTarget.defaultPort)
        if case .unsupported = workerTarget.portStrategy {} else {
            XCTFail("Expected unsupported strategy when no ports are published")
        }
    }

    func testOtherLanguagesAndTauriExclusion() async throws {
        // Python Django
        try writeFile("acme-django/manage.py", content: "#!/usr/bin/env python\nimport django\n")

        // Go with cmd/*
        try writeFile("acme-go/go.mod", content: "module example.com/acme-go\n")
        try writeFile("acme-go/cmd/api/main.go", content: "package main\nimport \"os\"\nfunc main() { _ = os.Getenv(\"PORT\") }\n")

        // Rust binary
        try writeFile("acme-rust/Cargo.toml", content: "[package]\nname = \"acme-rust\"\n")
        try writeFile("acme-rust/src/main.rs", content: "fn main() { let _ = std::env::var(\"PORT\"); }\n")

        // Tauri app (should NOT emit src-tauri cargo run)
        try writeFile("acme-tauri/package.json", content: """
        {
          "name": "acme-tauri",
          "scripts": { "dev": "vite" },
          "devDependencies": { "vite": "^6.0.0", "@tauri-apps/cli": "^2.0.0" }
        }
        """)
        try writeFile("acme-tauri/src-tauri/Cargo.toml", content: "[package]\nname = \"acme-tauri\"\n")
        try writeFile("acme-tauri/src-tauri/src/main.rs", content: "fn main() {}\n")
        try writeFile("acme-tauri/src-tauri/tauri.conf.json", content: "{}")

        // PHP Laravel
        try writeFile("acme-php/composer.json", content: "{}")
        try writeFile("acme-php/artisan", content: "#!/usr/bin/env php\n")

        let projects = try await ProjectDiscovery().discover(root: tempRoot)
        let byName = Dictionary(uniqueKeysWithValues: projects.map { ($0.name, $0) })

        let django = try XCTUnwrap(byName["acme-django"])
        XCTAssertEqual(django.tech, .python)
        XCTAssertEqual(django.targets.first?.command, "python3 manage.py runserver")
        XCTAssertEqual(django.targets.first?.defaultPort, 8000)
        XCTAssertEqual(django.targets.first?.portStrategy, .appendArgument(" {port}"))

        let goProj = try XCTUnwrap(byName["acme-go"])
        XCTAssertEqual(goProj.tech, .go)
        XCTAssertEqual(goProj.targets.first?.command, "go run ./cmd/api")
        XCTAssertEqual(goProj.targets.first?.portStrategy, .environment("PORT"))

        let rustProj = try XCTUnwrap(byName["acme-rust"])
        XCTAssertEqual(rustProj.tech, .rust)
        XCTAssertEqual(rustProj.targets.first?.command, "cargo run")
        XCTAssertEqual(rustProj.targets.first?.portStrategy, .environment("PORT"))

        let tauriProj = try XCTUnwrap(byName["acme-tauri"])
        XCTAssertEqual(tauriProj.tech, .tauri)
        XCTAssertEqual(tauriProj.targets.map(\.name), ["dev"])

        let phpProj = try XCTUnwrap(byName["acme-php"])
        XCTAssertEqual(phpProj.tech, .php)
        XCTAssertEqual(phpProj.targets.first?.command, "php artisan serve")
        XCTAssertEqual(phpProj.targets.first?.defaultPort, 8000)
        XCTAssertEqual(phpProj.targets.first?.portStrategy, .appendArgument(" --port={port}"))
    }

    func testDepthLimitSkippedDirsOrderingAndUniqueIDs() async throws {
        // Root dev, nested app dev, nested compose, skipped dirs, depth 4 ignored
        try writeFile("acme-full/pnpm-lock.yaml", content: "")
        try writeFile("acme-full/package.json", content: """
        {
          "name": "acme-full",
          "scripts": { "dev": "next dev" },
          "dependencies": { "next": "^15.0.0" }
        }
        """)
        try writeFile("acme-full/apps/shop-panel/package.json", content: """
        {
          "name": "shop-panel",
          "scripts": { "dev": "vite" },
          "devDependencies": { "vite": "^6.0.0" }
        }
        """)
        try writeFile("acme-full/deploy/docker-compose.dev.yml", content: """
        services:
          web:
            ports:
              - "8080:80"
        """)
        // Skipped directory
        try writeFile("acme-full/node_modules/some-pkg/package.json", content: """
        { "name": "some-pkg", "scripts": { "dev": "vite" } }
        """)
        // Depth 4 (beyond maxWalkDepth = 3)
        try writeFile("acme-full/a/b/c/d/package.json", content: """
        { "name": "too-deep", "scripts": { "dev": "vite" } }
        """)

        let projects = try await ProjectDiscovery().discover(root: tempRoot)
        let proj = try XCTUnwrap(projects.first { $0.name == "acme-full" })

        XCTAssertEqual(proj.targets.map(\.name), ["dev", "shop-panel · dev", "deploy · docker-compose.dev.yml"])
        XCTAssertEqual(Set(proj.targets.map(\.id)).count, proj.targets.count)
    }
}
