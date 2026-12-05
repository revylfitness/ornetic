import Foundation
import Observation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// A time the test moves by hand.
final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.withLock { t } }
    func advance(_ s: TimeInterval) { lock.withLock { t = t.addingTimeInterval(s) } }
}

/// Things that happened, in order, from any thread.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    private var n = 0
    var events: [String] { lock.withLock { list } }
    func add(_ e: String) { lock.withLock { list.append(e) } }
    func next() -> Int { lock.withLock { n += 1; return n } }
}

/// Waits (without blocking the main actor) until `ok` holds, for up to 10 s.
@MainActor func waitUntil(_ what: String, _ ok: () -> Bool) async {
    for _ in 0..<1000 where !ok() { try? await Task.sleep(for: .milliseconds(10)) }
    #expect(ok(), "timed out waiting for \(what)")
}

@Suite struct WatcherTimingTests {
    func touch(_ url: URL, _ s: Int) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + s))], ofItemAtPath: url.path)
    }

    func watcher(_ file: URL, _ clock: FakeClock, _ log: EventLog) -> ChangeWatcher {
        ChangeWatcher(files: { [file] }, clock: { clock.now }, onChange: { log.add("change") })
    }

    @Test func aFileWrittenOnEveryCheckStillReportsWithinTwoIntervals() async throws {
        let h = try TestHome()
        let file = h.root.appendingPathComponent("busy.json")
        try Data("{}".utf8).write(to: file)
        let clock = FakeClock(), log = EventLog()
        let w = watcher(file, clock, log)
        await w.rebase()
        // Claude Code rewriting the file before every check: there's never 1.5 s of quiet.
        clock.advance(2); try touch(file, 1); w.tick()
        clock.advance(2); try touch(file, 2); w.tick()
        #expect(log.events.isEmpty, "not yet two intervals since it was first seen")
        clock.advance(2); try touch(file, 3); w.tick()
        #expect(log.events == ["change"], "reported two intervals after it was first seen")
        clock.advance(2); try touch(file, 4); w.tick()
        #expect(log.events == ["change"], "the next one starts its own wait")
    }

    @Test func aChangeIsReportedOnceItSettles() async throws {
        let h = try TestHome()
        let file = h.root.appendingPathComponent("a.json")
        try Data("{}".utf8).write(to: file)
        let clock = FakeClock(), log = EventLog()
        let w = watcher(file, clock, log)
        await w.rebase()
        clock.advance(2); w.tick()
        #expect(log.events.isEmpty, "nothing changed")
        try touch(file, 1)
        clock.advance(2); w.tick()
        #expect(log.events.isEmpty, "just seen")
        clock.advance(2); w.tick()
        #expect(log.events == ["change"])
        clock.advance(2); w.tick()
        #expect(log.events == ["change"], "reported once")
    }

    @Test func checkingNowReportsWithoutWaiting() async throws {
        let h = try TestHome()
        let file = h.root.appendingPathComponent("a.json")
        try Data("{}".utf8).write(to: file)
        let clock = FakeClock(), log = EventLog()
        let w = watcher(file, clock, log)
        await w.rebase()
        w.tick(urgent: true)
        #expect(log.events.isEmpty, "nothing changed, so nothing to report")
        try touch(file, 1)
        w.tick(urgent: true)
        #expect(log.events == ["change"])
    }

    @Test func aLongerIntervalStretchesTheLongestWait() async throws {
        let h = try TestHome()
        let file = h.root.appendingPathComponent("busy.json")
        try Data("{}".utf8).write(to: file)
        let clock = FakeClock(), log = EventLog()
        let w = watcher(file, clock, log)
        w.setInterval(15)
        await w.rebase()  // runs after the new interval is in place (one queue)
        clock.advance(15); try touch(file, 1); w.tick()
        clock.advance(15); try touch(file, 2); w.tick()
        #expect(log.events.isEmpty)
        clock.advance(15); try touch(file, 3); w.tick()
        #expect(log.events == ["change"])
    }

    @Test func aChangeMadeDuringARescanIsStillSeen() async throws {
        let h = try TestHome()
        let file = h.root.appendingPathComponent("a.json")
        try Data("{}".utf8).write(to: file)
        let clock = FakeClock(), log = EventLog()
        let w = watcher(file, clock, log)
        // The order a rescan uses: the snapshot first, then the read, during which Claude Code writes again.
        await w.rebase()
        try touch(file, 1)
        clock.advance(2); w.tick()
        clock.advance(2); w.tick()
        #expect(log.events == ["change"])
        // Taking the snapshot after the read (the old order) swallowed it.
        try touch(file, 2)
        await w.rebase()
        clock.advance(2); w.tick()
        clock.advance(2); w.tick()
        #expect(log.events == ["change"])
    }

    @Test func theCheckWritesNothing() throws {
        let h = try TestHome()
        try h.makeProfile(nil)
        let two = try h.makeProfile("two")
        let fm = FileManager.default
        func snapshot() -> [String: Data] {
            var out: [String: Data] = [:]
            for case let u as URL in fm.enumerator(at: h.env.appSupport, includingPropertiesForKeys: nil) ?? .init() {
                out[u.path] = (try? Data(contentsOf: u)) ?? Data()
            }
            return out
        }
        let before = snapshot()
        let files = ChangeWatcher.currentFiles(h.env)
        #expect(files.contains(two.configFile(home: h.root)), "the new account is watched")
        #expect(snapshot() == before)
        #expect(!fm.fileExists(atPath: h.env.registryFile.path), "the new account wasn't saved")
        // A rescan does save it, which is how the test would notice the check doing so.
        var reg = Registry.load(h.env)
        _ = ProfileScanner.scan(h.env, registry: &reg)
        #expect(fm.fileExists(atPath: h.env.registryFile.path))
    }

    @Test func theHomeListingStillNoticesNewAccounts() throws {
        let h = try TestHome()
        let fm = FileManager.default
        #expect(ProfileScanner.candidateFolders(home: h.root).isEmpty)
        let two = try h.makeProfile("two")
        #expect(ProfileScanner.candidateFolders(home: h.root).map(\.lastPathComponent) == [".claude_two"], "a new folder changes the home folder")
        // A folder that only becomes an account when its file appears: the home folder itself doesn't change.
        let three = h.root.appendingPathComponent(".claude_three")
        try fm.createDirectory(at: three, withIntermediateDirectories: true)
        #expect(ProfileScanner.candidateFolders(home: h.root).map(\.lastPathComponent) == [".claude_two"])
        try Data("{}".utf8).write(to: three.appendingPathComponent(".claude.json"))
        #expect(ProfileScanner.candidateFolders(home: h.root).map(\.lastPathComponent) == [".claude_three", ".claude_two"])
        try fm.removeItem(at: two.dir)
        #expect(ProfileScanner.candidateFolders(home: h.root).map(\.lastPathComponent) == [".claude_three"])
        let codex = h.root.appendingPathComponent(".codex_work")
        try fm.createDirectory(at: codex, withIntermediateDirectories: true)
        try Data().write(to: codex.appendingPathComponent("config.toml"))
        #expect(ProfileScanner.codexCandidateFolders(home: h.root).map(\.lastPathComponent) == [".codex_work"])
    }
}

@Suite struct TreeHashCacheTests {
    @Test func anOwnCopyIsReadAgainOnlyWhenSomethingInItChanges() throws {
        let h = try TestHome()
        let fm = FileManager.default
        let dir = h.root.appendingPathComponent("skills")
        // 20,000 files, the size of a skill that ships its node_modules.
        for d in 0..<200 {
            let sub = dir.appendingPathComponent("s\(d)/lib")
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            for f in 0..<100 { try Data("\(d)-\(f)".utf8).write(to: sub.appendingPathComponent("f\(f).js")) }
        }
        let cache = TreeHashCache()
        var start = Date()
        let first = cache.hash(dir)
        let full = Date().timeIntervalSince(start)
        #expect(first != nil)
        #expect(first == FileOps.treeHash(dir))
        #expect(cache.fullHashes == 1)
        start = Date()
        #expect(cache.hash(dir) == first)
        let reused = Date().timeIntervalSince(start)
        #expect(cache.fullHashes == 1, "nothing changed, so nothing was read")
        print("tree hash of 20,000 files: \(Int(full * 1000)) ms in full, \(Int(reused * 1000)) ms reused")

        // Same size, different contents.
        let one = dir.appendingPathComponent("s7/lib/f3.js")
        let old = try #require(FileOps.modificationDate(one))
        try Data("7-4".utf8).write(to: one)
        let edited = cache.hash(dir)
        #expect(cache.fullHashes == 2)
        #expect(edited != first)
        #expect(edited == FileOps.treeHash(dir))

        // A write that puts the old time back is still caught (its change time moves).
        try Data("7-5".utf8).write(to: one)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: one.path)
        let sneaky = cache.hash(dir)
        #expect(cache.fullHashes == 3)
        #expect(sneaky == FileOps.treeHash(dir))
        #expect(sneaky != edited)

        // A new file, then a removed one.
        try Data("x".utf8).write(to: dir.appendingPathComponent("s0/new.js"))
        #expect(cache.hash(dir) == FileOps.treeHash(dir))
        try fm.removeItem(at: dir.appendingPathComponent("s0/new.js"))
        #expect(cache.hash(dir) == sneaky)
        #expect(cache.fullHashes == 5)

        // ⌘R forgets it.
        cache.removeAll()
        #expect(cache.hash(dir) == sneaky)
        #expect(cache.fullHashes == 6)
    }

    @Test func linksAndUnreadableFoldersAreHandled() throws {
        let h = try TestHome()
        let fm = FileManager.default
        let dir = h.root.appendingPathComponent("agents")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: dir.appendingPathComponent("a.md"))
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("link").path, withDestinationPath: "a.md")
        let cache = TreeHashCache()
        let first = cache.hash(dir)
        #expect(first == FileOps.treeHash(dir))
        // Pointing the link elsewhere changes the hash.
        try fm.removeItem(at: dir.appendingPathComponent("link"))
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("link").path, withDestinationPath: "b.md")
        #expect(cache.hash(dir) != first)
        #expect(cache.hash(dir) == FileOps.treeHash(dir))
        // A single file is always read.
        let file = dir.appendingPathComponent("a.md")
        let before = cache.fullHashes
        #expect(cache.hash(file) == FileOps.treeHash(file))
        #expect(cache.fullHashes == before)
        // A folder that can't be listed is never kept.
        let locked = dir.appendingPathComponent("locked")
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let n = cache.fullHashes
        _ = cache.hash(dir); _ = cache.hash(dir)
        #expect(cache.fullHashes == n + 2)
    }
}

@Suite @MainActor struct RescanTests {
    func model() throws -> AppModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-rescan-test-" + UUID().uuidString)
        let m = AppModel(deps: try Deps.demo(.allSame, root: root), actions: RecordedActions(chosenFolder: nil))
        m.loadNow()
        return m
    }

    @Test func rescansRunOneAtATimeAndTheNewestLands() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let log = EventLog()
        let gate = DispatchSemaphore(value: 0)
        m.loader = { d in
            let n = log.next()
            log.add("start \(n)")
            if n == 1 { gate.wait() }
            var x = DeckInput.load(env: d.env, runner: d.runner, store: d.store, probes: d.probes)
            x.settings.lastAccount = "rescan \(n)"
            log.add("end \(n)")
            return x
        }
        let first = Task { await m.refresh() }
        await waitUntil("the first rescan to start") { log.events == ["start 1"] }
        // Two more arrive while it's stuck. They share one rescan, and it doesn't start until the first is done.
        let second = Task { await m.refresh() }
        let third = Task { await m.refresh() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(log.events == ["start 1"])
        gate.signal()
        await first.value
        await second.value
        await third.value
        #expect(log.events == ["start 1", "end 1", "start 2", "end 2"])
        #expect(m.input?.settings.lastAccount == "rescan 2")
    }

    @Test func aChangeSeenWhileBusyRescansWhenItEnds() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let before = m.loads
        m.busy = true
        m.changeSeen()
        try await Task.sleep(for: .milliseconds(100))
        #expect(m.loads == before, "nothing rescans in the middle of a change")
        #expect(m.rescanPending)
        m.busy = false
        await waitUntil("the rescan after the change") { m.loads == before + 1 }
        #expect(!m.rescanPending)
    }

    @Test func aChangeSeenWhileASheetIsOpenRescansWhenItCloses() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let before = m.loads
        m.sheet = .review
        m.changeSeen()
        try await Task.sleep(for: .milliseconds(100))
        #expect(m.loads == before)
        m.sheet = nil
        await waitUntil("the rescan after the sheet") { m.loads == before + 1 }
    }

    @Test func aRescanThatFindsNothingNewDoesntRedraw() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        await m.refresh()
        let redrawn = EventLog()
        withObservationTracking { _ = m.input } onChange: { redrawn.add("input") }
        await m.refresh()
        #expect(redrawn.events.isEmpty, "the same data again isn't a change")
        // A real change is.
        var s = AppSettings.load(m.env)
        s.lastAccount = "work"
        try s.save(m.env)
        await m.refresh()
        #expect(redrawn.events == ["input"])
        #expect(m.input?.settings.lastAccount == "work")
    }
}
