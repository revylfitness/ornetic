import SwiftUI
import AppKit
import ProfileKit
import DeckPresenter

/// SwiftUI's accessibility nodes are NSObjects that implement the NSAccessibility methods without declaring
/// the Swift protocol, so they're called through an @objc mirror.
@objc protocol AXMirror {
    func accessibilityChildren() -> [Any]?
    func accessibilityIdentifier() -> String?
    func accessibilityRole() -> NSAccessibility.Role?
    func accessibilityLabel() -> String?
    func accessibilityTitle() -> String?
    func accessibilityValue() -> Any?
    func accessibilityHelp() -> String?
    func accessibilityPerformPress() -> Bool
    func accessibilityFrame() -> NSRect
    // The older attribute API, which list rows (NSOutlineRow) still use.
    func accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any?
}

struct AXNode {
    let o: NSObject
    private func call<T>(_ sel: String, _ f: (AXMirror) -> T?) -> T? { o.responds(to: Selector(sel)) ? f(unsafeBitCast(o, to: AXMirror.self)) : nil }
    var id: String { call("accessibilityIdentifier") { $0.accessibilityIdentifier() } ?? "" }
    var role: String { call("accessibilityRole") { $0.accessibilityRole()?.rawValue } ?? "" }
    var label: String { call("accessibilityLabel") { $0.accessibilityLabel() } ?? "" }
    var title: String { call("accessibilityTitle") { $0.accessibilityTitle() } ?? "" }
    var value: String { call("accessibilityValue") { $0.accessibilityValue() as? String } ?? "" }
    var help: String { call("accessibilityHelp") { $0.accessibilityHelp() } ?? "" }
    var children: [AXNode] {
        let kids = call("accessibilityChildren") { $0.accessibilityChildren() }
            ?? call("accessibilityAttributeValue:") { $0.accessibilityAttributeValue(.children) as? [Any] }
            ?? []
        return kids.compactMap { ($0 as? NSObject).map(AXNode.init) }
    }
    /// A switch's position.
    var isOn: Bool? { call("accessibilityValue") { ($0.accessibilityValue() as? NSNumber)?.boolValue } }
    var frame: CGRect { call("accessibilityFrame") { $0.accessibilityFrame() } ?? .zero }
    func press() -> Bool { call("accessibilityPerformPress") { $0.accessibilityPerformPress() } ?? false }
    func all(_ depth: Int = 0) -> [AXNode] { depth > 60 ? [self] : [self] + children.flatMap { $0.all(depth + 1) } }
    var texts: [String] { [label, title, value, help].filter { !$0.isEmpty } }
}

/// `ProfileDeck uitest [scenario…]`: hosts the real screen against demo homes in an off-screen window that is
/// never activated (no mouse, no focus), presses every control by identifier through accessibility, and checks
/// what happened. Prints a FAIL line for each problem.
@MainActor
public enum UITest {
    static var failures: [String] = []
    static var passes = 0
    /// The sidebar's width in System Settings, written out here so the check doesn't compare the app with itself.
    static let settingsSidebar: CGFloat = 232

    public static func run(_ args: [String]) -> Int32 {
        if args == ["link-helper"] { return linkHelper(AccountLoginDeps.ownProgram) }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXManualAccessibility"))
        app.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        let scenarios = args.isEmpty ? DemoScenario.allCases : args.compactMap(DemoScenario.init(rawValue:))
        let pluginScenes = args.isEmpty ? PluginDemoScene.allCases : args.compactMap(PluginDemoScene.init(rawValue:))
        let loginScenes = args.isEmpty ? LoginScene.allCases : args.compactMap(LoginScene.init(rawValue:))
        for s in scenarios { runScenario(s) }
        for p in pluginScenes { runPluginScene(p) }
        for l in loginScenes { runLoginScene(l) }
        checkMenuFixes(scenarios)
        precondition(!app.isActive, "the test must never activate the app")
        if MenuBarController.statusItemsCreated == 0 { passes += 1 } else { failures.append("a menu bar icon was made during the test") }
        for f in failures { print("FAIL \(f)") }
        print(failures.isEmpty ? "PASS \(passes) checks in \(scenarios.count + pluginScenes.count + loginScenes.count) scenarios" : "FAIL \(failures.count) of \(passes + failures.count) checks")
        return failures.isEmpty ? 0 : 1
    }

    /// `ProfileDeck uitest link-helper`: the check of a built app. Says where the link helper is that a real
    /// login would use for `program` and returns 0; says nothing and returns 1 when there is none, as for a
    /// program that sits in no app. It starts nothing of the app: no window is made and no data or saved
    /// setting is read.
    static func linkHelper(_ program: URL?, say: (String) -> Void = { print($0) }) -> Int32 {
        guard let helper = AccountLoginRelayServer.helper(for: program) else { return 1 }
        say(helper.path)
        return 0
    }

    /// A window that stays where it's put, far from every display. AppKit would otherwise move it onto one.
    final class FarWindow: NSWindow {
        static let place = NSPoint(x: -20000, y: -20000)
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    // MARK: Harness

    @MainActor final class Harness {
        let s: DemoScenario
        /// The plugin scene added on top of the demo home, if any.
        let plugins: PluginDemoScene?
        /// The login scene this harness was made for, if any: its name is what a failure is reported under.
        let loginScene: String?
        let model: AppModel
        let window: NSWindow
        let actions: RecordedActions
        let root: URL
        /// Stands in for the window's undo manager (Edit ▸ Undo / Redo).
        let undo = UndoManager()
        var names: [String] {
            var out: [String] = []
            guard let input = model.input else { return out }
            for i in input.scan.identities { out.append(i.displayName); out.append(i.slug) }
            for r in model.accounts { out.append(r.name) }
            if let c = input.catalog {
                for srv in c.servers.values {
                    out.append(srv.name); out.append(Presenter.serverSummary(srv.def) ?? "")
                    out.append(contentsOf: Catalog.referencedVariables(in: srv.def))
                }
            }
            for st in input.scan.statuses.values {
                out.append(contentsOf: st.config.mcpServers.keys)
                for d in st.config.mcpServers.values {
                    out.append(Presenter.serverSummary(d) ?? ""); out.append(contentsOf: Catalog.referencedVariables(in: d))
                }
            }
            // A key's name is the user's (SOURCE, say), not the app's wording.
            out.append(contentsOf: input.secrets.map { $0.split(separator: "/").last.map(String.init) ?? $0 })
            // What the user's own files are called and say isn't the app's wording.
            out.append(contentsOf: input.shared.entries.values.flatMap { $0 })
            out.append(contentsOf: input.shared.settingsKeys)
            if let text = input.shared.instructions { out.append(text.trimmingCharacters(in: .newlines)) }
            // Plugin and marketplace names are their authors' words.
            for g in input.plugins.report.groups { for id in g.plugins { out += [id.name, id.marketplace, id.description] } }
            for list in input.grokAccountPlugins.values { for p in list { out += [p.name, p.displayName, p.id, p.marketplace ?? ""] } }
            for m in input.grokPlugins.members {
                for r in m.rows { out += [r.grokID, r.claudeID, r.pluginName, r.grokMarketName, r.claudeMarketName] }
                out += m.extra
            }
            return out.filter { !$0.isEmpty }
        }

        /// A login scene hands in the stand-in it has prepared and a host that keeps the login window off screen;
        /// every other scene gets a stand-in of its own and no login window.
        init(_ s: DemoScenario, plugins: PluginDemoScene? = nil, loginScene: String? = nil,
             standIn: LoginStandIn = LoginStandIn(), loginHost: AccountLoginWindowHost? = nil) throws {
            self.s = s
            self.plugins = plugins
            self.loginScene = loginScene
            root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-uitest-\(s.rawValue)-\(UUID().uuidString.prefix(6))")
            actions = RecordedActions(chosenFolder: root.appendingPathComponent("picked"))
            var deps = try Deps.demo(s, root: root, plugins: plugins)
            // Here adding a server to these accounts keeps failing, to see what a switch does about it.
            if s == .failedChange { deps.runner = FailingClaude(home: deps.env.home, failDirs: ["work", "personal"]) }
            model = AppModel(deps: deps, actions: actions)
            // A login here is made of the stand-in parts: nothing is started and nothing outside the demo is read.
            model.attachLogin(.standIn, standIn: standIn, host: loginHost)
            model.undoManager = undo
            model.loadNow()
            let size = NSSize(width: WindowSetup.windowWidth, height: 640)
            window = FarWindow(contentRect: NSRect(origin: FarWindow.place, size: size),
                               styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.contentViewController = NSHostingController(rootView: HomeView().environment(model))
            window.setContentSize(size)
            window.toolbarStyle = .unified
            // Giving a window its content moves it onto the display; this puts it back before it is shown.
            window.setFrameOrigin(FarWindow.place)
            window.orderFrontRegardless() // off-screen; never key, never main, app never activated
            settle()
            // As at launch: Codex and Grok Build default homes are added once before anything else happens.
            let m = model, done = Done()
            Task {
                await m.adoptCodexIfNeeded()
                await m.adoptGrokIfNeeded()
                done.yes = true
            }
            wait("Codex and Grok Build to be added") { done.yes }
        }

        @MainActor final class Done { var yes = false }

        func settle(_ rounds: Int = 4) {
            for _ in 0..<rounds {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                window.contentView?.layoutSubtreeIfNeeded()
                window.attachedSheet?.contentView?.layoutSubtreeIfNeeded()
            }
        }

        @discardableResult
        func wait(_ what: String, timeout: TimeInterval = 15, _ cond: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if cond() { settle(2); return true }
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            fail("timed out waiting for \(what)")
            return false
        }

        /// The window's frame view, so the toolbar and its search field are included.
        var mainRoot: AXNode { AXNode(o: window.contentView!.superview!) }
        var sheetRoot: AXNode? { window.attachedSheet?.contentView.map(AXNode.init) }

        func node(_ id: String, inSheet: Bool = false) -> AXNode? {
            settle(1)
            let r = inSheet ? sheetRoot : mainRoot
            return r?.all().first { $0.id == id }
        }

        /// Presses a control by identifier. For a menu button, presses its primary action (never opens the menu).
        @discardableResult
        func press(_ id: String, inSheet: Bool = false) -> Bool {
            guard let n = node(id, inSheet: inSheet) else { fail("no control \(id)"); return false }
            var target = n
            if n.role == "AXMenuButton" || n.role == "AXPopUpButton" {
                guard let b = n.children.first(where: { $0.role == "AXButton" }) else { fail("\(id) is a menu without a primary button"); return false }
                target = b
            }
            // Menu primary buttons, toolbar buttons and switches act but report false; the caller checks the effect.
            // A switch is a real AppKit control behind a node that offers no action: click that control (no mouse involved).
            if !target.press(), target.role == "AXCheckBox" {
                guard let control = switchControl(at: target.frame, inSheet: inSheet) else { fail("no switch behind \(id)"); return false }
                control.performClick(nil)
            }
            settle()
            return true
        }

        /// The switch drawn where an accessibility node says it is.
        func switchControl(at frame: CGRect, inSheet: Bool) -> NSSwitch? {
            guard let w = inSheet ? window.attachedSheet : window, let content = w.contentView else { return nil }
            func find(_ v: NSView, _ out: inout [NSSwitch]) { if let c = v as? NSSwitch { out.append(c) }; for c in v.subviews { find(c, &out) } }
            var all: [NSSwitch] = []
            find(content, &all)
            func area(_ c: NSSwitch) -> CGFloat {
                let r = w.convertToScreen(c.convert(c.bounds, to: nil)).intersection(frame)
                return r.isNull ? 0 : r.width * r.height
            }
            return all.filter { area($0) > 0 && $0.isEnabled }.max { area($0) < area($1) }
        }

        var label: String { loginScene ?? plugins.map { "\(s.rawValue)+\($0.rawValue)" } ?? s.rawValue }
        func fail(_ m: String) { UITest.failures.append("[\(label)] \(m)") }
        func check(_ c: Bool, _ m: @autoclosure () -> String) { if c { UITest.passes += 1 } else { fail(m()) } }

        func checkWords(_ r: AXNode?, _ where_: String) {
            guard let r else { return }
            let ignore = names
            for n in r.all() { for t in n.texts {
                if let w = Copy.bannedWord(in: t, ignoring: ignore) { fail("\(where_): “\(t)” uses “\(w)”") } else { UITest.passes += 1 }
            } }
        }

        func closeSheet() {
            guard window.attachedSheet != nil else { return }
            if node("sheet.cancel", inSheet: true) != nil { press("sheet.cancel", inSheet: true) }
            else if node("sheet.done", inSheet: true) != nil { press("sheet.done", inSheet: true) }
            wait("the sheet to close") { window.attachedSheet == nil && model.sheet == nil }
        }

        func idle() { wait("the change to finish") { !model.busy } }

        /// Shows a sidebar item, as clicking its row would.
        func go(_ item: SidebarItem) { show(.item(item)) }

        /// Shows a page, as clicking the row that opens it would.
        func show(_ place: Place) {
            model.go(place)
            settle()
        }

        final class Flag { var on = false }

        /// Answers the question on screen the way its buttons do, after checking its wording.
        @discardableResult
        func answer(_ yes: Bool) -> Bool {
            guard wait("a question to be asked", { model.ask != nil }), let ask = model.ask else { return false }
            let ignore = names
            for t in [ask.confirmation.title, ask.confirmation.message, ask.confirmation.button] {
                if let w = Copy.bannedWord(in: t, ignoring: ignore) { fail("question: “\(t)” uses “\(w)”") } else { UITest.passes += 1 }
            }
            check(!ask.confirmation.title.isEmpty && !ask.confirmation.message.isEmpty, "a question without a title or an explanation")
            let done = Flag()
            Task { await model.answer(ask, yes); done.on = true }
            wait("the answer to finish") { done.on && !model.busy && model.ask == nil }
            wait("the question to close") { window.attachedSheet == nil }
            return true
        }

        func config(_ slug: String) -> Data? { model.identity(slug).flatMap { try? Data(contentsOf: $0.configFile(home: model.env.home)) } }

        /// Changes one server in an account's own file, as Claude would.
        func writeServer(_ slug: String, _ name: String, _ def: JSONValue) {
            guard let file = model.identity(slug)?.configFile(home: model.env.home), let data = try? Data(contentsOf: file),
                  var obj = (try? JSONValue.parse(data))?.objectValue else { fail("couldn't change \(slug)'s file"); return }
            var all = obj["mcpServers"]?.objectValue ?? [:]
            all[name] = def
            obj["mcpServers"] = .object(all)
            do { try FileOps.atomicWrite(JSONValue.object(obj).canonicalData, to: file) } catch { fail("couldn't change \(slug)'s file: \(error)") }
        }

        func servers(_ slug: String) -> [String: JSONValue] { model.input?.scan.status(slug)?.config.mcpServers ?? [:] }
        func file(_ slug: String, _ item: String) -> URL? { model.identity(slug)?.dir.appendingPathComponent(item) }
        func data(_ slug: String, _ item: String) -> Data? { file(slug, item).flatMap { try? Data(contentsOf: $0) } }
        func sharing(_ slug: String, _ item: String) -> LinkStatus? { model.input?.shared.status[slug]?[item] }

        /// The sidebar's outline view, to select a row the way a click does.
        var outline: NSOutlineView? {
            func find(_ v: NSView) -> NSOutlineView? { (v as? NSOutlineView) ?? v.subviews.lazy.compactMap(find).first }
            return window.contentView.flatMap(find)
        }

        var split: NSSplitView? {
            func find(_ v: NSView) -> NSSplitView? { (v as? NSSplitView) ?? v.subviews.lazy.compactMap(find).first }
            return window.contentView.flatMap(find)
        }

        /// The sidebar's column, as the split view lays it out.
        var sidebarColumn: NSView? { (split?.delegate as? NSSplitViewController)?.splitViewItems.first?.viewController.view }

        func onScreen(_ v: NSView) -> CGRect { window.convertToScreen(v.convert(v.bounds, to: nil)) }

        /// The sidebar is as wide as the one in System Settings and has no line down its edge. SwiftUI puts its own
        /// width back when the page changes, so this is asked at several moments.
        func checkSidebar(_ when: String) {
            settle(2)
            guard let split, let side = sidebarColumn else { fail("\(when): no sidebar"); return }
            check(abs(side.frame.width - UITest.settingsSidebar) < 0.5, "\(when): the sidebar is \(side.frame.width) wide, not \(UITest.settingsSidebar)")
            let lines = split.subviews.filter { !$0.isHidden && $0.alphaValue > 0 && $0.frame.width <= 1.5 && $0.frame.height > 100 }
            check(lines.isEmpty, "\(when): a line runs down the sidebar's edge (\(lines.map { NSStringFromClass(type(of: $0)) }.joined(separator: ", ")))")
        }

        /// Makes the window as tall as dragging its edge would.
        func resize(height: CGFloat) {
            window.setContentSize(NSSize(width: window.frame.width, height: height))
            settle()
        }

        /// An arrow key in the sidebar, handed straight to the list: no event is posted anywhere.
        func arrow(down: Bool) {
            let key = String(UnicodeScalar(UInt16(down ? NSDownArrowFunctionKey : NSUpArrowFunctionKey)).map(Character.init) ?? " ")
            guard let outline, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
                                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                        characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: down ? 125 : 126)
            else { fail("couldn't make an arrow key"); return }
            outline.keyDown(with: e)
            settle()
        }

        /// The Add Server sheet's text box.
        var pasteField: PasteTextView? {
            func find(_ v: NSView) -> PasteTextView? { (v as? PasteTextView) ?? v.subviews.lazy.compactMap(find).first }
            return window.attachedSheet?.contentView.flatMap(find)
        }

        /// Pastes into the Add Server box the way ⌘V does, from a pasteboard of its own: the real clipboard is never touched.
        func paste(_ text: String) {
            guard let field = pasteField else { fail("no box to paste into"); return }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.declareTypes([.string], owner: nil)
            board.setString(text, forType: .string)
            check(field.readSelection(from: board, type: .string), "the box didn't take the pasted text")
            settle()
        }

        /// Return in the Add Server box.
        func pressReturn() {
            pasteField?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            settle()
        }

        func openAddServer() {
            go(.page(.servers))
            press("server.add")
            wait("the Add Server sheet") { model.sheet == .server(nil) && window.attachedSheet != nil && model.quickAdd != nil && pasteField != nil }
        }

        /// A made-up key must not be readable anywhere on screen.
        func checkHidden(_ secret: String, _ where_: String) {
            let shown = (sheetRoot?.all() ?? []) + mainRoot.all()
            check(!shown.contains { n in n.texts.contains { $0.contains(secret) } }, "\(where_): the key is readable on screen")
        }

        /// Every file under the demo home that holds `secret`.
        func filesHolding(_ secret: String) -> [String] {
            let needle = Data(secret.utf8)
            var out: [String] = []
            let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
            while let u = e?.nextObject() as? URL {
                guard (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      let d = try? Data(contentsOf: u), d.range(of: needle) != nil else { continue }
                out.append(u.lastPathComponent)
            }
            return out
        }

        func cleanup() {
            window.orderOut(nil)
            try? FileManager.default.removeItem(at: root)
        }
    }

    // MARK: Scenarios

    static func runScenario(_ s: DemoScenario) {
        let h: Harness
        do { h = try Harness(s) } catch { failures.append("[\(s.rawValue)] couldn't build: \(error)"); return }
        defer { h.cleanup() }
        let m = h.model
        guard let input = m.input else { h.fail("didn't load"); return }
        checkMenu(h)

        h.check(m.place == .item(.page(.servers)), "launch should show MCP Servers")
        h.checkWords(h.mainRoot, "launch")
        h.checkSidebar("at launch")
        h.check(h.node("demo.mark") != nil, "nothing in the window says this is the demo")

        // The sidebar: a row for every page and account, and a mark exactly where something needs doing.
        let attention = m.attention
        for item in SetupPage.sidebar.map(SidebarItem.page) + [.localAPI] + m.accounts.map({ SidebarItem.account($0.id) }) {
            h.check(h.node("sidebar.\(item.rawValue)") != nil, "no sidebar row for \(item.rawValue)")
            let marked: Bool
            switch item {
            case .localAPI: marked = false
            case .page(let p): marked = attention.pages.contains(p)
            case .account(let a): marked = attention.accounts.contains(a)
            }
            let says = h.mainRoot.all().contains { $0.id == "sidebar.\(item.rawValue)" && $0.texts.contains { $0.contains("Needs attention") } }
            h.check(says == marked, "sidebar mark for \(item.rawValue) should be \(marked ? "shown" : "hidden")")
        }
        h.check(h.mainRoot.all().contains { $0.role == "AXTextField" || $0.role == "AXSearchField" }, "no search field")
        // A gap separates the accounts from the pages, not a heading. (A server's page has an Accounts heading of
        // its own, so only what lies inside the sidebar counts.)
        if let side = h.sidebarColumn.map(h.onScreen) {
            let heading = h.mainRoot.all().contains { $0.texts.contains("Accounts") && side.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
            h.check(!heading, "the sidebar has an Accounts heading")
        } else { h.fail("no sidebar to look for a heading in") }

        // MCP Servers: the status card only when something needs doing; every row says what the presenter says
        // and opens its page; Back returns to the list.
        let card = Presenter.serversCard(input)
        h.check((h.node("status.text") != nil) == (card != nil), "servers card shown=\(h.node("status.text") != nil) expected=\(card != nil)")
        h.check((h.node("status.action") != nil) == (card?.button != nil), "servers card button shown=\(h.node("status.action") != nil)")
        let list = Presenter.serversList(input)
        h.check((h.node("servers.empty") != nil) == list.isEmpty, "the empty message is shown wrongly")
        let items = list.shared + list.found
        // A list's page has its name in the card at its top, so the toolbar doesn't repeat it; a server's page has no
        // card, so there it does. Back and Forward stay where they are throughout.
        if let first = items.first {
            let x = h.node("nav.back")?.frame.minX
            func step(_ what: String, back: Bool, forward: Bool, title: Bool) {
                h.settle(2)
                h.check(m.canGoBack == back && m.canGoForward == forward, "\(what): Back is \(m.canGoBack ? "on" : "off") and Forward is \(m.canGoForward ? "on" : "off")")
                h.check((h.window.titleVisibility == .visible) == title, "\(what): the toolbar \(title ? "doesn't show" : "repeats") the page's name")
                let now = h.node("nav.back")?.frame.minX
                h.check(x != nil && now != nil && abs((now ?? 0) - (x ?? 0)) < 0.5, "\(what): Back moved from \(x ?? -1) to \(now ?? -1)")
            }
            step("the list", back: false, forward: false, title: false)
            h.press("servers.row.\(first.name)")
            step("a server's page", back: true, forward: false, title: true)
            h.press("nav.back")
            step("back on the list", back: false, forward: true, title: false)
            h.press("nav.forward")
            step("forward to the server", back: true, forward: false, title: true)
            h.checkSidebar("on a server's page")
            h.press("nav.back")
        }
        for (n, item) in items.enumerated() {
            guard let row = h.node("servers.row.\(item.name)") else { h.fail("no row for \(item.name)"); continue }
            let shown = row.all().flatMap(\.texts).joined(separator: " ")
            if let note = item.note {
                let want = note.extraCount > 0 ? "\(note.text) +\(note.extraCount)" : note.text
                h.check(shown.contains(want), "\(item.name)'s row says “\(shown)”, not “\(want)”")
            }
            guard n < 10 else { continue }
            h.press("servers.row.\(item.name)")
            h.check(m.place == .server(item.name), "\(item.name)'s row didn't open its page")
            h.check(m.selection == .page(.servers), "a server's page should keep MCP Servers selected")
            h.checkWords(h.mainRoot, "server page \(item.name)")
            checkServerPage(h, item)
            if let id = item.serverId, n < 4 {
                h.press("server.edit")
                h.wait("server sheet \(item.name)") { m.sheet == .server(id) && h.window.attachedSheet != nil }
                h.checkWords(h.sheetRoot, "server sheet \(item.name)")
                h.closeSheet()
            }
            h.press("nav.back")
            h.check(m.place == .item(.page(.servers)), "Back didn't return to the list from \(item.name)")
        }
        if let first = items.first {
            h.press("nav.forward")
            h.check(m.place == .server(items[min(items.count, 10) - 1].name), "Forward didn't go to the last server opened")
            h.go(.page(.servers))
            _ = first
        }

        // Add Server opens its sheet.
        h.press("server.add")
        h.wait("new server sheet") { m.sheet == .server(nil) && h.window.attachedSheet != nil }
        h.checkWords(h.sheetRoot, "new server sheet")
        h.check(h.pasteField != nil, "no box to paste into in the new server sheet")
        h.check(h.node("server.paste", inSheet: true) == nil, "a Paste button would make macOS ask about the clipboard")
        h.check(h.node("quick.edit", inSheet: true) != nil, "no way to enter a server by hand")
        h.check(h.node("quick.add", inSheet: true) != nil, "no Add button")
        h.closeSheet()
        h.checkSidebar("after a sheet closes")

        // Skills, Agents, Commands, Claude Settings, Instructions: a row for each account that matches the presenter.
        for page in SetupPage.sharing {
            h.go(.page(page))
            h.check(m.place == .item(.page(page)), "\(page.rawValue) didn't open")
            h.checkWords(h.mainRoot, "\(page.rawValue) page")
            let rows = Presenter.folderAccounts(page.items[0], input)
            // Claude's accounts first; Codex's on Skills and Instructions, Grok Build's on Skills, Agents and Instructions, Antigravity's on Skills.
            let claude = m.accounts.filter { $0.tool == .claude }
            h.check(rows.map(\.id) == claude.map(\.id), "\(page.rawValue) lists \(rows.map(\.id)), not Claude's accounts")
            let codex = Presenter.codexFolderAccounts(page.items[0], input)
            let grok = Presenter.grokFolderAccounts(page.items[0], input)
            let agy = Presenter.antigravityFolderAccounts(page.items[0], input)
            h.check(codex.isEmpty || page == .skills || page == .instructions, "\(page.rawValue) lists Codex's \(codex.map(\.id))")
            h.check(grok.isEmpty || page == .skills || page == .agents || page == .instructions, "\(page.rawValue) lists Grok Build's \(grok.map(\.id))")
            h.check(agy.isEmpty || page == .skills, "\(page.rawValue) lists Antigravity's \(agy.map(\.id))")
            for row in m.accounts where row.tool == .codex && !codex.contains(where: { $0.id == row.id }) {
                h.check(h.node("share.switch.\(row.id)") == nil, "\(page.rawValue) has a switch for Codex's \(row.id)")
            }
            for row in m.accounts where row.tool == .grok && !grok.contains(where: { $0.id == row.id }) {
                h.check(h.node("share.switch.\(row.id)") == nil, "\(page.rawValue) has a switch for Grok Build's \(row.id)")
            }
            for row in m.accounts where row.tool == .antigravity && !agy.contains(where: { $0.id == row.id }) {
                h.check(h.node("share.switch.\(row.id)") == nil, "\(page.rawValue) has a switch for Antigravity's \(row.id)")
            }
            for row in rows + codex + grok + agy { checkSwitch(h, row.state, "share.switch.\(row.id)", "\(page.rawValue) for \(row.id)") }
            h.check((h.node("share.codexFooter") != nil) == (page == .skills && !codex.isEmpty), "\(page.rawValue)'s Codex footer is shown wrongly")
            h.check((h.node("share.grokFooter") != nil) == (page == .skills && !grok.isEmpty), "\(page.rawValue)'s Grok Build skills footer is shown wrongly")
            h.check((h.node("share.grokAgentsFooter") != nil) == (page == .agents && !grok.isEmpty), "\(page.rawValue)'s Grok Build agents footer is shown wrongly")
            h.check((h.node("share.antigravityFooter") != nil) == (page == .skills && !agy.isEmpty), "\(page.rawValue)'s Antigravity footer is shown wrongly")
            let before = h.actions.log.count
            h.press("share.reveal")
            h.check(h.actions.log.dropFirst(before).contains { $0.hasPrefix("reveal ") }, "Show in Finder on \(page.rawValue) did nothing")
        }
        h.checkSidebar("after changing pages")

        // Every account page: wording, its status, Open / Log In, its sharing switches, Remove.
        for row in m.accounts {
            h.go(.account(row.id))
            h.checkWords(h.mainRoot, "account \(row.id)")
            let st = Presenter.accountStatus(input, slug: row.id)
            h.check(attention.accounts.contains(row.id) == (st != nil), "\(row.id) attention mark doesn't match its status")
            h.check((h.node("status.text") != nil) == (st != nil), "\(row.id)'s status card is shown wrongly")
            h.check((h.node("account.remove") != nil) == (m.identity(row.id)?.isDefault == false), "\(row.id) Remove shown wrongly")
            if row.tool == .codex {
                checkSwitch(h, Presenter.keepInStepSwitch(slug: row.id, input), "account.share.servers", "\(row.id)'s servers")
                for page in SetupPage.sharing {
                    if let c = Presenter.codexFolderAccounts(page.items[0], input).first(where: { $0.id == row.id }) {
                        checkSwitch(h, c.state, "account.share.\(page.rawValue)", "\(row.id)'s \(page.rawValue)")
                    } else {
                        h.check(h.node("account.share.\(page.rawValue)") == nil, "Codex's \(row.id) has a \(page.rawValue) switch")
                    }
                }
                let notes = h.node("account.codexNotes")?.all().flatMap(\.texts).joined(separator: " ") ?? ""
                for note in Presenter.codexAccountNotes(slug: row.id, input) {
                    h.check(notes.contains(note), "\(row.id)'s page doesn't say “\(note)”")
                }
            } else if row.tool == .grok {
                checkSwitch(h, Presenter.keepInStepSwitch(slug: row.id, input), "account.share.servers", "\(row.id)'s servers")
                for page in SetupPage.sharing {
                    if let g = Presenter.grokFolderAccounts(page.items[0], input).first(where: { $0.id == row.id }) {
                        checkSwitch(h, g.state, "account.share.\(page.rawValue)", "\(row.id)'s \(page.rawValue)")
                    } else {
                        h.check(h.node("account.share.\(page.rawValue)") == nil, "Grok Build's \(row.id) has a \(page.rawValue) switch")
                    }
                }
                let notes = h.node("account.grokNotes")?.all().flatMap(\.texts).joined(separator: " ") ?? ""
                for note in Presenter.grokAccountNotes(slug: row.id, input) {
                    h.check(notes.contains(note), "\(row.id)'s page doesn't say “\(note)”")
                }
            } else if row.tool == .antigravity {
                checkSwitch(h, Presenter.keepInStepSwitch(slug: row.id, input), "account.share.servers", "\(row.id)'s servers")
                for page in SetupPage.sharing {
                    if let a = Presenter.antigravityFolderAccounts(page.items[0], input).first(where: { $0.id == row.id }) {
                        checkSwitch(h, a.state, "account.share.\(page.rawValue)", "\(row.id)'s \(page.rawValue)")
                    } else {
                        h.check(h.node("account.share.\(page.rawValue)") == nil, "Antigravity's \(row.id) has a \(page.rawValue) switch")
                    }
                }
                let notes = h.node("account.antigravityNotes")?.all().flatMap(\.texts).joined(separator: " ") ?? ""
                for note in Presenter.antigravityAccountNotes(slug: row.id, input) {
                    h.check(notes.contains(note), "\(row.id)'s page doesn't say “\(note)”")
                }
            } else {
                for page in SetupPage.sharing {
                    checkSwitch(h, Presenter.folderSwitch(page.items[0], slug: row.id, input), "account.share.\(page.rawValue)", "\(row.id)'s \(page.rawValue)")
                }
            }
            let before = h.actions.log.count
            switch row.primary {
            case .open:
                h.press("account.\(row.id).open")
                h.check(h.actions.log.dropFirst(before).contains { $0.hasPrefix("open \(row.id) ") }, "Open \(row.id) didn't open it: \(h.actions.log)")
            case .logIn:
                h.press("account.\(row.id).login")
                h.check(h.actions.log.dropFirst(before).contains("login \(row.id)"), "Log In \(row.id) didn't start a login")
            }
        }

        h.checkSidebar("after the account pages")

        // Add Account is the list's last row at any height, the arrow keys pass over it, and it opens its sheet.
        checkAddAccount(h, "at the usual height")
        h.resize(height: 480)
        checkAddAccount(h, "in the shortest window")
        h.resize(height: 640)
        if let last = m.accounts.last {
            h.go(.account(last.id))
            h.arrow(down: true)
            h.check(m.selection == .account(last.id), "the Down arrow left the last account for \(m.selection?.rawValue ?? "nothing")")
            h.arrow(down: false)
            h.check(m.selection != nil && m.selection != .account(last.id), "the Up arrow didn't move from the last account")
        }
        h.press("account.add")
        h.wait("new account sheet") { m.sheet == .newAccount && h.window.attachedSheet != nil }
        h.checkWords(h.sheetRoot, "new account sheet")
        h.check(h.sheetRoot?.all().contains { $0.texts.contains { $0.contains("~/.claude_name") } } == true,
                "the new account sheet doesn't show where an account with no name yet would go")
        h.closeSheet()

        // ⌘F goes to the search field; a search lists what matches, and a result opens its page.
        m.find(); h.settle()
        h.check(!m.focusSearch, "the search field didn't take ⌘F")
        if let server = items.first {
            m.search = String(server.name.prefix(3)); h.settle()
            h.check(Presenter.search(input, m.search).contains { $0.place == .server(server.name) }, "searching “\(m.search)” doesn't find \(server.name)")
            h.checkWords(h.mainRoot, "search results")
            h.press("search.hit.server/\(server.name)")
            h.check(m.place == .server(server.name), "a search result didn't open \(server.name)")
        }
        m.search = "zz-no-such-thing"; h.settle()
        h.check(h.node("search.none") != nil, "no message for a search that matches nothing")
        m.search = ""; h.settle()
        h.check(h.node("sidebar.page.servers") != nil, "the sidebar didn't come back after the search")
        h.go(.page(.servers))

        scenarioFlows(h)

        if s == DemoScenario.allCases.first {
            h.go(.localAPI);h.press("gateway.connect")
            if h.wait("Connect an App sheet",timeout:4,{h.sheetRoot != nil}) {
                h.press("gateway.choose.t3",inSheet:true)
                let words=h.sheetRoot?.all().flatMap(\.texts) ?? []
                for field in ["Hub URL","Management key","Label (optional)"] {
                    h.check(words.contains(where:{$0.contains(field)}),"T3 setup is missing "+field)
                }
                h.press("sheet.done",inSheet:true)
            }
            h.go(.page(.servers))
        }


        // Nothing here may reach the real Settings window or activate the app, or show on a display.
        h.check(!NSApp.isActive, "the app was activated")
        h.check(!NSScreen.screens.contains { $0.frame.intersects(h.window.frame) }, "the test's window is on a display, at \(h.window.frame.origin)")
    }

    /// Add Account is the list's last row: right under the last account, inside what the list shows once it's
    /// scrolled to its end, and a button to VoiceOver.
    static func checkAddAccount(_ h: Harness, _ when: String) {
        guard let last = h.model.accounts.last, let outline = h.outline, let scroll = outline.enclosingScrollView else { h.fail("\(when): no sidebar list"); return }
        outline.scrollRowToVisible(outline.numberOfRows - 1)
        h.settle()
        guard let row = h.node("sidebar.account.\(last.id)"), let add = h.node("account.add") else { h.fail("\(when): no Add Account"); return }
        let gap = row.frame.minY - add.frame.maxY
        h.check(gap > -1 && gap < 20, "\(when): Add Account is \(Int(gap))pt under the last account, not right under it")
        let list = h.onScreen(scroll)
        let floor = h.node("demo.mark")?.frame.maxY ?? list.minY
        h.check(add.frame.minY >= floor - 0.5 && add.frame.maxY <= list.maxY + 0.5,
                "\(when): Add Account (\(Int(add.frame.minY))–\(Int(add.frame.maxY))) is outside what the list shows (\(Int(floor))–\(Int(list.maxY)))")
        h.check(add.role == "AXButton", "\(when): Add Account is read as \(add.role), not as a button")
    }

    /// A row's control is the one the presenter asks for, in the position it asks for, with its caption.
    static func checkSwitch(_ h: Harness, _ state: AccountSwitch, _ id: String, _ what: String) {
        let toggle = h.node(id)
        let replace = h.node(id.replacingOccurrences(of: "switch", with: "useShared"))
        switch state.control {
        case .toggle:
            h.check(toggle != nil, "\(what): no switch")
            h.check(toggle?.isOn == state.isOn, "\(what): the switch is \(toggle?.isOn.map { $0 ? "on" : "off" } ?? "missing"), should be \(state.isOn ? "on" : "off")")
        case .replace:
            h.check(toggle == nil && replace != nil, "\(what): should offer Use Shared… and no switch")
        case .none:
            h.check(toggle == nil && (replace == nil || !id.contains("switch")), "\(what): a row that can't change has a control")
        }
        if let caption = state.caption, !caption.isEmpty {
            h.check(h.mainRoot.all().contains { $0.texts.contains { $0.contains(caption) } }, "\(what): doesn't say “\(caption)”")
        }
    }

    /// The heading over Claude's accounts: "Claude Code" beside a Codex account (whose group is "Codex"), else "Accounts".
    static func checkAccountHeading(_ h: Harness, _ input: DeckInput, _ what: String) {
        let texts = Set(h.mainRoot.all().flatMap(\.texts))
        let heading = Presenter.claudeAccountsHeading(input)
        h.check(texts.contains(heading), "\(what): no “\(heading)” heading")
        let other = Presenter.hasOtherTools(input) ? "Accounts" : "Claude Code"
        h.check(!texts.contains(other), "\(what) still has the heading “\(other)”")
    }

    /// One server's page: a row for each account shown, the right control in each, and the buttons that apply.
    static func checkServerPage(_ h: Harness, _ item: ServerItem) {
        let m = h.model
        guard let input = m.input else { return }
        let rows = Presenter.serverAccounts(name: item.name, id: item.serverId, input)
        h.check(rows.map(\.id) == m.accounts.map(\.id), "\(item.name) lists \(rows.map(\.id)), not the accounts shown")
        if rows.contains(where: { $0.tool == .claude }) { checkAccountHeading(h, input, item.name) }
        for row in rows { checkSwitch(h, row.state, "server.switch.\(row.id)", "\(item.name) on \(row.id)") }
        if let id = item.serverId {
            h.check(h.node("server.remove") != nil && h.node("server.edit") != nil, "\(item.name): no Remove Server… or Edit…")
            h.check(h.node("server.addToAll") == nil, "\(item.name) is shared but offers Add to Every Account")
            h.check((h.node("server.allOn") != nil) == !Presenter.canTurnOnForAll(name: item.name, id: id, input).isEmpty, "\(item.name): Turn On for All shown wrongly")
        } else {
            // A server that isn't shared yet has nothing to switch: at most the one button, and a line saying why.
            let offered = Presenter.foundDefinition(item.name, input) != nil
            h.check((h.node("server.addToAll") != nil) == offered, "\(item.name): Add to Every Account should be \(offered ? "shown" : "hidden")")
            let footer = h.node("server.foundFooter")?.all().flatMap(\.texts).joined(separator: " ") ?? ""
            h.check(footer.contains(Presenter.foundServerFooter(name: item.name, input)), "\(item.name): the footer says “\(footer)”")
            h.check(h.node("server.remove") == nil && h.node("server.edit") == nil && h.node("server.allOn") == nil, "\(item.name) isn't shared but has shared buttons")
            h.check(!h.mainRoot.all().contains { $0.id.hasPrefix("server.switch.") }, "\(item.name) isn't shared but has switches")
        }
    }

    /// Add Server: paste, check, Return. All keys here are made up.
    static func addServerFlows(_ h: Harness) {
        let m = h.model
        let secret = "acme_madeUpKeyForTheTest0123456789abcdef"
        func has(_ name: String) -> Bool { m.servers.contains { $0.name == name } }
        func def(_ name: String) -> String { m.input?.catalog?.servers.values.first { $0.name == name }?.def.canonicalString ?? "" }
        h.go(.page(.servers))

        // 1. Several lines of JSON pasted with ⌘V arrive whole, the box empties, and Return adds the server.
        h.openAddServer()
        h.paste("""
        {
          "mcpServers": {
            "acme": {
              "type": "http",
              "url": "https://mcp.acme.example/mcp",
              "headers": { "Authorization": "Bearer \(secret)" }
            }
          }
        }
        """)
        guard let q = m.quickAdd, let first = q.items.first, q.items.count == 1 else { h.fail("pasted JSON wasn't read"); h.closeSheet(); return }
        h.check(h.pasteField?.string.isEmpty == true && q.text.isEmpty, "the pasted text stayed in the box")
        h.check(h.node("quick.name", inSheet: true)?.value == "acme", "the name shown is “\(h.node("quick.name", inSheet: true)?.value ?? "")”")
        h.check(h.sheetRoot?.all().contains { $0.texts.contains("https://mcp.acme.example/mcp") } == true, "the whole address isn't shown")
        let variable = first.keys.first?.variable ?? ""
        h.check(first.keys.count == 1 && first.keys[0].wasFound && variable == "ACME_TOKEN", "the key wasn't found (\(first.keys.map(\.variable)))")
        h.check(h.node("quick.keep.\(variable)", inSheet: true) != nil, "no Keep in Keychain box")
        h.checkHidden(secret, "Add Server")
        h.checkWords(h.sheetRoot, "Add Server with a key")
        // Unticking leaves the key in the server as pasted; ticking takes it out again.
        q.update(first.id, variable) { $0.keep = false }
        h.check(q.def(q.items[0]).canonicalString.contains(secret), "unticking didn't leave the key in place")
        q.update(first.id, variable) { $0.keep = true }
        h.check(!q.def(q.items[0]).canonicalString.contains(secret), "ticking didn't take the key out")
        h.pressReturn()
        h.wait("the sheet to close after Return") { h.window.attachedSheet == nil && m.sheet == nil }
        h.idle()
        h.wait("acme to be listed") { has("acme") }
        h.check(def("acme").contains("${\(variable)}") && !def("acme").contains(secret), "the server holds the key itself")
        h.wait("the key to be saved") { m.input?.secrets.contains(variable) == true }
        h.check(m.status?.allGood == true, "after Add: “\(m.status?.text ?? "")”")
        h.check(h.undo.undoActionName == "Add acme", "Undo is named “\(h.undo.undoActionName)”")
        h.check(!h.filesHolding("mcp.acme.example").isEmpty, "the server wasn't written to any account")
        h.check(h.filesHolding(secret).isEmpty, "the key was written to \(h.filesHolding(secret))")
        h.checkHidden(secret, "after Add")

        // 2. Pasting the same key for another server uses the saved one; a different key gets its own name.
        h.openAddServer()
        m.quickAdd?.read(#"claude mcp add --transport http acme https://mcp.acme.example/v2 --header "Authorization: Bearer \#(secret)""#, pasted: true)
        h.settle()
        h.check(m.quickAdd?.items.first?.saved == [variable] && m.quickAdd?.items.first?.keys.isEmpty == true, "the same key wasn't recognised as saved")
        h.check(h.sheetRoot?.all().contains { $0.texts.contains("Sends your saved key \(variable) to mcp.acme.example.") } == true, "the saved key isn't stated")
        h.check(h.node("quick.problem", inSheet: true) != nil && m.quickAdd?.canAdd == false, "a name that's taken can still be added")
        m.quickAdd?.read(#"claude mcp add --transport http acme https://mcp.acme.example/v2 --header "Authorization: Bearer other_\#(secret)""#, pasted: true)
        h.check(m.quickAdd?.items.first?.keys.first?.variable == variable + "_2", "a different key would replace the saved one")
        h.closeSheet()

        // 3. Undo takes the server away again (the key stays in the Keychain, as every key does).
        h.undo.undo(); h.idle()
        h.wait("undo of Add") { !has("acme") }

        // 4. Several servers at once: the one already here is skipped, the rest are one change.
        h.openAddServer()
        m.quickAdd?.read(#"{"mcpServers":{"linear":{"type":"http","url":"https://mcp.linear.app/mcp"},"alpha":{"type":"http","url":"https://mcp.alpha.example/mcp"},"beta":{"command":"npx","args":["-y","beta-mcp"]}}}"#, pasted: true)
        h.settle()
        h.check(m.quickAdd?.items.count == 3, "three servers weren't read")
        h.check(h.sheetRoot?.all().contains { $0.texts.contains("Already added") } == true, "linear isn't marked as already added")
        h.check(m.quickAdd?.addTitle == "Add 2 Servers", "the button reads “\(m.quickAdd?.addTitle ?? "")”")
        h.checkWords(h.sheetRoot, "Add Server with several")
        let linearBefore = def("linear")
        h.press("quick.add", inSheet: true)
        h.wait("the sheet to close") { h.window.attachedSheet == nil && m.sheet == nil }
        h.idle()
        h.wait("both to be listed") { has("alpha") && has("beta") }
        h.check(def("linear") == linearBefore, "the server that was already here changed")
        h.check(h.undo.undoActionName == "Add 2 Servers", "Undo is named “\(h.undo.undoActionName)”")
        h.undo.undo(); h.idle()
        h.wait("undo of both") { !has("alpha") && !has("beta") }
        h.check(has("linear"), "undo took linear too")

        // 5. Edit… opens the form with everything carried over, the found key included.
        h.openAddServer()
        m.quickAdd?.read(#"npx -y gamma-mcp --api-key gamma_\#(secret)"#, pasted: true)
        h.settle()
        let gammaKey = m.quickAdd?.items.first?.keys.first?.variable ?? ""
        h.check(gammaKey == "GAMMA_API_KEY", "the key in the command line became “\(gammaKey)”")
        h.checkHidden(secret, "Add Server with a command")
        h.press("quick.edit", inSheet: true)
        h.wait("the form") { h.node("server.name", inSheet: true) != nil }
        h.check(h.node("server.name", inSheet: true)?.value == "gamma", "the form's name is “\(h.node("server.name", inSheet: true)?.value ?? "")”")
        h.check(h.node("server.args", inSheet: true)?.value == "-y gamma-mcp --api-key '${GAMMA_API_KEY}'"
                || h.node("server.args", inSheet: true)?.value == "-y gamma-mcp --api-key ${GAMMA_API_KEY}", "the form's arguments are “\(h.node("server.args", inSheet: true)?.value ?? "")”")
        h.check(h.node("server.key.\(gammaKey)", inSheet: true) != nil, "the form has no field for the found key")
        h.checkHidden(secret, "the form after Edit…")
        h.press("server.save", inSheet: true)
        h.wait("the form to close") { h.window.attachedSheet == nil && m.sheet == nil }
        h.idle()
        h.wait("gamma to be listed") { has("gamma") }
        h.check(m.input?.secrets.contains(gammaKey) == true, "the found key wasn't saved from the form")
        h.check(h.filesHolding(secret).isEmpty, "the key was written to \(h.filesHolding(secret))")
        h.undo.undo(); h.idle()
        h.wait("undo of gamma") { !has("gamma") }

        // 6. Text that can't be read: pasted text is cleared (it may hold a key), typed text stays.
        h.openAddServer()
        h.paste("not a server \(secret)")
        h.check(h.node("quick.message", inSheet: true) != nil && m.quickAdd?.text.isEmpty == true && h.pasteField?.string.isEmpty == true,
                "unreadable pasted text wasn't cleared")
        h.checkHidden(secret, "unreadable paste")
        m.quickAdd?.text = "not a server"
        h.settle()
        h.pressReturn()
        h.check(m.quickAdd?.text == "not a server" && h.node("quick.message", inSheet: true) != nil, "unreadable typed text was cleared")
        // A web page isn't a server; Enter by Hand… still opens an empty form.
        m.quickAdd?.read("https://github.com/modelcontextprotocol/servers", pasted: true)
        h.settle()
        h.check(m.quickAdd?.message?.contains("web page") == true && m.quickAdd?.canAdd == false, "a web page was taken for a server")
        h.press("quick.edit", inSheet: true)
        h.wait("the empty form") { h.node("server.name", inSheet: true) != nil }
        h.check(h.node("server.name", inSheet: true)?.value.isEmpty == true, "Enter by Hand… didn't open an empty form")
        h.checkWords(h.sheetRoot, "the form by hand")
        h.closeSheet()

        findByName(h)
        h.check(!NSApp.isActive, "Add Server activated the app")
    }

    /// Typing a name: the built-in list, and the registry only when its row is pressed. The registry here is canned.
    static func findByName(_ h: Harness) {
        let m = h.model
        let secret = "prisma_madeUpKeyForTheTest0123456789abcdef"
        func has(_ name: String) -> Bool { m.servers.contains { $0.name == name } }
        func def(_ name: String) -> String { m.input?.catalog?.servers.values.first { $0.name == name }?.def.canonicalString ?? "" }
        func shows(_ text: String) -> Bool { h.sheetRoot?.all().contains { $0.texts.contains { $0.contains(text) } } == true }
        func type(_ text: String) { m.quickAdd?.text = text; h.settle() }
        guard let registry = m.deps.registry as? FixtureRegistry else { h.fail("the test would ask the real registry"); return }

        // 7. A few letters list the servers that start with them. Nothing is sent anywhere. Return takes the first that isn't here yet.
        h.openAddServer()
        type("git")
        h.check(h.node("quick.match.github", inSheet: true) != nil && h.node("quick.match.gitlab", inSheet: true) != nil, "typing “git” didn't list GitHub and GitLab")
        h.check(shows("Already added"), "GitHub isn't marked as already added")
        h.check(h.node("quick.registry", inSheet: true) != nil && shows("Search the MCP registry for “git”"), "no row to search the registry")
        h.check(m.quickAdd?.canAdd == false && m.quickAdd?.whyNot == "Choose a server from the list.", "Add is on while the list is showing")
        h.checkWords(h.sheetRoot, "Add Server with matches")
        h.check(m.quickAdd?.highlighted?.id == "match.gitlab", "Return would press “\(m.quickAdd?.highlighted?.id ?? "nothing")”")
        // The arrow keys move through the rows that can be pressed, and stop at the ends.
        h.pasteField?.doCommand(by: #selector(NSResponder.moveDown(_:))); h.settle(1)
        h.check(m.quickAdd?.highlighted?.id == "registry", "↓ didn't move to the registry row")
        h.pasteField?.doCommand(by: #selector(NSResponder.moveUp(_:))); h.settle(1)
        h.pasteField?.doCommand(by: #selector(NSResponder.moveUp(_:))); h.settle(1)
        h.check(m.quickAdd?.highlighted?.id == "match.gitlab", "↑ didn't move back to GitLab")
        h.pressReturn()
        h.check(m.quickAdd?.items.count == 1 && h.node("quick.name", inSheet: true)?.value == "gitlab", "Return didn't choose GitLab")
        h.check(shows("https://gitlab.com/api/v4/mcp") && m.quickAdd?.text.isEmpty == true && h.pasteField?.string.isEmpty == true, "the chosen server isn't shown with its whole address")
        h.check(registry.asked.isEmpty, "choosing from the list asked the registry about \(registry.asked)")
        h.pressReturn()
        h.wait("the sheet to close after Return") { h.window.attachedSheet == nil && m.sheet == nil }
        h.idle()
        h.wait("gitlab to be listed") { has("gitlab") }
        h.check(def("gitlab") == #"{"type":"http","url":"https://gitlab.com/api/v4/mcp"}"#, "gitlab was written as \(def("gitlab"))")
        h.check(h.undo.undoActionName == "Add gitlab", "Undo is named “\(h.undo.undoActionName)”")
        h.undo.undo(); h.idle()
        h.wait("undo of gitlab") { !has("gitlab") }

        // 8. A key the server can do without: left empty it sends nothing; filled in it goes to the Keychain, never to a file.
        h.openAddServer()
        type("prisma")
        h.press("quick.match.prisma", inSheet: true)
        guard let q = m.quickAdd, let it = q.items.first, let row = it.keys.first else { h.fail("pressing Prisma didn't choose it"); h.closeSheet(); return }
        h.check(row.variable == "PRISMA_TOKEN" && row.optional && h.node("quick.key.PRISMA_TOKEN", inSheet: true) != nil, "Prisma's optional key isn't asked for")
        h.check(q.def(it).canonicalString == #"{"type":"http","url":"https://mcp.prisma.io/mcp"}"#, "an empty optional key still sends a header: \(q.def(it).canonicalString)")
        h.check(q.canAdd, "an optional key left empty blocks Add")
        h.pressReturn()
        h.wait("the sheet to close") { h.window.attachedSheet == nil && m.sheet == nil }
        h.idle()
        h.wait("prisma to be listed") { has("prisma") }
        h.check(def("prisma") == #"{"type":"http","url":"https://mcp.prisma.io/mcp"}"#, "prisma was written as \(def("prisma"))")
        h.check(m.input?.secrets.contains("PRISMA_TOKEN") != true, "an empty key was saved")
        h.undo.undo(); h.idle()
        h.wait("undo of prisma") { !has("prisma") }
        h.openAddServer()
        type("prisma")
        h.pressReturn()
        m.quickAdd?.update(0, "PRISMA_TOKEN") { $0.typed = secret }
        h.settle()
        h.check(m.quickAdd?.items.first.map { m.quickAdd!.def($0).canonicalString } == #"{"headers":{"Authorization":"Bearer ${PRISMA_TOKEN}"},"type":"http","url":"https://mcp.prisma.io/mcp"}"#, "a typed key isn't sent as a reference")
        h.checkHidden(secret, "Add Server with a typed key")
        h.press("quick.add", inSheet: true)
        h.wait("the sheet to close") { h.window.attachedSheet == nil && m.sheet == nil }
        h.idle()
        h.wait("prisma to be listed") { has("prisma") }
        h.wait("the key to be saved") { m.input?.secrets.contains("PRISMA_TOKEN") == true }
        h.check(def("prisma").contains("${PRISMA_TOKEN}") && h.filesHolding(secret).isEmpty, "the typed key was written to \(h.filesHolding(secret))")
        h.undo.undo(); h.idle()
        h.wait("undo of prisma") { !has("prisma") }

        // 9. A name that isn't in the list: the registry is asked only when its row is pressed.
        h.openAddServer()
        type("neon")
        h.check(h.node("quick.registry", inSheet: true) != nil && m.quickAdd?.highlighted == nil, "“neon” didn't offer the registry, unhighlighted")
        h.pressReturn()
        h.check(registry.asked.isEmpty && m.quickAdd?.highlighted?.id == "registry" && h.node("quick.message", inSheet: true) == nil,
                "the first Return did more than point at the registry row (asked: \(registry.asked))")
        h.pressReturn()
        h.wait("the registry's answer") { h.node("quick.result.com.neon/mcp", inSheet: true) != nil }
        h.check(registry.asked == ["neon"], "the registry was asked about \(registry.asked)")
        h.check(shows("com.neon/mcp") && shows("mcp.neon.tech") && shows("io.github.mcp-dir/neon-mcp") && shows("api.mcp.ai"), "rows don't show the full registry name and the host")
        h.check(h.node("quick.registry", inSheet: true) == nil, "the search row is still there after the answer")
        h.check(m.quickAdd?.highlighted?.id == "result.com.neon/mcp", "Return would press “\(m.quickAdd?.highlighted?.id ?? "nothing")”")
        h.checkWords(h.sheetRoot, "Add Server with registry rows")
        h.press("quick.result.com.neon/mcp", inSheet: true)
        h.check(h.node("quick.name", inSheet: true)?.value == "neon" && shows("https://mcp.neon.tech/mcp"), "choosing a registry row didn't show it")
        h.check(m.quickAdd?.items.first?.keys.map(\.variable) == ["NEON_TOKEN"] && m.quickAdd?.items.first?.keys.first?.optional == true, "neon's optional key isn't asked for")
        h.pressReturn()
        h.wait("the sheet to close") { h.window.attachedSheet == nil && m.sheet == nil }
        h.idle()
        h.wait("neon to be listed") { has("neon") }
        h.check(def("neon") == #"{"type":"http","url":"https://mcp.neon.tech/mcp"}"#, "neon was written as \(def("neon"))")
        h.undo.undo(); h.idle()
        h.wait("undo of neon") { !has("neon") }

        // 10. What never goes to the registry: pasted text, anything that looks like a key. And what a failed search says.
        h.openAddServer()
        h.paste("neon")
        h.check(m.quickAdd?.text.isEmpty == true && h.node("quick.message", inSheet: true) != nil && h.node("quick.registry", inSheet: true) == nil,
                "a pasted word that isn't in the list wasn't cleared")
        h.paste("git")
        h.check(m.quickAdd?.text == "git" && h.node("quick.match.gitlab", inSheet: true) != nil, "a pasted name that's in the list didn't list its matches")
        h.check(h.node("quick.registry", inSheet: true) == nil, "pasted text can be sent to the registry")
        type("ghp_abcdefgh")
        h.check(h.node("quick.registry", inSheet: true) == nil, "something that looks like a key can be sent to the registry")
        type("my server")
        h.check(h.node("quick.registry", inSheet: true) == nil, "two words can be sent to the registry")
        h.check(registry.asked == ["neon"], "the registry was asked about \(registry.asked)")
        type("offline")
        h.press("quick.registry", inSheet: true)
        h.wait("the failed search to say so") { shows("Couldn't search right now.") }
        h.check(h.node("quick.registry", inSheet: true) != nil, "a failed search can't be tried again")
        type("zzzz")
        h.press("quick.registry", inSheet: true)
        h.wait("the empty answer to say so") { shows("Nothing to add from the MCP registry for “zzzz”.") }
        h.checkWords(h.sheetRoot, "Add Server with nothing found")
        // Enter by Hand… with a list showing opens an empty form, not whatever was read before.
        h.press("quick.edit", inSheet: true)
        h.wait("the empty form") { h.node("server.name", inSheet: true) != nil }
        h.check(h.node("server.name", inSheet: true)?.value.isEmpty == true, "Enter by Hand… from the list didn't open an empty form")
        h.closeSheet()
    }

    /// The status button and the flows that change things, per scenario.
    static func scenarioFlows(_ h: Harness) {
        let m = h.model
        let everyone = m.accounts.map(\.id)
        func configs() -> [Data?] { everyone.map(h.config) }
        func isOn(_ id: String) -> Bool? { h.node(id)?.isOn }
        switch h.s {
        case .realClone:
            // Sync, then Edit ▸ Undo, then Redo.
            let before = m.status?.text
            h.press("status.action"); h.idle()
            h.check(m.status?.allGood == true, "after Sync the status is “\(m.status?.text ?? "")”")
            h.check(m.lastMessage?.isEmpty == false, "Sync didn't say what it did")
            h.check(h.node("status.text") == nil, "the card stays after everything was done")
            h.checkWords(h.mainRoot, "after Sync")
            h.wait("Undo to be offered") { h.undo.canUndo }
            h.undo.undo(); h.idle()
            h.wait("undo to finish") { m.status?.text == before }
            h.wait("Redo to be offered") { h.undo.canRedo }
            h.undo.redo(); h.idle()
            h.wait("redo to finish") { m.status?.allGood == true }

        case .firstRun:
            h.press("status.action"); h.idle()
            h.check(m.input?.isFirstRun == false, "Use all didn't create the server list")
            h.check(!m.servers.isEmpty, "no servers after Use all")
            h.wait("Undo to be offered") { h.undo.canUndo }
            h.check(h.undo.undoActionName.hasPrefix("Use all"), "Undo is named “\(h.undo.undoActionName)”")
            h.checkWords(h.mainRoot, "after Use all")
            // Now every server has switches.
            if let first = m.servers.first, let account = everyone.first {
                h.show(.server(first.name))
                h.check(h.node("server.switch.\(account)") != nil || h.node("server.useShared.\(account)") != nil, "no switches on \(first.name) after Use all")
                h.check(h.node("server.addToAll") == nil, "\(first.name) still offers Add to Every Account")
                h.go(.page(.servers))
            }

        case .removedOutside, .editedOutside, .onlyOnOne:
            if h.s == .onlyOnOne {
                // The server only one account has: its page offers one thing, which puts it on every account.
                let before = configs()
                h.show(.server("foo"))
                h.press("server.addToAll"); h.idle()
                h.wait("foo to be shared") { m.servers.contains { $0.name == "foo" } }
                h.check(everyone.filter { $0 != "api" }.allSatisfy { h.servers($0)["foo"] != nil }, "foo isn't on every account: \(everyone.filter { h.servers($0)["foo"] == nil })")
                h.check(isOn("server.switch.default") == true && h.node("server.addToAll") == nil, "foo's page didn't turn into switches")
                h.checkWords(h.mainRoot, "after Add to Every Account")
                h.check(h.undo.undoActionName == "Add foo to every account", "Undo is named “\(h.undo.undoActionName)”")
                h.undo.undo(); h.idle()
                h.wait("undo of Add to Every Account") { !m.servers.contains { $0.name == "foo" } }
                h.wait("the files to be put back") { configs() == before }
                h.check(h.node("server.addToAll") != nil, "after undo foo's page doesn't offer Add to Every Account again")
                // Nothing nags about it: no card, no mark; it's just listed as found.
                h.go(.page(.servers))
                h.check(h.node("status.action") == nil && h.node("servers.row.foo") != nil, "a server only one account has should be listed, not flagged")
                h.show(.server("foo"))
                h.press("server.addToAll"); h.idle()
                h.wait("foo to be shared") { m.servers.contains { $0.name == "foo" } }
                h.check(m.status?.allGood == true, "after Add to Every Account the status is “\(m.status?.text ?? "")”")
                h.check(Presenter.serversList(m.input!).found.isEmpty, "foo is still listed as found")
                return
            }
            if h.s == .editedOutside, let input = m.input,
               let found = Presenter.serversList(input).shared.lazy.compactMap({ item in
                   Presenter.serverAccounts(name: item.name, id: item.serverId, input).first { if case .replace = $0.state.control { true } else { false } }.map { (item.name, $0.id) }
               }).first {
                // Use Shared… asks first. Cancel changes nothing; Replace does, and Undo puts the account's version back.
                let (name, slug) = found
                let before = configs()
                let mine = h.servers(slug)[name]
                h.show(.server(name))
                h.press("server.useShared.\(slug)")
                h.answer(false)
                h.check(configs() == before && h.node("server.useShared.\(slug)") != nil, "Cancel changed \(name) on \(slug)")
                h.press("server.useShared.\(slug)")
                h.answer(true); h.idle()
                h.wait("\(name) to be the shared version on \(slug)") { isOn("server.switch.\(slug)") == true }
                h.check(h.servers(slug)[name] != mine, "Replace left \(slug)'s version of \(name)")
                h.undo.undo(); h.idle()
                h.wait("undo of Use Shared") { h.servers(slug)[name] == mine && h.node("server.useShared.\(slug)") != nil }
                h.check(configs() == before, "undo didn't put \(slug)'s file back exactly")
                h.go(.page(.servers))
            } else if h.s == .editedOutside {
                h.fail("no account with a different version to ask about")
            }
            h.press("status.action")
            h.wait("review sheet") { m.sheet == .review && h.window.attachedSheet != nil }
            h.checkWords(h.sheetRoot, "review sheet")
            guard let row = m.reviewRows.first, let first = row.choices.first else { h.fail("no review rows"); h.closeSheet(); return }
            h.press("review.\(row.item.id).\(first.decision.rawValue)", inSheet: true); h.idle()
            h.wait("review row to go") { !m.reviewRows.contains { $0.id == row.id } }
            h.check(h.node("review.empty", inSheet: true) != nil, "review sheet doesn't say it's done")
            h.closeSheet()
            h.check(m.status?.allGood == true, "after Review the status is “\(m.status?.text ?? "")”")

        case .missingKey:
            guard case .addKey(let id)? = m.status?.intent else { h.fail("status isn't Add Key"); return }
            h.press("status.action")
            h.wait("server sheet") { m.sheet == .server(id) && h.window.attachedSheet != nil }
            h.check(h.node("server.key.CONTEXT7_API_KEY", inSheet: true) != nil || h.sheetRoot?.all().contains { $0.id.hasPrefix("server.key.") } == true,
                    "no key field in the server sheet")
            h.closeSheet()
            // The server's own page says which key is missing and opens the same sheet.
            let v = m.input?.catalog.flatMap { c in c.servers[id].map { Catalog.referencedVariables(in: $0.def).sorted() } } ?? []
            if let name = m.servers.first(where: { $0.id == id })?.name, let key = v.first {
                h.show(.server(name))
                h.press("server.addKey.\(key)")
                h.wait("server sheet from the key row") { m.sheet == .server(id) && h.window.attachedSheet != nil }
                h.closeSheet()
            } else { h.fail("no key to add") }
            // Saving the key clears the problem.
            try? m.saveSecrets(v.map { ($0, nil, "test-value") })
            m.loadNow(); h.settle()
            h.check(m.status?.allGood == true, "after saving the key the status is “\(m.status?.text ?? "")”")
            h.check(h.mainRoot.all().allSatisfy { !$0.id.hasPrefix("server.addKey.") }, "Add Key… is still offered after the key was saved")

        case .failedChange:
            h.press("status.action")
            h.check(h.actions.log.last == "settings" && m.settingsTab == .history, "Details didn't go to History")
            m.settingsTab = .general
            h.go(.account("personal"))
            h.press("status.action")
            h.check(h.actions.log.last == "settings" && m.settingsTab == .history, "the account's Details didn't go to History")
            // A switch whose change fails goes back to where it was, and says why.
            h.show(.server("sentry"))
            h.check(isOn("server.switch.work") == true, "sentry isn't waiting on work")
            h.press("server.switch.work"); h.idle()
            h.wait("sentry to be off for work") { isOn("server.switch.work") == false }
            let list = m.input?.catalog
            h.press("server.switch.work"); h.idle()
            h.wait("the failure to be shown") { m.alert != nil }
            h.check(m.alert?.hasPrefix("Couldn't add sentry.") == true, "the failure says “\(m.alert ?? "")”")
            h.check(Copy.bannedWord(in: m.alert ?? "", ignoring: h.names) == nil, "the failure uses an engine word: \(m.alert ?? "")")
            h.check(isOn("server.switch.work") == false, "a change that failed left the switch on")
            h.check(h.servers("work")["sentry"] == nil && m.input?.catalog == list, "a change that failed left something behind")
            m.alert = nil
            h.wait("the alert to close") { h.window.attachedSheet == nil }

        case .invalid:
            guard case .editServer(let id)? = m.status?.intent else { h.fail("status isn't Edit"); return }
            h.press("status.action")
            h.check(m.sheet == .server(id), "Edit didn't open the server")
            h.check(h.node("server.problem", inSheet: true) == nil, "the problem shows before anything was edited")
            h.closeSheet()

        case .allSame:
            guard let linear = m.servers.first(where: { $0.name == "linear" }) else { h.fail("no linear"); return }
            let untouched = configs()
            func listed() -> Bool { m.servers.contains { $0.id == linear.id } }

            // A server's switch. Off really removes the server from that one account; Undo restores the file.
            h.show(.server("linear"))
            h.press("server.switch.work"); h.idle()
            h.wait("linear to be off for work") { isOn("server.switch.work") == false }
            h.check(h.servers("work")["linear"] == nil, "off left linear on work")
            h.check(zip(everyone, zip(configs(), untouched)).allSatisfy { $0.0 == "work" || $0.1.0 == $0.1.1 }, "turning linear off for work touched another account")
            h.check(h.undo.undoActionName == "Remove linear from work", "Undo is named “\(h.undo.undoActionName)”")
            h.check(h.node("result.text") == nil, "a change to one account shouldn't announce itself")
            h.check(listed(), "turning linear off for one account removed it from the list")
            h.undo.undo(); h.idle()
            h.wait("undo of off") { isOn("server.switch.work") == true }
            h.check(configs() == untouched, "undo didn't put work's file back exactly")

            // Two flips, Turn On for All (which says what it did, with Undo), then two undos, newest first.
            h.press("server.switch.work"); h.idle()
            h.wait("linear to be off for work") { isOn("server.switch.work") == false }
            h.check(h.node("server.allOn") != nil, "no Turn On for All while an account is off")
            h.press("server.switch.personal"); h.idle()
            h.wait("linear to be off for personal") { isOn("server.switch.personal") == false }
            h.check(h.servers("work")["linear"] == nil && h.servers("personal")["linear"] == nil, "two flips didn't remove linear from both")
            h.press("server.allOn"); h.idle()
            h.wait("linear to be on for both") { isOn("server.switch.work") == true && isOn("server.switch.personal") == true }
            h.check(h.servers("work")["linear"] != nil && h.servers("personal")["linear"] != nil, "Turn On for All didn't add linear")
            h.check(h.node("server.allOn") == nil, "Turn On for All is offered with nothing to turn on")
            h.check(h.node("result.text") != nil && h.node("result.undo") != nil, "a change to several accounts didn't say so")
            h.checkWords(h.mainRoot, "result bar")
            h.press("result.undo"); h.idle()
            h.wait("undo from the bar") { isOn("server.switch.work") == false && isOn("server.switch.personal") == false }
            h.check(h.node("result.text") == nil, "the bar stayed after its Undo")
            h.undo.undo(); h.idle()
            h.wait("undo of the second flip") { isOn("server.switch.personal") == true && isOn("server.switch.work") == false }
            h.undo.undo(); h.idle()
            h.wait("undo of the first flip") { isOn("server.switch.work") == true }
            h.check(configs() == untouched, "two undos didn't put the files back exactly")

            // An account with a different version: Use Shared… asks first; Cancel changes nothing.
            h.writeServer("personal", "linear", .object(["type": .string("http"), "url": .string("https://changed.example/mcp")]))
            m.loadNow(); h.settle()
            let differing = configs()
            h.check(h.node("server.useShared.personal") != nil && h.node("server.switch.personal") == nil, "a different version should offer Use Shared… and no switch")
            h.checkWords(h.mainRoot, "server page with a different version")
            h.press("server.useShared.personal")
            h.answer(false)
            h.check(configs() == differing && h.node("server.useShared.personal") != nil, "Cancel changed personal's version")
            h.press("server.useShared.personal")
            h.answer(true); h.idle()
            h.wait("personal to have the shared version") { isOn("server.switch.personal") == true }
            h.check(h.servers("personal")["linear"] == h.servers("default")["linear"], "Replace didn't give personal the shared version")
            h.undo.undo(); h.idle()
            h.wait("undo of Use Shared") { h.node("server.useShared.personal") != nil }
            h.check(configs() == differing, "undo didn't put personal's version back exactly")
            if let shared = h.servers("default")["linear"] { h.writeServer("personal", "linear", shared) }
            m.loadNow(); h.settle()
            h.check(isOn("server.switch.personal") == true, "personal didn't go back to the shared version")

            // Remove Server… asks first. Cancel leaves it; Remove takes it off every account; Undo and Redo.
            let whole = configs()
            h.press("server.remove")
            h.answer(false)
            h.check(listed() && configs() == whole, "Cancel removed something")
            h.press("server.remove")
            h.answer(true); h.idle()
            h.wait("linear to go") { !listed() }
            h.check(m.place == .item(.page(.servers)), "removing a server should go back to the list")
            h.check(everyone.allSatisfy { h.servers($0)["linear"] == nil }, "linear is still on \(everyone.filter { h.servers($0)["linear"] != nil })")
            h.check(m.status?.allGood == true, "after remove: “\(m.status?.text ?? "")”")
            h.check(h.undo.undoActionName == "Delete linear", "Undo is named “\(h.undo.undoActionName)”")
            h.undo.undo(); h.idle()
            h.wait("undo") { listed() }
            h.wait("Redo to be offered") { h.undo.canRedo }
            h.undo.redo(); h.idle()
            h.wait("redo") { !listed() }
            h.wait("Undo again") { h.undo.canUndo }
            h.undo.undo(); h.idle()
            h.wait("second undo") { listed() }
            h.check(configs() == whole, "undo of Remove Server didn't put the files back exactly")
            // The same from the Edit sheet, with its red confirmation.
            h.show(.server("linear"))
            h.press("server.edit")
            h.wait("server sheet") { h.window.attachedSheet != nil }
            h.press("server.delete", inSheet: true)
            h.checkWords(h.sheetRoot, "delete confirmation")
            h.press("server.confirm", inSheet: true); h.idle()
            h.wait("the sheet to close") { h.window.attachedSheet == nil }
            h.check(!listed(), "linear is still listed")
            h.undo.undo(); h.idle()
            h.wait("undo of delete") { listed() }

            // Skills: off gives the account a separate copy; an exact copy goes back without a question.
            h.go(.page(.skills))
            if let input = m.input { checkAccountHeading(h, input, "Skills") }
            h.check(h.sharing("work", "skills") == .shared && isOn("share.switch.work") == true, "work doesn't start with shared skills")
            h.press("share.switch.work"); h.idle()
            h.wait("skills to be separate") { h.sharing("work", "skills") == .ownIdentical && isOn("share.switch.work") == false }
            h.check(Presenter.separateNote(m.input!, slug: "work")?.contains("skills") == true, "work doesn't say its skills are separate")
            h.checkWords(h.mainRoot, "skills with a separate copy")
            h.press("share.switch.work"); h.idle()
            h.wait("skills to be shared again") { h.sharing("work", "skills") == .shared && isOn("share.switch.work") == true }
            h.check(m.ask == nil, "an exact copy asked before going back to shared")
            // With a skill of its own in there, on asks first; Cancel leaves the switch and the files alone.
            h.press("share.switch.work"); h.idle()
            h.wait("skills to be separate") { h.sharing("work", "skills") == .ownIdentical }
            let own = h.file("work", "skills/client-only/SKILL.md")!
            try? FileOps.ensureDirectory(own.deletingLastPathComponent())
            try? FileOps.atomicWrite(Data("Client instructions\n".utf8), to: own)
            m.loadNow(); h.settle()
            h.check(h.mainRoot.all().contains { $0.texts.contains("Has 3 skills of its own") }, "the row doesn't count the account's skills")
            h.press("share.switch.work")
            h.wait("the question") { m.ask != nil }
            h.check(isOn("share.switch.work") == true, "the switch should stay where it was put while its question is open")
            h.answer(false)
            h.wait("the switch to go back") { isOn("share.switch.work") == false }
            h.check(h.sharing("work", "skills") == .ownDifferent && (try? Data(contentsOf: own)) == Data("Client instructions\n".utf8), "Cancel changed work's skills")
            h.press("share.switch.work")
            h.answer(true); h.idle()
            h.wait("skills to be shared") { h.sharing("work", "skills") == .shared && isOn("share.switch.work") == true }
            h.check(!FileManager.default.fileExists(atPath: own.path), "the account's skill is still in the shared folder")
            h.undo.undo(); h.idle()
            h.wait("undo of sharing skills") { h.sharing("work", "skills") == .ownDifferent }
            h.check((try? Data(contentsOf: own)) == Data("Client instructions\n".utf8), "undo didn't put the account's skill back exactly")
            h.press("share.switch.work")
            h.answer(true); h.idle()
            h.wait("skills to be shared") { h.sharing("work", "skills") == .shared }

            // Claude Settings: "personal" has its own. Replacing asks; Undo restores the exact file.
            h.go(.page(.settings))
            let mine = h.data("personal", "settings.json")
            h.check(h.sharing("personal", "settings.json") == .ownDifferent && mine != nil, "personal doesn't start with separate settings")
            h.press("share.switch.personal")
            h.answer(false)
            h.check(h.data("personal", "settings.json") == mine && h.sharing("personal", "settings.json") == .ownDifferent, "Cancel changed personal's settings")
            h.wait("the switch to go back") { isOn("share.switch.personal") == false }
            h.press("share.switch.personal")
            h.answer(true); h.idle()
            h.wait("settings to be shared") { h.sharing("personal", "settings.json") == .shared && isOn("share.switch.personal") == true }
            h.checkWords(h.mainRoot, "after sharing settings")
            h.undo.undo(); h.idle()
            h.wait("undo of sharing") { h.sharing("personal", "settings.json") == .ownDifferent }
            h.check(h.data("personal", "settings.json") == mine, "undo didn't put personal's settings back exactly")
            // The same switch on the account's own page asks the same question.
            h.go(.account("personal"))
            h.press("account.share.settings")
            h.answer(false)
            h.check(h.data("personal", "settings.json") == mine, "Cancel on the account page changed personal's settings")

            // Instructions: a separate copy that was edited is replaced only after asking; Undo restores the exact file.
            h.go(.page(.instructions))
            h.press("share.switch.work"); h.idle()
            h.wait("instructions to be separate") { h.sharing("work", "CLAUDE.md") == .ownIdentical }
            let notes = Data("# Work\n\nOnly for this account.\n".utf8)
            try? FileOps.atomicWrite(notes, to: h.file("work", "CLAUDE.md")!)
            m.loadNow(); h.settle()
            h.press("share.switch.work")
            h.answer(true); h.idle()
            h.wait("instructions to be shared") { h.sharing("work", "CLAUDE.md") == .shared }
            h.undo.undo(); h.idle()
            h.wait("undo of sharing instructions") { h.sharing("work", "CLAUDE.md") == .ownDifferent }
            h.check(h.data("work", "CLAUDE.md") == notes, "undo didn't put work's instructions back exactly")
            h.press("share.switch.work")
            h.answer(true); h.idle()
            h.wait("instructions to be shared") { h.sharing("work", "CLAUDE.md") == .shared }

            // Remove Account asks first; Cancel leaves it.
            h.go(.account("work"))
            h.press("account.remove")
            h.wait("remove sheet") { m.sheet == .removeAccount("work") && h.window.attachedSheet != nil }
            h.check(h.node("account.remove.loginInFolder", inSheet: true) == nil, "the remove sheet names a login file work doesn't have")
            h.checkWords(h.sheetRoot, "remove sheet")
            h.closeSheet()
            h.check(m.accounts.contains { $0.id == "work" }, "Cancel removed the account")

            // A Claude Code login kept as a file in the folder is named before the folder goes to the Trash.
            // The file is empty and sits in this made-up home only.
            let workFolder = m.identity("work")?.dir
            let madeUp = workFolder.map { FileOps.realPath($0).hasPrefix(FileOps.realPath(m.env.home) + "/") } ?? false
            h.check(madeUp, "work's folder isn't in the made-up home")
            if let workFolder, madeUp {
                let login = ClaudeLoginFile.url(in: workFolder)
                try? Data().write(to: login)
                h.press("account.remove")
                h.wait("remove sheet") { m.sheet == .removeAccount("work") && h.window.attachedSheet != nil }
                let note = h.node("account.remove.loginInFolder", inSheet: true)?.all().flatMap(\.texts).joined(separator: " ") ?? ""
                h.check(note.contains(CodexLoginFile.goesToTrash), "the remove sheet doesn't say work's login file goes to the Trash (“\(note)”)")
                h.checkWords(h.sheetRoot, "remove sheet with a login file")
                h.closeSheet()
                try? FileManager.default.removeItem(at: login)
                h.check(!ClaudeLoginFile.exists(in: workFolder) && m.accounts.contains { $0.id == "work" }, "the made-up login file is still in work")
            }

            addServerFlows(h)

        case .openSessions:
            // A new account gets every server.
            let count = m.accounts.count
            Task { try? await m.createAccount(name: "uitest") }
            h.wait("the new account") { m.accounts.count == count + 1 }
            h.idle()
            h.check(m.status?.allGood == true, "after New Account: “\(m.status?.text ?? "")”")
            h.check(m.accounts.contains { $0.name == "uitest" }, "new account not listed")
            h.check(m.selection?.slug.flatMap { m.identity($0)?.displayName } == "uitest", "the new account isn't selected")
            h.check(h.node("sidebar.account.uitest") != nil, "the new account isn't in the sidebar")

            // With six accounts in the shortest window the list is longer than the window: Add Account scrolls with
            // it, and still opens its sheet from the end.
            var n = 2
            while m.accounts.count < 6, n < 6 {
                let before = m.accounts.count
                let name = "uitest\(n)"
                Task { try? await m.createAccount(name: name) }
                h.wait("another account") { m.accounts.count == before + 1 }
                h.idle()
                n += 1
            }
            h.check(m.accounts.count >= 6, "couldn't make six accounts")
            h.resize(height: 480)
            if let outline = h.outline {
                outline.scrollRowToVisible(0); h.settle()
                let top = h.node("account.add")?.frame.minY
                checkAddAccount(h, "with six accounts")
                let end = h.node("account.add")?.frame.minY
                h.check(top != nil && end != nil && (end ?? 0) - (top ?? 0) > 8, "with six accounts: Add Account didn't scroll with the list (\(top ?? -1) → \(end ?? -1))")
            }
            h.press("account.add")
            h.wait("new account sheet from the end of the list") { m.sheet == .newAccount && h.window.attachedSheet != nil }
            h.closeSheet()
            h.resize(height: 640)

        case .hiddenAccount:
            h.check(!m.accounts.contains { $0.id == "claude-explicit" }, "hidden account is shown")
            h.check(h.node("sidebar.account.claude-explicit") == nil, "hidden account is in the sidebar")

        case .codex:
            codexFlows(h)

        case .grok:
            grokFlows(h)

        case .thirtyServers:
            h.check(h.mainRoot.all().filter { $0.id.hasPrefix("servers.row.") }.count == m.servers.count, "not every server has a row")
            if let last = m.servers.last {
                m.search = last.name; h.settle()
                h.check(h.node("search.hit.server/\(last.name)") != nil, "searching for \(last.name) doesn't list it")
                m.search = ""; h.settle()
            }
        }
    }

    /// Codex next to Claude: what each page says, a switch that changes one table, and Undo byte for byte.
    /// Every file and folder under `dir`, without following links: names, folder modes, link targets and sizes.
    nonisolated static func tree(_ dir: URL) -> [String] {
        var out: [String] = []
        func walk(_ d: URL, _ prefix: String) {
            for name in ((try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []).sorted() {
                let p = d.appendingPathComponent(name)
                var st = stat()
                guard lstat(p.path, &st) == 0 else { continue }
                switch st.st_mode & S_IFMT {
                case S_IFLNK: out.append("\(prefix)\(name) -> \(FileOps.readLink(p) ?? "?")")
                case S_IFDIR: out.append("\(prefix)\(name)/ \(String(st.st_mode & 0o7777, radix: 8))"); walk(p, prefix + name + "/")
                default: out.append("\(prefix)\(name) \(st.st_size)")
                }
            }
        }
        walk(dir, "")
        return out
    }

    /// Codex's Skills and Instructions rows: what they change, what they leave alone, and Undo.
    static func codexLinkFlows(_ h: Harness) {
        let m = h.model
        guard let codex = m.identity("codex") else { h.fail("no Codex account"); return }
        func isOn(_ id: String) -> Bool? { h.node(id)?.isOn }
        func text(_ id: String) -> String { h.node(id)?.all().flatMap(\.texts).joined(separator: " ") ?? "" }
        func says(_ s: String) -> Bool { h.mainRoot.all().contains { $0.texts.contains { $0.contains(s) } } }
        func reload() { m.loadNow(); h.settle() }
        let source = LinkConfig.load(m.env).source
        let skills = codex.dir.appendingPathComponent("skills")
        let agents = m.env.home.appendingPathComponent(".agents/skills")
        let start = tree(skills), agentsStart = tree(agents)

        // Codex doesn't use shared agents, commands or Claude settings. Claude's accounts are still headed "Claude Code",
        // which says why Codex isn't listed.
        for page in [SetupPage.agents, .commands, .settings] {
            h.go(.page(page))
            h.check(h.node("share.switch.codex") == nil, "\(page.rawValue) has a switch for Codex")
            if let input = m.input { checkAccountHeading(h, input, page.rawValue) }
        }

        // Skills on asks about the empty folder in the way, links each shared skill next to Codex's own, and says so.
        h.go(.page(.skills))
        if let input = m.input { checkAccountHeading(h, input, "Skills") }
        h.check(isOn("share.switch.codex") == false, "Codex's Skills switch starts on")
        h.check(text("share.codexFooter").contains("Shared skills are added next to Codex's own. Turning this off removes only those."),
                "the Skills page's Codex footer says “\(text("share.codexFooter"))”")
        h.press("share.switch.codex")
        h.wait("the question") { m.ask != nil }
        h.check(m.ask?.confirmation.message.contains("1 empty folder in the way of shared skills") == true, "Skills on asks “\(m.ask?.confirmation.message ?? "")”")
        h.answer(true); h.idle()
        h.wait("skills to be on for Codex") { isOn("share.switch.codex") == true }
        for name in ["code-review", "release-notes"] {
            h.check(FileOps.readLink(skills.appendingPathComponent(name)) == source.appendingPathComponent("skills/\(name)").path, "\(name) isn't linked into Codex's skills")
        }
        let on = tree(skills)
        h.check(start.filter { !$0.hasPrefix("release-notes") }.allSatisfy(on.contains), "turning skills on changed Codex's own skills: \(on)")
        h.check(tree(agents) == agentsStart, "turning skills on changed ~/.agents")
        h.check(m.lastMessage?.contains("Added 2 shared skills.") == true && m.lastMessage?.contains(CodexSkills.reloadNote) == true,
                "after Skills on: “\(m.lastMessage ?? "")”")
        h.checkWords(h.mainRoot, "skills on for Codex")
        h.undo.undo(); h.idle()
        h.wait("undo of skills on") { isOn("share.switch.codex") == false }
        h.check(tree(skills) == start, "undo didn't put Codex's skills folder back: \(tree(skills))")

        // A shared skill added later: the account says so, and Add links just that one.
        h.press("share.switch.codex"); h.wait("the question") { m.ask != nil }
        h.answer(true); h.idle()
        h.wait("skills to be on again") { isOn("share.switch.codex") == true }
        let added = source.appendingPathComponent("skills/triage")
        try? FileOps.ensureDirectory(added)
        try? Data("# triage\nDemo content.\n".utf8).write(to: added.appendingPathComponent("SKILL.md"))
        reload()
        h.go(.account("codex"))
        h.check(text("status.text").contains("1 new shared skill isn't in Codex yet."), "Codex's status says “\(text("status.text"))”")
        h.check(isOn("account.share.skills") == true && says("1 new shared skill not added yet"), "Codex's Skills row doesn't say a skill is new")
        h.press("status.action"); h.idle()
        h.wait("triage to be added") { FileOps.readLink(skills.appendingPathComponent("triage")) == added.path }
        h.check(m.lastMessage?.contains("Added 1 shared skill.") == true, "after Add: “\(m.lastMessage ?? "")”")
        h.check(h.node("status.text") == nil, "Codex's status stays after Add")

        // Off, from the account's page: only the app's links go, and the empty folder comes back as it was.
        h.press("account.share.skills"); h.settle()
        h.check(m.ask == nil, "Skills off asked a question")
        h.idle()
        h.wait("skills to be off for Codex") { isOn("account.share.skills") == false }
        h.check(tree(skills) == start, "turning skills off left \(tree(skills))")
        h.check(tree(agents) == agentsStart, "turning skills off changed ~/.agents")
        h.check(m.lastMessage?.contains("Removed 3 shared skills.") == true, "after Skills off: “\(m.lastMessage ?? "")”")
        try? FileManager.default.removeItem(at: added)
        reload()

        // Instructions: Codex reads the shared CLAUDE.md as its AGENTS.md.
        let agentsMD = codex.dir.appendingPathComponent("AGENTS.md"), shared = source.appendingPathComponent("CLAUDE.md")
        h.go(.page(.instructions))
        h.check(isOn("share.switch.codex") == false, "Codex's Instructions switch starts on")
        h.press("share.switch.codex"); h.settle()
        h.check(m.ask == nil, "Instructions on asked when Codex has none")
        h.idle()
        h.wait("instructions to be on for Codex") { isOn("share.switch.codex") == true }
        h.check(FileOps.readLink(agentsMD) == shared.path, "AGENTS.md isn't a link to the shared instructions")
        h.undo.undo(); h.idle()
        h.wait("undo of instructions on") { isOn("share.switch.codex") == false }
        h.check(!FileOps.entryExists(agentsMD), "undo left AGENTS.md")

        // Its own instructions: asking first, a backup, and Undo puts them back exactly.
        let own = Data("# Codex notes\nUse tabs.\n".utf8)
        try? own.write(to: agentsMD)
        reload()
        h.check(says("Has different instructions"), "Codex's own AGENTS.md isn't shown as different")
        h.press("share.switch.codex")
        h.wait("the question") { m.ask != nil }
        h.check(m.ask?.confirmation.message.contains("backup") == true, "replacing AGENTS.md asks “\(m.ask?.confirmation.message ?? "")”")
        h.answer(true); h.idle()
        h.wait("instructions to be on over its own") { isOn("share.switch.codex") == true }
        h.check(FileOps.readLink(agentsMD) == shared.path, "AGENTS.md wasn't replaced with the link")
        h.undo.undo(); h.idle()
        h.wait("undo of replacing AGENTS.md") { isOn("share.switch.codex") == false }
        h.check(!FileOps.isSymlink(agentsMD) && (try? Data(contentsOf: agentsMD)) == own, "undo didn't put Codex's AGENTS.md back")

        // Another instructions file in the folder is pointed out, without naming it.
        let other = codex.dir.appendingPathComponent("AGENTS.override.md")
        try? Data("Other notes.\n".utf8).write(to: other)
        reload()
        h.check(says("Codex is using another instructions file in this folder."), "the other instructions file isn't pointed out")
        h.checkWords(h.mainRoot, "Codex instructions")
        try? FileManager.default.removeItem(at: other)
        try? FileManager.default.removeItem(at: agentsMD)
        reload()
    }

    static func codexFlows(_ h: Harness) {
        let m = h.model
        guard let input = m.input else { h.fail("nothing loaded"); return }
        let everyone = m.accounts.map(\.id)
        func configs() -> [Data?] { everyone.map(h.config) }
        func isOn(_ id: String) -> Bool? { h.node(id)?.isOn }
        func text(_ id: String, inSheet: Bool = false) -> String { h.node(id, inSheet: inSheet)?.all().flatMap(\.texts).joined(separator: " ") ?? "" }
        func says(_ s: String) -> Bool { h.mainRoot.all().contains { $0.texts.contains { $0.contains(s) } } }
        func toml() -> String { h.config("codex").flatMap { String(data: $0, encoding: .utf8) } ?? "" }
        func listed(_ name: String) -> Bool { m.servers.contains { $0.name == name } }

        // The sidebar: Claude's accounts, then Codex's after a wider gap, with no heading.
        h.check(everyone == ["default", "api", "personal", "work", "codex"], "the accounts are in the order \(everyone)")
        h.go(.page(.servers))
        func gap(_ a: String, _ b: String) -> CGFloat? {
            guard let x = h.node("sidebar.account.\(a)"), let y = h.node("sidebar.account.\(b)") else { return nil }
            return x.frame.minY - y.frame.maxY
        }
        if let between = gap("api", "personal"), let before = gap("work", "codex") {
            h.check(before > between + 4, "Codex's accounts aren't set apart: \(Int(before))pt before Codex, \(Int(between))pt between Claude's")
        } else { h.fail("no sidebar rows to measure") }

        // MCP Servers: the found footer names both apps, and a server only Codex has says so.
        h.check(says(Presenter.foundFooter(input)) && Presenter.foundFooter(input).contains("Claude or Codex"), "the found footer doesn't name Claude or Codex")
        h.check(text("servers.row.posthog").contains("Only on Codex"), "posthog's row says “\(text("servers.row.posthog"))”")

        // Each server's page says what Codex does with it.
        h.show(.server("filesystem"))
        h.check(h.node("server.useShared.codex") != nil && says("Uses a different version"), "filesystem doesn't offer Use Shared… on Codex")
        h.show(.server("node_repl"))
        h.check(says("Comes with the ChatGPT app"), "node_repl doesn't say it comes with the ChatGPT app")
        h.check(h.node("server.addToAll") == nil && !h.mainRoot.all().contains { $0.id.hasPrefix("server.switch.") }, "node_repl offers to change it")
        h.check(text("server.foundFooter").contains("It stays as it is there."), "node_repl's footer says “\(text("server.foundFooter"))”")
        h.show(.server("helper"))
        h.check(says("Claude can't choose the folder this server runs in."), "helper doesn't say why Claude can't take it")
        h.check(h.node("server.addToAll") == nil, "helper offers Add to Every Account")
        h.show(.server("posthog"))
        let sent = Presenter.serverSwitch(name: "posthog", id: Presenter.serverId(named: "posthog", input), slug: "codex", input)
        h.check(says("On in Codex") && sent.detail.map(says) == true, "posthog doesn't say Codex sends it as written")
        h.check(h.node("server.switch.codex") == nil, "posthog has a switch on Codex")
        h.show(.server("notion"))
        h.check(isOn("server.switch.codex") == true && isOn("server.switch.work") == false, "notion's switches are wrong")
        h.show(.server("linear"))
        h.check(says("In Claude or Codex"), "linear's login doesn't say where")
        h.check(h.node("server.codexKeyNote") == nil, "linear has a key note but needs no key")

        // A Codex switch: off takes out that one table and nothing else; Undo puts the file back byte for byte.
        let untouched = configs()
        let lines = toml().components(separatedBy: "\n")
        h.press("server.switch.codex"); h.idle()
        h.wait("linear to be off for Codex") { isOn("server.switch.codex") == false }
        let after = toml().components(separatedBy: "\n")
        let cut = lines.count - after.count
        let at = after.indices.first { lines[$0] != after[$0] } ?? after.count
        h.check(cut > 0 && Array(lines[..<at]) == Array(after[..<at]) && Array(lines[(at + cut)...]) == Array(after[at...]),
                "turning linear off for Codex changed more than one place in config.toml")
        let removed = cut > 0 ? lines[at..<(at + cut)].filter { $0.hasPrefix("[") } : []
        h.check(!removed.isEmpty && removed.allSatisfy { $0.hasPrefix("[mcp_servers.linear") }, "turning linear off took out \(removed)")
        h.check(zip(everyone, zip(configs(), untouched)).allSatisfy { $0.0 == "codex" || $0.1.0 == $0.1.1 }, "turning linear off for Codex touched another account")
        h.check(h.undo.undoActionName.contains("linear"), "Undo is named “\(h.undo.undoActionName)”")
        h.undo.undo(); h.idle()
        h.wait("undo of linear off") { isOn("server.switch.codex") == true }
        h.check(configs() == untouched, "undo didn't put config.toml back exactly")

        // On: a server that needs a key gets its table, and the page says where Codex gets the key.
        h.show(.server("search"))
        h.check(h.node("server.codexKeyNote") == nil, "the key note shows before Codex has search")
        h.press("server.switch.codex"); h.settle()
        if m.ask != nil { h.answer(true) }
        h.idle()
        h.wait("search to be on for Codex") { isOn("server.switch.codex") == true }
        h.check(toml().contains("[mcp_servers.search]") && toml().contains("SOURCE"), "turning search on didn't add its table with its key's name")
        let note = Presenter.codexKeyNote(name: "search", id: Presenter.serverId(named: "search", m.input ?? input), m.input ?? input) ?? "(none)"
        h.check(text("server.codexKeyNote").contains(note), "the key note says “\(text("server.codexKeyNote"))”")
        h.checkWords(h.mainRoot, "search on Codex")
        h.undo.undo(); h.idle()
        h.wait("undo of search on") { isOn("server.switch.codex") == false }
        h.check(configs() == untouched, "undo of search on didn't put config.toml back exactly")

        // Remove Server… names Codex and the ChatGPT app; Undo puts every file back.
        h.show(.server("linear"))
        h.press("server.remove")
        h.wait("the question") { m.ask != nil }
        h.check(m.ask?.confirmation.message.contains("It's removed from every account, including Codex and the ChatGPT app.") == true,
                "Remove Server says “\(m.ask?.confirmation.message ?? "")”")
        h.answer(true); h.idle()
        h.wait("linear to go") { !listed("linear") }
        h.check(!toml().contains("[mcp_servers.linear"), "linear is still in config.toml")
        h.undo.undo(); h.idle()
        h.wait("undo of Remove Server") { listed("linear") }
        h.check(configs() == untouched, "undo of Remove Server didn't put the files back exactly")

        // Add Server says All Accounts includes Codex.
        h.go(.page(.servers))
        h.press("server.add")
        h.wait("new server sheet") { m.sheet == .server(nil) && h.window.attachedSheet != nil }
        h.press("quick.edit", inSheet: true)
        h.wait("the form") { h.node("server.name", inSheet: true) != nil }
        h.check(text("server.allAccountsNote", inSheet: true).contains(Presenter.allAccountsNote(input) ?? "(none)"),
                "Add Server says “\(text("server.allAccountsNote", inSheet: true))”")
        h.closeSheet()

        codexLinkFlows(h)

        // The Codex account's page: one Servers switch and who else reads its file. Off writes nothing; Undo.
        h.go(.account("codex"))
        h.check(isOn("account.share.servers") == true, "Codex's Servers switch is off")
        for n in Presenter.codexAccountNotes(slug: "codex", input) { h.check(text("account.codexNotes").contains(n), "Codex's page doesn't say “\(n)”") }
        h.check(says("Also used by the ChatGPT app."), "Codex's page doesn't mention the ChatGPT app")
        h.press("account.share.servers"); h.settle()
        if m.ask != nil { h.answer(true) }
        h.idle()
        h.wait("Codex to stop using shared servers") { isOn("account.share.servers") == false }
        h.check(configs() == untouched, "turning off shared servers changed a file")
        h.check(says("Keeps only its own servers"), "the switch doesn't say what off means")
        h.undo.undo(); h.idle()
        h.wait("undo of shared servers off") { isOn("account.share.servers") == true }
        h.check(configs() == untouched, "undo changed a file")

        // New Account: choosing Codex shows where it goes and what it gets.
        h.press("account.add")
        h.wait("new account sheet") { m.sheet == .newAccount && h.window.attachedSheet != nil }
        if let picker = h.node("newAccount.tool", inSheet: true) {
            let codex = picker.all().first { $0.id != "newAccount.tool" && $0.texts.contains("Codex") }
            if codex?.press() != true, let w = h.window.attachedSheet?.contentView {
                func find(_ v: NSView) -> NSSegmentedControl? { (v as? NSSegmentedControl) ?? v.subviews.lazy.compactMap(find).first }
                if let seg = find(w) { seg.selectedSegment = 1; seg.sendAction(seg.action, to: seg.target) }
            }
            h.settle(2)
            h.check(text("newAccount.folder", inSheet: true).contains("~/.codex_name"), "the folder line says “\(text("newAccount.folder", inSheet: true))”")
            h.check(text("newAccount.text", inSheet: true).contains(Presenter.newAccountText(tool: .codex, useShared: true)),
                    "the sheet says “\(text("newAccount.text", inSheet: true))”")
            h.checkWords(h.sheetRoot, "new Codex account sheet")
        } else { h.fail("New Account has no choice of app") }
        h.closeSheet()

        // A new Codex account: private folder and file, the shared servers Codex can take, none it can't.
        let count = m.accounts.count
        Task { try? await m.createAccount(name: "uitest", useShared: true, tool: .codex) }
        h.wait("the new Codex account") { m.accounts.count == count + 1 }
        h.idle()
        guard let made = m.identity("codex-uitest") else { h.fail("no codex-uitest account"); return }
        let fm = FileManager.default
        let mode = { (u: URL) in ((try? fm.attributesOfItem(atPath: u.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1 }
        let file = made.configFile(home: m.env.home)
        h.check(mode(made.dir) == 0o700 && mode(file) == 0o600, "the new folder is \(String(mode(made.dir), radix: 8)) and its file \(String(mode(file), radix: 8))")
        let made_ = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        h.check(made_.contains("[mcp_servers.linear]"), "the new Codex account didn't get linear")
        h.check(!made_.contains("posthog") && !made_.contains("node_repl"), "the new Codex account got a server only the default Codex has")
        h.check(m.status?.allGood == true, "after New Account: “\(m.status?.text ?? "")”")
        let source = LinkConfig.load(m.env).source
        h.check(FileOps.readLink(made.dir.appendingPathComponent("AGENTS.md")) == source.appendingPathComponent("CLAUDE.md").path,
                "the new Codex account's AGENTS.md isn't the shared instructions")
        for skill in CodexSkills.shared(m.env) {
            h.check(FileOps.readLink(made.dir.appendingPathComponent("skills/\(skill.folder)")) == skill.path, "the new Codex account didn't get \(skill.folder)")
        }

        // Remove refuses while a Codex session is open in it, before anything goes to the Trash.
        guard let now = m.input else { return }
        let plan = ProfileManager.removalPlan(made, scan: now.scan)
        h.check(plan.runningSessions == 1, "the open Codex session in codex-uitest isn't seen (\(plan.runningSessions))")
        guard plan.runningSessions == 1 else { return } // Never risk the Trash.
        h.go(.account("codex-uitest"))
        h.press("account.remove")
        h.wait("remove sheet") { m.sheet == .removeAccount("codex-uitest") && h.window.attachedSheet != nil }
        h.check(text("account.remove.sessions", inSheet: true).contains(ProfileManager.quitFirst(plan)), "the sheet doesn't ask to quit Codex first")
        h.check(h.sheetRoot?.all().contains { $0.texts.contains { $0.contains("Logins to servers are shared by every Codex folder") } } == true,
                "the sheet doesn't say server logins stay")
        h.checkWords(h.sheetRoot, "remove Codex account sheet")
        h.closeSheet()
        final class Box { var text: String?; var done = false }
        let box = Box()
        Task { box.text = await m.removeAccount("codex-uitest", deleteLogin: false); box.done = true }
        h.wait("the refusal") { box.done }
        h.check(box.text?.contains("Quit the 1 Codex session open in it first.") == true, "Remove said “\(box.text ?? "nothing")”")
        h.check(fm.fileExists(atPath: made.dir.path) && m.identity("codex-uitest") != nil, "a refused Remove still removed the account")
    }

    /// Grok Build next to Claude: headings, key note, skills/agents links, server toggle and Undo byte-for-byte.
    static func grokFlows(_ h: Harness) {
        let m = h.model
        guard let grok = m.identity("grok") else { h.fail("no Grok Build account"); return }
        func isOn(_ id: String) -> Bool? { h.node(id)?.isOn }
        func text(_ id: String) -> String { h.node(id)?.all().flatMap(\.texts).joined(separator: " ") ?? "" }
        let file = grok.configFile(home: m.env.home)
        let beforeBytes = try? Data(contentsOf: file)

        // Toggle `github` on for Grok Build, verify key note and Undo byte-for-byte.
        h.show(.server("github"))
        h.check(isOn("server.switch.grok") == false, "github starts on for Grok Build")
        h.press("server.switch.grok"); h.idle()
        h.wait("github on for Grok Build") { isOn("server.switch.grok") == true }
        h.check(text("server.grokKeyNote").contains("grok-<name>"), "server.grokKeyNote missing: “\(text("server.grokKeyNote"))”")
        h.checkWords(h.mainRoot, "github on for Grok Build")
        h.undo.undo(); h.idle()
        h.wait("github undone for Grok Build") { isOn("server.switch.grok") == false }
        h.check((try? Data(contentsOf: file)) == beforeBytes, "undo didn't restore Grok Build config.toml byte-for-byte")

        // Agents on & off for Grok Build: links top-level lowercase *.md without touching Grok's own triage.md.
        let agentsDir = grok.dir.appendingPathComponent("agents")
        let agentsBefore = tree(agentsDir)
        h.go(.page(.agents))
        h.check(isOn("share.switch.grok") == false, "Grok Build Agents switch starts on")
        h.check(text("share.grokAgentsFooter").contains("Shared agents are added next to Grok Build's own."),
                "Agents page Grok footer says “\(text("share.grokAgentsFooter"))”")
        h.press("share.switch.grok"); h.idle()
        h.wait("agents on for Grok Build") { isOn("share.switch.grok") == true }
        h.check(FileOps.isSymlink(agentsDir.appendingPathComponent("reviewer.md")), "reviewer.md wasn't linked into Grok Build")
        h.check(FileOps.exists(agentsDir.appendingPathComponent("triage.md")), "Grok Build's own triage.md disappeared")
        h.checkWords(h.mainRoot, "agents on for Grok Build")
        h.undo.undo(); h.idle()
        h.wait("agents undone for Grok Build") { isOn("share.switch.grok") == false }
        h.check(tree(agentsDir) == agentsBefore, "undo didn't restore Grok Build agents dir: \(tree(agentsDir))")

        // Plugins tab switch to Grok Build works cleanly and passes Copy.banned check.
        m.pluginProviderTab = .grok
        h.go(.page(.plugins))
        h.checkWords(h.mainRoot, "Grok Build plugins tab")
        m.pluginProviderTab = .claude
    }
}
