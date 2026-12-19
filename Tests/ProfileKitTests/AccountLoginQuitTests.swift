import AppKit
import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// What a quit that is being decided leaves behind: how often the login was told, the answer it was handed, and
/// how often the app was told it may quit.
@MainActor final class QuitReplyBox {
    var answer: (@MainActor () -> Void)?
    var told = 0
    var replies = 0
}

/// Quitting: the login is told at once, the app quits at once only when neither the model nor the login is in
/// the middle of something, and otherwise it is told exactly once that it may quit.
///
/// Every test lets its waiter finish, so nothing keeps running after it.
@Suite @MainActor struct AccountLoginQuitTests {
    /// A short wait between two looks, so that a waiter does not spin.
    static let pause: @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(1)) }

    @Test func aFreeAppQuitsAtOnce() async {
        let gate = QuitGate()
        let box = QuitReplyBox()
        let reply = gate.terminate(busy: { false }, tellLogin: { answer in
            box.told += 1
            answer()
        }, pause: Self.pause, reply: { box.replies += 1 })
        #expect(reply == .terminateNow)
        #expect(box.told == 1)
        await breathe()
        #expect(box.replies == 0)
    }

    @Test func aBusyModelIsWaitedForAndAnsweredOnce() async {
        let gate = QuitGate()
        let box = QuitReplyBox()
        let busy = WiringCount()
        busy.n = 1
        let reply = gate.terminate(busy: { busy.n > 0 }, tellLogin: { answer in
            box.told += 1
            answer()
        }, pause: Self.pause, reply: { box.replies += 1 })
        #expect(reply == .terminateLater)
        #expect(box.told == 1)
        await breathe()
        #expect(box.replies == 0)
        busy.n = 0
        await waitUntil("the reply") { box.replies > 0 }
        await breathe()
        #expect(box.replies == 1)
    }

    @Test func aBusyLoginIsWaitedForAndAnsweredOnce() async {
        let gate = QuitGate()
        let box = QuitReplyBox()
        let reply = gate.terminate(busy: { false }, tellLogin: { answer in
            box.told += 1
            box.answer = answer
        }, pause: Self.pause, reply: { box.replies += 1 })
        #expect(reply == .terminateLater)
        await breathe()
        #expect(box.replies == 0)
        box.answer?()
        await waitUntil("the reply") { box.replies > 0 }
        // A login that answers twice changes nothing.
        box.answer?()
        await breathe()
        #expect(box.replies == 1)
        #expect(box.told == 1)
    }

    @Test func aRunningLoginIsStoppedBeforeTheAppMayQuit() async {
        let gate = QuitGate()
        let box = QuitReplyBox()
        let r = CoordRig()
        r.toBrowser()
        let reply = gate.terminate(busy: { false }, tellLogin: { r.c.quit($0) }, pause: Self.pause,
                                   reply: { box.replies += 1 })
        #expect(reply == .terminateLater)
        #expect(r.c.isQuitting)
        #expect(r.c.state == .stopping)
        await breathe()
        #expect(box.replies == 0)
        r.parts.settle()
        await waitUntil("the reply") { box.replies > 0 }
        await breathe()
        #expect(box.replies == 1)
        #expect(!r.c.isBusy)
    }

    @Test func aSecondQuitWhileOneIsPendingStartsNoSecondWaiter() async {
        let gate = QuitGate()
        let box = QuitReplyBox()
        let second = QuitReplyBox()
        let busy = WiringCount()
        busy.n = 1
        let tell: (@escaping @MainActor () -> Void) -> Void = { answer in
            box.told += 1
            answer()
        }
        #expect(gate.terminate(busy: { busy.n > 0 }, tellLogin: tell, pause: Self.pause, reply: { box.replies += 1 }) == .terminateLater)
        #expect(gate.terminate(busy: { busy.n > 0 }, tellLogin: tell, pause: Self.pause, reply: { second.replies += 1 }) == .terminateLater)
        #expect(gate.terminate(busy: { false }, tellLogin: tell, pause: Self.pause, reply: { second.replies += 1 }) == .terminateLater)
        #expect(box.told == 1)
        await breathe()
        #expect(box.replies == 0)
        busy.n = 0
        await waitUntil("the reply") { box.replies > 0 }
        await breathe()
        #expect(box.replies == 1)
        #expect(second.replies == 0)
    }

    @Test func aLoginThatAnswersAtOnceIsNotAnsweredTwice() async {
        // The login is idle, so it answers while it is being told.
        let free = QuitGate()
        let box = QuitReplyBox()
        let idle = CoordRig()
        #expect(free.terminate(busy: { false }, tellLogin: { idle.c.quit($0) }, pause: Self.pause,
                               reply: { box.replies += 1 }) == .terminateNow)
        #expect(idle.c.isQuitting)
        await breathe()
        #expect(box.replies == 0)

        // The same with a model that is still busy: one reply, once the model is free.
        let gate = QuitGate()
        let later = QuitReplyBox()
        let other = CoordRig()
        let busy = WiringCount()
        busy.n = 1
        #expect(gate.terminate(busy: { busy.n > 0 }, tellLogin: { other.c.quit($0) }, pause: Self.pause,
                               reply: { later.replies += 1 }) == .terminateLater)
        await breathe()
        #expect(later.replies == 0)
        busy.n = 0
        await waitUntil("the reply") { later.replies > 0 }
        await breathe()
        #expect(later.replies == 1)
    }

    @Test func quittingThroughTheModelTellsItsLogin() async throws {
        let rig = try WiringRig(.allSame)
        defer { rig.cleanUp() }
        let gate = QuitGate()
        let box = QuitReplyBox()
        let m = rig.m
        m.busy = true
        // This is the call the app itself makes when it is asked to quit.
        let reply = m.quitReply(gate) { box.replies += 1 }
        #expect(reply == .terminateLater)
        #expect(m.login.isQuitting)
        await breathe()
        #expect(box.replies == 0)
        // Asked again while the first answer is pending: later again, and still nobody is answered.
        #expect(m.quitReply(gate) { box.replies += 1 } == .terminateLater)
        await breathe()
        #expect(box.replies == 0)
        // A press that comes while the app is quitting starts nothing.
        m.logIn("work", reference: try rig.reference("work"))
        #expect(m.login.sheet == nil)
        #expect(rig.log.isEmpty)
        m.busy = false
        await waitUntil("the reply") { box.replies > 0 }
        await breathe()
        #expect(box.replies == 1)
    }

    @Test func aQuitWhileAPressIsBeingDecidedWaitsForTheDecisionAndOpensNothing() async throws {
        // The quit comes before the decision's work away from the main thread has run, or after it has run and
        // while its answer is still on the way back.
        for late in [false, true] {
            let rig = try WiringRig(attach: false)
            defer { rig.cleanUp() }
            // These parts keep their work and their timers until the test runs them. The five seconds a quit
            // waits at most therefore never pass here by themselves, however long other tests keep the main thread.
            let parts = CoordParts()
            parts[\.switchOn] = false
            let m = rig.m
            m.login = AccountLoginCoordinator(parts.deps)
            let slug = "2-api"
            let reference = try rig.reference(slug)

            // Without a quit, this press ends in Terminal as soon as its decision has come back.
            m.logIn(slug, reference: reference)
            #expect(m.login.state == .deciding)
            #expect(parts[\.terminals].isEmpty)
            parts.settle()
            #expect(m.login.state == .idle)
            #expect(parts[\.terminals].count == 1)

            // The same press again, and the app is asked to quit while that decision is on its way.
            m.logIn(slug, reference: reference)
            try #require(m.login.state == .deciding)
            let asked = parts[\.trace].count
            if late { parts.stepOff() }
            let gate = QuitGate()
            let box = QuitReplyBox()
            // This is the call the app itself makes when it is asked to quit.
            let reply = m.quitReply(gate) { box.replies += 1 }
            #expect(reply == .terminateLater, "\(late)")
            #expect(m.login.isQuitting)
            #expect(m.login.state == .deciding, "\(late)")
            // The one waiter asks the gate this question, and the answer is no while the decision is on its way.
            #expect(!gate.mayReply(busy: m.busy), "\(late)")
            await breathe()
            #expect(box.replies == 0, "\(late)")
            // Asked again meanwhile: later again, and still nobody is answered.
            #expect(m.quitReply(gate) { box.replies += 1 } == .terminateLater, "\(late)")
            await breathe()
            #expect(box.replies == 0, "\(late)")
            #expect(m.login.state == .deciding, "\(late)")

            // The decision comes back, and only then is the app told that it may quit: once.
            parts.settle()
            #expect(m.login.state == .idle, "\(late)")
            #expect(!m.login.isBusy)
            await waitUntil("the reply") { box.replies > 0 }
            await breathe()
            #expect(box.replies == 1, "\(late)")
            // The decision has run to its end by now, so what it would have opened or started would be here.
            let since = Array(parts[\.trace].dropFirst(asked))
            #expect(parts[\.terminals].count == 1, "\(late)")
            #expect(!since.contains("terminal") && !since.contains("tool.start") && !since.contains("lock.turn"), "\(since)")
            #expect(!since.contains("window.show") && !since.contains("refusal"), "\(since)")
            // A decision that had taken the lock gave it back once; one that saw the quit first took nothing.
            #expect(since.filter { $0 == "lock.take" }.count == (late ? 1 : 0), "\(since)")
            #expect(since.filter { $0 == "lock.release" }.count == (late ? 1 : 0), "\(since)")
            #expect(m.login.window == nil)
            #expect(m.login.sheet == nil)
            #expect(m.alert == nil)
            #expect(rig.log.isEmpty)

            // The five seconds pass: nobody is answered twice, and nothing is opened after all.
            parts.advance(10)
            await breathe()
            #expect(box.replies == 1, "\(late)")
            #expect(parts[\.terminals].count == 1, "\(late)")
        }
    }

    @Test func theDecisionWithoutAWaiter() {
        let gate = QuitGate()
        let box = QuitReplyBox()
        let tell: (@escaping @MainActor () -> Void) -> Void = { answer in
            box.told += 1
            answer()
        }
        // Nobody is waiting, so nobody may be answered.
        #expect(!gate.mayReply(busy: false))
        let first = gate.ask(busy: true, tellLogin: tell)
        #expect(first.reply == .terminateLater)
        #expect(first.startsWaiter)
        let second = gate.ask(busy: true, tellLogin: tell)
        #expect(second.reply == .terminateLater)
        #expect(!second.startsWaiter)
        let third = gate.ask(busy: false, tellLogin: tell)
        #expect(third.reply == .terminateLater)
        #expect(!third.startsWaiter)
        #expect(box.told == 1)
        #expect(!gate.mayReply(busy: true))
        #expect(gate.mayReply(busy: false))
        // The one who waited was answered, so there is nobody left to answer.
        #expect(!gate.mayReply(busy: false))
        let later = gate.ask(busy: false, tellLogin: tell)
        #expect(later.reply == .terminateNow)
        #expect(!later.startsWaiter)
        #expect(!gate.mayReply(busy: false))
        #expect(box.told == 1)
    }

    @Test func theDecisionWaitsForTheLoginsAnswer() {
        let gate = QuitGate()
        let box = QuitReplyBox()
        let asked = gate.ask(busy: false) { answer in
            box.told += 1
            box.answer = answer
        }
        #expect(asked.reply == .terminateLater)
        #expect(asked.startsWaiter)
        #expect(!gate.mayReply(busy: false))
        box.answer?()
        #expect(!gate.mayReply(busy: true))
        #expect(gate.mayReply(busy: false))
        #expect(!gate.mayReply(busy: false))
        #expect(box.told == 1)
    }

    @Test func aFreeDecisionStartsNoWaiter() {
        let gate = QuitGate()
        let asked = gate.ask(busy: false) { $0() }
        #expect(asked.reply == .terminateNow)
        #expect(!asked.startsWaiter)
        #expect(!gate.mayReply(busy: false))
    }
}
