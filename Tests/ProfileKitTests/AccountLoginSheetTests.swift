import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// The warning sheet a Log In press can get: what it says, its two buttons and what each one does, how one
/// warning is told from the next, and when the main window shows it.
@Suite @MainActor struct AccountLoginSheetTests {
    /// A model on demo data whose account "work" has a login, so a plain Log In press for it gets a warning.
    static func warned(_ actions: CountingActions = CountingActions(), name: String? = nil) throws -> (WiringRig, AccountLoginSheet) {
        let rig = try WiringRig(.allSame, actions: actions)
        let reference = try rig.reference("work")
        if let name {
            rig.m.login.press(.logIn, reference: reference, name: name)
        } else {
            rig.m.logIn("work", reference: reference)
        }
        return (rig, try #require(rig.m.login.sheet))
    }

    static func sheet(_ warning: AccountLoginWarning = .claudeHasLogin, name: String = "Work",
                      reference: AccountRef = CoordParts.ref(.claude)) -> AccountLoginSheet {
        AccountLoginSheet(warning: warning, name: name, reference: reference, shownState: .hasLogin, shownCLI: LoginStandIn.tool)
    }

    // MARK: What the sheet says

    @Test func theSheetNamesTheAccountAndSaysTheWarning() throws {
        let (rig, shown) = try Self.warned()
        defer { rig.cleanUp() }
        #expect(AccountLoginSheetView.title(shown) == AccountLoginText.title(rig.name("work")))
        #expect(AccountLoginSheetView.title(shown).contains(rig.name("work")))
        #expect(shown.text == AccountLoginText.warning(.claudeHasLogin))
        #expect(AccountLoginSheetView.titleIdentifier == "login.sheet.title")
        #expect(AccountLoginSheetView.textIdentifier == "login.sheet.text")
        // The title follows the name the warning was made with.
        #expect(AccountLoginSheetView.title(Self.sheet(name: "Client A")) == AccountLoginText.title("Client A"))
        #expect(AccountLoginSheetView.title(Self.sheet(name: "Client A")) != AccountLoginSheetView.title(Self.sheet(name: "Client B")))
    }

    @Test func thereAreTwoButtonsAndCancelIsTheOneReturnPresses() {
        typealias View = AccountLoginSheetView
        #expect(View.choices == [.openTerminal, .cancel])
        #expect(View.Choice.allCases.count == 2)
        #expect(View.title(.openTerminal) == "Open Terminal")
        #expect(View.title(.openTerminal) == AccountLoginText.openTerminal)
        #expect(View.title(.cancel) == "Cancel")
        #expect(View.title(.cancel) == AccountLoginText.cancel)
        #expect(View.identifier(.openTerminal) == "login.sheet.button.terminal")
        #expect(View.identifier(.cancel) == "login.sheet.button.cancel")
        #expect(View.defaultChoice == .cancel)
    }

    // MARK: What the buttons do

    @Test func openTerminalIsAPressOfItsOwnForTheAccountOfTheWarning() throws {
        let actions = CountingActions()
        let (rig, shown) = try Self.warned(actions)
        defer { rig.cleanUp() }
        let reference = try rig.reference("work")
        #expect(actions.log.isEmpty)
        AccountLoginSheetView.press(.openTerminal, in: shown, rig.m.login)
        // Terminal was opened once, for a login the person agreed to although the account has one.
        #expect(actions.log == ["login work"])
        #expect(actions.checked == [CheckedLogin(ref: reference, name: rig.name("work"), cli: LoginStandIn.tool, agreed: .hasLogin)])
        #expect(rig.m.login.sheet == nil)
        #expect(rig.m.login.window == nil)
        #expect(rig.m.alert == nil)
    }

    @Test func openTerminalCarriesTheNameTheWarningShows() throws {
        let actions = CountingActions()
        let (rig, shown) = try Self.warned(actions, name: "Another Name")
        defer { rig.cleanUp() }
        #expect(shown.name == "Another Name")
        AccountLoginSheetView.press(.openTerminal, in: shown, rig.m.login)
        #expect(actions.checked.map(\.name) == ["Another Name"])
        #expect(actions.checked.map(\.ref) == [shown.reference])
    }

    @Test func openTerminalForAWarningAboutAnotherFolderIsRefused() throws {
        let actions = CountingActions()
        let (rig, shown) = try Self.warned(actions, name: "Another Name")
        defer { rig.cleanUp() }
        // The warning is about a folder the account no longer names. The press hands that reference back, and
        // the refusal names the account as the sheet did.
        var old = shown
        old.reference = staleCopy(shown.reference)
        AccountLoginSheetView.press(.openTerminal, in: old, rig.m.login)
        #expect(actions.log.isEmpty)
        #expect(rig.m.alert == AccountLoginWiringTests.text(.accountChanged, "Another Name"))
        #expect(rig.m.login.sheet == nil)
    }

    @Test func cancelTakesTheWarningAwayAndStartsNothing() async throws {
        let actions = CountingActions()
        let (rig, shown) = try Self.warned(actions)
        defer { rig.cleanUp() }
        AccountLoginSheetView.press(.cancel, in: shown, rig.m.login)
        #expect(rig.m.login.sheet == nil)
        #expect(rig.m.login.state == .idle)
        #expect(rig.m.login.window == nil)
        #expect(rig.m.alert == nil)
        await breathe()
        #expect(actions.log.isEmpty)
    }

    // MARK: One warning and the next

    @Test func aWarningIsToldFromAnotherByAccountWarningAndName() {
        let one = Self.sheet()
        #expect(one.id == Self.sheet().id)
        #expect(one.id != Self.sheet(.cantTell).id)
        #expect(one.id != Self.sheet(name: "Home").id)
        #expect(one.id != Self.sheet(reference: CoordParts.ref(.claude, slug: "home")).id)
        #expect(one.id != Self.sheet(reference: staleCopy(CoordParts.ref(.claude))).id)
        // What the warning was decided from is not part of what is drawn.
        var later = one
        later.shownState = .cantTell
        #expect(one.id == later.id)
    }

    // MARK: When the main window shows it

    @Test func aBusyMainWindowShowsNoWarning() {
        let one = Self.sheet()
        #expect(AccountLoginSheetView.presented(one, mainWindowBusy: false) == one)
        #expect(AccountLoginSheetView.presented(one, mainWindowBusy: true) == nil)
        #expect(AccountLoginSheetView.presented(nil, mainWindowBusy: false) == nil)
        #expect(AccountLoginSheetView.presented(nil, mainWindowBusy: true) == nil)
    }

    @Test func theMainWindowShowsTheCoordinatorsWarning() throws {
        let rig = try WiringRig(.allSame)
        defer { rig.cleanUp() }
        #expect(!rig.m.mainWindowBusy)
        #expect(rig.m.shownLoginSheet == nil)
        rig.m.logIn("work", reference: try rig.reference("work"))
        let shown = try #require(rig.m.login.sheet)
        #expect(rig.m.shownLoginSheet == shown)
        // The warning is not one of the model's own sheets, so the main window does not count as busy with it.
        #expect(rig.m.sheet == nil)
        #expect(!rig.m.mainWindowBusy)
    }

    @Test func aWarningWaitsBehindTheModelsSheetAndLosesNothingOfIt() throws {
        for open in [Sheet.newAccount, .server(nil), .review, .removeAccount("work"), .plugins("work")] {
            let rig = try WiringRig(.allSame)
            defer { rig.cleanUp() }
            rig.m.sheet = open
            #expect(rig.m.mainWindowBusy)
            rig.m.logIn("work", reference: try rig.reference("work"))
            let waiting = try #require(rig.m.login.sheet)
            #expect(rig.m.shownLoginSheet == nil, "\(open)")
            #expect(rig.m.sheet == open, "\(open)")
            // Nobody has answered a warning that was never shown, so it stays.
            rig.m.loginSheetDismissed()
            #expect(rig.m.login.sheet == waiting, "\(open)")
            #expect(rig.m.sheet == open, "\(open)")
            // The model's sheet has gone: now the warning is shown.
            rig.m.sheet = nil
            #expect(rig.m.shownLoginSheet == waiting, "\(open)")
            #expect(rig.log.isEmpty)
        }
    }

    @Test func aWarningWaitsBehindAnAlertAndBehindAQuestion() throws {
        let rig = try WiringRig(.allSame)
        defer { rig.cleanUp() }
        rig.m.logIn("work", reference: try rig.reference("work"))
        let waiting = try #require(rig.m.login.sheet)
        #expect(rig.m.shownLoginSheet == waiting)

        rig.m.alert = "Something else."
        #expect(rig.m.mainWindowBusy)
        #expect(rig.m.shownLoginSheet == nil)
        rig.m.loginSheetDismissed()
        #expect(rig.m.login.sheet == waiting)
        #expect(rig.m.alert == "Something else.")
        rig.m.alert = nil
        #expect(rig.m.shownLoginSheet == waiting)

        rig.m.ask = Ask(confirmation: Confirmation(title: "A question", message: "About something else.")) {}
        #expect(rig.m.mainWindowBusy)
        #expect(rig.m.shownLoginSheet == nil)
        rig.m.loginSheetDismissed()
        #expect(rig.m.login.sheet == waiting)
        #expect(rig.m.ask != nil)
        rig.m.ask = nil
        #expect(!rig.m.mainWindowBusy)
        #expect(rig.m.shownLoginSheet == waiting)
    }

    @Test func aShownWarningThatGoesAwayByItselfCountsAsCancel() async throws {
        let actions = CountingActions()
        let (rig, _) = try Self.warned(actions)
        defer { rig.cleanUp() }
        #expect(rig.m.shownLoginSheet != nil)
        rig.m.loginSheetDismissed()
        #expect(rig.m.login.sheet == nil)
        #expect(rig.m.shownLoginSheet == nil)
        #expect(rig.m.login.state == .idle)
        await breathe()
        #expect(actions.log.isEmpty)
        #expect(rig.m.alert == nil)
        // With no warning there is nothing to cancel.
        rig.m.loginSheetDismissed()
        #expect(rig.m.login.sheet == nil)
    }
}
