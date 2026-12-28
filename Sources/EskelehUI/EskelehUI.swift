import EskelehModels
import SwiftUI

@MainActor enum Icons {
    static var cache = [String: NSImage]()
    static func load(_ name: String) -> NSImage {
        if let icon = cache[name] { return icon }
        let fallback = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources")
        for base in [Bundle.main.resourceURL, fallback].compactMap({ $0 }) {
            if let icon = NSImage(contentsOf: base.appendingPathComponent("Icons/" + name + ".svg")) {
                icon.isTemplate = true
                cache[name] = icon
                return icon
            }
        }
        return NSImage(size: .init(width: 18, height: 18))
    }
}
@MainActor func glyph(_ name: String, _ size: CGFloat = 16) -> some View {
    Image(nsImage: Icons.load(name)).renderingMode(.template).resizable().frame(width: size, height: size)
        .accessibilityHidden(true)
}
@MainActor func tool(_ icon: String, _ title: String, _ action: @escaping () -> Void) -> some View {
    RoundAction(icon: icon, title: title, action: action)
}
struct RoundAction: View {
    let icon: String
    let title: String
    let action: () -> Void
    @State var hover = false
    var body: some View {
        Button(action: action) {
            glyph(icon, icon.hasPrefix("player") ? 14 : 16)
                .foregroundStyle(hover ? Color.primary : .secondary)
                .frame(width: 24, height: 24).background(.primary.opacity(hover ? 0.11 : 0), in: Circle())
                .contentShape(Circle())
        }.buttonStyle(.plain).onHover { hover = $0 }.help(title).accessibilityLabel(title)
    }
}

extension Tech {
    var icon: String {
        switch self {
        case .next: "brand-nextjs"
        case .vite: "brand-vite"
        case .expo, .reactRouter: "brand-react"
        case .node, .nest: "brand-nodejs"
        case .docker: "brand-docker"
        case .go: "brand-golang"
        case .rust: "brand-rust"
        case .python: "brand-python"
        case .swift: "brand-swift"
        case .flutter: "brand-flutter"
        case .php: "brand-php"
        case .staticSite: "world"
        case .turbo, .bun: "bolt"
        case .tauri: "box"
        case .unknown: "code"
        }
    }
}
extension RunSession {
    var docker: Bool {
        if case .docker = kind { return true }
        return false
    }
    var location: String { docker ? "Docker" : "Local" }
}
struct Entry: Identifiable {
    var p: Project?
    var s: RunSession?
    var id: String { s?.id ?? p!.id }
    var name: String { p?.name ?? s!.name }
}
struct Panel: View {
    @Bindable var m: AppModel
    @FocusState var searching: Bool

    var height: CGFloat = 570

    var groups: [(String, [Entry])] {
        let sessions = m.snapshot.sessions
        if m.running {
            let all = sessions.map { s in Entry(p: m.projects.first { $0.id == s.projectID }, s: s) }
            return [
                ("Your projects", all.filter { $0.p != nil && !$0.s!.isSystem }),
                ("Elsewhere on this Mac", all.filter { $0.p == nil && !$0.s!.docker && !$0.s!.isSystem }),
                ("Other Docker containers", all.filter { $0.p == nil && $0.s!.docker && !$0.s!.isSystem }),
                ("macOS services and apps", all.filter { $0.s!.isSystem }),
            ]
        }
        let projects = m.projects.filter { m.query.isEmpty || $0.name.localizedStandardContains(m.query) }
        var active = [Entry]()
        var idle = [Entry]()
        var other = [Entry]()
        for p in projects {
            let matches = sessions.filter { $0.projectID == p.id && !$0.isSystem }
            if !matches.isEmpty {
                active += matches.map { Entry(p: p, s: $0) }
            } else if p.targets.isEmpty {
                other.append(Entry(p: p))
            } else {
                idle.append(Entry(p: p))
            }
        }
        return [("Active", active), ("Ready to start", idle), ("No run target", other)]
    }
    func folded(_ title: String) -> Bool {
        ["No run target", "macOS services and apps"].contains(title) && !m.unfolded.contains(title)
    }
    var entries: [Entry] { groups.flatMap { folded($0.0) ? [] : $0.1 } }
    func move(_ delta: Int) {
        let rows = entries
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == m.selected } ?? (delta > 0 ? -1 : rows.count)
        m.selected = rows[max(0, min(rows.count - 1, index + delta))].id
    }
    func toggle(_ id: String) {
        m.expanded = m.expanded == id ? nil : id
        m.confirm = nil
        if m.expanded != nil { m.refresh() }
    }
    @Namespace var tabs
    @Environment(\.accessibilityReduceMotion) var reduce
    @Environment(\.colorScheme) var scheme
    var motion: Animation? { reduce ? nil : .spring(duration: 0.25, bounce: 0.08) }
    func tab(_ running: Bool) -> some View {
        let selected = running == m.running
        return Button {
            withAnimation(motion) { m.running = running }
        } label: {
            HStack(spacing: 5) {
                Text(running ? "Running" : "Projects")
                if running { Text(String(m.count)).monospacedDigit().foregroundStyle(.secondary) }
            }.fixedSize().font(.system(size: 12, weight: .semibold)).foregroundStyle(selected ? Color.primary : .secondary)
                .padding(.horizontal, 11).frame(height: 26).background {
                    if selected {
                        Capsule().fill(Color.white.opacity(scheme == .dark ? 0.14 : 0.92)).shadow(
                            color: .black.opacity(0.09), radius: 1, y: 1
                        ).matchedGeometryEffect(id: "selected", in: tabs)
                    }
                }.contentShape(Capsule())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if m.settings {
                    Text("Eskeleh settings").font(.headline)
                    Spacer()
                    tool("refresh", "Refresh projects") { m.refresh(true) }
                } else {
                    HStack(spacing: 0) {
                        tab(false)
                        tab(true)
                    }.padding(2).background(.primary.opacity(0.06), in: Capsule())
                    if !m.running {
                        HStack(spacing: 5) {
                            glyph("search", 14).foregroundStyle(.secondary)
                            TextField("Search", text: $m.query, prompt: Text("Search").foregroundColor(.secondary))
                                .textFieldStyle(.plain).focused($searching)
                                .onKeyPress(.downArrow) {
                                    move(1)
                                    return .handled
                                }
                                .onKeyPress(.upArrow) {
                                    move(-1)
                                    return .handled
                                }
                                .onSubmit { if let id = m.selected ?? entries.first?.id { toggle(id) } }
                            if !m.query.isEmpty { tool("x", "Clear search") { m.query = "" } }
                        }.padding(.horizontal, 8).frame(height: 28).background(
                            .primary.opacity(0.045), in: Capsule())
                    } else {
                        Spacer()
                    }
                }
                tool(m.settings ? "x" : "settings", m.settings ? "Close settings" : "Settings") {
                    m.settings.toggle()
                }.keyboardShortcut(",")
            }.frame(height: 32).padding(.horizontal, 16).padding(.vertical, 10)
            Divider().opacity(0.55)
            if m.settings {
                preferences.fixedSize(horizontal: false, vertical: true)
            } else {
                if !m.snapshot.dockerAvailable && !m.loading {
                    HStack {
                        glyph("brand-docker")
                        Text("Docker isn’t running")
                        Spacer()
                        Button("Start Docker") { m.perform("docker") { try await m.runtime.startDockerEngine() } }
                            .disabled(m.busy.contains("docker"))
                    }.padding(10)
                    if let error = m.errors["docker"] { Text(error).foregroundStyle(.red) }
                    Divider()
                }
                if m.loading {
                    ProgressView("Finding projects…").controlSize(.small).frame(height: 150)
                } else if m.missing && !m.running {
                    Text("Can’t open the projects folder").bold().padding(.top, 40)
                    Text(m.folder).foregroundStyle(.secondary)
                    Button("Choose folder…") { m.choose() }.padding()
                    Color.clear.frame(height: 24)
                } else if groups.allSatisfy({ $0.1.isEmpty }) {
                    glyph(m.running ? "server" : "search", 28).foregroundStyle(.secondary).padding(.top, 42)
                    Text(
                        m.running
                            ? "Nothing running"
                            : m.query.isEmpty ? "No projects in this folder" : "No matching projects"
                    ).bold().padding(8)
                    if !m.query.isEmpty && !m.running {
                        Button("Clear search") { m.query = "" }
                    } else if !m.running {
                        Button("Choose folder…") { m.choose() }
                    }
                    Color.clear.frame(height: 42)
                } else {
                    list
                }
            }
        }.frame(width: 404).frame(maxHeight: height, alignment: .top)
            .background {
                PopoverMaterial().overlay(scheme == .dark ? Color.black.opacity(0.27) : Color.white.opacity(0.63))
            }
            .animation(motion, value: m.expanded)
            .animation(motion, value: m.snapshot.sessions.map { $0.id })

            .onAppear { searching = !m.running && !m.settings }
            .onChange(of: m.focus) { searching = !m.running && !m.settings }
            .onChange(of: m.running) {
                m.selected = nil
                m.expanded = nil
                m.confirm = nil
                searching = !m.running
            }
            .onChange(of: m.query) { m.selected = nil }
            .onChange(of: m.settings) { searching = !m.settings && !m.running }
    }
    var list: some View {
        ScrollViewReader { proxy in
            ViewThatFits(in: .vertical) {
                rows.fixedSize(horizontal: false, vertical: true)
                ScrollView { rows }
            }.onChange(of: m.selected) { if let id = m.selected { proxy.scrollTo(id) } }
                .onChange(of: m.expanded) {
                    if let id = m.expanded {
                        Task { @MainActor in
                            await Task.yield()
                            withAnimation(motion) { proxy.scrollTo(id) }
                        }
                    }
                }
        }
    }
    var rows: some View {
        VStack(spacing: 0) {
            ForEach(groups, id: \.0) { title, rows in
                if !rows.isEmpty {
                    HStack(spacing: 5) {
                        if ["No run target", "macOS services and apps"].contains(title) {
                            Button {
                                if folded(title) {
                                    m.unfolded.insert(title)
                                } else {
                                    m.unfolded.remove(title)
                                }
                            } label: {
                                glyph(folded(title) ? "plus" : "minus", 13)
                                Text(title)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(title)
                        }
                        Text(String(rows.count)).monospacedDigit().fontWeight(.regular)
                        Spacer()
                        stopAll(title, rows)
                    }.frame(height: 18).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 3)
                    if !folded(title) {
                        ForEach(rows) { row in
                            ProjectRow(m: m, row: row) { toggle(row.id) }.id(row.id)
                        }
                    }
                }
            }
        }.padding(.bottom, 12)

    }
    /// Stops everything a section lists. Always asks first, since it can include things started elsewhere.
    @ViewBuilder func stopAll(_ title: String, _ rows: [Entry]) -> some View {
        let sessions = rows.compactMap(\.s).filter { !$0.isSystem }
        let id = "all:" + title
        if !sessions.isEmpty {
            if m.confirm == id {
                Button("Cancel") { m.confirm = nil }.buttonStyle(.plain).padding(.trailing, 8)
                Button("Stop \(sessions.count)") { m.stopAll(sessions) }.buttonStyle(.plain).foregroundStyle(.red)
                    .accessibilityLabel("Confirm: stop \(sessions.count) in " + title)
            } else {
                Button("Stop all") { m.confirm = id }.buttonStyle(.plain)
                    .accessibilityLabel("Stop all in " + title)
            }
        }
    }
    var preferences: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Projects folder").font(.headline)
            HStack {
                glyph("folder")
                Text(m.demo ? "~/Projects" : (m.folder as NSString).abbreviatingWithTildeInPath).lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Choose…") { m.choose() }
            }
            Divider()
            Toggle("Launch at login", isOn: Binding(get: { m.login }, set: m.setLogin)).toggleStyle(.switch)
                .controlSize(.small)
            if !m.loginError.isEmpty { Text(m.loginError).foregroundStyle(.secondary) }
            Divider()
            HStack {
                Text("Projects keep running when you quit.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Quit Eskeleh") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
        }.padding(16)
    }
}

struct PopoverMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
