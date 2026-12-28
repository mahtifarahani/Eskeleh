import AppKit
import SwiftUI

/// Offscreen keyframes for scripts/make-demo.sh. No status item or live runtime.
@MainActor public func renderFilm(to directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    NSApp.appearance = NSAppearance(named: .aqua)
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
    for state in ["idle", "play", "busy", "active", "hover", "details", "edit", "restart", "updated", "running", "confirm", "stopped", "off"] {
        let m = AppModel(discovery: DemoDiscovery(), runtime: DemoRuntime(), demo: true)
        m.projects = Array(DemoDiscovery.projects.prefix(6))
        m.projects[3].iconPath = nil // Show the built-in Go tile.
        for path in m.projects.compactMap(\.iconPath) {
            m.logos[path] = ProjectLogo.decode(URL(fileURLWithPath: path))
        }
        m.snapshot = .init(sessions: DemoRuntime.initial, dockerAvailable: true)
        m.loading = false
        let project = m.projects[3]
        let target = project.targets[0]
        let changed = ["updated", "running", "confirm", "stopped", "off"].contains(state)
        var atlas = DemoRuntime.session(project, target, changed ? 8081 : 8000)
        atlas.startedAt = Date()
        if state == "play" { m.previewHover = project.id }
        if state == "busy" { m.busy.insert(project.id) }
        if !["idle", "play", "busy"].contains(state) { m.snapshot.sessions.append(atlas) }
        if state == "hover" { m.previewHover = atlas.id }
        if ["details", "edit", "restart", "updated"].contains(state) { m.expanded = atlas.id }
        if changed || ["edit", "restart"].contains(state) { m.ports[target.id] = "8081" }
        if state == "restart" { m.busy.insert(project.id) }
        m.running = ["running", "confirm", "stopped"].contains(state)
        if state == "confirm" { m.confirm = "all:Your projects" }
        if ["stopped", "off"].contains(state) { m.snapshot.sessions.removeAll { $0.projectID != nil } }
        try capture(state, Panel(m: m).environment(\.colorScheme, .light).background(Color(nsColor: .windowBackgroundColor)))
        if ["idle", "active", "stopped"].contains(state) {
            try capture("menu\(m.count)", HStack(spacing: 4) {
                glyph("anchor", 18)
                Text(String(m.count)).monospacedDigit()
            }.foregroundStyle(.white).frame(width: 48, height: 28))
        }
    }
    try capture("system", HStack(spacing: 17) {
        Image(systemName: "battery.100")
        Image(systemName: "wifi")
        Image(systemName: "magnifyingglass")
        Image(systemName: "switch.2")
        Text("\(Date(), style: .time)").fontWeight(.medium)
    }.font(.system(size: 14)).foregroundStyle(.white).padding(3))
}
