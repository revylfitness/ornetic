import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// Two coordinators on the same fake parts: one whose thread hops wait in queues that are emptied after every
/// step, and one whose hops run on the spot. After each step both must have asked for the same things in the
/// same order and stand in the same place.
@MainActor
struct HopPair {
    let queued = CoordParts()
    let direct = CoordParts()
    let a: AccountLoginCoordinator
    let b: AccountLoginCoordinator
    let ref: AccountRef
    let name = "Work"

    init(_ tool: Identity.Tool = .claude, _ setUp: (CoordParts) -> Void = { _ in }) {
        setUp(queued)
        setUp(direct)
        a = AccountLoginCoordinator(queued.deps)
        var deps = direct.deps
        deps.offMain = { $0() }
        deps.onMain = { job in MainActor.assumeIsolated { job() } }
        b = AccountLoginCoordinator(deps)
        ref = CoordParts.ref(tool)
    }

    /// Does the same thing to both, lets the queued one finish, and compares.
    func step(_ what: String, _ action: (AccountLoginCoordinator, CoordParts) -> Void) {
        action(a, queued)
        queued.settle()
        action(b, direct)
        #expect(direct.with { $0.offJobs.isEmpty && $0.mainJobs.isEmpty }, "\(what): the direct hops left work waiting")
        #expect(a.state == b.state, "\(what): state \(a.state) and \(b.state)")
        #expect(a.window == b.window, "\(what): window")
        #expect(a.sheet == b.sheet, "\(what): sheet")
        #expect(a.isBusy == b.isBusy, "\(what): busy")
        #expect(queued[\.trace] == direct[\.trace], "\(what): \(queued[\.trace]) and \(direct[\.trace])")
        #expect(queued[\.refusals] == direct[\.refusals], "\(what): refusals")
        #expect(queued[\.terminals] == direct[\.terminals], "\(what): terminals")
        #expect(queued[\.replies] == direct[\.replies], "\(what): replies")
        #expect(queued[\.titles] == direct[\.titles], "\(what): titles")
        #expect(queued[\.addresses] == direct[\.addresses], "\(what): addresses")
        #expect(queued[\.timers].count == direct[\.timers].count, "\(what): timers")
    }

    func press(_ press: AccountLoginCoordinator.Press = .logIn) {
        step("press \(press)") { c, _ in c.press(press, reference: ref, name: name) }
    }

    /// The tool hands over what the browser window needs.
    func handOver() {
        step("hand over") { _, parts in
            if ref.tool == .codex {
                parts[\.launches].last?.output(Data(AccountLoginPromptTests.text().utf8))
            } else if let link = CoordParts.link {
                _ = parts.relay.hand(.link(link))
            }
        }
    }

    func quit() {
        step("quit") { c, parts in c.quit { parts.with { $0.replies += 1 } } }
    }
}

/// The login coordinator behaves the same whether its two thread hops are queued or run on the spot. The demo
/// data's stand-in parts rely on this: with hops that run on the spot a press is settled when it returns.
@Suite @MainActor struct AccountLoginInlineHopTests {
    @Test func aTerminalDecisionIsTheSame() {
        for tool in Identity.Tool.allCases {
            let pair = HopPair(tool) { $0[\.switchOn] = false }
            pair.press()
            #expect(pair.direct[\.terminals].count == 1)
            #expect(pair.b.state == .idle)
        }
    }

    @Test func aWarningAndItsTerminalButtonAreTheSame() {
        for tool in [Identity.Tool.claude, .codex] {
            let pair = HopPair(tool) { $0[\.evidence] = CoordParts.loggedIn(tool) }
            pair.press()
            #expect(pair.b.sheet != nil)
            #expect(pair.direct[\.terminals].isEmpty)
            pair.press(.sheetTerminal)
            #expect(pair.b.sheet == nil)
            #expect(pair.direct[\.terminals].count == 1)
        }
    }

    @Test func everyRefusalIsTheSame() {
        let answers: [AccountLoginTake] = [.anotherCopy, .leftoverProcess, .damagedRecord, .failed,
                                           .heldHere(.attempt), .heldHere(.removal)]
        for answer in answers {
            let pair = HopPair { $0[\.take] = answer }
            pair.press()
            #expect(pair.direct[\.refusals].count == 1)
            #expect(pair.direct[\.terminals].isEmpty)
        }
        let changed = HopPair { $0[\.target] = .changed }
        changed.press()
        #expect(changed.direct[\.refusals] == [AccountLoginText.failure(.accountChanged, tool: .claude, account: "Work")])
        let missing = HopPair { $0[\.cliFound] = false }
        missing.press()
        #expect(missing.direct[\.refusals].count == 1)
        let none = HopPair()
        none.step("no reference") { c, _ in c.press(.logIn, reference: nil, name: "Work") }
        #expect(none.direct[\.refusals] == [AccountLoginText.failure(.folderUnknown, tool: .claude, account: "Work")])
    }

    @Test func aWholeLoginInsideTheAppIsTheSame() {
        for tool in [Identity.Tool.claude, .codex] {
            let pair = HopPair(tool)
            pair.press()
            #expect(pair.b.state == .waitingForLinkOrCode)
            pair.handOver()
            #expect(pair.b.state == .browserOpen)
            pair.step("logs in") { _, parts in parts[\.evidence] = CoordParts.loggedIn(tool) }
            pair.step("browser closes") { _, parts in parts.closeBrowser() }
            pair.step("tool ends") { _, parts in
                parts[\.launches].last?.ended(StreamedEnd(how: .exited(0), groupGone: true))
            }
            #expect(pair.b.state == .ended)
            #expect(pair.b.window?.end != nil)
            pair.step("close") { c, _ in c.close() }
            #expect(pair.b.state == .idle)
            #expect(pair.b.window == nil)
        }
    }

    @Test func cancellingTryingAgainAndOpeningTerminalAreTheSame() {
        for tool in [Identity.Tool.claude, .codex] {
            let pair = HopPair(tool)
            pair.press()
            pair.step("cancel") { c, _ in c.cancel() }
            #expect(pair.b.state == .ended)
            pair.press(.tryAgain)
            #expect(pair.b.state == .waitingForLinkOrCode)
            pair.handOver()
            pair.press(.windowTerminal)
            #expect(pair.b.state == .idle)
            #expect(pair.direct[\.terminals].count == 1)
            #expect(pair.b.window == nil)
        }
    }

    @Test func aSecondPressDuringAnAttemptAndAClosedWindowAreTheSame() {
        let pair = HopPair()
        pair.press()
        pair.press()
        #expect(pair.direct[\.refusals] == [AccountLoginText.failure(.finishFirst, tool: .claude, account: "Work")])
        pair.step("window closed") { _, parts in parts.closeWindow() }
        #expect(pair.b.state == .idle)
        #expect(pair.b.window == nil)
    }

    @Test func failuresAtTheStartAndTimeRunningOutAreTheSame() {
        let turn = HopPair { $0[\.turns] = false }
        turn.press()
        #expect(turn.b.state == .ended)
        let slow = HopPair()
        slow.press()
        slow.step("time passes") { _, parts in parts.advance(3600) }
        #expect(slow.b.state == .ended)
        let unconfirmed = HopPair { $0[\.stopConfirms] = false }
        unconfirmed.press()
        unconfirmed.step("cancel") { c, _ in c.cancel() }
        #expect(unconfirmed.b.window?.end?.result == AccountLoginText.failure(.stopUnconfirmed, tool: .claude, account: "Work"))
        unconfirmed.step("close") { c, _ in c.close() }
        #expect(unconfirmed.b.state == .idle)
        unconfirmed.press()
    }

    @Test func quittingIsTheSame() {
        let idle = HopPair()
        idle.quit()
        #expect(idle.direct[\.replies] == 1)
        idle.press()
        #expect(idle.direct[\.trace] == [])
        for tool in [Identity.Tool.claude, .codex] {
            let running = HopPair(tool)
            running.press()
            running.handOver()
            running.quit()
            #expect(running.direct[\.replies] == 1)
            #expect(running.b.state == .ended)
            running.quit()
            #expect(running.direct[\.replies] == 2)
        }
        let ended = HopPair()
        ended.press()
        ended.step("cancel") { c, _ in c.cancel() }
        ended.quit()
        #expect(ended.b.window?.buttons == [.close])
    }

    @Test func wakingAfterTheTimeIsUpIsTheSame() {
        let pair = HopPair()
        pair.press()
        pair.step("sleep") { _, parts in parts.sleep(3600) }
        pair.step("wake") { c, _ in c.macWoke() }
        #expect(pair.b.state == .ended)
    }
}
