import SwiftUI
import AppKit
import ProfileKit
import DeckPresenter

/// The login scenes about a single press and its answer: the warnings and their sheet, an account that changed
/// underneath a sheet or a row, an account whose folder cannot be told, and "Log In Now" in the New Account sheet.
extension UITest {
    // MARK: The warnings and their sheet

    static func loginWarnings() {
        loginWarningsClaude()
        loginWarningsCodex()
    }

    /// The three warnings a Claude Code account can get, every way of saying no to one, and "Open Terminal" with
    /// nothing changed underneath.
    private static func loginWarningsClaude() {
        guard let r = loginRig(.loginWarnings, .realClone) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m, login = r.login
        let slug = "default", other = "2-api", row = "account.sheet.login"
        guard let name = r.name(slug), let otherName = r.name(other) else {
            h.fail("the demo data has no accounts \(slug) and \(other)")
            return
        }
        h.go(.account(slug))
        h.check(h.node(row)?.texts.contains("Log In Again") == true, "the Login row's button reads \(h.node(row)?.texts ?? [])")
        h.check(h.node("account.\(slug).login") == nil, "an account with a login offers Log In at the top of its page")

        /// One press of "Log In Again" that must get this warning, and then one way of saying no to it.
        func warned(_ evidence: AccountLoginProbe.Evidence, _ warning: AccountLoginWarning, _ when: String, words: Bool = false,
                    no: () -> Void) {
            r.standIn.set { $0.evidence[slug] = evidence }
            let before = r.seen
            h.press(row)
            guard r.expectWarning(warning, name: name, when) else { return }
            h.check(r.seen == before, "\(when): something was started behind the warning: \(r.seen)")
            if words { h.checkWords(h.sheetRoot, "the warning sheet") }
            no()
            r.expectNoWarning("\(when), answered")
            r.checkNothingStarted(since: before, "\(when), answered")
            r.checkMainWindowClear("\(when), answered")
        }

        // The account has a login. Cancel, by its button.
        warned(LoginMade.loggedIn(.claude), .claudeHasLogin, "Log In Again with a login there", words: true) {
            h.press("login.sheet.button.cancel", inSheet: true)
        }
        // A later press works again, and "Open Terminal" with nothing changed opens Terminal, once.
        var before = r.seen
        h.press(row)
        if r.expectWarning(.claudeHasLogin, name: name, "Log In Again a second time") {
            h.press("login.sheet.button.terminal", inSheet: true)
            r.wait("Terminal after Open Terminal on the warning", timeout: 5) { r.terminals.count == 1 && login.sheet == nil && login.state == .idle }
            r.expectNoWarning("Open Terminal on the warning")
            h.check(r.terminals == [LoginRig.terminal(slug)], "Open Terminal on the warning handed over \(r.terminals)")
            h.check(r.seen.actions.count == before.actions.count + 1, "Open Terminal on the warning handed over \(r.seen.actions.dropFirst(before.actions.count))")
            h.check(r.seen.starts == before.starts && r.seen.turns == before.turns && r.seen.windows == before.windows
                        && login.window == nil && r.windows.host.window == nil,
                    "Open Terminal on the warning started a login inside Ornetic")
            r.checkMainWindowClear("Open Terminal on the warning")
        }

        // Ornetic cannot tell. Return presses the sheet's default button, which has to be Cancel.
        warned(LoginMade.unclear, .cantTell, "Log In Again when Ornetic cannot tell", words: true) {
            r.key("\r", code: 36)
        }
        // Special settings. Escape.
        warned(LoginMade.special, .specialSettings, "Log In Again with special settings", words: true) {
            r.key("\u{1b}", code: 53)
        }
        // The sheet goes away by none of its own buttons and by no key of its own: the sheet's window is handed
        // the system's cancel, which is how a sheet is closed from outside. The main window then says that its
        // sheet has gone, and that has to count as Cancel.
        warned(LoginMade.loggedIn(.claude), .claudeHasLogin, "Log In Again before the sheet is closed from outside") {
            let taken = h.window.attachedSheet?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil) ?? false
            h.check(taken, "the warning sheet did not take the system's cancel")
            h.settle()
        }

        // The same warning for a press from the Dock: it goes up on the main window, which is brought forward.
        r.standIn.set { $0.evidence[other] = LoginMade.loggedIn(.claude) }
        let dock = DeckDelegate.dockMenu(m)
        if let index = dock.items.firstIndex(where: { $0.title == "Log In to \(otherName)" }) {
            before = r.seen
            let forwards = r.forwards
            dock.performActionForItem(at: index)
            if r.expectWarning(.claudeHasLogin, name: otherName, "a Dock row for an account with a login") {
                h.check(r.forwards > forwards, "the main window was not brought forward for a warning from the Dock")
                h.check(r.seen == before, "something was started behind the Dock's warning: \(r.seen)")
                h.press("login.sheet.button.cancel", inSheet: true)
                r.expectNoWarning("Cancel on the Dock's warning")
                r.checkNothingStarted(since: before, "Cancel on the Dock's warning")
            }
        } else {
            h.fail("the Dock menu has no Log In row for \(otherName): \(dock.items.map(\.title))")
        }

        // The same press from the Dock while the New Account sheet is up. The main window can show one sheet, so
        // the warning waits behind that sheet with nobody having answered it, and goes up once the sheet has gone.
        h.press("account.add")
        let adding = r.wait("the New Account sheet before a press from the Dock", timeout: 5) {
            m.sheet == .newAccount && h.node("newAccount.create", inSheet: true) != nil
        }
        let behind = DeckDelegate.dockMenu(m)
        if adding, let index = behind.items.firstIndex(where: { $0.title == "Log In to \(otherName)" }) {
            let when = "a Dock row pressed while the New Account sheet is up"
            before = r.seen
            behind.performActionForItem(at: index)
            let decided = r.wait("\(when): the warning", timeout: 5) { login.sheet != nil }
            // The window is given time to do whatever it would do with a second sheet.
            h.settle(4)
            h.check(decided && login.sheet?.warning == .claudeHasLogin && login.sheet?.name == otherName,
                    "\(when): the warning is \(String(describing: login.sheet?.warning)) for \(login.sheet?.name ?? "nobody")")
            h.check(m.sheet == .newAccount && m.shownLoginSheet == nil,
                    "\(when): the main window shows \(String(describing: m.sheet)) and the warning \(String(describing: m.shownLoginSheet?.warning))")
            let up = h.sheetRoot?.all() ?? []
            h.check(up.contains { $0.id == "newAccount.create" } && !up.contains { $0.id == "login.sheet.text" },
                    "\(when): the sheet on the main window is not the New Account sheet")
            h.check(r.seen == before && login.state == .idle, "\(when): something was started behind the sheets: \(r.seen)")
            h.press("sheet.cancel", inSheet: true)
            r.wait("\(when): the New Account sheet to go", timeout: 5) { m.sheet == nil }
            if r.expectWarning(.claudeHasLogin, name: otherName, "the Dock's warning once the New Account sheet has gone") {
                h.check(r.seen == before, "something was started behind the warning that waited: \(r.seen)")
                h.press("login.sheet.button.cancel", inSheet: true)
                r.expectNoWarning("Cancel on the warning that waited behind the New Account sheet")
                r.checkNothingStarted(since: before, "Cancel on the warning that waited behind the New Account sheet")
            }
            r.checkMainWindowClear("the warning that waited behind the New Account sheet, answered")
        } else {
            h.closeSheet()
            h.fail("no New Account sheet with a Dock row for \(otherName) behind it: \(behind.items.map(\.title))")
        }
        r.finish()
    }

    /// The warning a Codex account with a login gets, in Codex's own words.
    private static func loginWarningsCodex() {
        guard let r = loginRig(.loginWarnings, .codex) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m, login = r.login
        guard let account = m.accounts.first(where: { $0.tool == .codex }) else {
            h.fail("the demo data has no Codex account")
            return
        }
        let slug = account.id, name = account.name, row = "account.sheet.login"
        r.standIn.set { $0.evidence[slug] = LoginMade.loggedIn(.codex) }
        h.go(.account(slug))
        h.check(AccountLoginText.warning(.codexHasLogin) != AccountLoginText.warning(.claudeHasLogin), "the two tools' warnings read the same")
        var before = r.seen
        h.press(row)
        if r.expectWarning(.codexHasLogin, name: name, "Log In Again for a Codex account") {
            h.check(r.seen == before, "something was started behind the Codex warning: \(r.seen)")
            h.checkWords(h.sheetRoot, "the Codex warning sheet")
            h.press("login.sheet.button.terminal", inSheet: true)
            r.wait("Terminal after Open Terminal on the Codex warning", timeout: 5) { r.terminals.count == 1 && login.sheet == nil && login.state == .idle }
            r.expectNoWarning("Open Terminal on the Codex warning")
            h.check(r.terminals == [LoginRig.terminal(slug)], "Open Terminal on the Codex warning handed over \(r.terminals)")
            h.check(r.seen.starts == before.starts && r.seen.windows == before.windows && login.window == nil,
                    "Open Terminal on the Codex warning started a login inside Ornetic")
        }
        before = r.seen
        h.press(row)
        if r.expectWarning(.codexHasLogin, name: name, "Log In Again for a Codex account, a second time") {
            h.press("login.sheet.button.cancel", inSheet: true)
            r.expectNoWarning("Cancel on the Codex warning")
            r.checkNothingStarted(since: before, "Cancel on the Codex warning")
        }
        r.finish()
    }

    // MARK: An account that changed underneath, and one that cannot be told

    static func loginChanged() {
        guard let r = loginRig(.loginChanged, .realClone) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m, login = r.login
        let slug = "default", other = "2-api", row = "account.sheet.login"
        guard let name = r.name(slug), let otherName = r.name(other) else {
            h.fail("the demo data has no accounts \(slug) and \(other)")
            return
        }
        let changed = AccountLoginText.failure(.accountChanged, tool: .claude, account: name)
        h.go(.account(slug))

        /// A warning is up, something changes underneath it, and "Open Terminal" is pressed: the sheet closes,
        /// the sentence about a changed account is an alert over the main window, and nothing starts.
        func underneath(_ when: String, change: () -> Void, back: () -> Void) {
            r.standIn.set { $0.evidence[slug] = LoginMade.loggedIn(.claude) }
            h.press(row)
            guard r.expectWarning(.claudeHasLogin, name: name, when) else { return }
            change()
            let before = r.seen
            // The button is the one drawn before the change. It is pressed without another look at the sheet.
            if let button = h.sheetRoot?.all().first(where: { $0.id == "login.sheet.button.terminal" }) {
                _ = button.press()
            } else {
                h.fail("\(when): the sheet has no Open Terminal button")
            }
            r.expectRefusal(changed, when)
            r.expectNoWarning(when)
            r.checkNothingStarted(since: before, when)
            r.checkMainWindowClear(when)
            back()
            h.settle()
        }

        underneath("Open Terminal after the login went away", change: {
            r.standIn.set { $0.evidence[slug] = LoginMade.nothing }
        }, back: {})
        let real = m.loginReference(slug)
        underneath("Open Terminal after the name came to mean another account", change: {
            h.check(r.reuse(slug), "the account \(slug) has no reference to change")
        }, back: {
            m.loadNow()
        })
        h.check(real != nil && m.loginReference(slug) == real, "a load did not put the account's reference back")
        underneath("Open Terminal after the tool was replaced", change: {
            r.standIn.set { $0.cli = LoginMade.otherTool }
        }, back: {
            r.standIn.set { $0.cli = LoginMade.tool }
        })

        // An account whose folder cannot be used, and one for which no folder is known at all.
        let unknown = AccountLoginText.failure(.folderUnknown, tool: .claude, account: otherName)
        let header = "account.\(other).login"
        r.standIn.set {
            $0.evidence[other] = LoginMade.nothing
            $0.target = .unusable(.pathFails)
        }
        h.go(.account(other))
        var before = r.seen
        h.press(header)
        r.expectRefusal(unknown, "Log In for a folder that cannot be used")
        r.checkNothingStarted(since: before, "Log In for a folder that cannot be used")
        r.checkMainWindowClear("Log In for a folder that cannot be used")
        r.standIn.set { $0.target = nil }

        // The model is given a load that found no folder for any account, which is all the page then has to draw.
        m.storeLoginReferences([:])
        h.settle()
        h.check(m.loginReference(other) == nil, "the account still has a reference")
        before = r.seen
        h.press(header)
        r.expectRefusal(unknown, "Log In with no folder known")
        r.checkNothingStarted(since: before, "Log In with no folder known")
        r.checkMainWindowClear("Log In with no folder known")
        m.loadNow()
        h.settle()

        // With the folder known again the same button starts a login.
        if r.startAttempt(header, slug: other, name: otherName, tool: .claude, "Log In with the folder known again") {
            r.cancelAndClose("Log In with the folder known again")
        }
        h.check(login.state == .idle, "the login is \(login.state) at the end")
        r.finish()
    }

    // MARK: Rows and buttons drawn before the account changed

    /// Every control that asks for a Log In keeps the account as it was when the control was drawn. Each one is
    /// taken as drawn, the account's name is then made to mean another account, and the old control is fired at
    /// once: the answer is the sentence about a changed account. Each is then fired fresh, and a login starts.
    static func loginOldRows() {
        guard let r = loginRig(.loginOldRows, .realClone) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m
        let slug = "2-api"
        guard let name = r.name(slug), let real = m.loginReference(slug) else {
            h.fail("the demo data has no account \(slug) with a folder")
            return
        }
        let changed = AccountLoginText.failure(.accountChanged, tool: .claude, account: name)
        r.standIn.set { $0.evidence[slug] = LoginMade.nothing }
        h.go(.account(slug))

        /// `take` gives the control as it is drawn now, as something that fires it, or nil when it is not there.
        func stale(_ what: String, forward: Bool = false, take: () -> (() -> Void)?) {
            h.settle()
            guard let old = take() else {
                h.fail("\(what): not there")
                return
            }
            guard r.reuse(slug) else {
                h.fail("\(what): the account has no reference to change")
                return
            }
            let before = r.seen, forwards = r.forwards
            old()
            r.expectRefusal(changed, "\(what), drawn before the account changed")
            r.checkNothingStarted(since: before, "\(what), drawn before the account changed")
            if forward { h.check(r.forwards > forwards, "\(what): the main window was not brought forward for the answer") }
            m.loadNow()
            h.settle()
            h.check(m.loginReference(slug) == real, "\(what): a load did not put the account's reference back")
            guard let fresh = take() else {
                h.fail("\(what): not there after the load")
                return
            }
            let mark = r.seen
            fresh()
            if r.checkStarted(since: mark, slug: slug, name: name, tool: .claude, "\(what), drawn afresh") {
                r.cancelAndClose("\(what), drawn afresh")
            }
            r.rest()
        }

        // The Dock menu.
        stale("the Dock row", forward: true) {
            let dock = DeckDelegate.dockMenu(m)
            guard let index = dock.items.firstIndex(where: { $0.title == "Log In to \(name)" }) else { return nil }
            h.check(dock.items.count == m.accounts.count, "the Dock menu has \(dock.items.count) rows for \(m.accounts.count) accounts")
            return { dock.performActionForItem(at: index) }
        }

        // The menu bar's menu. Its controller is made without a menu bar item and is asked to fill its menu the
        // way the system asks just before a menu opens. The controller keeps that menu to itself, so it is found
        // among the controller's stored values. A row is fired the way a click fires it.
        let controller = MenuBarController(model: m, windows: AppWindows())
        stale("the menu bar row", forward: true) {
            controller.menuNeedsUpdate(NSMenu())
            let menus = Mirror(reflecting: controller).children.compactMap { $0.value as? NSMenu }
            h.check(menus.count == 1, "the menu bar's controller keeps \(menus.count) menus, not one")
            let items = (menus.first?.items ?? []).compactMap { $0 as? KeyedMenuItem }
            guard let item = items.first(where: { $0.key == .row(slug) }) else { return nil }
            h.check(item.reference == m.loginReference(slug), "the menu bar row was not built with the account's reference")
            return { controller.fire(item) }
        }

        // The sidebar's menu for the account's row.
        stale("the sidebar's menu") {
            guard let menu = r.sidebarMenu(name), let index = menu.items.firstIndex(where: { $0.title == "Log In" }) else { return nil }
            return { menu.performActionForItem(at: index) }
        }

        // The two buttons of the account's page.
        for id in ["account.\(slug).login", "account.sheet.login"] {
            stale("the page's button \(id)") {
                guard let node = h.node(id) else { return nil }
                return { _ = node.press() }
            }
        }

        // The line at the top of a page that says what needs doing. No page has a Log In in that line today, so
        // one is made from the line the home page has, and the line's own view is put in a window of its own.
        if var line = m.status {
            line.text = "Log in to \(name)."
            line.button = "Log In"
            line.intent = .logIn(slug: slug)
            line.allGood = false
            let window = r.host(StatusRow(status: line).padding(20), size: NSSize(width: 560, height: 120))
            stale("the button of the line that says what needs doing") {
                guard let node = r.nodes(in: window).first(where: { $0.id == "status.action" }) else { return nil }
                return { _ = node.press() }
            }
            r.remove(window)
        } else {
            h.fail("the home page has no line that says what needs doing")
        }
        r.finish()
    }

    // MARK: Log In Now

    static func loginNow() {
        loginNowBothTools()
        loginNowOneTool()
    }

    /// The checkbox in the New Account sheet with both tools able to log in inside Ornetic.
    private static func loginNowBothTools() {
        guard let r = loginRig(.loginNow, .codex) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m, login = r.login
        let names = ["nowone", "nowtwo", "nowthree", "nowfour", "nowfive", "nowsix", "nowseven", "noweight"]
        // A new account has no login, whichever tool it is for.
        r.standIn.set {
            for name in names {
                $0.evidence[name] = LoginMade.nothing
                $0.evidence["codex-" + name] = LoginMade.nothing
            }
        }
        // Whether the New Account sheet was still open each time a login window was shown.
        let tally = LoginTally()
        r.windows.whenShown = { tally.notes.append(m.sheet != nil) }
        let box = "newAccount.logInNow"

        // Create with the checkbox as it comes: on. The login starts for the new account, after the sheet has gone.
        var known = Set(m.accounts.map(\.id))
        if r.newAccount(names[0], "New Account") {
            let node = h.node(box, inSheet: true)
            h.check(node != nil && node?.isOn == true, "Log In Now is not offered, or is not on to begin with")
            h.check(node?.texts.contains(AccountLoginText.logInNow) == true, "the checkbox reads \(node?.texts ?? [])")
            h.checkWords(h.sheetRoot, "the New Account sheet")
            let before = r.seen
            if let made = r.create(after: known, "Create with Log In Now on") {
                h.check(made.name == names[0] && made.tool == .claude, "the new account is \(made.name), for \(made.tool)")
                if r.checkStarted(since: before, slug: made.id, name: made.name, tool: .claude, quiet: false, "Log In Now") {
                    h.check(tally.notes == [false], "the login window came while the New Account sheet was still open: \(tally.notes)")
                    r.cancelAndClose("Log In Now")
                }
            }
        }

        // The checkbox turned off: the account is made and no login starts.
        r.rest()
        known = Set(m.accounts.map(\.id))
        if r.newAccount(names[1], "New Account with the checkbox to be turned off") {
            h.press(box, inSheet: true)
            h.check(h.node(box, inSheet: true)?.isOn == false, "the checkbox did not turn off")
            let before = r.seen
            if r.create(after: known, "Create with Log In Now off") != nil {
                r.checkNoLogin(since: before, "Create with Log In Now off")
                r.checkMainWindowClear("Create with Log In Now off")
            }
        }

        // Cancel: no account and no login.
        known = Set(m.accounts.map(\.id))
        if r.newAccount(names[2], "New Account to be cancelled") {
            h.check(h.node(box, inSheet: true)?.isOn == true, "the checkbox is not on again in a new sheet")
            let before = r.seen
            h.closeSheet()
            h.settle()
            h.check(Set(m.accounts.map(\.id)) == known, "Cancel made an account")
            r.checkNoLogin(since: before, "Cancel in New Account")
            r.checkMainWindowClear("Cancel in New Account")
        }

        // Create, then Cancel before the account has been made, then the sheet asked for again. The three presses
        // follow one another with nothing in between, so the account is made only after them. It is still made,
        // but the sheet Create was pressed in has gone, so nothing is logged in to: not when the account is
        // there, and not when the sheet that is up by then has gone either.
        known = Set(m.accounts.map(\.id))
        if r.newAccount(names[7], "New Account to be cancelled while the account is made") {
            let when = "Cancel while the account is made"
            let create = h.node("newAccount.create", inSheet: true), cancel = h.node("sheet.cancel", inSheet: true)
            let add = h.node("account.add")
            let before = r.seen, mark = m.mainSheetMark
            if let create, let cancel, let add {
                _ = create.press()
                _ = cancel.press()
                _ = add.press()
                // Looked at before anything else can run: the sheet went and was asked for again, and the account
                // is not there yet.
                h.check(m.mainSheetMark == mark &+ 2 && m.sheet == .newAccount,
                        "\(when): the sheet changed \(m.mainSheetMark &- mark) times and is \(String(describing: m.sheet))")
                h.check(Set(m.accounts.map(\.id)) == known, "\(when): the account was made before Cancel was pressed")
                r.wait("\(when): the account", timeout: 15) { m.accounts.contains { !known.contains($0.id) } && !m.busy }
                h.check(m.accounts.filter { !known.contains($0.id) }.map(\.name) == [names[7]],
                        "\(when): the accounts made are \(m.accounts.filter { !known.contains($0.id) }.map(\.name))")
                r.checkNoLogin(since: before, when)
                h.closeSheet()
                r.checkNoLogin(since: before, "\(when), once no sheet is left")
                r.checkMainWindowClear(when)
            } else {
                h.fail("\(when): Create, Cancel or Add Account is not there to press")
            }
        }

        // The tool cannot log in inside Ornetic when the sheet opens: no checkbox, and Create starts nothing.
        r.standIn.set { $0.cli = LoginMade.otherTool }
        known = Set(m.accounts.map(\.id))
        if r.newAccount(names[3], "New Account with a tool version that is not known") {
            r.wait("the sheet to learn what works", timeout: 5) { !login.available(.claude) }
            h.check(h.node(box, inSheet: true) == nil, "Log In Now is offered for a tool that cannot log in inside Ornetic")
            let before = r.seen
            if r.create(after: known, "Create with no checkbox") != nil {
                r.checkNoLogin(since: before, "Create with no checkbox")
                r.checkMainWindowClear("Create with no checkbox")
            }
        }
        r.standIn.set { $0.cli = LoginMade.tool }

        // A Codex account: the same checkbox, and the login that starts is Codex's.
        known = Set(m.accounts.map(\.id))
        tally.notes = []
        if r.newAccount(names[4], codex: true, "New Account for Codex") {
            r.wait("the sheet to learn what works again", timeout: 5) { login.available(.codex) }
            h.check(h.node(box, inSheet: true)?.isOn == true, "Log In Now is not offered for Codex, or is not on")
            let before = r.seen
            if let made = r.create(after: known, "Create for Codex with Log In Now on") {
                h.check(made.tool == .codex, "the new account is for \(made.tool), not Codex")
                if r.checkStarted(since: before, slug: made.id, name: made.name, tool: .codex, quiet: false, "Log In Now for Codex") {
                    h.check(tally.notes == [false], "the Codex login window came while the New Account sheet was still open: \(tally.notes)")
                    r.cancelAndClose("Log In Now for Codex")
                }
            }
        }

        // The tool stops being able to log in inside Ornetic while the sheet is open: the checkbox is still
        // there and on, the account is made, and the answer is one sentence over the main window.
        r.rest()
        known = Set(m.accounts.map(\.id))
        if r.newAccount(names[5], "New Account before the tool is replaced") {
            r.wait("the checkbox", timeout: 5) { h.node(box, inSheet: true) != nil }
            h.check(h.node(box, inSheet: true)?.isOn == true, "Log In Now is not offered, or is not on")
            r.standIn.set { $0.cli = LoginMade.otherTool }
            let before = r.seen
            if let made = r.create(after: known, alert: true, "Create after the tool was replaced") {
                r.expectRefusal(AccountLoginText.failure(.logInNowSkipped, tool: .claude, account: made.name), "Log In Now after the tool was replaced")
                h.check(login.sheet == nil, "Log In Now after the tool was replaced put up a warning")
                r.checkNoLogin(since: before, "Log In Now after the tool was replaced")
                r.checkMainWindowClear("Log In Now after the tool was replaced")
            }
        }
        r.standIn.set { $0.cli = LoginMade.tool }
        login.refreshAvailability()
        r.wait("what works to be found again", timeout: 5) { login.available(.claude) }

        // The new account turns out to have a login already: the same one sentence, and no warning sheet.
        r.standIn.set { $0.evidence[names[6]] = LoginMade.loggedIn(.claude) }
        known = Set(m.accounts.map(\.id))
        if r.newAccount(names[6], "New Account that will have a login") {
            h.check(h.node(box, inSheet: true)?.isOn == true, "Log In Now is not offered, or is not on")
            let before = r.seen
            if let made = r.create(after: known, alert: true, "Create for an account that has a login") {
                r.expectRefusal(AccountLoginText.failure(.logInNowSkipped, tool: .claude, account: made.name), "Log In Now for an account that has a login")
                h.check(login.sheet == nil, "Log In Now for an account that has a login put up a warning")
                r.checkNoLogin(since: before, "Log In Now for an account that has a login")
                r.checkMainWindowClear("Log In Now for an account that has a login")
            }
        }
        r.finish()
    }

    /// The checkbox follows the tool chosen in the sheet: here only Claude Code can log in inside Ornetic.
    private static func loginNowOneTool() {
        var only = LoginMade.capabilities
        only.clis.removeAll { $0.tool == .codex }
        guard let r = loginRig(.loginNow, .codex, capabilities: only) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m, login = r.login
        let name = "nowonly", box = "newAccount.logInNow"
        r.standIn.set {
            $0.evidence[name] = LoginMade.nothing
            $0.evidence["codex-" + name] = LoginMade.nothing
        }
        let known = Set(m.accounts.map(\.id))
        h.press("account.add")
        let up = r.wait("the New Account sheet", timeout: 5) {
            m.sheet == .newAccount && h.node("newAccount.create", inSheet: true) != nil && login.available(.claude)
        }
        guard up else { return }
        h.check(!login.available(.codex), "Codex counts as able to log in inside Ornetic")
        h.check(h.node(box, inSheet: true)?.isOn == true, "Log In Now is not offered for Claude Code, or is not on")
        h.check(r.pickCodex(), "Codex could not be picked")
        h.check(h.node(box, inSheet: true) == nil, "Log In Now is still offered after Codex was picked")
        h.check(r.typeInSheet(name), "the name could not be typed")
        let before = r.seen
        if let made = r.create(after: known, "Create for Codex with no checkbox") {
            h.check(made.tool == .codex, "the new account is for \(made.tool), not Codex")
            r.checkNoLogin(since: before, "Create for Codex with no checkbox")
            r.checkMainWindowClear("Create for Codex with no checkbox")
        }
        r.finish()
    }
}
