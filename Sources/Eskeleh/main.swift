import AppKit
import EskelehDiscovery
import EskelehRuntime
import EskelehUI

try MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let arguments = CommandLine.arguments
    if let i = arguments.firstIndex(of: "--film"), i + 1 < arguments.count {
        try renderFilm(to: URL(fileURLWithPath: arguments[i + 1]))
        exit(0)
    }
    if let i = arguments.firstIndex(of: "--snapshot"), i + 1 < arguments.count {
        try renderSnapshots(to: URL(fileURLWithPath: arguments[i + 1]))
        exit(0)
    }
    let model =
        arguments.contains("--demo")
        ? AppModel(discovery: DemoDiscovery(), runtime: DemoRuntime(), demo: true)
        : AppModel(discovery: ProjectDiscovery(), runtime: RuntimeEngine())
    let status = StatusItem(model: model)
    withExtendedLifetime(status) { app.run() }
}
