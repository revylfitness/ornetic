import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// What a login shows on the main window when the press came from somewhere that has no window of its own: the
/// main window is brought forward for a warning and for a sentence, and a sentence that cannot be shown yet is
/// kept until it can.
@Suite @MainActor struct AccountLoginForwardTests {
    /// A model that counts how often it asked for the main window. No window is behind the count.
    @MainActor struct Rig {
        let actions = CountingActions()
        let forward = WiringCount()
        let rig: WiringRig
        var m: AppModel { rig.m }

        init(_ scenario: DemoScenario = .realClone) throws {
            rig = try WiringRig(scenario, actions: actions)
            let forward = forward
            rig.m.bringMainWindowForward = { forward.n += 1 }
        }

        func text(_ failure: AccountLoginFailure, _ slug: String) -> String {
            AccountLoginWiringTests.text(failure, rig.name(slug))
        }
    }

    // MARK: The way forward

    @Test func aModelNobodyToldHowBringsNothingForward() async throws {
        let rig = try WiringRig(.allSame)
        defer { rig.cleanUp() }
        #expect(rig.m.bringMainWindowForward == nil)
        // A warning and a refusal both come out as before.
        rig.m.logIn("work", reference: try rig.reference("work"))
        await breathe()
        #expect(rig.m.login.sheet != nil)
        rig.m.login.cancelSheet()
        rig.m.logIn("work", reference: nil)
        #expect(rig.m.alert == AccountLoginWiringTests.text(.folderUnknown, rig.name("work")))
    }

    @Test func theWayForwardStaysWhenNewPartsAreAttached() async throws {
        let r = try Rig(.allSame)
        defer { r.rig.cleanUp() }
        let before = r.m.login
        try #require(r.m.attachLogin(.standIn, standIn: r.rig.standIn) == .standIn)
        #expect(r.m.login !== before)
        #expect(r.m.bringMainWindowForward != nil)
        r.m.logIn("work", reference: nil)
        #expect(r.forward.n == 1)
        // The new coordinator's warning is watched as the first one's was.
        r.m.alert = nil
        r.m.logIn("work", reference: try r.rig.reference("work"))
        #expect(r.m.login.sheet != nil)
        await waitUntil("the main window for the warning") { r.forward.n == 2 }
    }

    // MARK: A warning

    @Test func aWarningBringsTheMainWindowForwardEachTimeOneGoesUp() async throws {
        let r = try Rig(.allSame)
        defer { r.rig.cleanUp() }
        let reference = try r.rig.reference("work")
        r.m.logIn("work", reference: reference)
        #expect(r.m.login.sheet != nil)
        await waitUntil("the main window") { r.forward.n == 1 }
        await breathe()
        #expect(r.forward.n == 1)

        // A warning that goes away brings nothing forward.
        r.m.login.cancelSheet()
        await breathe()
        #expect(r.forward.n == 1)

        // The next warning does again.
        r.m.logIn("work", reference: reference)
        await waitUntil("the main window a second time") { r.forward.n == 2 }
        await breathe()
        #expect(r.forward.n == 2)
        #expect(r.actions.log.isEmpty)
        #expect(r.m.alert == nil)
    }

    @Test func aWarningThatWentAwayAtOnceBringsNothingForward() async throws {
        let r = try Rig(.allSame)
        defer { r.rig.cleanUp() }
        let reference = try r.rig.reference("work")
        r.m.logIn("work", reference: reference)
        r.m.login.cancelSheet()
        await breathe()
        #expect(r.forward.n == 0)
        // The watch goes on after that.
        r.m.logIn("work", reference: reference)
        await waitUntil("the main window") { r.forward.n == 1 }
    }

    @Test func aWarningOfACoordinatorTheModelNoLongerUsesBringsNothingForward() async throws {
        let r = try Rig(.allSame)
        defer { r.rig.cleanUp() }
        let reference = try r.rig.reference("work")
        let old = r.m.login
        try #require(r.m.attachLogin(.standIn, standIn: r.rig.standIn) == .standIn)
        old.press(.logIn, reference: reference, name: "Work")
        #expect(old.sheet != nil)
        await breathe()
        #expect(r.forward.n == 0)
        #expect(r.m.shownLoginSheet == nil)
    }

    @Test func aLoginThatOpensTerminalBringsNothingForward() async throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        r.m.logIn("2-api", reference: try r.rig.reference("2-api"))
        #expect(r.actions.log == ["login 2-api"])
        await breathe()
        #expect(r.forward.n == 0)
    }

    // MARK: A sentence

    @Test func aRefusalIsAnAlertAndBringsTheMainWindowForward() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        r.m.logIn("2-api", reference: nil)
        #expect(r.m.alert == r.text(.folderUnknown, "2-api"))
        #expect(r.m.lastError == r.text(.folderUnknown, "2-api"))
        #expect(r.forward.n == 1)
        #expect(r.actions.log.isEmpty)
    }

    @Test func aTerminalThatDidNotOpenIsSaidAndBringsTheMainWindowForward() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        r.actions.fails = "Terminal did not answer."
        r.m.logIn("2-api", reference: try r.rig.reference("2-api"))
        #expect(r.m.alert == Copy.scrub(PDError.precondition("Terminal did not answer.").localizedDescription))
        #expect(r.forward.n == 1)
    }

    @Test func anAccountThatChangedBeforeTerminalOpenedIsSaidAndBringsTheMainWindowForward() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        let ghost = AccountRef(slug: "ghost", tool: .antigravity, isDefault: false, recordedPath: "/nowhere", realPath: "/nowhere",
                               folder: DirIdentity(device: 9, inode: 9))
        r.m.openLoginTerminal(.plain(ref: ghost, name: "Ghost"))
        #expect(r.m.alert == AccountLoginWiringTests.text(.accountChanged, "Ghost", .antigravity))
        #expect(r.forward.n == 1)
        #expect(r.actions.log.isEmpty)
    }

    @Test func aModelWithoutPartsSaysItsRefusalTheSameWay() async throws {
        let rig = try WiringRig(attach: false)
        defer { rig.cleanUp() }
        let forward = WiringCount()
        rig.m.bringMainWindowForward = { forward.n += 1 }
        rig.m.sheet = .newAccount
        rig.m.logIn("2-api", reference: try rig.reference("2-api"))
        await waitUntil("the refusal") { forward.n == 1 }
        await breathe()
        #expect(rig.m.alert == nil)
        rig.m.sheet = nil
        #expect(rig.m.alert == AccountLoginWiringTests.text(.notSafe, rig.name("2-api")))
        #expect(forward.n == 1)
    }

    // MARK: A sentence behind an open sheet

    @Test func aSentenceWaitsBehindAnOpenSheetAndIsShownOnceItHasGone() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        let said = r.text(.folderUnknown, "2-api")
        r.m.sheet = .newAccount
        r.m.logIn("2-api", reference: nil)
        // No alert can go up over a sheet. The sheet's own line has the sentence meanwhile.
        #expect(r.m.alert == nil)
        #expect(r.m.lastError == said)
        #expect(r.m.sheet == .newAccount)
        #expect(r.forward.n == 1)

        r.m.sheet = nil
        #expect(r.m.alert == said)
        #expect(r.forward.n == 1)

        // It is shown once. The next sheet that closes says nothing.
        r.m.alert = nil
        r.m.sheet = .review
        r.m.sheet = nil
        #expect(r.m.alert == nil)
    }

    @Test func aSentenceStaysKeptWhileOneSheetTurnsIntoAnother() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        let said = r.text(.folderUnknown, "2-api")
        r.m.sheet = .newAccount
        r.m.logIn("2-api", reference: nil)
        r.m.sheet = .review
        #expect(r.m.alert == nil)
        r.m.sheet = nil
        #expect(r.m.alert == said)
    }

    @Test func theLastOfTwoSentencesBehindASheetIsTheOneShown() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        let first = r.text(.folderUnknown, "2-api")
        let second = r.text(.accountChanged, "2-api")
        try #require(first != second)
        r.m.sheet = .newAccount
        r.m.logIn("2-api", reference: nil)
        #expect(r.m.lastError == first)
        r.m.logIn("2-api", reference: staleCopy(try r.rig.reference("2-api")))
        #expect(r.m.lastError == second)
        #expect(r.forward.n == 2)
        #expect(r.m.alert == nil)
        r.m.sheet = nil
        #expect(r.m.alert == second)
        #expect(r.actions.log.isEmpty)
    }

    @Test func whatLogInNowHasToSayComesAfterAKeptSentence() throws {
        // The account has a login, so Log In Now is skipped, and that is said last.
        let r = try Rig(.allSame)
        defer { r.rig.cleanUp() }
        let reference = try r.rig.reference("work")
        let kept = r.text(.folderUnknown, "work")
        let skipped = r.text(.logInNowSkipped, "work")
        try #require(kept != skipped)
        r.m.sheet = .newAccount
        r.m.logIn("work", reference: nil)
        r.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (reference, true), mark: r.m.mainSheetMark)
        #expect(r.m.alert == nil)
        #expect(r.m.lastError == kept)
        r.m.sheet = nil
        #expect(r.m.alert == skipped)
        #expect(r.m.lastError == skipped)
        #expect(r.forward.n == 2)
        #expect(r.m.login.sheet == nil)
        #expect(r.actions.log.isEmpty)
    }

    @Test func aSentenceWithNoSheetOpenIsNotKeptForLater() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        r.m.logIn("2-api", reference: nil)
        #expect(r.m.alert == r.text(.folderUnknown, "2-api"))
        r.m.alert = nil
        r.m.sheet = .newAccount
        r.m.sheet = nil
        #expect(r.m.alert == nil)
    }

    @Test func aKeptSentenceIsShownAndLogInNowStillRuns() throws {
        let placed = WiringCount()
        let host = offScreenLoginHost(placed)
        let actions = CountingActions()
        let rig = try InAppLoginSettingsTests.ready(actions: actions, host: host)
        defer { rig.cleanUp() }
        let reference = try rig.reference("2-api")
        let said = AccountLoginWiringTests.text(.folderUnknown, rig.name("personal-home"))
        rig.m.sheet = .newAccount
        rig.m.logIn("personal-home", reference: nil)
        rig.m.logInNowWhenSheetHasGone(shown: true, on: true, made: (reference, true), mark: rig.m.mainSheetMark)
        #expect(rig.m.alert == nil)
        rig.m.sheet = nil
        #expect(rig.m.alert == said)
        #expect(rig.m.login.window?.reference == reference)
        #expect(placed.n == 1)
        #expect(actions.log.isEmpty)
    }

    // MARK: A press from the menu while a change from the menu runs

    @Test func aLoginIsAnsweredEvenWhileAMenuChangeRunsWithNoWindow() throws {
        let r = try Rig()
        defer { r.rig.cleanUp() }
        r.m.windowShowing(false)
        r.m.menuChangeRunning = true
        defer { r.m.menuChangeRunning = false }
        // What the change itself has to say stays with the menu, as before.
        r.m.show(message: "The change did not work.")
        #expect(r.m.alert == nil)
        #expect(r.m.lastError == "The change did not work.")
        #expect(r.forward.n == 0)
        // A login is not that change. Its sentence is an alert, and the main window comes forward for it.
        r.m.logIn("2-api", reference: nil)
        #expect(r.m.alert == r.text(.folderUnknown, "2-api"))
        #expect(r.forward.n == 1)
        #expect(r.actions.log.isEmpty)
    }
}
