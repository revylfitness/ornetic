import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// "Log In Now" from the New Account sheet: the rule for when it runs, that the model remembers the new account
/// and logs in to it once the sheet has gone and never otherwise, and that such a login never opens Terminal and
/// never asks with a warning.
@Suite @MainActor struct AccountLoginNowTests {
    typealias Made = (reference: AccountRef?, applied: Bool)

    /// A model where a login inside Ornetic is there for Claude Code, with a login window that stays off screen.
    @MainActor struct Rig {
        let actions = CountingActions()
        let placed = WiringCount()
        let host: AccountLoginWindowHost
        let rig: WiringRig
        var m: AppModel { rig.m }

        init(_ scenario: DemoScenario = .realClone) throws {
            host = offScreenLoginHost(placed)
            rig = try InAppLoginSettingsTests.ready(scenario, actions: actions, host: host)
        }

        /// Whether anything at all was started, shown or said.
        var untouched: Bool {
            host.window == nil && placed.n == 0 && m.login.window == nil && m.login.sheet == nil && m.login.state == .idle
                && actions.log.isEmpty && m.alert == nil && !m.loginWiring.pressed
        }
    }

    // MARK: The rule

    @Test func theRuleTakesEverythingAtOnce() {
        let reference = CoordParts.ref(.claude)
        for shown in [false, true] {
            for on in [false, true] {
                for applied in [false, true] {
                    for open in [false, true] {
                        let all = shown && on && applied && open
                        #expect(LogInNowRule.reference(shown: shown, on: on, applied: applied, made: reference, sheetStillOpen: open)
                                == (all ? reference : nil), "\(shown) \(on) \(applied) \(open)")
                        #expect(LogInNowRule.reference(shown: shown, on: on, applied: applied, made: nil, sheetStillOpen: open) == nil)
                    }
                }
            }
        }
    }

    // MARK: It runs once the sheet has gone

    @Test func itRunsOnceWhenTheSheetHasGone() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        let reference = try r.rig.reference("2-api")
        r.m.sheet = .newAccount
        r.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (reference, true), mark: r.m.mainSheetMark)
        // The sheet is still open, so nothing has been started.
        #expect(r.untouched)

        r.m.sheet = nil
        #expect(r.placed.n == 1)
        #expect(r.host.window?.title == AccountLoginText.title(r.rig.name("2-api")))
        #expect(r.m.login.window?.reference == reference)
        #expect(r.m.login.window?.name == r.rig.name("2-api"))
        #expect(r.m.login.state == .ended)
        #expect(r.m.loginWiring.pressed)
        #expect(r.actions.log.isEmpty)
        #expect(r.m.login.sheet == nil)
        #expect(r.m.alert == nil)

        // It was taken out when it ran: a sheet that opens and closes later starts nothing.
        r.m.login.close()
        #expect(r.host.window == nil)
        r.m.sheet = .newAccount
        r.m.sheet = nil
        r.m.sheet = .review
        r.m.sheet = nil
        #expect(r.placed.n == 1)
        #expect(r.m.login.window == nil)
        #expect(r.m.login.state == .idle)
        #expect(r.actions.log.isEmpty)
    }

    @Test func anAccountThatWasJustMadeIsLoggedInToAfterTheSheetHasClosed() async throws {
        let r = try Rig(.allSame)
        defer { r.rig.cleanUp() }
        r.m.login.refreshAvailability()
        let shown = r.m.login.available(.claude)
        #expect(shown)
        r.m.sheet = .newAccount
        let mark = r.m.mainSheetMark
        let made = try await r.m.createAccount(name: "Client")
        let reference = try #require(made.reference)
        #expect(made.applied)
        #expect(r.m.sheet == .newAccount)
        // The new account has no login yet.
        r.rig.standIn.set { $0.evidence[reference.slug] = CoordParts.nothing }
        r.m.logInNowWhenSheetHasGone(shown: shown, on: true, made: made, mark: mark)
        #expect(r.host.window == nil)
        #expect(r.m.login.state == .idle)

        r.m.sheet = nil
        #expect(r.placed.n == 1)
        #expect(r.host.window?.title == AccountLoginText.title("Client"))
        #expect(r.m.login.window?.reference == reference)
        #expect(r.m.login.window?.name == "Client")
        #expect(r.actions.log.isEmpty)
        #expect(r.m.login.sheet == nil)
    }

    @Test func settingTheSheetToWhatItAlreadyIsChangesNothing() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        let reference = try r.rig.reference("2-api")
        r.m.sheet = .newAccount
        let mark = r.m.mainSheetMark
        r.m.sheet = .newAccount
        #expect(r.m.mainSheetMark == mark)
        r.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (reference, true), mark: mark)
        r.m.sheet = .newAccount
        #expect(r.untouched)
        r.m.sheet = nil
        #expect(r.m.login.window?.reference == reference)
        #expect(r.placed.n == 1)
    }

    @Test func itGoesToTheCoordinatorTheModelHasWhenTheSheetCloses() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        let reference = try r.rig.reference("2-api")
        r.m.sheet = .newAccount
        r.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (reference, true), mark: r.m.mainSheetMark)
        // New parts are attached while the sheet is open. What was remembered has nothing to do with the parts.
        let before = r.m.login
        try #require(r.m.attachLogin(.standIn, standIn: r.rig.standIn, host: r.host) == .standIn)
        #expect(r.m.login !== before)
        #expect(r.untouched)
        r.m.sheet = nil
        #expect(r.m.login.window?.reference == reference)
        #expect(before.window == nil)
        #expect(r.placed.n == 1)
    }

    // MARK: When it does not run

    @Test func itDoesNotRunUnlessEverythingWasThere() throws {
        let cases: [(shown: Bool, on: Bool, applied: Bool, reference: Bool)] = [
            (false, true, true, true), (true, false, true, true), (true, true, false, true), (true, true, true, false),
            (false, false, false, false),
        ]
        for c in cases {
            let r = try Rig()
            defer { r.rig.cleanUp() }
            let reference = try r.rig.reference("2-api")
            r.m.sheet = .newAccount
            r.m.logInNowWhenSheetHasGone(shown: c.shown, on: c.on, made: (c.reference ? reference : nil, c.applied),
                                         mark: r.m.mainSheetMark)
            r.m.sheet = nil
            #expect(r.untouched, "\(c)")
        }
    }

    @Test func aSheetThatOnlyClosesRunsNothing() throws {
        // Cancel, and "Use an existing folder…", close the sheet without telling the model anything.
        let r = try Rig()
        defer { r.rig.cleanUp() }
        r.m.sheet = .newAccount
        r.m.sheet = nil
        #expect(r.untouched)
    }

    @Test func aSheetThatClosedWhileTheAccountWasBeingMadeRunsNothing() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        let reference = try r.rig.reference("2-api")
        r.m.sheet = .newAccount
        let mark = r.m.mainSheetMark
        // Create was pressed, and the sheet was closed before the model answered.
        r.m.sheet = nil
        #expect(r.m.mainSheetMark != mark)
        r.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (reference, true), mark: mark)
        #expect(r.untouched)
        r.m.sheet = .newAccount
        r.m.sheet = nil
        #expect(r.untouched)
    }

    @Test func aSheetThatWasOpenedAgainMeanwhileRunsNothing() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        let reference = try r.rig.reference("2-api")
        r.m.sheet = .newAccount
        let mark = r.m.mainSheetMark
        r.m.sheet = nil
        r.m.sheet = .newAccount
        // The same kind of sheet is open, and it is not the one Create was pressed in.
        #expect(r.m.mainSheetMark != mark)
        r.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (reference, true), mark: mark)
        r.m.sheet = nil
        #expect(r.untouched)
    }

    @Test func anotherSheetInItsPlaceForgetsIt() throws {
        for next in [Sheet.review, .plugins("2-api"), .server(nil)] {
            let r = try Rig()
            defer { r.rig.cleanUp() }
            let reference = try r.rig.reference("2-api")
            r.m.sheet = .newAccount
            r.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (reference, true), mark: r.m.mainSheetMark)
            r.m.sheet = next
            #expect(r.untouched, "\(next)")
            r.m.sheet = nil
            #expect(r.untouched, "\(next)")
        }
    }

    @Test func anAnswerForAnotherSheetThanNewAccountIsNotRemembered() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        let reference = try r.rig.reference("2-api")
        r.m.sheet = .review
        r.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (reference, true), mark: r.m.mainSheetMark)
        r.m.sheet = nil
        #expect(r.untouched)
        // With no sheet at all there is nothing to wait for, and nothing is remembered either.
        r.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (reference, true), mark: r.m.mainSheetMark)
        #expect(r.untouched)
        r.m.sheet = .newAccount
        r.m.sheet = nil
        #expect(r.untouched)
    }

    @Test func aLaterAnswerReplacesAnEarlierOne() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        let reference = try r.rig.reference("2-api")
        r.m.sheet = .newAccount
        r.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (reference, true), mark: r.m.mainSheetMark)
        // The second answer says the checkbox was off.
        r.m.logInNowWhenSheetHasGone(shown: true, on: false, made: (reference, true), mark: r.m.mainSheetMark)
        r.m.sheet = nil
        #expect(r.untouched)
    }

    // MARK: Never Terminal, never a warning

    @Test func withoutALoginInsideOrneticItSaysSoAndOpensNoTerminal() throws {
        // The checkbox was drawn, and by the time the sheet has gone nothing works inside Ornetic any more.
        let actions = CountingActions()
        let rig = try WiringRig(actions: actions)
        defer { rig.cleanUp() }
        let slug = "2-api"
        let reference = try rig.reference(slug)
        rig.m.sheet = .newAccount
        rig.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (reference, true), mark: rig.m.mainSheetMark)
        #expect(rig.m.alert == nil)
        rig.m.sheet = nil
        // A plain press for this account opens Terminal. This one says why nothing was started instead.
        let said = AccountLoginWiringTests.text(.logInNowSkipped, rig.name(slug))
        #expect(rig.m.alert == said)
        #expect(rig.m.lastError == said)
        #expect(actions.log.isEmpty)
        #expect(rig.m.login.sheet == nil)
        #expect(rig.m.login.window == nil)
        #expect(rig.m.login.state == .idle)

        rig.m.alert = nil
        rig.m.logIn(slug, reference: reference)
        #expect(actions.log == ["login \(slug)"])
    }

    @Test func forAnAccountWithALoginItSaysSoAndShowsNoWarning() throws {
        let r = try Rig(.allSame)
        defer { r.rig.cleanUp() }
        let reference = try r.rig.reference("work")
        r.m.sheet = .newAccount
        r.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (reference, true), mark: r.m.mainSheetMark)
        r.m.sheet = nil
        // A plain press for this account gets the warning sheet. This one is refused in a sentence.
        #expect(r.m.alert == AccountLoginWiringTests.text(.logInNowSkipped, r.rig.name("work")))
        #expect(r.m.login.sheet == nil)
        #expect(r.m.shownLoginSheet == nil)
        #expect(r.m.login.window == nil)
        #expect(r.host.window == nil)
        #expect(r.actions.log.isEmpty)

        r.m.alert = nil
        r.m.logIn("work", reference: reference)
        #expect(r.m.login.sheet?.warning == .claudeHasLogin)
    }

    @Test func aReferenceThatIsNoLongerTheAccountsIsRefusedAndNothingStarts() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        let slug = "2-api"
        r.m.sheet = .newAccount
        r.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (staleCopy(try r.rig.reference(slug)), true),
                                     mark: r.m.mainSheetMark)
        r.m.sheet = nil
        #expect(r.m.alert == AccountLoginWiringTests.text(.accountChanged, r.rig.name(slug)))
        #expect(r.host.window == nil)
        #expect(r.actions.log.isEmpty)
        #expect(r.m.login.state == .idle)
    }
}
