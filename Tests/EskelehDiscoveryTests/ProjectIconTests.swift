import XCTest
@testable import EskelehDiscovery

final class ProjectIconTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func touch(_ path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
    }

    func testPrefersLargeAppIconOverFaviconAndLogo() throws {
        for file in ["favicon.ico", "favicon-16x16.png", "logo.svg", "apple-touch-icon.png"] { try touch("public/" + file) }
        XCTAssertEqual(ProjectIcon.find(in: [root]), root.path + "/public/apple-touch-icon.png")
    }

    func testIgnoresTemplateAndTinyIcons() throws {
        for file in ["vite.svg", "favicon-16x16.png", "icon-32x32.png", "banner.png"] { try touch("public/" + file) }
        XCTAssertNil(ProjectIcon.find(in: [root]))
    }

    func testFallsBackToNestedPackage() throws {
        try touch("web/src/app/icon.svg")
        XCTAssertEqual(ProjectIcon.find(in: [root, root.appendingPathComponent("web")]), root.path + "/web/src/app/icon.svg")
    }
}
