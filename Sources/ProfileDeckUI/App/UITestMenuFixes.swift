import AppKit
import ProfileKit
import DeckPresenter

/// Every fix the menu offers in each scenario, clicked the way AppKit sends it: through the controller's handler, on
/// the item `MenuBuilder` made. Each runs on a fresh copy of the scenario with no window showing, and must write
/// without a window or Edit ▸ Undo, leave an Undo row, and have that row put every file back.
extension UITest {
    @MainActor final class FixBox {
        let label: String
        let model: AppModel
        let root: URL
        let undo = UndoManager()
        let windows = AppWindows()
        let controller: MenuBarController

        init(_ s: DemoScenario, label: String, prepare: (URL) throws -> Void) throws {
            self.label = label
            root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-uitest-fix-\(s.rawValue)-\(UUID().uuidString.prefix(6))")
            var deps = try Deps.demo(s, root: root)
            if s == .failedChange { deps.runner = FailingClaude(home: deps.env.home, failDirs: ["work", "personal"]) }
            model = AppModel(deps: deps, actions: RecordedActions(chosenFolder: nil))
            model.undoManager = undo
            // The app's first read records the accounts there, so one `prepare` adds is new.
            model.keepsKnownAccounts = true
            model.loadNow()
            try prepare(root)
            model.loadNow()
            controller = MenuBarController(model: model, windows: windows)
            let m = model, done = Harness.Done()
            Task {
                await m.adoptCodexIfNeeded()
                await m.adoptGrokIfNeeded()
                done.yes = true
            }
            _ = wait("Codex and Grok Build to be added") { done.yes }
            // As in the menu bar with every window closed.
            model.windowShowing(false)
        }

        func fail(_ m: String) { UITest.failures.append("[\(label)] menu fix: \(m)") }
        func check(_ c: Bool, _ m: @autoclosure () -> String) { if c { UITest.passes += 1 } else { fail(m()) } }

        @discardableResult
        func wait(_ what: String, timeout: TimeInterval = 15, _ cond: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if cond() { return true }
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            fail("timed out waiting for \(what)")
            return false
        }

        var items: [KeyedMenuItem] {
            MenuBuilder.items(model.menuBar, target: controller, action: #selector(MenuBarController.fire(_:))).compactMap { $0 as? KeyedMenuItem }
        }

        /// What a fix and its Undo may change: each account's servers, the shared list's accounts and two settings.
        struct Files: Equatable {
            var servers: [String: [String: JSONValue]]
            var shared: [String: Catalog.ProfileSpec]
            var ignored: Set<String>
            var kept: Set<String>
        }
        var files: Files {
            let s = AppSettings.load(model.env)
            return Files(servers: (model.input?.scan.statuses ?? [:]).mapValues(\.config.mcpServers),
                         shared: model.input?.catalog?.profiles ?? [:],
                         ignored: Set(s.ignored), kept: Set(s.keptSeparate))
        }

        var names: [String] {
            guard let input = model.input else { return [] }
            var out = input.scan.identities.flatMap { [$0.displayName, $0.slug] } + model.accounts.map(\.name)
            out += input.catalog?.servers.values.map(\.name) ?? []
            out += input.scan.statuses.values.flatMap { $0.config.mcpServers.keys }
            return out
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    /// The scenarios, plus one with an account made outside the app.
    static func checkMenuFixes(_ scenarios: [DemoScenario]) {
        var cases: [(DemoScenario, String, (URL) throws -> Void)] = scenarios.map { s in (s, s.rawValue, { _ in }) }
        if scenarios.contains(.realClone) {
            cases.append((.realClone, "realClone + new account", { root in
                let dir = root.appendingPathComponent(".claude_4")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data(#"{"mcpServers":{}}"#.utf8).write(to: dir.appendingPathComponent(".claude.json"))
            }))
        }
        for (s, label, prepare) in cases {
            // What can be clicked, read once; each click then gets its own copy of the scenario.
            let clicks: [(problem: String, title: String)]
            do {
                let b = try FixBox(s, label: label, prepare: prepare)
                defer { b.remove() }
                clicks = b.items.compactMap { i in
                    guard let k = i.key, case .button(let p, let t) = k, i.isEnabled, b.model.menuBar.action(for: k)?.isFix == true else { return nil }
                    return (p, t)
                }
                if label.hasSuffix("new account") { b.check(clicks.contains { $0.title == "Use Shared Servers" }, "no Use Shared Servers for account 4") }
            } catch { failures.append("[\(label)] menu fix: couldn't build: \(error)"); continue }
            for c in clicks {
                do {
                    let b = try FixBox(s, label: label, prepare: prepare)
                    defer { b.remove() }
                    checkFix(b, problem: c.problem, title: c.title, expectFailure: s == .failedChange)
                } catch { failures.append("[\(label)] menu fix: couldn't build: \(error)") }
            }
        }
    }

    private static func checkFix(_ b: FixBox, problem: String, title: String, expectFailure: Bool) {
        let m = b.model
        let what = "“\(title)” (\(problem))"
        guard let item = b.items.first(where: { $0.key == .button(problem: problem, title: title) }) else { b.fail("\(what) isn't in the menu"); return }
        let before = b.files
        let shown = NSApp.windows.filter(\.isVisible).count

        b.controller.fire(item)
        guard b.wait("\(what) to finish", { (m.menuUndo != nil || m.menuResult != nil) && !m.busy && !m.menuChangeRunning }) else { return }
        b.check(NSApp.windows.filter(\.isVisible).count == shown && !NSApp.isActive, "\(what) brought a window forward")
        b.check(!b.undo.canUndo, "\(what) went into Edit ▸ Undo")
        b.check(m.alert == nil && m.lastError == nil, "\(what) left an alert for a window that isn't showing: \(m.alert ?? m.lastError ?? "")")
        b.check(m.updatingSlug == nil, "\(what) still says it's updating")
        let after = b.items
        for i in after {
            for t in [i.title, i.subtitle].compactMap({ $0 }) {
                if let w = Copy.bannedWord(in: t, ignoring: b.names) { b.fail("after \(what): “\(t)” uses “\(w)”") } else { UITest.passes += 1 }
            }
        }
        if let r = m.menuResult {
            b.check(expectFailure && r.title == "Couldn't finish \(title)", "\(what) says “\(r.title)” \(r.subtitle ?? "")")
            b.check(r.subtitle.map { !$0.isEmpty && !$0.hasSuffix(".") } ?? true, "\(what)'s reason reads “\(r.subtitle ?? "")”")
            return
        }
        b.check(b.files != before, "\(what) changed nothing")
        b.check(!m.menuBar.allProblems.contains { $0.id == problem && $0.buttons.contains { $0.title == title } }, "\(what) is still offered after it ran")
        guard let u = m.menuUndo else { b.fail("\(what) left no Undo row"); return }
        b.check(u.title == "Undo \(title)" && !u.subtitle.isEmpty, "\(what)'s Undo row reads “\(u.title)” / “\(u.subtitle)”")
        guard let row = after.first(where: { $0.key == .undo }) else { b.fail("\(what): no Undo item in the menu"); return }
        b.check(after.first === row && row.isEnabled && row.title == u.title && row.subtitle == u.subtitle, "\(what): the Undo item isn't the menu's first line")

        b.controller.fire(row)
        guard b.wait("Undo \(title) to finish", { (m.menuUndo == nil || m.menuResult != nil) && !m.busy && !m.menuChangeRunning }) else { return }
        b.check(m.menuResult == nil && m.alert == nil, "Undo \(title) says “\(m.menuResult?.title ?? m.alert ?? "")”")
        b.check(b.files == before, "Undo \(title) didn't put the files back")
        b.check(!m.menuBar.allProblems.isEmpty && !b.undo.canUndo, "after Undo \(title) the problem is gone or Edit ▸ Undo has it")
        b.check(!b.items.contains { $0.key == .undo }, "the Undo item is still there after Undo \(title)")
    }
}
