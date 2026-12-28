import EskelehModels
import SwiftUI

struct ProjectRow: View {
    @Bindable var m: AppModel
    let row: Entry
    let toggle: () -> Void
    @State var hover = false
    var key: String { row.p?.id ?? row.id }
    var expanded: Bool { m.expanded == row.id }
    var target: RunTarget? {
        guard let p = row.p else { return nil }
        if let s = row.s { return p.targets.first { $0.id == s.targetID } }
        return m.target(p)
    }
    @State var folderHover = false
    var highlighted: Bool { hover || m.selected == row.id || m.previewHover == row.id }
    var logo: ProjectLogo? { row.p?.iconPath.flatMap { m.logos[$0] } }
    /// The project runs more than one thing, so the row has to say which one it is.
    var hasSiblings: Bool {
        guard let p = row.p, row.s != nil else { return false }
        return m.snapshot.sessions.filter { $0.projectID == p.id && !$0.isSystem }.count > 1
    }
    func part(_ s: RunSession) -> String { s.docker ? "Docker" : target?.name ?? s.name }
    var tooltip: String {
        var lines = [row.name + (row.s.map { " · " + part($0) } ?? "")]
        if let run = target?.script ?? row.s?.command ?? target?.command { lines.append(run) }
        if let path = row.s?.workingDirectory ?? target?.workingDirectory ?? row.p?.path { lines.append(shortPath(path)) }
        return lines.joined(separator: "\n")
    }
    var label: String {
        row.name + ", " + (row.s.map { hasSiblings ? part($0) + ", " : "" } ?? "") + (row.s?.state.rawValue ?? "idle") + ", "
            + (row.s?.location ?? row.p?.tech.rawValue ?? "")
    }
    func age(_ minutes: Int) -> String {
        switch minutes {
        case 0: "Just now"
        case ..<60: "\(minutes) min"
        case ..<1440: "\(minutes / 60) h" + (minutes % 60 == 0 ? "" : " \(minutes % 60) min")
        default: "\(minutes / 1440) d" + (minutes / 60 % 24 == 0 ? "" : " \(minutes / 60 % 24) h")
        }
    }
    func subtitle(_ s: RunSession) -> String {
        if s.state == .failed { return "Failed · " + (target?.name ?? s.location) }
        if case .docker(_, let containers) = s.kind {
            return "Docker · "
                + (containers.isEmpty
                    ? s.name : String(containers.count) + (containers.count == 1 ? " container" : " containers"))
        }
        var parts = [String]()
        if s.state == .paused { parts.append("Paused") }
        if !hasSiblings { parts.append(target?.name ?? (row.p == nil || s.name == row.name ? "Local" : s.name)) }
        if let date = s.startedAt {
            let minutes = max(0, Int(-date.timeIntervalSinceNow / 60))
            parts.append(age(minutes))
        } else if case .process(let pid) = s.kind {
            parts.append("PID " + String(pid))
        }
        if hasSiblings, let run = target?.script { parts.append(run) }
        return parts.joined(separator: " · ")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Button(action: toggle) {
                    HStack(spacing: 10) {
                        ProjectTile(row: row, logo: logo)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(row.name).font(.system(size: 13, weight: row.s == nil ? .medium : .semibold))
                                    .lineLimit(expanded ? nil : 1).truncationMode(.middle)
                                    .frame(maxWidth: row.s == nil && !expanded ? 212 : nil, alignment: .leading)
                                if let s = row.s, hasSiblings {
                                    Text(part(s)).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                                        .layoutPriority(1)
                                }
                            }
                            if let s = row.s {
                                Text(subtitle(s)).lineLimit(1).truncationMode(hasSiblings ? .tail : .middle)
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(tooltip).accessibilityLabel(label).accessibilityHint(
                    expanded ? "Hide details" : "Show details")
                if let s = row.s {
                    if let port = s.ports.first { portLink(port.hostPort).padding(.leading, 14) }
                    if s.ports.count > 1 {
                        Button("+" + String(s.ports.count - 1), action: toggle).buttonStyle(.plain)
                    }
                }
                if m.busy.contains(key) || row.s?.state == .starting {
                    ProgressView().controlSize(.small).frame(width: 24)
                } else if let s = row.s {
                    if !s.isSystem { controls(s) }
                } else if let p = row.p, let t = target, !expanded {
                    if highlighted {
                        targetMenu(p, t)
                        tool("player-play", "Start " + p.name) { m.start(p, t) }
                    } else {
                        Button(action: toggle) {
                            Text(m.port(t).isEmpty ? "" : ":" + m.port(t)).font(.system(size: 12))
                                .monospacedDigit().foregroundStyle(.secondary).padding(.trailing, 6)
                        }.buttonStyle(.plain)
                    }
                }
            }.frame(minHeight: row.s == nil ? 34 : 40)
            if let s = row.s, m.confirm == s.id || m.confirm == "restart" + s.id {
                HStack {
                    Text("Started outside Eskeleh.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { m.confirm = nil }
                    if m.confirm == s.id {
                        Button("Stop") { stop(s) }
                    } else if let p = row.p, let t = target {
                        Button("Restart") { m.start(p, t, replacing: s) }
                    }
                }.controlSize(.small)
            }
            if let error = m.errors[key] ?? row.s?.failureMessage {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .top) {

                        Text(error).textSelection(.enabled).lineLimit(expanded ? nil : 3)
                    }
                    // The start that failed may be for another target than the one this row shows.
                    if let p = row.p, let t = m.target(p), m.errors[key] != nil {
                        let current = row.s?.targetID == t.id ? row.s : nil
                        if let port = m.suggestions[key], reason(t) == nil {
                            Button("Use port \(String(port))") {
                                m.editPort(String(port), for: t)
                                m.start(p, t, replacing: current)
                            }
                        } else if current == nil {
                            Button("Retry") { m.start(p, t) }
                        }
                    }
                }.font(.callout).padding(.leading, 40).padding(.bottom, 6)
            }
            if expanded { details.padding(.horizontal, 4).padding(.bottom, 8) }
        }.padding(.horizontal, 8).padding(.vertical, 3)
            .background(
                .primary.opacity(m.selected == row.id ? 0.12 : expanded || highlighted ? 0.055 : 0),
                in: RoundedRectangle(cornerRadius: 11)
            )
            .padding(.horizontal, 8).onHover { hover = $0 }
    }
    func portLink(_ port: Int) -> some View {
        PortLink(port: port)
    }
    func reason(_ t: RunTarget) -> String? {
        if case .unsupported(let message) = t.portStrategy { return message }
        return nil
    }
    func portField(_ t: RunTarget) -> some View {
        TextField("Auto", text: Binding(get: { m.port(t) }, set: { m.editPort($0, for: t) }))
            .font(.system(size: 12)).monospacedDigit().multilineTextAlignment(.trailing)
            .textFieldStyle(.plain).padding(.horizontal, 6).frame(width: 57, height: 22)
            .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 5))
            .disabled(reason(t) != nil).help(reason(t) ?? "Port").accessibilityLabel("Port")
    }
    @ViewBuilder func targetMenu(_ p: Project, _ t: RunTarget) -> some View {
        if p.targets.count > 1 {
            Menu {
                ForEach(p.targets) { option in Button(option.name) { m.select(option, p) } }
            } label: {
                Text(t.name).font(.callout).lineLimit(1).frame(maxWidth: .infinity, alignment: .trailing)
            }.menuStyle(.borderlessButton).frame(width: expanded ? 94 : 65).help(t.command)
        } else {
            Text(t.name).font(.callout).foregroundStyle(.secondary).lineLimit(1).frame(
                width: 72, alignment: .trailing)
        }
    }
    func stop(_ s: RunSession) { m.perform(key) { try await m.runtime.stop(s) } }
    @ViewBuilder func controls(_ s: RunSession) -> some View {
        if s.state == .failed {
            if !expanded, let p = row.p, let t = target {
                Button("Retry") { m.start(p, t) }.controlSize(.small)
            }
        } else {
            tool(s.state == .paused ? "player-play" : "player-pause", s.state == .paused ? "Resume" : "Pause") {
                m.perform(key) {
                    if s.state == .paused { try await m.runtime.resume(s) } else { try await m.runtime.pause(s) }
                }
            }
            tool("player-stop", "Stop " + row.name) {
                if s.isManaged { stop(s) } else { m.confirm = s.id }
            }
        }
    }
    func field<V: View>(_ name: String, @ViewBuilder content: () -> V) -> some View {
        HStack(alignment: name == "Folder" ? .center : .firstTextBaseline, spacing: 8) {
            Text(name).foregroundStyle(.secondary).frame(width: 71, alignment: .leading)
            content()
        }
    }
    func idleTargets(_ p: Project) -> [RunTarget] {
        let live = Set(m.snapshot.sessions.filter { $0.projectID == p.id && $0.state != .failed }.compactMap(\.targetID))
        return p.targets.filter { !live.contains($0.id) && $0.id != row.s?.targetID }
    }
    func shortPath(_ path: String) -> String {
        let home = m.demo ? "/Users/me" : NSHomeDirectory()
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
    @ViewBuilder var details: some View {
        VStack(alignment: .leading, spacing: 8) {

            if let path = row.s?.workingDirectory ?? target?.workingDirectory ?? row.p?.path {
                field("Folder") {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                    } label: {
                        Text(shortPath(path)).lineLimit(1).truncationMode(.middle)
                    }.buttonStyle(.plain).help(path)
                    Spacer(minLength: 0)
                    HStack(spacing: 2) {
                        tool("copy", "Copy path") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(path, forType: .string)
                        }
                        tool("terminal", "Open in Terminal") {
                            if let app = NSWorkspace.shared.urlForApplication(
                                withBundleIdentifier: "com.apple.Terminal")
                            {
                                NSWorkspace.shared.open(
                                    [URL(fileURLWithPath: path)], withApplicationAt: app,
                                    configuration: NSWorkspace.OpenConfiguration())
                            }
                        }
                    }.opacity(folderHover || m.selected == row.id || m.previewHover == row.id ? 1 : 0)
                }.contentShape(Rectangle()).onHover { folderHover = $0 }
            }
            if logo != nil, let p = row.p { field("Technology") { Text(p.tech.rawValue.capitalized) } }
            if let command = row.s?.command ?? target?.command {
                field("Command") {
                    Text(command).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
            }
            if let script = target?.script {
                field("Runs") {
                    Text(script).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
            }
            if let s = row.s {
                if let started = s.startedAt {
                    field("Started") { Text(started.formatted(date: .abbreviated, time: .shortened)) }
                }
                ForEach(Array(s.ports.dropFirst().enumerated()), id: \.offset) { _, binding in
                    field("Port") { portLink(binding.hostPort) }
                }
                if case .docker(_, let containers) = s.kind, !containers.isEmpty {
                    field("Containers") {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(containers) { c in
                                HStack(spacing: 5) {
                                    Circle().fill(
                                        c.state == .running ? Color.green : c.state == .failed ? .red : .orange
                                    ).frame(width: 6, height: 6)
                                    Text(c.name).lineLimit(1).truncationMode(.middle)
                                    Text(c.state.rawValue).foregroundStyle(.secondary)
                                }.help(c.image)
                            }
                        }
                    }
                }
                if let p = row.p, !s.isSystem, !idleTargets(p).isEmpty {
                    field("Also start") {
                        Menu {
                            ForEach(idleTargets(p)) { t in
                                Button(m.port(t).isEmpty ? t.name : t.name + "  :" + m.port(t)) { m.start(p, t) }
                            }
                        } label: {
                            Text("Choose…")
                        }.menuStyle(.borderlessButton).fixedSize().disabled(m.busy.contains(key))
                            .accessibilityLabel("Also start another target of " + row.name)
                    }
                }
                if let logs = m.logs[s.id], !logs.isEmpty {
                    ScrollView {
                        Text(logs).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(
                            maxWidth: .infinity, alignment: .leading)
                    }.frame(height: CGFloat(min(8, logs.components(separatedBy: "\n").count)) * 15).padding(8)
                        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
                }
            }
            if let p = row.p, let t = target, row.s?.isSystem != true, row.s?.state != .starting,
                m.confirm != "restart" + row.id
            {
                if let reason = reason(t) { Text(reason).foregroundStyle(.secondary) }
                Divider()
                HStack(spacing: 8) {
                    if row.s == nil { targetMenu(p, t) } else { Text(t.name).lineLimit(1).help(t.name) }
                    Spacer(minLength: 0)
                    Text("Port").foregroundStyle(.secondary)
                    portField(t)
                    Button(
                        row.s == nil
                            ? "Start"
                            : row.s?.state == .failed
                                ? "Retry" : m.port(t).isEmpty ? "Restart" : "Restart on " + m.port(t)
                    ) {
                        if let s = row.s, !s.isManaged, s.state != .failed {
                            m.confirm = "restart" + s.id
                        } else {
                            m.start(p, t, replacing: row.s)
                        }
                    }.disabled(m.busy.contains(key)).fixedSize()
                }
            }
        }.font(.system(size: 12)).controlSize(.small)
    }
}

struct PortLink: View {
    let port: Int
    @State var hover = false
    var body: some View {
        Button {
            NSWorkspace.shared.open(URL(string: "http://localhost:" + String(port))!)
        } label: {
            HStack(spacing: 3) {

                Text(":" + String(port)).monospacedDigit()
            }.font(.system(size: 12, weight: .medium)).padding(.horizontal, 8).frame(height: 23)
                .background(.primary.opacity(hover ? 0.12 : 0.065), in: Capsule())
        }.buttonStyle(.plain).fixedSize().overlay(alignment: .leading) {
            if hover {
                glyph("external-link", 12).foregroundStyle(.secondary).offset(x: -16).allowsHitTesting(false)
            }
        }.onHover { hover = $0 }.help("Open localhost:" + String(port))
    }
}
