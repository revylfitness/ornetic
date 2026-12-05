import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// The app's side of automatic plugin work: the batched notice follows the notification rules, and the app's busy
/// state reaches the coordinator.
@Suite @MainActor struct PluginNoticeTests {
    typealias Box = NoticeWiringTests.Box

    static func done(_ name: String, on member: String = "3", kind: PluginPlan.Kind = .install) -> PluginAutoCoordinator.Done {
        PluginAutoCoordinator.Done(kind: kind, memberKey: member, memberName: "Account \(member)",
                                   plugin: PluginID(name: name, marketplace: "acme"))
    }

    @Test func postsOneNoticeAndCountsTowardTheGap() throws {
        let b = try Box(.allSame); defer { b.remove() }
        b.model.pluginNotice([Self.done("expo"), Self.done("stripe")])
        let p = try #require(b.notes.posted.only)
        #expect(p.id.hasPrefix("plugins-") && !p.failed && p.keys.isEmpty)
        #expect(p.title == "Plugins synced")
        #expect(p.body == "Installed expo and stripe on Account 3. Restart open Claude sessions to use them.")
        #expect(b.model.noticeLog?.lastPosted == b.clock.now)
        #expect(NoticeLog.load(b.env)?.lastPosted == b.clock.now, "saved, so a relaunch keeps the gap")

        // The next batch waits out the 10 minutes, then goes with whatever came meanwhile.
        b.clock.now += 60
        b.model.pluginNotice([Self.done("lint", on: "2", kind: .update)])
        #expect(b.notes.posted.count == 1)
        b.check(after: 30)
        #expect(b.notes.posted.count == 1)
        b.check(after: NoticeLog.gap)
        #expect(b.notes.posted.count == 2)
        #expect(b.notes.posted.last?.body == "Updated lint on Account 2. Restart open Claude sessions to use it.")
    }

    @Test func aPluginNoticeHoldsBackAnOutsideChangeNotice() throws {
        let b = try Box(.allSame); defer { b.remove() }
        b.model.pluginNotice([Self.done("expo")])
        #expect(b.notes.posted.count == 1)
        try b.addOutside()
        b.check(after: 10)
        b.check(after: 61)
        #expect(b.notes.posted.count == 1, "at most one notification every 10 minutes")
    }

    @Test func quietWithAWindowInFront() throws {
        let b = try Box(.allSame); defer { b.remove() }
        b.front = true
        b.model.pluginNotice([Self.done("expo")])
        b.front = false
        b.check(after: NoticeLog.gap + 1)
        #expect(b.notes.posted.isEmpty, "the window showed it")
    }

    @Test func quietWithNotifyMeOff() throws {
        let b = try Box(.allSame, notify: false); defer { b.remove() }
        b.model.pluginNotice([Self.done("expo")])
        b.check(after: NoticeLog.gap + 1)
        #expect(b.notes.posted.isEmpty)
    }

    @Test func busyReachesTheCoordinator() throws {
        let b = try Box(.allSame); defer { b.remove() }
        let m = b.model
        let scheduler = ManualScheduler()
        let c = PluginAutoCoordinator(env: m.env, claude: m.deps.runner, cliVersion: { nil }, scheduler: scheduler)
        m.pluginAuto = c
        c.launch()
        #expect(scheduler.delays == [0])

        #expect(!m.autoBusy)
        m.sheet = .review
        #expect(m.autoBusy)
        #expect(scheduler.delays == [0], "becoming busy asks for nothing")
        m.sheet = nil
        #expect(scheduler.delays == [0, 0], "going idle asks for a pass")

        m.alert = "Something"
        m.flipping["x"] = true
        m.alert = nil
        #expect(m.autoBusy && scheduler.delays.count == 2, "still busy while a switch is mid-change")
        m.flipping = [:]
        #expect(!m.autoBusy && scheduler.delays.count == 3)

        m.creatingAccount = true
        #expect(m.autoBusy)
        m.creatingAccount = false
        #expect(scheduler.delays.count == 4)

        // Each rescan asks the coordinator to look again.
        b.check(after: 1)
        #expect(scheduler.delays.count == 5 && scheduler.last == 0)
    }
}
