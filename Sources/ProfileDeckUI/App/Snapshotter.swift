import SwiftUI
import AppKit
import ProfileKit
import DeckPresenter

/// `ProfileDeck snapshot [outDir] [scenario… | plugin scene…]`: renders the screen, the sheets and Settings for each
/// demo scenario, and the Plugins page for each plugin scene, light and dark, to PNGs. Off-screen; never activates the app.
@MainActor
public enum Snapshotter {
    public static func run(_ args: [String]) -> Int32 {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let named = args.compactMap(DemoScenario.init(rawValue:))
        let namedPlugins = args.compactMap(PluginDemoScene.init(rawValue:))
        let outArg = args.first { DemoScenario(rawValue: $0) == nil && PluginDemoScene(rawValue: $0) == nil && !$0.hasPrefix("--") }
        let out = URL(fileURLWithPath: outArg ?? "artifacts", isDirectory: true)
        // Nothing named: every scenario and every plugin scene. Otherwise only what's named.
        let everything = named.isEmpty && namedPlugins.isEmpty
        let scenarios = everything ? DemoScenario.allCases : named
        let pluginScenes = everything ? PluginDemoScene.allCases : namedPlugins
        var count = 0
        do {
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            if args.contains("--codex-plugins") {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-codex-snapshot-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: root) }
                let deps = try Deps.demo(.codex, root: root)
                try CodexPluginDemo.populate(deps.env)
                let model = AppModel(deps: deps, actions: RecordedActions(chosenFolder: nil))
                model.loadNow()
                model.pluginProviderTab = .codex
                model.go(.item(.page(.plugins)))
                for dark in [false, true] {
                    let file = out.appendingPathComponent(dark ? "codex-plugins-dark.png" : "codex-plugins-light.png")
                    try renderWindow(HomeView().environment(model), size: CGSize(width: WindowSetup.windowWidth, height: 1320),
                                     dark: dark, to: file)
                }
                return 0
            }
            if args.contains("--grok-plugins") {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-grok-snapshot-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: root) }
                let deps = try Deps.demo(.grok, root: root)
                try GrokPluginDemo.populate(deps.env)
                let model = AppModel(deps: deps, actions: RecordedActions(chosenFolder: nil))
                model.loadNow()
                model.pluginProviderTab = .grok
                model.go(.item(.page(.plugins)))
                for dark in [false, true] {
                    let file = out.appendingPathComponent(dark ? "grok-plugins-dark.png" : "grok-plugins-light.png")
                    try renderWindow(HomeView().environment(model), size: CGSize(width: WindowSetup.windowWidth, height: 1320),
                                     dark: dark, to: file)
                }
                return 0
            }
            for s in scenarios {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-snap-\(s.rawValue)-\(UUID().uuidString.prefix(6))")
                defer { try? FileManager.default.removeItem(at: root) }
                let model = AppModel(deps: try Deps.demo(s, root: root), actions: RecordedActions(chosenFolder: nil))
                model.loadNow()
                // The main window, with its real title bar, sidebar and toolbar: the servers page for every scenario;
                // every page, a server, an account and a search for the full ones.
                var shots: [(String, () -> Void)] = [("servers", { model.go(.item(.page(.servers))) })]
                let list = model.input.map(Presenter.serversList)
                if let first = (list?.shared.first { $0.note?.warning == true } ?? list?.shared.first) {
                    shots.append(("server", { model.go(.server(first.name)) }))
                }
                if let found = list?.found.first {
                    shots.append(("server-found", { model.go(.server(found.name)) }))
                }
                if s == .allSame || s == .realClone || s == .codex || s == .grok {
                    for page in SetupPage.sidebar.dropFirst() {
                        shots.append((page.rawValue, { model.go(.item(.page(page))) }))
                    }
                    let specialAccounts = model.accounts.filter {
                        s == .codex ? model.identity($0.id)?.isCodex == true : model.identity($0.id)?.isGrok == true
                    }
                    for a in (s == .codex || s == .grok) ? specialAccounts : Array(model.accounts.prefix(2)) {
                        shots.append(("account-\(a.id)", { model.go(.item(.account(a.id))) }))
                    }
                } else if let a = model.accounts.first(where: { model.attention.accounts.contains($0.id) }) {
                    shots.append(("account-\(a.id)", { model.go(.item(.account(a.id))) }))
                }
                if s == .allSame {
                    shots.append(("search", { model.go(.item(.page(.servers))); model.search = "re" }))
                }
                for (name, show) in shots {
                    model.search = ""
                    show()
                    for dark in [false, true] {
                        let url = out.appendingPathComponent("\(s.rawValue)-\(name)\(dark ? "-dark" : "").png")
                        try renderWindow(HomeView().environment(model), size: CGSize(width: WindowSetup.windowWidth, height: 640), dark: dark, to: url)
                        count += 1
                    }
                }
                model.search = ""
                model.go(.item(.page(.servers)))
                if s == .allSame {
                    try renderWindow(HomeView().environment(model), size: CGSize(width: WindowSetup.windowWidth, height: 480), dark: false,
                                     to: out.appendingPathComponent("allSame-servers-minimum.png"))
                    count += 1
                    // The same window after two page changes, which is when SwiftUI puts its own sidebar width back.
                    if let name = list?.shared.first?.name {
                        try renderWindow(HomeView().environment(model), size: CGSize(width: WindowSetup.windowWidth, height: 640), dark: true,
                                         to: out.appendingPathComponent("allSame-server-after-change-dark.png")) {
                            model.go(.item(.page(.skills)))
                            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                            model.go(.server(name))
                        }
                        count += 1
                        model.go(.item(.page(.servers)))
                    }
                }
                var views: [(String, AnyView, CGSize)] = []
                if s == .realClone || s == .allSame {
                    if let a = model.accounts.first(where: { model.identity($0.id)?.isDefault == false }) {
                        views.append(("remove-account", AnyView(RemoveAccountSheet(slug: a.id)), .zero))
                    }
                    views.append(("new-account", AnyView(NewAccountSheet()), .zero))
                    views.append(("new-server", AnyView(ServerSheet(serverId: nil)), .zero))
                    if s == .allSame {
                        for (name, text) in addServerSamples {
                            let quick = QuickAddModel()
                            quick.attach(model)
                            quick.read(text, pasted: true)
                            views.append(("new-server-\(name)", AnyView(ServerSheet(serverId: nil, quick: quick)), .zero))
                        }
                        // A typed name: the built-in matches, and what the registry rows look like (from saved answers; nothing is asked).
                        let typed = QuickAddModel()
                        typed.attach(model)
                        typed.text = "git"
                        views.append(("new-server-matches", AnyView(ServerSheet(serverId: nil, quick: typed)), .zero))
                        let found = QuickAddModel()
                        found.attach(model)
                        found.text = "neon"
                        found.show(ServerDirectory.rows(from: FixtureRegistry.neon.map { Data($0.utf8) }, term: "neon") ?? [], for: "neon")
                        views.append(("new-server-results", AnyView(ServerSheet(serverId: nil, quick: found)), .zero))
                    }
                    views.append(("app-settings", AnyView(SettingsView()), CGSize(width: 560, height: 460)))
                }
                if s == .codex || s == .grok {
                    views.append(("app-settings", AnyView(SettingsView()), CGSize(width: 560, height: 460)))
                }
                if s == .allSame {
                    // The menu bar switches, with both of macOS's notes showing.
                    views.append(("app-settings-menubar", AnyView(SettingsView()), CGSize(width: 560, height: 520)))
                }
                if s == .failedChange || s == .allSame || s == .codex || s == .grok {
                    views.append(("history", AnyView(SettingsView()), CGSize(width: 560, height: 460)))
                }
                if let row = model.servers.first(where: { $0.usesKeys }) ?? model.servers.first {
                    views.append(("edit-server", AnyView(ServerSheet(serverId: row.id)), CGSize(width: 580, height: 560)))
                }
                if !model.reviewRows.isEmpty {
                    views.append(("review", AnyView(ReviewSheet()), CGSize(width: 560, height: 420)))
                }
                for (name, view, size) in views {
                    model.settingsTab = name == "history" ? .history : .general
                    menuBarSettings(name == "app-settings-menubar", model)
                    for dark in [false, true] {
                        let url = out.appendingPathComponent("\(s.rawValue)-\(name)\(dark ? "-dark" : "").png")
                        if name.hasPrefix("app-settings") || name == "history" {
                            // A window of its own in the app; a view drawing itself leaves its tab control blank.
                            try renderWindow(view.environment(model), size: size, dark: dark, to: url)
                        } else {
                            try render(view.environment(model), size: size == .zero ? nil : size, dark: dark, to: url)
                        }
                        count += 1
                    }
                }
            }
            count += try pluginShots(pluginScenes, to: out)
        } catch {
            FileHandle.standardError.write(Data("Snapshot failed: \(error)\n".utf8))
            return 1
        }
        precondition(!NSApplication.shared.isActive, "snapshots must never activate the app")
        print("Wrote \(count) images to \(out.path)")
        return 0
    }

    /// Settings as the real app shows it with the menu bar available: open at login waiting for your OK, and
    /// notifications turned off in System Settings. Nothing is registered or asked.
    static func menuBarSettings(_ on: Bool, _ model: AppModel) {
        model.menuBarAvailable = on
        if on {
            model.loginItem = RecordedLoginItem(state: .needsOK)
            let n = RecordedNotifier()
            n.answer = .denied
            model.notifier = n
            model.loginState = .needsOK
            model.noticePermission = .denied
        } else {
            model.loginItem = nil
            model.notifier = nil
        }
    }

    /// Draws as the active window without becoming key (no focus is taken).
    final class KeyLookingWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
        override var canBecomeKey: Bool { false }
        // Pictures only: AppKit asks these when it draws the title bar and the controls, so the window is drawn
        // as it looks in use (coloured switches and window buttons) while the app stays in the background.
        @objc func _hasActiveAppearance() -> Bool { true }
        @objc func _hasKeyAppearance() -> Bool { true }
        @objc func _hasMainAppearance() -> Bool { true }
        @objc func hasKeyAppearance() -> Bool { true }
        @objc func hasMainAppearance() -> Bool { true }
    }

    /// Renders a real titled window (title bar, sidebar and toolbar included), off-screen. The window server takes
    /// the picture, because a view drawing itself leaves the sidebar's material blank; that needs the Mac's
    /// Screen Recording permission, and says so when it's missing.
    /// `then` runs in the open window before the picture is taken: a page change, as the app would make it.
    static func renderWindow<V: View>(_ view: V, size: CGSize, dark: Bool, to url: URL, then: (() -> Void)? = nil) throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw PDError.refused("Pictures of the window need Screen Recording permission for the app running this (System Settings ▸ Privacy & Security ▸ Screen & System Audio Recording).")
        }
        let hc = NSHostingController(rootView: view.environment(\.controlActiveState, .key))
        let w = KeyLookingWindow(contentRect: CGRect(origin: CGPoint(x: -20000, y: -20000), size: size),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentViewController = hc
        w.setContentSize(size)
        w.toolbarStyle = .unified
        w.setFrameOrigin(CGPoint(x: -20000, y: -20000))
        w.orderFrontRegardless()
        defer { w.orderOut(nil) }
        for _ in 0..<4 { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }
        // A window that opens on an account's page hands the keyboard to its Name field, which greys the sidebar's
        // selection. In the app the page is reached from the sidebar, so the sidebar has the keyboard.
        func list(_ v: NSView) -> NSView? { v is NSOutlineView ? v : v.subviews.lazy.compactMap(list).first }
        if let root = w.contentView, let l = list(root) { w.makeFirstResponder(l) }
        for _ in 0..<2 { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }
        if let then {
            then()
            for _ in 0..<4 { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }
        }
        try? FileManager.default.removeItem(at: url)
        let cap = Process()
        cap.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        cap.arguments = ["-x", "-o", "-l", String(w.windowNumber), url.path]
        try cap.run()
        while cap.isRunning { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        guard cap.terminationStatus == 0, let rep = NSImageRep(contentsOf: url) else {
            throw PDError.refused("no picture of the window was taken (\(url.lastPathComponent))")
        }
        // The right size, and not a blank sheet: a real window has more than a handful of colours in it.
        let scale = CGFloat(rep.pixelsWide) / w.frame.width
        guard abs(scale - scale.rounded()) < 0.05, abs(CGFloat(rep.pixelsHigh) - w.frame.height * scale) <= 2 * scale else {
            throw PDError.refused("the picture is \(rep.pixelsWide)×\(rep.pixelsHigh), not the window's \(Int(w.frame.width))×\(Int(w.frame.height)) (\(url.lastPathComponent))")
        }
        guard let bitmap = rep as? NSBitmapImageRep ?? NSBitmapImageRep(data: (try? Data(contentsOf: url)) ?? Data()),
              distinctColours(bitmap) > 24 else {
            throw PDError.refused("the picture came out blank (\(url.lastPathComponent))")
        }
    }

    static func distinctColours(_ rep: NSBitmapImageRep) -> Int {
        var seen = Set<UInt32>()
        let stepX = max(1, rep.pixelsWide / 60), stepY = max(1, rep.pixelsHigh / 60)
        for y in stride(from: 0, to: rep.pixelsHigh, by: stepY) {
            for x in stride(from: 0, to: rep.pixelsWide, by: stepX) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                seen.insert(UInt32(c.redComponent * 255) << 16 | UInt32(c.greenComponent * 255) << 8 | UInt32(c.blueComponent * 255))
            }
        }
        return seen.count
    }

    /// What gets pasted into Add Server for its pictures. The key is made up.
    static let addServerSamples: [(String, String)] = [
        ("preview", "https://mcp.notion.com/mcp"),
        ("keys", #"claude mcp add --transport http ref https://api.ref.tools/mcp --header "x-ref-api-key: ref-madeUpForThePicture0123456789abcd""#),
        ("ask", #"{"mcpServers":{"brave-search":{"command":"npx","args":["-y","@modelcontextprotocol/server-brave-search"],"env":{"BRAVE_API_KEY":"YOUR_API_KEY_HERE"}}}}"#),
        ("several", #"{"mcpServers":{"linear":{"type":"http","url":"https://mcp.linear.app/mcp"},"sentry":{"type":"http","url":"https://mcp.sentry.dev/mcp"},"playwright":{"command":"npx","args":["@playwright/mcp@latest"]}}}"#),
        ("unreadable", "https://github.com/modelcontextprotocol/servers"),
    ]

    /// `size` nil draws the view at the size it asks for, as a sheet that fits its content would be.
    static func render<V: View>(_ view: V, size given: CGSize?, dark: Bool, to url: URL) throws {
        let host = NSHostingView(rootView: view.frame(width: given?.width, height: given?.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = given ?? host.fittingSize
        host.frame = CGRect(origin: .zero, size: size)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -20000, y: -20000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = host.appearance
        window.contentView = host
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw PDError.refused("no bitmap") }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw PDError.refused("no png") }
        try png.write(to: url)
    }
}
