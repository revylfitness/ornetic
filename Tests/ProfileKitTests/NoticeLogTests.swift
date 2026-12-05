import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

/// When a problem notifies: the minute's wait, the 10-minute forget, one notification per 10 minutes, and the
/// checks that only record.
@Suite struct NoticeLogTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func at(_ s: TimeInterval) -> Date { Self.t0.addingTimeInterval(s) }

    /// "notion is only on 2": one key per account it's on.
    func extra(_ name: String, _ slugs: String...) -> MenuProblem {
        MenuProblem(id: "extra/\(name)", kind: .extra, heading: "\(name) is only on account \(slugs.joined(separator: " and "))",
                    subtitle: "Changed outside Ornetic", buttons: [], headingAction: nil,
                    keys: slugs.map { "extra/\($0)/\(name)" }, target: .perform(.review), outside: true)
    }
    func unreadable(_ slug: String) -> MenuProblem {
        MenuProblem(id: "unreadable/\(slug)", kind: .unreadable, heading: "Account \(slug)'s .claude.json can't be read",
                    subtitle: "Ornetic won't change it until it can be read", buttons: [], headingAction: nil,
                    keys: ["unreadable/\(slug)"], target: .show(.account(slug)), outside: false)
    }
    func behind() -> MenuProblem {
        MenuProblem(id: "behind", kind: .behind, heading: "work is behind", subtitle: nil, buttons: [], headingAction: nil,
                    keys: [], target: .perform(.review), outside: false)
    }

    @Test func nothingTheFirstTime() {
        var log = NoticeLog.seeded([extra("a", "2"), behind()])
        #expect(log.notified == ["extra/2/a"])
        for s in [0.0, 61, 700] {
            let o = log.update([extra("a", "2")], unreadable: [], now: at(s))
            #expect(o.post == nil && o.next == nil)
        }
    }

    @Test func waitsAMinuteThenNotifiesOnce() throws {
        var log = NoticeLog()
        var o = log.update([extra("a", "2")], unreadable: [], now: at(0))
        #expect(o.post == nil && o.next == at(60))
        o = log.update([extra("a", "2")], unreadable: [], now: at(30))
        #expect(o.post == nil && o.next == at(60))
        o = log.update([extra("a", "2")], unreadable: [], now: at(60))
        let p = try #require(o.post)
        #expect(p.notice.title == "a is only on account 2" && p.notice.body == "Changed outside Ornetic")
        #expect(p.notice.keys == ["extra/2/a"] && log.delivered[p.id] == ["extra/2/a"] && o.next == nil)
        for s in [61.0, 700, 2000] { #expect(log.update([extra("a", "2")], unreadable: [], now: at(s)).post == nil) }
    }

    @Test func problemsThatNeverNotifyAreLeftOut() {
        var log = NoticeLog()
        _ = log.update([behind()], unreadable: [], now: at(0))
        #expect(log.update([behind()], unreadable: [], now: at(120)).post == nil && log == NoticeLog())
    }

    @Test func oneThatComesAndGoesInAMinuteStartsOver() {
        var log = NoticeLog()
        _ = log.update([extra("a", "2")], unreadable: [], now: at(0))
        #expect(log.update([], unreadable: [], now: at(30)).next == nil)
        #expect(log.update([extra("a", "2")], unreadable: [], now: at(50)).next == at(110))
        #expect(log.update([extra("a", "2")], unreadable: [], now: at(70)).post == nil)
        #expect(log.update([extra("a", "2")], unreadable: [], now: at(110)).post != nil)
    }

    @Test func goneForTenMinutesIsForgotten() throws {
        var log = NoticeLog()
        _ = log.update([extra("a", "2")], unreadable: [], now: at(0))
        let id = try #require(log.update([extra("a", "2")], unreadable: [], now: at(60)).post?.id)
        // Solved: its notification comes out of Notification Centre.
        #expect(log.update([], unreadable: [], now: at(100)).remove == [id])
        // Back within 10 minutes: not again.
        #expect(log.update([extra("a", "2")], unreadable: [], now: at(400)).next == nil)
        #expect(log.update([extra("a", "2")], unreadable: [], now: at(500)).post == nil)
        _ = log.update([], unreadable: [], now: at(600))
        _ = log.update([], unreadable: [], now: at(1199))
        #expect(log.notified.contains("extra/2/a"))
        _ = log.update([], unreadable: [], now: at(1200))
        #expect(log.notified.isEmpty && log.goneSince.isEmpty)
        // Back after that: a new problem.
        _ = log.update([extra("a", "2")], unreadable: [], now: at(1300))
        #expect(log.update([extra("a", "2")], unreadable: [], now: at(1360)).post != nil)
    }

    @Test func oneEveryTenMinutesWithTheRestCombined() throws {
        var log = NoticeLog()
        _ = log.update([extra("a", "2")], unreadable: [], now: at(0))
        #expect(log.update([extra("a", "2")], unreadable: [], now: at(60)).post != nil)
        let all = [extra("a", "2"), extra("b", "3"), extra("c", "4")]
        _ = log.update(all, unreadable: [], now: at(100))
        _ = log.update(all, unreadable: [], now: at(120))
        let o = log.update(all, unreadable: [], now: at(180))
        #expect(o.post == nil && o.next == at(660))
        let p = try #require(log.update(all, unreadable: [], now: at(660)).post)
        #expect(p.notice.title == "2 changes outside Ornetic" && p.notice.body == "b is only on account 3, and 1 more")
        #expect(Set(p.notice.keys) == ["extra/3/b", "extra/4/c"])
    }

    @Test func aProblemNotifiesOnceForAllItsAccounts() throws {
        var log = NoticeLog()
        _ = log.update([extra("a", "2")], unreadable: [], now: at(0))
        // Found on account 3 too before the minute was up: one notification covers both.
        let p = try #require(log.update([extra("a", "2", "3")], unreadable: [], now: at(60)).post)
        #expect(p.notice.keys == ["extra/2/a", "extra/3/a"])
        // Gone from one account: still there. Gone from both: solved.
        #expect(log.update([extra("a", "3")], unreadable: [], now: at(100)).remove.isEmpty)
        #expect(log.update([], unreadable: [], now: at(110)).remove == [p.id])
    }

    @Test func theRescanAfterYourOwnChangeOnlyRecords() throws {
        var log = NoticeLog()
        _ = log.update([extra("a", "2")], unreadable: [], now: at(0))
        // "b" shows up in the rescan after a change made in Ornetic; "a" was already waiting.
        _ = log.update([extra("a", "2"), extra("b", "3")], unreadable: [], now: at(10), ownChange: true)
        #expect(log.notified == ["extra/3/b"] && log.pending.keys.sorted() == ["extra/2/a"])
        let p = try #require(log.update([extra("a", "2"), extra("b", "3")], unreadable: [], now: at(60)).post)
        #expect(p.notice.keys == ["extra/2/a"])
    }

    @Test func aWindowInFrontOnlyRecords() {
        var log = NoticeLog()
        _ = log.update([extra("a", "2")], unreadable: [], now: at(0))
        _ = log.update([extra("a", "2"), extra("b", "3")], unreadable: [], now: at(30), windowInFront: true)
        #expect(log.notified == ["extra/2/a", "extra/3/b"] && log.pending.isEmpty)
        #expect(log.update([extra("a", "2"), extra("b", "3")], unreadable: [], now: at(90)).post == nil)
    }

    @Test func anUnreadableAccountKeepsItsKeys() throws {
        var log = NoticeLog()
        _ = log.update([extra("a", "2")], unreadable: [], now: at(0))
        let id = try #require(log.update([extra("a", "2")], unreadable: [], now: at(60)).post?.id)
        // Account 2's file can't be read for a while, so "a" can't be seen there: nothing is forgotten or removed.
        var o = log.update([unreadable("2")], unreadable: ["2"], now: at(100))
        #expect(o.remove.isEmpty && log.notified.contains("extra/2/a") && log.goneSince.isEmpty)
        o = log.update([unreadable("2")], unreadable: ["2"], now: at(2000))
        #expect(log.notified.contains("extra/2/a"))
        // Still unreadable after its minute (and 10 minutes since the last one): that notifies.
        #expect(o.post?.notice.keys == ["unreadable/2"])
        // Readable again with "a" still there: not again.
        o = log.update([extra("a", "2")], unreadable: [], now: at(2100))
        #expect(o.post == nil)
        _ = log.update([extra("a", "2")], unreadable: [], now: at(3000))
        #expect(!log.delivered.keys.contains { $0 != id } && log.delivered[id] != nil)
    }

    @Test func theListIsKeptInTheStateFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-notice-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let env = PDEnvironment(home: root)
        #expect(NoticeLog.load(env) == nil)
        var log = NoticeLog()
        _ = log.update([extra("a", "2")], unreadable: [], now: at(0))
        _ = log.update([extra("a", "2")], unreadable: [], now: at(60))
        try log.save(env)
        #expect(NoticeLog.file(env).path.hasPrefix(env.stateDir.path))
        let back = try #require(NoticeLog.load(env))
        #expect(back.notified == log.notified && back.delivered == log.delivered)
        #expect(back.lastPosted.map { abs($0.timeIntervalSince(at(60))) < 1 } == true)
        try Data("{ not json".utf8).write(to: NoticeLog.file(env))
        #expect(NoticeLog.load(env) == nil, "an unreadable list is seeded again, so nothing notifies")
        NoticeLog.remove(env)
        #expect(!FileManager.default.fileExists(atPath: NoticeLog.file(env).path))
    }
}
