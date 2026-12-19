import AppKit
import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// Staying open in the menu bar: who gets an icon, the Dock icon, quitting, how often files are checked, login
/// launches, the open-sessions gate, looking a menu item's key up again, and what the menu knows from the window.
@Suite struct AppRulesTests {
    // MARK: Who gets a menu bar icon

    @Test func onlyTheAppGetsAnIcon() {
        let id = "dev.local.profiledeck"
        for face in [AppFace.pdctl, .snapshot, .uitest, .tests] {
            #expect(!MenuBarGate.enabled(face: face, bundleID: id, isDemo: false, debugBuild: false, environment: ["PD_MENUBAR": "1"]))
        }
        #expect(MenuBarGate.enabled(face: .app, bundleID: id, isDemo: false, debugBuild: false, environment: [:]))
    }

    @Test func noBundleNoIcon() {
        #expect(!MenuBarGate.enabled(face: .app, bundleID: nil, isDemo: false, debugBuild: false, environment: [:]))
        #expect(!MenuBarGate.enabled(face: .app, bundleID: "", isDemo: false, debugBuild: false, environment: ["PD_MENUBAR": "1"]))
    }

    @Test func demoAndDebugNeedTheSwitch() {
        let id = "dev.local.profiledeck"
        #expect(!MenuBarGate.enabled(face: .app, bundleID: id, isDemo: true, debugBuild: false, environment: [:]))
        #expect(!MenuBarGate.enabled(face: .app, bundleID: id, isDemo: false, debugBuild: true, environment: [:]))
        #expect(!MenuBarGate.enabled(face: .app, bundleID: id, isDemo: true, debugBuild: false, environment: ["PD_MENUBAR": "0"]))
        #expect(MenuBarGate.enabled(face: .app, bundleID: id, isDemo: true, debugBuild: false, environment: ["PD_MENUBAR": "1"]))
        #expect(MenuBarGate.enabled(face: .app, bundleID: id, isDemo: true, debugBuild: true, environment: ["PD_MENUBAR": "1"]))
    }

    @Test func showInMenuBarDefaultsOnAndSurvivesOldFiles() throws {
        #expect(AppSettings().showInMenuBar)
        let old = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(old.showInMenuBar)
        var s = AppSettings(); s.showInMenuBar = false
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        #expect(!back.showInMenuBar)
    }

    // MARK: Rules

    @Test func quittingWaitsWhileBusy() {
        #expect(QuitRule.reply(busy: true, loginBusy: false) == .terminateLater)
        #expect(QuitRule.reply(busy: false, loginBusy: true) == .terminateLater)
        #expect(QuitRule.reply(busy: true, loginBusy: true) == .terminateLater)
        #expect(QuitRule.reply(busy: false, loginBusy: false) == .terminateNow)
    }

    @Test func dockIcon() {
        #expect(DockRule.policy(menuBarOn: false, windowsShowing: false) == .regular)
        #expect(DockRule.policy(menuBarOn: false, windowsShowing: true) == .regular)
        #expect(DockRule.policy(menuBarOn: true, windowsShowing: true) == .regular)
        #expect(DockRule.policy(menuBarOn: true, windowsShowing: false) == .accessory)
    }

    @Test func checksSlowDownWhileClosed() {
        #expect(CheckRule.interval(windowShowing: true) == 2)
        #expect(CheckRule.interval(windowShowing: false) == 15)
    }

    @Test func demoWatchesOnlyInTheDebugMenuBar() {
        #expect(CheckRule.watches(isDemo: false, menuBarAvailable: false))
        #expect(CheckRule.watches(isDemo: false, menuBarAvailable: true))
        #expect(CheckRule.watches(isDemo: true, menuBarAvailable: true))
        #expect(!CheckRule.watches(isDemo: true, menuBarAvailable: false))
    }

    @Test func loginLaunch() {
        let oapp = AEEventID(kAEOpenApplication), lgit = OSType(keyAELaunchedAsLogInItem)
        #expect(LaunchRule.isLogin(eventID: oapp, launchedAs: lgit))
        #expect(!LaunchRule.isLogin(eventID: oapp, launchedAs: nil))
        #expect(!LaunchRule.isLogin(eventID: oapp, launchedAs: OSType(keyAELaunchedAsServiceItem)))
        #expect(!LaunchRule.isLogin(eventID: AEEventID(kAEReopenApplication), launchedAs: lgit))
        #expect(!LaunchRule.isLogin(eventID: nil, launchedAs: nil))
    }

    // MARK: The open-sessions gate

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.withLock { n } }
        func bump() -> Int { lock.withLock { n += 1; return n } }
    }

    func session(_ pid: Int32) -> ClaudeSession {
        ClaudeSession(pid: pid, configDir: "/tmp/pd-gate", bundleID: nil, cwd: nil, startedAt: Date(timeIntervalSince1970: 1_000_000))
    }

    @Test func sessionsAreNotReadWhileClosed() {
        let calls = Counter()
        let gate = SessionGate()
        let p = gate.wrap(Probes(keychainItemExists: { s, _ in s == "yes" }, sessions: { _ = calls.bump(); return [] }))
        #expect(!gate.isOpen)
        #expect(p.sessions().isEmpty && p.sessions().isEmpty)
        #expect(calls.count == 0 && gate.reads == 0)
        // The Keychain check is passed through untouched.
        #expect(p.keychainItemExists("yes", nil) && !p.keychainItemExists("no", nil))
    }

    @Test func sessionsAreReadWhileOpenAndKeptAfterClosing() {
        let calls = Counter()
        let gate = SessionGate(open: true)
        let p = gate.wrap(Probes(keychainItemExists: { _, _ in false }, sessions: { [self] in [session(Int32(calls.bump()))] }))
        #expect(p.sessions().map(\.pid) == [1])
        #expect(p.sessions().map(\.pid) == [2])
        #expect(gate.reads == 2 && calls.count == 2)
        gate.isOpen = false
        #expect(p.sessions().map(\.pid) == [2], "closed: the last answer, without looking")
        #expect(calls.count == 2 && gate.reads == 2)
        gate.isOpen = true
        #expect(p.sessions().map(\.pid) == [3])
    }

    // MARK: Looking a key up again

    final class Home {
        let root: URL
        let world: DemoScenario.World
        init(_ s: DemoScenario) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-rules-\(s.rawValue)-\(UUID().uuidString.prefix(6))")
            world = try DemoScenario.build(s, root: root)
        }
        deinit { try? FileManager.default.removeItem(at: root) }
        var input: DeckInput { DeckInput.load(env: world.env, runner: world.runner, store: MemorySecretStore(world.secrets), probes: world.probes) }
    }

    @Test func keysFindTheirActions() throws {
        let i = try Home(.onlyOnOne).input
        let m = Presenter.menuBar(i)
        let p = try #require(m.problems.first)
        for b in p.buttons { #expect(m.action(for: .button(problem: p.id, title: b.title)) == b.action) }
        #expect(m.action(for: .heading(problem: p.id)) == (p.headingAction ?? p.target))
        let row = try #require(m.claudeRows.first)
        #expect(m.action(for: .row(row.id)) == row.action)
        #expect(m.action(for: .open) == .show(nil))
        #expect(m.action(for: .more) == .show(nil))
        #expect(m.action(for: .settings) == .settings)
        #expect(m.action(for: .quit) == .quit)
        #expect(m.action(for: .result) == nil)
        #expect(m.action(for: .undo) == nil, "nothing to undo yet")
    }

    @Test func staleKeysFindNothing() throws {
        let i = try Home(.onlyOnOne).input
        let m = Presenter.menuBar(i)
        let p = try #require(m.problems.first)
        #expect(m.action(for: .button(problem: p.id, title: "Not A Button")) == nil)
        #expect(m.action(for: .button(problem: "extra/nobody/nothing", title: p.buttons[0].title)) == nil)
        #expect(m.action(for: .heading(problem: "gone/1")) == nil)
        #expect(m.action(for: .row("no-such-account")) == nil)
        // The same key, after the problem went away.
        let clear = Presenter.menuBar(try Home(.allSame).input)
        #expect(clear.action(for: .button(problem: p.id, title: p.buttons[0].title)) == nil)
    }

    @Test func fixesWaitWhileBusy() throws {
        let i = try Home(.onlyOnOne).input
        let fix = try #require(Presenter.menuBar(i).problems.first?.buttons.first?.action)
        #expect(fix.isFix)
        #expect(Presenter.menuBar(i).isEnabled(fix))
        for busy in [MenuBarState.Busy.blocked, .updating(nil)] {
            let m = Presenter.menuBar(i, state: .init(busy: busy))
            #expect(!m.isEnabled(fix))
            #expect(m.isEnabled(.show(nil)) && m.isEnabled(.settings) && m.isEnabled(.quit))
        }
    }

    @Test func whatBringsTheWindowForward() {
        #expect(MenuAction.show(nil).needsWindow)
        #expect(MenuAction.perform(.review).needsWindow)
        #expect(MenuAction.perform(.addServer).needsWindow)
        #expect(!MenuAction.perform(.openAccount(slug: "2")).needsWindow)
        #expect(!MenuAction.perform(.logIn(slug: "2")).needsWindow)
        #expect(!MenuAction.perform(.history).needsWindow)
        #expect(!MenuAction.settings.needsWindow && !MenuAction.quit.needsWindow)
        #expect(!MenuAction.undo.needsWindow && !MenuAction.useShared(slug: "2").needsWindow)
        #expect(!MenuAction.update(slugs: ["2"], fingerprint: "f").needsWindow)
    }
}

/// What the menu learns from the window, and the background start.
@Suite @MainActor struct AppModelMenuBarTests {
    func model(_ s: DemoScenario = .onlyOnOne, codex: Bool = false) throws -> AppModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-menustate-" + UUID().uuidString)
        let deps = try Deps.demo(s, root: root)
        if codex { try DemoCodex.write(root: root) }
        let m = AppModel(deps: deps, actions: RecordedActions(chosenFolder: nil))
        m.loadNow()
        return m
    }

    @Test func menuStateFollowsTheWindow() throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        #expect(m.menuBarState.busy == .idle && m.menuBar.fixesEnabled)
        m.sheet = .review
        #expect(m.menuBarState.busy == .blocked && !m.menuBar.fixesEnabled)
        #expect(m.menuBar.busyLine == "Finish in Ornetic first")
        m.sheet = nil
        m.flipping["x"] = true
        #expect(m.menuBarState.busy == .blocked)
        m.flipping = [:]
        m.busy = true
        #expect(m.menuBarState.busy == .updating(nil) && m.menuBar.busyLine == "Updating…")
        m.busy = false
        #expect(m.menuBarState.busy == .idle)
    }

    @Test func aLoginLaunchWaitsForAWindowBeforeAddingCodex() async throws {
        let m = try model(.allSame, codex: true)
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        m.windowShowing(false)
        #expect(!m.showingWindow)
        await m.start(deferCodex: true)
        #expect(m.input?.settings.codexAdded == false && !AppSettings.load(m.env).codexAdded)
        m.windowShowing(true)
        await waitUntil("Add Codex") { AppSettings.load(m.env).codexAdded }
        #expect(m.input?.plans.contains { $0.title == "Add Codex" } == true)
    }

    @Test func anOrdinaryLaunchAddsCodexAtOnce() async throws {
        let m = try model(.allSame, codex: true)
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        await m.start(deferCodex: true)
        #expect(AppSettings.load(m.env).codexAdded, "the window is showing, so nothing waits")
    }
}
