import EskelehModels
import XCTest
@testable import EskelehUI

private struct NoProjects: ProjectDiscovering {
    func discover(root: URL) async throws -> [Project] { [] }
}

private actor Recorder: RuntimeControlling {
    var stopped = Set<String>()
    func snapshot(projects: [Project]) async -> RuntimeSnapshot { .init(sessions: [], dockerAvailable: true) }
    func start(_ target: RunTarget, in project: Project, port: Int?) async throws {}
    func pause(_ session: RunSession) async throws {}
    func resume(_ session: RunSession) async throws {}
    func stop(_ session: RunSession) async throws {
        stopped.insert(session.id)
        if session.id == "pid:2" { throw RunError.commandFailed("Still busy") }
    }
    func logs(_ session: RunSession, lines: Int) async -> String? { nil }
    func startDockerEngine() async throws {}
}

final class StopAllTests: XCTestCase {
    @MainActor func testStopsEverySessionEvenWhenOneFails() async throws {
        let runtime = Recorder()
        let model = AppModel(discovery: NoProjects(), runtime: runtime, demo: true)
        let sessions = [(2, "/p/bakery"), (3, "/p/bakery"), (4, nil)].map { pid, project in
            RunSession(id: "pid:\(pid)", name: "vite", kind: .process(pid: Int32(pid)), state: .running, projectID: project)
        }
        model.stopAll(sessions)
        for _ in 0..<100 where await runtime.stopped.count < 3 || model.errors.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        let stopped = await runtime.stopped
        XCTAssertEqual(stopped, ["pid:2", "pid:3", "pid:4"])
        XCTAssertEqual(model.errors, ["/p/bakery": "Still busy"])
    }
}
