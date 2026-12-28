import XCTest
@testable import EskelehDiscovery

final class ServerPortVariableTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func testNodeConfigWithCustomName() throws {
        try write("src/common/config/config.loader.ts", """
        redis: { port: parseInt(process.env.REDIS_PORT ?? '', 10) || 6379 },
        web: { port: parseInt(process.env.APP_PORT ?? '', 10) || 8080 },
        """)
        let found = ServerPortVariable.inNodeSource(of: root)
        XCTAssertEqual(found, ServerPortVariable(name: "APP_PORT", isAddress: false, fallbackPort: 8080))
        XCTAssertEqual(found?.strategy, .environment("APP_PORT"))
        try write(".env", "SECRET=x\nAPP_PORT=9100\n")
        XCTAssertEqual(found?.defaultPort(in: root), 9100)
    }

    func testRedisPortAloneIsNotTheServerPort() throws {
        try write("src/config/redis.ts", "port: process.env.REDIS_PORT || 6379")
        XCTAssertNil(ServerPortVariable.inNodeSource(of: root))
    }

    func testGoAddress() throws {
        try write("internal/config/config.go", #"HTTPAddr: env("HTTP_ADDR", ":8080"),"#)
        XCTAssertEqual(ServerPortVariable.inGoSource(of: root, command: "server")?.strategy, .environment("HTTP_ADDR=:{port}"))
    }

    func testGoAddressPrefixedWithCommandName() throws {
        try write("cmd/bakery/main.go", #"addr := os.Getenv("BAKERY_ADDR")"#)
        try write("internal/config/env.go", #"Addr: optional("BAKERY_ADDR", ":8090"),"#)
        XCTAssertEqual(ServerPortVariable.inGoSource(of: root, command: "bakery"),
                       ServerPortVariable(name: "BAKERY_ADDR", isAddress: true, fallbackPort: 8090))
        XCTAssertNil(ServerPortVariable.inGoSource(of: root, command: "other"))
    }
}
