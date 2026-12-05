import AppKit
import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// Notifications from the app: what each check posts and removes, what stays quiet (Ornetic's own changes, a
/// window in front, "Notify me" off), fixes from the menu that didn't finish, where a click goes, asking macOS, the
/// accounts recorded on the first read, and which build gets macOS's notifications at all.
@Suite @MainActor struct NoticeWiringTests {
    /// The time and whether a window is in front, as the model sees them. Held apart from `Box`: a rescan the
    /// model started can run after a test has finished with it.
    @MainActor final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var front = false
    }

    @MainActor final class Box {
        let model: AppModel
        let root: URL
        let notes = RecordedNotifier()
        let clock = Clock()
        var front: Bool { get { clock.front } set { clock.front = newValue } }
        init(_ s: DemoScenario, notify: Bool = true, prepare: (URL, PDEnvironment) throws -> Void = { _, _ in }) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-notice-\(s.rawValue)-\(UUID().uuidString.prefix(6))")
            let deps = try Deps.demo(s, root: root)
            var st = AppSettings.load(deps.env)
            st.showInMenuBar = true
            st.notifyOutside = notify
            try st.save(deps.env)
            try prepare(root, deps.env)
            model = AppModel(deps: deps, actions: RecordedActions(chosenFolder: nil))
            model.undoManager = UndoManager()
            model.keepsKnownAccounts = true
            model.notifier = notes
            let clock = clock
            model.now = { clock.now }
            model.windowInFront = { clock.front }
            model.loadNow()
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        var env: PDEnvironment { model.env }
        /// Time passes, then the files are read again.
        func check(after seconds: TimeInterval) {
            clock.now += seconds
            model.loadNow()
        }
        func addOutside(_ name: String = "foo", folder: String? = nil) throws {
            try DemoScenario.setServers(root, folder) { $0[name] = NoticeWiringTests.stdio }
        }
        func removeOutside(_ name: String = "foo", folder: String? = nil) throws {
            try DemoScenario.setServers(root, folder) { $0[name] = nil }
        }
    }

    static let stdio: JSONValue = ["type": "stdio", "command": "foo-mcp", "args": [], "env": [:]]

    // MARK: Changes made outside

    @Test func theFirstCheckOnlyRecords() throws {
        let b = try Box(.onlyOnOne); defer { b.remove() }
        #expect(FileManager.default.fileExists(atPath: NoticeLog.file(b.env).path))
        #expect(b.model.menuBar.allProblems.contains { $0.kind == .extra }, "a problem there before stays quiet")
        b.check(after: 120)
        #expect(b.notes.posted.isEmpty)
    }

    @Test func anOutsideChangeNotifiesAfterAMinuteAndGoesWhenSolved() throws {
        let b = try Box(.allSame); defer { b.remove() }
        try b.addOutside()
        b.check(after: 10)
        #expect(b.notes.posted.isEmpty, "not before its minute")
        b.check(after: 61)
        let p = try #require(b.notes.posted.first)
        #expect(b.notes.posted.count == 1 && !p.failed)
        #expect(p.keys.contains { $0.hasPrefix("extra/") && $0.hasSuffix("/foo") })
        #expect(p.title.contains("foo") || p.body.contains("foo"), "\(p.title) / \(p.body)")
        b.check(after: 61)
        #expect(b.notes.posted.count == 1, "once")
        try b.removeOutside()
        b.check(after: 5)
        #expect(b.notes.removed == [p.id], "taken out of Notification Centre once solved")
    }

    @Test func itSurvivesQuittingAndOpeningAgain() throws {
        let b = try Box(.allSame); defer { b.remove() }
        try b.addOutside()
        b.check(after: 10)
        b.check(after: 61)
        #expect(b.notes.posted.count == 1)
        b.model.noticeLog = nil // as after opening again: read from the file
        b.check(after: 61)
        #expect(b.notes.posted.count == 1)
    }

    // MARK: Quiet

    @Test func profileDecksOwnChangeStaysQuiet() async throws {
        let b = try Box(.onlyOnOne); defer { b.remove() }
        let m = b.model
        let p = try #require(m.menuBar.allProblems.first { $0.kind == .extra })
        b.clock.now += 30
        await m.menuFix(.button(problem: p.id, title: "Add to All Accounts"))
        #expect(m.menuUndo != nil)
        b.clock.now += 2
        await m.menuFix(.undo)
        #expect(!m.menuBar.allProblems.isEmpty, "the undo brings a problem back")
        b.check(after: 2)
        b.check(after: 120)
        #expect(b.notes.posted.isEmpty)
    }

    @Test func aWindowInFrontOnlyRecords() throws {
        let b = try Box(.allSame); defer { b.remove() }
        b.front = true
        try b.addOutside()
        b.check(after: 10)
        b.check(after: 61)
        b.front = false
        b.check(after: 120)
        #expect(b.notes.posted.isEmpty)
    }

    @Test func notifyMeOffForgetsAndOnStartsAgain() throws {
        let b = try Box(.allSame); defer { b.remove() }
        let file = NoticeLog.file(b.env)
        var s = AppSettings.load(b.env); s.notifyOutside = false
        b.model.saveSettings(s)
        b.check(after: 10)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try b.addOutside()
        b.check(after: 120)
        #expect(b.notes.posted.isEmpty)
        s.notifyOutside = true
        b.model.saveSettings(s)
        b.check(after: 10)
        #expect(FileManager.default.fileExists(atPath: file.path), "on again: what's there now is recorded")
        b.check(after: 120)
        #expect(b.notes.posted.isEmpty)
    }

    @Test func theMenuBarOffMeansNoNotifications() throws {
        let b = try Box(.allSame); defer { b.remove() }
        var s = AppSettings.load(b.env); s.showInMenuBar = false
        b.model.saveSettings(s)
        try b.addOutside()
        b.check(after: 10)
        b.check(after: 120)
        #expect(b.notes.posted.isEmpty && !FileManager.default.fileExists(atPath: NoticeLog.file(b.env).path))
    }

    @Test func aFileThatCantBeReadDoesntCount() throws {
        let b = try Box(.allSame) { _, env in
            try env.ensureAppDirs()
            try Data("{ not json".utf8).write(to: env.settingsFile)
        }
        defer { b.remove() }
        #expect(NoticeLog.readError(try #require(b.model.input)))
        #expect(!FileManager.default.fileExists(atPath: NoticeLog.file(b.env).path), "nothing recorded from a check that hit a read error")
    }

    // MARK: Fixes from the menu

    @Test func aFixThatDidntFinishNotifiesEvenWithNotifyMeOff() async throws {
        let b = try Box(.onlyOnOne, notify: false); defer { b.remove() }
        let m = b.model
        let p = try #require(m.menuBar.allProblems.first { $0.kind == .extra })
        await m.menuFix(.button(problem: p.id, title: "Add to All Accounts"))
        try DemoScenario.setServers(b.root, "personal") { $0["foo"] = MenuFixTests.other }
        await m.refresh()

        // With the window showing it says so there instead.
        await m.menuFix(.undo)
        #expect(b.notes.posted.isEmpty)

        m.windowShowing(false)
        await m.menuFix(.undo)
        let n = try #require(b.notes.posted.last)
        #expect(n.failed && n.title == "Couldn't finish Undo Add to All Accounts" && n.body == "Open Ornetic to see why")
        #expect(m.noticeTarget(keys: n.keys, failed: true) == .perform(.history))
    }

    // MARK: Clicks and asking

    @Test func aClickOpensTheProblemItWasAbout() throws {
        let b = try Box(.onlyOnOne); defer { b.remove() }
        let p = try #require(b.model.menuBar.allProblems.first { $0.kind == .extra })
        #expect(b.model.noticeTarget(keys: p.keys, failed: false) == p.target)
        #expect(b.model.noticeTarget(keys: ["extra/nobody/gone"], failed: false) == .show(nil), "solved since: the window as it was")
    }

    @Test func macOSIsAskedWhenTheWindowFirstCloses() throws {
        let b = try Box(.allSame); defer { b.remove() }
        #expect(b.notes.asked == 0)
        b.model.windowShowing(false)
        #expect(b.notes.asked == 1)
        b.notes.answer = .allowed
        b.model.windowShowing(true)
        b.model.windowShowing(false)
        #expect(b.notes.asked == 1)
    }

    // MARK: Accounts there on the first read

    @Test func accountsThereOnTheFirstReadAreNeverNew() throws {
        let b = try Box(.realClone); defer { b.remove() }
        let known = try #require(KnownAccounts.load(b.env))
        #expect(known == Set(try #require(b.model.input).scan.identities.map(\.slug)))
        #expect(!b.model.menuBar.allProblems.contains { $0.kind == .newAccount })
        try DemoScenario.writeJSON(["mcpServers": .object([:])], b.root.appendingPathComponent(".claude_4/.claude.json"))
        b.model.loadNow()
        #expect(b.model.menuBar.allProblems.contains { $0.kind == .newAccount })
        #expect(KnownAccounts.load(b.env) == known, "recorded once")
    }

    @Test func onlyTheAppRecordsAccounts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-notice-known-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let deps = try Deps.demo(.realClone, root: root)
        let m = AppModel(deps: deps, actions: RecordedActions(chosenFolder: nil))
        m.loadNow()
        #expect(KnownAccounts.load(deps.env) == nil)
        try DemoScenario.writeJSON(["mcpServers": .object([:])], root.appendingPathComponent(".claude_4/.claude.json"))
        m.loadNow()
        #expect(!m.menuBar.allProblems.contains { $0.kind == .newAccount }, "never asked about before the app has recorded them")
    }

    // MARK: Which build notifies

    @Test func onlyAnInstalledAppGetsMacOSNotifications() {
        let id = "dev.local.profiledeck", home = "/Users/someone"
        func sink(_ face: AppFace = .app, path: String, demo: Bool = false, debug: Bool = false, env: [String: String] = [:]) -> NoticeGate.Sink {
            NoticeGate.sink(face: face, bundleID: id, bundlePath: path, home: home, isDemo: demo, debugBuild: debug, environment: env)
        }
        #expect(sink(path: "/Users/someone/Applications/Ornetic.app") == .system)
        #expect(sink(path: "/Applications/Ornetic.app") == .system)
        #expect(sink(path: "/Users/someone/Applications/../Applications/Ornetic.app") == .system)
        #expect(sink(path: "/Users/someone/Developer/profile-deck/build/Ornetic.app") == .none)
        #expect(sink(path: "/Users/someone/Developer/profile-deck/.build/debug") == .none, "no .app")
        for face in [AppFace.pdctl, .snapshot, .uitest, .tests] {
            #expect(sink(face, path: "/Applications/Ornetic.app", env: ["PD_MENUBAR": "1", "PD_NOTIFY_FILE": "/tmp/n.jsonl"]) == .none)
        }
        #expect(sink(path: "/Applications/Ornetic.app", demo: true, env: ["PD_MENUBAR": "1"]) == .none)
        #expect(sink(path: "/Applications/Ornetic.app", demo: true, env: ["PD_MENUBAR": "1", "PD_NOTIFY_FILE": "n.jsonl"]) == .none, "a full path only")
        #expect(sink(path: "/tmp/x/Ornetic.app", demo: true, env: ["PD_MENUBAR": "1", "PD_NOTIFY_FILE": "/tmp/n.jsonl"]) == .file("/tmp/n.jsonl"))
        #expect(sink(path: "/tmp/x/Ornetic.app", debug: true, env: ["PD_MENUBAR": "1", "PD_NOTIFY_FILE": "/tmp/n.jsonl"]) == .file("/tmp/n.jsonl"))
        #expect(sink(path: "/tmp/x/Ornetic.app", debug: true, env: ["PD_NOTIFY_FILE": "/tmp/n.jsonl"]) == .none, "the menu bar's switch first")
    }

    @Test func aRecordedNotifierWritesLinesForTheLiveCheck() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pd-notice-\(UUID().uuidString.prefix(6)).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let n = RecordedNotifier(file: file)
        n.post(MenuNotice(title: "t", body: "b", keys: ["k"], target: .show(nil)), id: "a", failed: false)
        n.remove(["a"])
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2 && lines[0].contains("\"post\"") && lines[1].contains("\"remove\""))
    }
}
