import EskelehModels
import XCTest
@testable import EskelehRuntime

final class TargetMatcherTests: XCTestCase {
    private func target(_ command: String, port: Int? = nil) -> RunTarget {
        RunTarget(id: command, name: command, kind: .local, workingDirectory: "/p/bakery", command: command, defaultPort: port, portStrategy: .environment("PORT"))
    }
    private func match(_ targets: [RunTarget], _ commands: [[String]], ports: Set<Int> = []) -> String? {
        TargetMatcher.match(targets, commands: commands, directories: ["/p/bakery"], ports: ports)
    }

    func testScriptWhoseNameStartsWithAnother() {
        let targets = [target("pnpm run dev", port: 5274), target("pnpm run dev:mock", port: 5273)]
        let server = ["node", "/p/bakery/node_modules/.bin/../vite/bin/vite.js"]
        XCTAssertEqual(match(targets, [server, ["node", "/opt/pnpm/bin/pnpm.cjs", "dev:mock"]]), "pnpm run dev:mock")
        XCTAssertEqual(match(targets, [server, ["node", "/opt/pnpm/bin/pnpm.cjs", "dev"]]), "pnpm run dev")
        XCTAssertEqual(match(targets, [server, ["/bin/zsh", "-c", "pnpm run dev:mock"]]), "pnpm run dev:mock")
    }

    func testUnknownStartIsNotGuessed() {
        XCTAssertNil(match([target("pnpm run dev", port: 5274)], [["node", "server.js"]], ports: [5274]))
    }

    func testGoCommands() {
        let targets = [target("go run ./cmd/server"), target("go run ./cmd/worker")]
        XCTAssertEqual(match(targets, [["/tmp/go-build/server"], ["go", "run", "./cmd/server"]]), "go run ./cmd/server")
    }
}
