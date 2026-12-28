import AppKit
import SwiftUI

/// Offscreen keyframes for scripts/make-demo.sh. No status item or live runtime.
@MainActor public func renderFilm(to directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    NSApp.appearance = NSAppearance(named: .darkAqua)
    func capture<V: View>(_ name: String, _ content: V) throws {
        let view = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 404, height: 570),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        window.setContentSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name + ".png"))
    }
    for state in ["idle", "play", "active", "details", "edit", "updated", "closed", "confirm", "off"] {
        let m = AppModel(discovery: DemoDiscovery(), runtime: DemoRuntime(), demo: true)
        m.projects = [0, 1, 2, 7, 3, 4].map { DemoDiscovery.projects[$0] }
        m.projects[4].iconPath = nil
        for path in m.projects.compactMap(\.iconPath) {
            m.logos[path] = ProjectLogo.decode(URL(fileURLWithPath: path))
        }
        m.loading = false
        let project = m.projects[4]
        let target = project.targets[0]
        let changed = ["updated", "closed", "confirm", "off"].contains(state)
        var atlas = DemoRuntime.session(project, target, changed ? 8081 : 8000)
        atlas.startedAt = Date()
        var sessions = m.projects.prefix(4).map { DemoRuntime.session($0, $0.targets[0], nil) }
        if state == "play" { m.previewHover = project.id }
        if !["idle", "play"].contains(state) { sessions.append(atlas) }
        if ["details", "edit", "updated"].contains(state) { m.expanded = atlas.id }
        if changed || state == "edit" { m.ports[target.id] = "8081" }
        if state == "confirm" { m.confirm = "all:Active" }
        m.snapshot = .init(sessions: state == "off" ? [] : sessions, dockerAvailable: true)
        try capture(state, Panel(m: m).environment(\.colorScheme, .dark).background(Color(nsColor: .windowBackgroundColor)))
    }
}
