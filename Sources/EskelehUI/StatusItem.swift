import EskelehModels
import SwiftUI

@MainActor public final class StatusItem: NSObject, NSPopoverDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let popover = NSPopover()
    let model: AppModel
    var timer: Timer?
    var monitor: Any?
    public init(model: AppModel) {
        self.model = model
        super.init()
        let icon = Icons.load("anchor").copy() as! NSImage
        icon.size = .init(width: 18, height: 18)
        icon.isTemplate = true
        let button = item.button!
        button.image = icon
        button.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(click)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.setAccessibilityLabel("Eskeleh")
        popover.behavior = .transient
        popover.delegate = self
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        model.tick = { [weak self] in
            guard let self else { return }
            self.item.button?.title = self.model.count == 0 ? "" : " " + String(self.model.count)
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.popover.isShown, event.window == self.popover.contentViewController?.view.window
            else { return event }
            let m = self.model
            if event.keyCode == 53 {
                if m.confirm != nil {
                    m.confirm = nil
                } else if m.settings {
                    m.settings = false
                } else if m.expanded != nil {
                    m.expanded = nil
                } else if !m.query.isEmpty {
                    m.query = ""
                } else {
                    self.popover.performClose(nil)
                }
                return nil
            }
            if event.modifierFlags.contains(.command) {
                if event.charactersIgnoringModifiers == "1" || event.charactersIgnoringModifiers == "2" {
                    m.settings = false
                    m.running = event.charactersIgnoringModifiers == "2"
                    return nil
                }
                if event.charactersIgnoringModifiers == "r" {
                    m.refresh(true)
                    return nil
                }
                if event.charactersIgnoringModifiers == "f" {
                    m.settings = false
                    m.running = false
                    m.focus += 1
                    return nil
                }
            }
            if m.running && !m.settings && !(event.window?.firstResponder is NSTextView) {
                let panel = Panel(m: m)
                if event.keyCode == 125 || event.keyCode == 126 {
                    panel.move(event.keyCode == 125 ? 1 : -1)
                    return nil
                }
                if event.keyCode == 36, let id = m.selected {
                    panel.toggle(id)
                    return nil
                }
            }
            return event
        }
        refresh()
        schedule()
    }
    func schedule() {
        timer?.invalidate()
        // Closed, only the count shows, so it can wait. The tolerance lets macOS group wake-ups.
        let interval: TimeInterval = model.open ? 2 : 15
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.model.refresh() }
        }
        timer?.tolerance = interval / 5
    }
    @objc func refresh() { model.refresh(true) }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func click() {
        guard let button = item.button else { return }
        if NSApp.currentEvent?.type == .rightMouseUp {
            popover.performClose(nil)
            let menu = NSMenu()
            menu.addItem(withTitle: "Refresh", action: #selector(refresh), keyEquivalent: "r").target = self
            menu.addItem(withTitle: "Quit Eskeleh", action: #selector(quit), keyEquivalent: "q").target = self
            item.menu = menu
            button.performClick(nil)
            item.menu = nil
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            model.settings = false
            model.open = true
            model.refresh()
            schedule()
            let height = min(570, (button.window?.screen?.visibleFrame.height ?? 640) - 45)
            let controller = NSHostingController(rootView: Panel(m: model, height: height))
            controller.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
            popover.contentViewController = controller
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            model.focus += 1
        }
    }
    public func popoverDidClose(_ notification: Notification) {
        model.open = false
        model.confirm = nil
        schedule()
    }
}

@MainActor public func renderSnapshots(to directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for dark in [false, true] {
        let mode = dark ? "dark" : "light"
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        NSApp.appearance = appearance
        let glyphView = NSHostingView(
            rootView: HStack(spacing: 4) {
                glyph("anchor", 18)
                Text("4").monospacedDigit()
            }.padding(4).environment(\.colorScheme, dark ? .dark : .light).background(
                Color(nsColor: .windowBackgroundColor)))
        glyphView.frame.size = glyphView.fittingSize
        glyphView.layoutSubtreeIfNeeded()
        if let rep = glyphView.bitmapImageRepForCachingDisplay(in: glyphView.bounds) {
            glyphView.cacheDisplay(in: glyphView.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(
                to: directory.appendingPathComponent("anchor-" + mode + ".png"))
        }
        for state in [
            "projects", "hover", "running", "details", "settings", "empty", "missing", "search", "loading",
            "docker",
            "conflict", "failed", "confirm", "stopall", "siblings", "busy", "long", "logs",
        ] {
            let m = AppModel(discovery: DemoDiscovery(), runtime: DemoRuntime(), demo: true)
            m.projects = DemoDiscovery.projects
            for path in m.projects.compactMap({ $0.iconPath }) {
                m.logos[path] = ProjectLogo.decode(URL(fileURLWithPath: path))
            }
            if state == "hover" { m.previewHover = m.projects[3].id }
            m.snapshot = .init(sessions: DemoRuntime.initial, dockerAvailable: state != "docker")
            if state == "docker" { m.snapshot.sessions.removeAll { $0.docker } }
            m.loading = state == "loading"
            m.settings = state == "settings"
            m.missing = state == "missing"
            m.running = ["running", "empty"].contains(state)
            if state == "empty" { m.snapshot.sessions = [] }
            if state == "long" {
                m.query = "kitchen"
                m.expanded = m.projects[12].id
            }
            if state == "logs" {
                m.expanded = m.snapshot.sessions[0].id
                m.logs[m.expanded!] = "Ready in 420 ms\nGET / 200 · 28 ms"
            }
            if state == "search" { m.query = "pineapple" }
            if state == "details" {
                m.expanded = m.snapshot.sessions[1].id
                m.previewHover = m.expanded
                m.ports[m.projects[1].targets[0].id] = "8081"
            }
            if state == "confirm" { m.confirm = m.snapshot.sessions[1].id }
            if state == "siblings" {
                var p = m.projects[0]
                p.targets[0].script = "vite --mode demo --port 3000 --strictPort"
                var mock = p.targets[0]
                mock.id += "mock"
                mock.name = "dev:mock"
                mock.script = "vite"
                p.targets.append(mock)
                m.projects[0] = p
                m.snapshot.sessions[0].targetID = p.targets[0].id
                var second = DemoRuntime.session(p, mock, 3002)
                second.id = "demo-mock"
                m.snapshot.sessions.insert(second, at: 1)
            }
            if state == "stopall" { m.confirm = "all:Active" }
            if state == "busy" { m.busy.insert(m.projects[3].id) }
            if state == "conflict" {
                let p = m.projects[3]
                m.ports[p.targets[0].id] = "3000"
                m.errors[p.id] = "Port 3000 is already used by bakery-web."
                m.suggestions[p.id] = 3001
            }
            if state == "failed" {
                m.snapshot.sessions[0].state = .failed
                m.snapshot.sessions[0].ports = []
                m.snapshot.sessions[0].failureMessage = "Cannot find module ‘next’. Run pnpm install."
            }
            let view = NSHostingView(
                rootView: Panel(m: m).environment(\.colorScheme, dark ? .dark : .light).background(
                    Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 404, height: 570), styleMask: .borderless,
                backing: .buffered, defer: false)
            window.appearance = appearance
            window.contentView = view
            window.setContentSize(view.fittingSize)
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(
                to: directory.appendingPathComponent(state + "-" + mode + ".png"))
        }
    }
}
