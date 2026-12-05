import AppKit
import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// Fixes clicked in the menu bar's menu: each finds its problem again, writes through the window's code, leaves an
/// Undo row (never Edit ▸ Undo), and says so in the menu when it can't.
@Suite @MainActor struct MenuFixTests {
    @MainActor final class Box {
        let model: AppModel
        let root: URL
        let undo = UndoManager()
        init(_ s: DemoScenario, _ prepare: (URL) throws -> Void = { _ in }) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-menufix-\(s.rawValue)-\(UUID().uuidString.prefix(6))")
            let deps = try Deps.demo(s, root: root)
            model = AppModel(deps: deps, actions: RecordedActions(chosenFolder: nil))
            model.undoManager = undo
            // The app's first read records the accounts there, so one `prepare` adds is new.
            model.keepsKnownAccounts = true
            model.loadNow()
            try prepare(root)
            model.loadNow()
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        var plans: Int { model.input?.plans.count ?? 0 }
        func servers(_ folder: String?) -> [String: JSONValue] {
            let slug = folder ?? model.input?.visible.first?.slug ?? ""
            return model.input?.scan.status(slug)?.config.mcpServers ?? [:]
        }
    }

    static let other: JSONValue = ["type": "stdio", "command": "other-mcp", "args": [], "env": [:]]

    func problem(_ m: AppModel, _ kind: MenuProblem.Kind) throws -> MenuProblem {
        try #require(m.menuBar.allProblems.first { $0.kind == kind }, "no \(kind) problem in \(m.menuBar.allProblems.map(\.heading))")
    }
    func key(_ p: MenuProblem, _ title: String) -> MenuKey { .button(problem: p.id, title: title) }

    // MARK: Changes

    @Test func addToAllWritesAndUndoes() async throws {
        let b = try Box(.onlyOnOne); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .extra)
        let plans = b.plans
        await m.menuFix(key(p, "Add to All Accounts"))
        #expect(!m.busy && m.menuResult == nil && m.alert == nil)
        #expect(b.plans == plans + 1 && m.input?.plans.first?.title == "Add foo to every account")
        #expect(b.servers("personal")["foo"] != nil)
        #expect(m.menuUndo?.title == "Undo Add to All Accounts" && m.menuUndo?.subtitle == "foo")
        #expect(m.menuBar.undo == m.menuUndo && m.menuBar.action(for: .undo) == .undo)
        #expect(!m.menuBar.allProblems.contains { $0.id == p.id })
        #expect(!b.undo.canUndo, "a fix from the menu stays out of Edit ▸ Undo")
        #expect(m.result == nil, "no line under the window's page for a change from the menu")

        await m.menuFix(.undo)
        #expect(m.menuUndo == nil && m.menuResult == nil)
        #expect(m.input?.plans.first?.title == "Undo “Add foo to every account”")
        #expect(b.servers("personal")["foo"] == nil)
        #expect(m.menuBar.allProblems.map(\.id) == [p.id])
        #expect(!b.undo.canUndo)
    }

    @Test func addItBack() async throws {
        let b = try Box(.removedOutside); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .removed)
        await m.menuFix(key(p, "Add It Back"))
        #expect(b.servers("work")["linear"] != nil)
        #expect(m.menuUndo?.title == "Undo Add It Back" && m.menuUndo?.subtitle == "linear")
        #expect(m.menuBar.allProblems.isEmpty)
        await m.menuFix(.undo)
        #expect(b.servers("work")["linear"] == nil)
        // Undo is Ornetic's own change, so work is now just missing linear (as after Edit ▸ Undo in the window).
        #expect(m.menuBar.allProblems.map(\.id) == ["behind"])
    }

    @Test func anUpdateRunsWhenItsStepsAreTheSame() async throws {
        let b = try Box(.realClone); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .behind)
        await m.menuFix(key(p, "Add zoo-mcp to Default"))
        #expect(m.menuResult == nil, "the steps worked out from the files the change is built from should match the menu's")
        #expect(b.servers(nil)["zoo-mcp"] != nil)
        #expect(m.menuUndo?.title == "Undo Add zoo-mcp to Default" && m.menuUndo?.subtitle == "Default")
        #expect(m.menuBar.allProblems.isEmpty)
        await m.menuFix(.undo)
        #expect(b.servers(nil)["zoo-mcp"] == nil && m.menuBar.allProblems.map(\.id) == [p.id])
    }

    @Test func useSharedServersOnANewAccount() async throws {
        let b = try Box(.realClone) { root in
            try DemoScenario.writeJSON(["mcpServers": .object([:])], root.appendingPathComponent(".claude_4/.claude.json"))
        }
        defer { b.remove() }
        let m = b.model
        let p = try problem(m, .newAccount)
        await m.menuFix(key(p, "Use Shared Servers"))
        #expect(m.input?.catalog?.profiles["4"] != nil && !b.servers("4").isEmpty)
        #expect(m.menuUndo?.title == "Undo Use Shared Servers" && m.menuUndo?.subtitle == "Account 4")
        #expect(!m.menuBar.allProblems.contains { $0.kind == .newAccount })
        #expect(!b.undo.canUndo)
        await m.menuFix(.undo)
        #expect(m.input?.catalog?.profiles["4"] == nil)
        #expect(m.menuBar.allProblems.contains { $0.id == p.id })
    }

    // MARK: Settings-only choices

    @Test func keepOnOneAccountOnly() async throws {
        let b = try Box(.onlyOnOne); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .extra)
        let plans = b.plans
        await m.menuFix(key(p, "Keep on work Only"))
        #expect(AppSettings.load(m.env).ignored == ["work/foo"])
        #expect(b.plans == plans, "only a setting changed")
        #expect(m.menuUndo == MenuUndo(button: "Keep on work Only", subtitle: "foo", kind: .settings(ignored: ["work/foo"], keptSeparate: [])))
        #expect(m.menuBar.allProblems.isEmpty && !m.busy)
        await m.menuFix(.undo)
        #expect(AppSettings.load(m.env).ignored.isEmpty && m.menuUndo == nil)
        #expect(m.menuBar.allProblems.map(\.id) == [p.id])
    }

    @Test func leaveAsIsOnEveryAccount() async throws {
        let b = try Box(.allSame) { root in
            for f in [nil, "work", "personal", "api"] { try DemoScenario.setServers(root, f) { $0["bar"] = Self.other } }
        }
        defer { b.remove() }
        let m = b.model
        let p = try problem(m, .extra)
        await m.menuFix(key(p, "Leave As Is"))
        #expect(AppSettings.load(m.env).ignored.count == 4)
        #expect(m.menuBar.allProblems.isEmpty)
        await m.menuFix(.undo)
        #expect(AppSettings.load(m.env).ignored.isEmpty && m.menuBar.allProblems.map(\.id) == [p.id])
    }

    @Test func keepSeparate() async throws {
        let b = try Box(.realClone) { root in
            try DemoScenario.writeJSON(["mcpServers": .object([:])], root.appendingPathComponent(".claude_4/.claude.json"))
        }
        defer { b.remove() }
        let m = b.model
        let p = try problem(m, .newAccount)
        await m.menuFix(key(p, "Keep Separate"))
        #expect(AppSettings.load(m.env).keptSeparate == ["4"])
        #expect(m.menuUndo == MenuUndo(button: "Keep Separate", subtitle: "Account 4", kind: .settings(ignored: [], keptSeparate: ["4"])))
        #expect(!m.menuBar.allProblems.contains { $0.kind == .newAccount })
        await m.menuFix(.undo)
        #expect(AppSettings.load(m.env).keptSeparate.isEmpty && m.menuUndo == nil)
        #expect(m.menuBar.allProblems.contains { $0.id == p.id })
    }

    @Test func aSettingsUndoRowGoesWhenItsValueIsGone() async throws {
        let b = try Box(.onlyOnOne); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .extra)
        await m.menuFix(key(p, "Keep on work Only"))
        #expect(m.menuUndo != nil)
        var s = AppSettings.load(m.env); s.ignored = []; try s.save(m.env)
        await m.refresh()
        #expect(m.menuUndo == nil)
    }

    // MARK: Finding the problem again

    @Test func aProblemThatChangedWritesNothing() async throws {
        let b = try Box(.removedOutside); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .removed)
        let plans = b.plans
        // Removed from another account after the menu was read.
        try DemoScenario.setServers(b.root, "personal") { $0["linear"] = nil }
        await m.menuFix(key(p, "Add It Back"))
        #expect(b.plans == plans && b.servers("work")["linear"] == nil)
        #expect(m.menuResult == .changed && m.menuBar.result == .changed && m.menuUndo == nil)
        #expect(m.menuBar.allProblems.first?.heading == "linear was removed from personal and work")
    }

    @Test func aProblemThatWentAwayDoesNothing() async throws {
        let b = try Box(.removedOutside); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .removed)
        let def = try #require(b.servers(nil)["linear"])
        try DemoScenario.setServers(b.root, "work") { $0["linear"] = def }
        let plans = b.plans
        await m.menuFix(key(p, "Add It Back"))
        #expect(b.plans == plans && m.menuResult == nil && m.menuUndo == nil)
        #expect(m.menuBar.allProblems.isEmpty)
    }

    @Test func anUpdateWhoseStepsChangedIsNotRun() async throws {
        let b = try Box(.realClone); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .behind)
        var c = try #require(Catalog.load(m.env))
        let id = try #require(c.serverID(named: "zoo-mcp"))
        c.servers[id]!.def = DemoHome.http("https://mcp.zoo.example/v2")
        try c.save(m.env)
        let plans = b.plans
        await m.menuFix(key(p, "Add zoo-mcp to Default"))
        #expect(m.menuResult == .changed && b.plans == plans && b.servers(nil)["zoo-mcp"] == nil)
    }

    @Test func anUpdateChecksAgainOnWhatItIsBuiltFrom() async throws {
        let b = try Box(.realClone); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .behind)
        // The menu's rescan still sees the old files; the change itself reads the new ones.
        let stale = try #require(m.input)
        m.loader = { _ in stale }
        var c = try #require(Catalog.load(m.env))
        let id = try #require(c.serverID(named: "zoo-mcp"))
        c.servers[id]!.def = DemoHome.http("https://mcp.zoo.example/v2")
        try c.save(m.env)
        let plans = b.plans
        await m.menuFix(key(p, "Add zoo-mcp to Default"))
        #expect(m.menuResult == .changed && b.plans == plans && m.menuUndo == nil)
        #expect(!m.busy && m.updatingSlug == nil)
    }

    // MARK: Waiting, failing and the result line

    @Test func fixesWaitForTheWindow() async throws {
        let b = try Box(.onlyOnOne); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .extra)
        let plans = b.plans
        m.sheet = .review
        await m.menuFix(key(p, "Add to All Accounts"))
        m.sheet = nil
        m.flipping["work"] = true
        await m.menuFix(key(p, "Keep on work Only"))
        m.flipping = [:]
        #expect(b.plans == plans && AppSettings.load(m.env).ignored.isEmpty && m.menuUndo == nil && m.menuResult == nil)
    }

    @Test func aBlockedUndoWithNoWindowSaysSoInTheMenu() async throws {
        let b = try Box(.onlyOnOne); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .extra)
        await m.menuFix(key(p, "Add to All Accounts"))
        let undo = try #require(m.menuUndo)
        // Changed on one account since: the undo can't run, but could once that's put back.
        try DemoScenario.setServers(b.root, "personal") { $0["foo"] = Self.other }
        await m.refresh()
        m.windowShowing(false)
        await m.menuFix(.undo)
        #expect(m.menuResult?.title == "Couldn't finish Undo Add to All Accounts")
        #expect(m.menuResult?.subtitle?.contains("changed since") == true && m.menuResult?.subtitle?.hasSuffix(".") == false)
        #expect(m.alert == nil && m.lastError == nil, "no alert for a window that isn't there")
        #expect(m.menuUndo == undo, "it can still be undone once the file is put back")
        #expect(m.menuBar.result == m.menuResult)
    }

    @Test func aBlockedUndoWithTheWindowShowingSaysSoThere() async throws {
        let b = try Box(.onlyOnOne); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .extra)
        await m.menuFix(key(p, "Add to All Accounts"))
        try DemoScenario.setServers(b.root, "personal") { $0["foo"] = Self.other }
        await m.refresh()
        await m.menuFix(.undo)
        #expect(m.alert?.contains("changed since") == true)
        #expect(m.menuResult == nil)
    }

    @Test func theResultLineStaysUntilTheMenuHasBeenOpened() throws {
        let b = try Box(.onlyOnOne); defer { b.remove() }
        let m = b.model
        // The click that ran the fix closed the menu first; the result arrives after.
        m.setMenuResult(.changed)
        m.menuClosed()
        #expect(m.menuResult == .changed)
        m.menuOpened()
        #expect(m.menuResult == .changed && m.menuBar.result == .changed)
        m.menuClosed()
        #expect(m.menuResult == nil)
        // Arriving while the menu is open, it's on screen at once (the menu follows the model).
        m.menuOpened()
        m.setMenuResult(.changed)
        m.menuClosed()
        #expect(m.menuResult == nil)
    }

    @Test func aWindowChangeTakesOverTheUndoRow() async throws {
        let b = try Box(.onlyOnOne); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .extra)
        await m.menuFix(key(p, "Add to All Accounts"))
        #expect(m.menuUndo != nil)
        await m.keepServersInStep("api", on: false)
        #expect(m.menuUndo == nil)
        #expect(b.undo.canUndo, "the window's own change is in Edit ▸ Undo")
    }

    @Test func undoingInHistoryDropsTheUndoRow() async throws {
        let b = try Box(.onlyOnOne); defer { b.remove() }
        let m = b.model
        let p = try problem(m, .extra)
        await m.menuFix(key(p, "Add to All Accounts"))
        guard case .change(let id)? = m.menuUndo?.kind else { Issue.record("no Undo row"); return }
        // History's Undo runs as a change of its own while the menu isn't involved.
        m.menuChangeRunning = true
        _ = await m.undo(id)
        m.menuChangeRunning = false
        await m.refresh()
        #expect(m.menuUndo == nil)
    }

    // MARK: Kept separate

    @Test func theSharedServersSwitchRemembersKeptSeparate() async throws {
        let b = try Box(.allSame); defer { b.remove() }
        let m = b.model
        await m.keepServersInStep("api", on: false)
        #expect(AppSettings.load(m.env).keptSeparate == ["api"] && m.input?.settings.keptSeparate == ["api"])
        #expect(!m.menuBar.allProblems.contains { $0.kind == .newAccount }, "turned off in the window on purpose")
        await m.keepServersInStep("api", on: true)
        #expect(AppSettings.load(m.env).keptSeparate.isEmpty)
    }

    @Test func aNewAccountMadeWithoutSharingIsKeptSeparate() async throws {
        let b = try Box(.allSame); defer { b.remove() }
        let m = b.model
        try await m.createAccount(name: "solo", useShared: false)
        let slug = try #require(m.input?.visible.first { $0.displayName == "solo" }?.slug)
        #expect(AppSettings.load(m.env).keptSeparate == [slug])
        #expect(!m.menuBar.allProblems.contains { $0.kind == .newAccount })
    }
}
