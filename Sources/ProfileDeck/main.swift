import Foundation
import ProfileKit
import DeckPresenter
import ProfileDeckUI
import GatewayControl

// One binary, four faces: the app, `pdctl` (via symlink name or first argument), `snapshot` and `uitest`.
let argv = CommandLine.arguments
let invokedAs = URL(fileURLWithPath: argv[0]).lastPathComponent

@MainActor func pdctl(_ args: [String]) -> Int32 {
    // The check a Terminal login runs first. It builds nothing below: no login shell, no saved settings, no scan.
    if LoginGateCommand.handles(args) { return LoginGateCommand.runLive(args) }
    if args.first == "status" { return StatusCommand.run(Array(args.dropFirst())) }
    if args.first == "menu" { return MenuCommand.run(Array(args.dropFirst())) }
    if args.first == "remove-server" { return RemoveServerCommand.run(Array(args.dropFirst())) }
    // Plugin commands never build `.live()`: no login shell, no saved scan.
    if CodexPluginCtl.handles(args) {
        if args.contains("--demo") && !args.contains("--grok") { return CodexPluginCtl.demo(args) }
        return CodexPluginCtl(env: .liveNoScan()).run(args)
    }
    if GrokPluginCtl.handles(args) {
        if args.contains("--demo") { return GrokPluginCtl.demo(args) }
        return GrokPluginCtl(env: .liveNoScan()).run(args)
    }
    if PluginCtl.handles(args) { return PluginCtl.runLive(args) }
    return PDCtl(env: .live()).run(args)
}

let gatewayArgs = invokedAs == "pdctl" ? Array(argv.dropFirst()) : (argv.dropFirst().first == "pdctl" ? Array(argv.dropFirst(2)) : [])
if gatewayArgs.first == "gateway" {
    exit(await GatewayCLI.run(Array(gatewayArgs.dropFirst())))
} else if invokedAs == "pdctl" {
    exit(pdctl(Array(argv.dropFirst())))
} else if argv.count > 1, argv[1] == "pdctl" {
    exit(pdctl(Array(argv.dropFirst(2))))
} else if argv.count > 1, argv[1] == "snapshot" {
    exit(Snapshotter.run(Array(argv.dropFirst(2))))
} else if argv.count > 1, argv[1] == "uitest" {
    exit(UITest.run(Array(argv.dropFirst(2))))
} else {
    DeckApp.main()
}
