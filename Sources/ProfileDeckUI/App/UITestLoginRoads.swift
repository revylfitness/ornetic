import SwiftUI
import AppKit
import ProfileKit
import DeckPresenter

/// The login scenes that follow a login from its start to its end: both tools' roads, the Settings switch, a
/// plugin notice that has to wait, quitting, closing the windows, and Remove Account.
extension UITest {
    /// What the stand-in tool says it is when it is started.
    static let loginRunning = AccountLoginRelayServer.Tool(pid: 4242, group: 4242, started: 7)

    /// What a scene writes down from inside a closure: how often something ran, and what was true when it did.
    @MainActor final class LoginTally {
        var count = 0
        var notes: [Bool] = []
        var stops: [Int] = []
    }

    /// The app's own answer to "does closing the last window quit?", for one setting of the menu bar item. The
    /// rule reads the setting from the one shared place, so it is put there for the length of the question and
    /// put back at once. Nothing else is asked of the app's delegate.
    static func lastWindowQuits(menuBarOn: Bool) -> Bool {
        let shared = AppWindows.shared
        let was = shared.menuBarOn
        shared.menuBarOn = menuBarOn
        defer { shared.menuBarOn = was }
        return DeckDelegate().applicationShouldTerminateAfterLastWindowClosed(NSApp)
    }
}

extension UITest.LoginRig {
    typealias LoginMade = UITest.LoginMade

    /// The name an account is shown under.
    func name(_ slug: String) -> String? { m.accounts.first { $0.id == slug }?.name }

    /// Everything the login window draws, for the check of its words.
    var windowRoot: AXNode? { windows.host.window?.contentView.map { AXNode(o: $0.superview ?? $0) } }

    /// Whether the sheet on the main window says exactly this somewhere.
    func sheetSays(_ text: String) -> Bool { h.sheetRoot?.all().contains { $0.texts.contains(text) } == true }

    /// A login started for this account since `before`: its window is up, the tool was started exactly once with
    /// the reference the account has now, nothing was stopped, and nothing is up over the main window. A step
    /// that hands other things to the system on its way is not `quiet`, and then only Terminal logins are counted.
    func checkStarted(since before: Seen, slug: String, name: String, tool kind: Identity.Tool, quiet: Bool = true,
                      _ when: String) -> Bool {
        guard expectAttempt(name: name, tool: kind, when) else { return false }
        let now = seen
        h.check(now.turns == before.turns + 1 && now.starts == before.starts + 1 && now.stops == before.stops,
                "\(when): the tool was started \(now.starts - before.starts) times and stopped \(now.stops - before.stops) times")
        h.check(now.windows == before.windows + 1, "\(when): \(now.windows - before.windows) login windows were shown")
        let reference = m.loginReference(slug)
        h.check(reference != nil && tool.launches.last?.ref == reference && login.window?.reference == reference,
                "\(when): the login is not for the account \(slug) as it is now")
        let terminalsBefore = before.actions.filter { $0.hasPrefix("login ") }
        h.check(quiet ? now.actions == before.actions : terminals == terminalsBefore,
                "\(when): something was handed to the system: \(now.actions.dropFirst(before.actions.count))")
        checkMainWindowClear(when)
        return true
    }

    /// Presses a control and expects a login to start for this account.
    func startAttempt(_ id: String, slug: String, name: String, tool kind: Identity.Tool, _ when: String) -> Bool {
        let before = seen
        h.press(id)
        return checkStarted(since: before, slug: slug, name: name, tool: kind, when)
    }

    /// The login window after the browser window was asked for: the two lines, the code between its own two
    /// lines when the tool gave one, the hint, and the two buttons of a running login.
    func checkRunning(name: String, tool kind: Identity.Tool, code: String?, _ when: String) {
        let nodes = windowNodes()
        func node(_ id: String) -> AXNode? { nodes.first { $0.id == id } }
        var rows = ["login.window.line.0", "login.window.line.1"]
        if code != nil { rows += ["login.window.code.before", "login.window.code", "login.window.code.after"] }
        rows.append("login.window.hint")
        h.check(windowRows(nodes) == rows, "\(when): the login window shows \(windowRows(nodes))")
        h.check(shows(node("login.window.line.0"), AccountLoginText.whichAccount(name))
                    && shows(node("login.window.line.1"), AccountLoginText.checkBrowser),
                "\(when): the two lines read \(node("login.window.line.0")?.texts ?? []) and \(node("login.window.line.1")?.texts ?? [])")
        if let code {
            h.check(shows(node("login.window.code.before"), AccountLoginText.enterCode),
                    "\(when): the line above the code reads \(node("login.window.code.before")?.texts ?? [])")
            h.check(shows(node("login.window.code"), code), "\(when): the code reads \(node("login.window.code")?.texts ?? [])")
            h.check(shows(node("login.window.code.after"), AccountLoginText.onlyIfYouStarted),
                    "\(when): the line below the code reads \(node("login.window.code.after")?.texts ?? [])")
        }
        h.check(shows(node("login.window.hint"), AccountLoginText.hint(kind) ?? ""),
                "\(when): the hint reads \(node("login.window.hint")?.texts ?? [])")
        let buttons = windowButtons(nodes)
        h.check(buttons.map(\.id) == [WindowButton.cancel.id, WindowButton.terminal.id]
                    && words(buttons) == [WindowButton.cancel.title, WindowButton.terminal.title],
                "\(when): the login window's buttons are \(buttons.map(\.id)), reading \(words(buttons))")
    }

    /// The tool gives its login link, through the relay.
    func giveLink() -> Bool {
        guard let link = LoginMade.link else { return false }
        return relay.hand(.link(link))
    }

    /// Cancel in the login window: the tool is stopped exactly once, the end screen says the login was cancelled
    /// and offers all three buttons for an account that still has no login, and Close takes the window away.
    func cancelAndClose(_ when: String) {
        let before = seen
        pressInWindow(.cancel)
        guard expectEnd(AccountLoginText.cancelled, state: .noLogin, buttons: [.close, .terminal, .tryAgain], "\(when), Cancel") else { return }
        h.check(seen.stops == before.stops + 1, "\(when): Cancel stopped the tool \(seen.stops - before.stops) times")
        closeEnd("\(when), Close")
    }

    /// The person closes the login window, by its close button.
    func closeLoginWindowAsPerson() {
        guard let window = windows.host.window else { return }
        window.performClose(nil)
        if windows.host.window != nil { window.close() }
        h.settle(2)
    }

    /// No login was started and no Terminal login was handed over since `before`, whatever else a step handed to
    /// the system, and the login is at rest with no window of its own.
    func checkNoLogin(since before: Seen, _ when: String) {
        h.settle(4)
        var now = seen, was = before
        now.actions = now.actions.filter { $0.hasPrefix("login ") }
        was.actions = was.actions.filter { $0.hasPrefix("login ") }
        h.check(now == was, "\(when): a login was started or handed to Terminal: \(now), where it was \(was)")
        h.check(login.state == .idle, "\(when): the login is \(login.state), not at rest")
        h.check(login.window == nil && windows.host.window == nil, "\(when): a login window is up")
    }

    // MARK: Settings

    func settingsSwitch(in window: NSWindow) -> AXNode? { nodes(in: window).first { $0.id == "settings.inAppLogin" } }

    /// The switch in a Settings window and the lines under it: which way the switch is, what it is called, and
    /// exactly these lines with these sentences, in this order.
    func checkSettings(in window: NSWindow, on: Bool, lines: [(id: String, text: String)], _ when: String) {
        let all = nodes(in: window)
        let toggle = all.first { $0.id == "settings.inAppLogin" }
        h.check(toggle != nil && toggle?.isOn == on, "\(when): the switch is \(String(describing: toggle?.isOn)), not \(on)")
        // A switch in a form gives its name to the form's row and keeps none itself, so the name is looked for
        // in the whole window: it has to be there exactly once.
        let named = all.filter { $0.texts.contains(AccountLoginText.settingsSwitch) }.count
        h.check(named == 1, "\(when): \(named) things in Settings read \(AccountLoginText.settingsSwitch)")
        let drawn = all.filter { $0.id.hasPrefix("settings.inAppLogin.") }
        h.check(drawn.map(\.id) == lines.map(\.id), "\(when): the lines under the switch are \(drawn.map(\.id)), not \(lines.map(\.id))")
        for line in lines {
            let node = drawn.first { $0.id == line.id }
            h.check(shows(node, line.text), "\(when): the line \(line.id) reads \(node?.texts ?? []), not \(line.text)")
        }
    }

    /// Flips the switch in a Settings window by its own control, and sees that the new value was saved: on the
    /// screen, in the model, and in the file the next start reads.
    func flipSettingsSwitch(in window: NSWindow, to on: Bool, _ when: String) {
        guard let node = settingsSwitch(in: window) else {
            h.fail("\(when): Settings has no switch")
            return
        }
        // The switch answers a press with "not done" and flips all the same, so the press is judged by what the
        // switch then shows. Only when it did not move is the control behind it clicked.
        _ = node.press()
        h.settle(2)
        if settingsSwitch(in: window)?.isOn != on {
            switchControl(at: node.frame, in: window)?.performClick(nil)
            h.settle(2)
        }
        wait("\(when): the setting to reach the model", timeout: 5) { m.input?.settings.inAppLogin == on }
        h.idle()
        h.settle(2)
        h.check(settingsSwitch(in: window)?.isOn == on, "\(when): the switch does not show \(on)")
        h.check(m.input?.settings.inAppLogin == on, "\(when): the model's setting is \(String(describing: m.input?.settings.inAppLogin))")
        h.check(AppSettings.load(m.env).inAppLogin == on, "\(when): the setting was not saved")
    }

    // MARK: New Account

    /// Picks Codex in the New Account sheet. The segment answers a press with "not done" whether or not it took
    /// it, so the control behind it is set as well, which changes nothing when the press was taken.
    func pickCodex() -> Bool {
        guard let picker = h.node("newAccount.tool", inSheet: true) else { return false }
        let segment = picker.all().first { $0.id != "newAccount.tool" && $0.texts.contains("Codex") }
        if segment?.press() != true {
            func find(_ view: NSView) -> NSSegmentedControl? { (view as? NSSegmentedControl) ?? view.subviews.lazy.compactMap(find).first }
            guard let control = h.window.attachedSheet?.contentView.flatMap(find) else { return false }
            control.selectedSegment = 1
            control.sendAction(control.action, to: control.target)
        }
        h.settle(2)
        return true
    }

    /// Opens the New Account sheet with the sidebar's button, picks Codex when asked to, and types a name. False
    /// when the sheet did not come or would not take the name.
    func newAccount(_ name: String, codex: Bool = false, _ when: String) -> Bool {
        h.press("account.add")
        let up = wait("\(when): the New Account sheet", timeout: 5) {
            m.sheet == .newAccount && h.node("newAccount.create", inSheet: true) != nil
        }
        guard up else { return false }
        if codex, !pickCodex() {
            h.fail("\(when): Codex could not be picked")
            return false
        }
        guard typeInSheet(name) else {
            h.fail("\(when): the name could not be typed")
            return false
        }
        return true
    }

    /// Presses Create and waits until an account is there that was not `known` and the sheet has gone. Gives the
    /// new account. When an alert is to follow the sheet, the wait does not ask for a main window with nothing
    /// over it, because the alert is itself over it.
    func create(after known: Set<String>, alert: Bool = false, _ when: String) -> AccountRow? {
        h.press("newAccount.create", inSheet: true)
        wait("\(when): the new account", timeout: 15, alertExpected: alert) {
            m.accounts.contains { !known.contains($0.id) } && !m.busy && m.sheet == nil
                && (alert || h.window.attachedSheet == nil)
        }
        let made = m.accounts.filter { !known.contains($0.id) }
        guard made.count == 1, let row = made.first else {
            h.fail("\(when): Create made \(made.map(\.id)), not one account")
            return nil
        }
        return row
    }
}

extension UITest {
    // MARK: Claude Code's road

    static func loginLink() {
        guard let r = loginRig(.loginLink, .realClone) else { return }
        defer { r.cleanup() }
        let h = r.h, login = r.login, tool = r.tool
        let slug = "2-api"
        guard let name = r.name(slug) else {
            h.fail("the demo data has no account \(slug)")
            return
        }
        let header = "account.\(slug).login", row = "account.sheet.login"
        r.standIn.set { $0.evidence[slug] = LoginMade.nothing }
        h.go(.account(slug))

        // A login that goes well: the browser window gets exactly the link the tool gave, and the end screen
        // says so once the tool has ended and the account has a login.
        if r.startAttempt(header, slug: slug, name: name, tool: .claude, "Log In at the top of the page") {
            h.check(tool.launches.last?.relay != nil, "Claude Code was started without the link relay")
            h.check(r.relay.calls == [.open, .tool(loginRunning)], "the relay was told \(r.relay.calls) before any link")
            h.check(r.browser.opened.isEmpty, "a browser window was opened before the tool gave a link")
            h.checkWords(r.windowRoot, "the login window")
            h.check(r.giveLink(), "the relay would not take the link")
            r.wait("the browser window", timeout: 5) { login.state == .browserOpen }
            h.check(r.browser.opened.map(\.absoluteString) == [LoginMade.linkText],
                    "the browser window was given \(r.browser.opened), not the link the tool gave")
            h.check(r.relay.calls == [.open, .tool(loginRunning), .confirm], "the relay was told \(r.relay.calls) for the link")
            r.checkRunning(name: name, tool: .claude, code: nil, "with the browser window open")
            h.check(tool.counts.stops == 0 && r.browser.closedByProgram == 0, "something was stopped or closed while the login ran")
            r.standIn.set { $0.evidence[slug] = LoginMade.loggedIn(.claude) }
            tool.ends(.exited(0))
            if r.expectEnd(AccountLoginText.finished(.claude), state: .hasLogin, buttons: [.close, .terminal], "a login that went well") {
                h.check(tool.counts == LoginFakeTool.Counts(turns: 1, starts: 1, stops: 0, records: 1, releases: 1),
                        "a login that went well left \(tool.counts)")
                h.check(r.browser.closedByProgram == 1, "the browser window was closed \(r.browser.closedByProgram) times at the end")
                h.check(r.relay.calls == [.open, .tool(loginRunning), .confirm, .close, .removeFolder],
                        "the relay was told \(r.relay.calls) over the whole login")
                h.check(r.terminals.isEmpty, "a login inside Ornetic was also handed to Terminal: \(r.terminals)")
                h.checkWords(r.windowRoot, "the end screen")
                r.checkMainWindowClear("a login that went well")
                r.closeEnd("a login that went well")
            }
        }

        // Cancel, then Try Again, then a tool that stops early, then Open Terminal on that end screen.
        r.rest()
        r.standIn.set { $0.evidence[slug] = LoginMade.nothing }
        h.check(h.node(row)?.texts.contains("Log In") == true, "the Login row's button reads \(h.node(row)?.texts ?? [])")
        let beforeCancel = r.seen
        if r.startAttempt(row, slug: slug, name: name, tool: .claude, "Log In in the Login row") {
            let running = r.seen, closed = r.browser.closedByProgram
            r.pressInWindow(.cancel)
            if r.expectEnd(AccountLoginText.cancelled, state: .noLogin, buttons: [.close, .terminal, .tryAgain], "Cancel during a login") {
                let now = r.seen
                h.check(now.stops == running.stops + 1, "Cancel stopped the tool \(now.stops - running.stops) times")
                h.check(now.records == running.records + 1 && now.starts == running.starts && now.actions == running.actions,
                        "Cancel left \(now), where the running login had \(running)")
                h.check(now.browser == running.browser && r.browser.closedByProgram == closed, "Cancel before any link touched a browser window")
                h.check(Array(r.relay.calls.dropFirst(beforeCancel.relay)) == [.open, .tool(loginRunning), .close, .removeFolder],
                        "the relay was told \(r.relay.calls.dropFirst(beforeCancel.relay)) for a cancelled login")
                r.pressInWindow(.tryAgain)
                if r.checkStarted(since: now, slug: slug, name: name, tool: .claude, "Try Again") {
                    let again = r.seen
                    tool.ends(.exited(1))
                    let early = AccountLoginText.failure(.stoppedEarly, tool: .claude, account: name)
                    if r.expectEnd(early, state: .noLogin, buttons: [.close, .terminal, .tryAgain], "a tool that stops early") {
                        h.check(r.seen.stops == again.stops, "a tool that had ended by itself was stopped as well")
                        let end = r.seen
                        r.pressInWindow(.terminal)
                        r.wait("Terminal after Open Terminal on the end screen", timeout: 5) {
                            login.state == .idle && r.windows.host.window == nil && !r.terminals.isEmpty
                        }
                        h.check(r.terminals == [LoginRig.terminal(slug)], "Open Terminal on the end screen handed over \(r.terminals)")
                        h.check(r.seen.starts == end.starts && r.seen.windows == end.windows && login.window == nil,
                                "Open Terminal on the end screen started a login inside Ornetic")
                        r.checkMainWindowClear("Open Terminal on the end screen")
                    }
                }
            }
        }

        // The person closes the browser window, the tool still ends well, and Open Terminal on the end screen of
        // an account that now has a login gets the warning instead of Terminal. The end screen stays up behind
        // the warning, and Cancel on the warning leaves it there.
        r.rest()
        r.standIn.set { $0.evidence[slug] = LoginMade.nothing }
        if r.startAttempt(header, slug: slug, name: name, tool: .claude, "Log In once more") {
            let closed = r.browser.closedByProgram, stops = tool.counts.stops
            h.check(r.giveLink(), "the relay would not take the second link")
            r.wait("the browser window again", timeout: 5) { login.state == .browserOpen }
            r.browser.closedByPerson()
            h.settle(2)
            h.check(login.state == .waitingForCLI, "after the person closed the browser window the login is \(login.state)")
            r.checkRunning(name: name, tool: .claude, code: nil, "after the browser window was closed")
            h.check(tool.counts.stops == stops && r.browser.closedByProgram == closed, "closing the browser window stopped something")
            r.standIn.set { $0.evidence[slug] = LoginMade.loggedIn(.claude) }
            tool.ends(.exited(0))
            if r.expectEnd(AccountLoginText.finished(.claude), state: .hasLogin, buttons: [.close, .terminal], "a login finished after the browser window was closed") {
                h.check(r.browser.closedByProgram == closed, "a browser window the person had closed was closed again")
                let mark = r.seen
                r.pressInWindow(.terminal)
                if r.expectWarning(.claudeHasLogin, name: name, overEndScreen: true,
                                   "Open Terminal on the end screen of a finished login") {
                    h.check(r.seen == mark, "something was started behind that warning: \(r.seen)")
                    h.press("login.sheet.button.cancel", inSheet: true)
                    r.expectNoWarning("Cancel on that warning")
                    h.settle(2)
                    h.check(r.seen == mark, "Cancel on that warning: something was started or handed over: \(r.seen), where it was \(mark)")
                    if r.expectEnd(AccountLoginText.finished(.claude), state: .hasLogin, buttons: [.close, .terminal],
                                   "Cancel on that warning") {
                        r.closeEnd("Cancel on that warning")
                    }
                }
            }
        }
        r.finish()
    }

    // MARK: Codex's road

    static func loginCode() {
        guard let r = loginRig(.loginCode, .codex) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m, login = r.login, tool = r.tool
        guard let account = m.accounts.first(where: { $0.tool == .codex }) else {
            h.fail("the demo data has no Codex account")
            return
        }
        let slug = account.id, name = account.name, row = "account.sheet.login"
        r.standIn.set { $0.evidence[slug] = LoginMade.nothing }
        h.go(.account(slug))

        // The code road from start to finish: no relay, the code and its two lines in the window, the browser
        // window on the one fixed page, and a good end after the person closed that window.
        if r.startAttempt(row, slug: slug, name: name, tool: .codex, "Log In for a Codex account") {
            h.check(r.relay.calls.isEmpty && tool.launches.last?.relay == nil, "Codex was started with the link relay")
            h.check(r.browser.opened.isEmpty, "a browser window was opened before Codex gave its code")
            tool.says(LoginMade.codePrompt)
            r.wait("the code", timeout: 5) { login.state == .browserOpen }
            h.check(r.browser.opened.map(\.absoluteString) == [AccountLoginPrompt.address],
                    "the browser window was given \(r.browser.opened), not the page Codex names")
            r.checkRunning(name: name, tool: .codex, code: LoginMade.code, "with the code shown")
            h.checkWords(r.windowRoot, "the login window with a code")
            r.browser.closedByPerson()
            h.settle(2)
            h.check(login.state == .waitingForCLI, "after the person closed the browser window the login is \(login.state)")
            r.standIn.set { $0.evidence[slug] = LoginMade.loggedIn(.codex) }
            tool.ends(.exited(0))
            if r.expectEnd(AccountLoginText.finished(.codex), state: .hasLogin, buttons: [.close, .terminal], "a Codex login that went well") {
                h.check(tool.counts == LoginFakeTool.Counts(turns: 1, starts: 1, stops: 0, records: 1, releases: 1),
                        "a Codex login that went well left \(tool.counts)")
                h.check(r.relay.calls.isEmpty && r.browser.closedByProgram == 0 && r.terminals.isEmpty,
                        "a Codex login that went well touched the relay, the browser window or Terminal")
                r.closeEnd("a Codex login that went well")
            }
        }

        // Open Terminal while the login runs: the login is stopped, Terminal follows, and no end screen is left.
        r.rest()
        r.standIn.set { $0.evidence[slug] = LoginMade.nothing }
        if r.startAttempt(row, slug: slug, name: name, tool: .codex, "Log In before Open Terminal") {
            tool.says(LoginMade.codePrompt)
            r.wait("the code again", timeout: 5) { login.state == .browserOpen }
            let mark = r.seen, closed = r.browser.closedByProgram
            r.pressInWindow(.terminal)
            r.wait("Terminal after Open Terminal during a login", timeout: 5) {
                login.state == .idle && r.windows.host.window == nil && !r.terminals.isEmpty
            }
            let now = r.seen
            h.check(now.stops == mark.stops + 1, "Open Terminal during a login stopped the tool \(now.stops - mark.stops) times")
            h.check(r.browser.closedByProgram == closed + 1, "Open Terminal during a login left the browser window open")
            h.check(login.window == nil && r.windowNodes().isEmpty, "an end screen was left after Open Terminal during a login")
            h.check(r.terminals == [LoginRig.terminal(slug)], "Open Terminal during a login handed over \(r.terminals)")
            h.check(now.starts == mark.starts && now.windows == mark.windows, "Open Terminal during a login started another login")
            r.checkMainWindowClear("Open Terminal during a login")
        }

        // No browser window can be had: the login fails with that sentence and the tool is stopped.
        r.rest()
        r.standIn.set { $0.evidence[slug] = LoginMade.nothing }
        if r.startAttempt(row, slug: slug, name: name, tool: .codex, "Log In with no browser window to be had") {
            r.browser.opens = false
            let mark = r.seen
            tool.says(LoginMade.codePrompt)
            let none = AccountLoginText.failure(.noBrowserWindow, tool: .codex, account: name)
            if r.expectEnd(none, state: .noLogin, buttons: [.close, .terminal, .tryAgain], "no browser window") {
                h.check(r.seen.stops == mark.stops + 1 && r.seen.browser == mark.browser, "no browser window: the tool was left running")
                r.closeEnd("no browser window")
            }
            r.browser.opens = true
        }

        // The person closes the browser window and the tool then gives up.
        r.rest()
        if r.startAttempt(row, slug: slug, name: name, tool: .codex, "Log In before the browser window is closed early") {
            tool.says(LoginMade.codePrompt)
            r.wait("the code a third time", timeout: 5) { login.state == .browserOpen }
            r.browser.closedByPerson()
            h.settle(2)
            let mark = r.seen
            tool.ends(.exited(1))
            let early = AccountLoginText.failure(.browserClosed, tool: .codex, account: name)
            if r.expectEnd(early, state: .noLogin, buttons: [.close, .terminal, .tryAgain], "the browser window closed early") {
                h.check(r.seen.stops == mark.stops, "a tool that had ended by itself was stopped as well")
                r.closeEnd("the browser window closed early")
            }
        }
        r.finish()
    }

    // MARK: The Settings switch

    static func loginSwitchOff() {
        loginSwitchOneTool()
        loginSwitchTwoTools()
    }

    /// The switch with Claude Code alone: its line, the same Log In press with the switch off and on, and a tool
    /// version Ornetic does not know.
    private static func loginSwitchOneTool() {
        guard let r = loginRig(.loginSwitchOff, .realClone) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m, login = r.login
        let slug = "2-api"
        guard let name = r.name(slug) else {
            h.fail("the demo data has no account \(slug)")
            return
        }
        let header = "account.\(slug).login", line = "settings.inAppLogin.claude"
        r.standIn.set { $0.evidence[slug] = LoginMade.nothing }
        h.go(.account(slug))
        let settings = r.host(SettingsView(), size: NSSize(width: 560, height: 520))
        r.wait("Settings", timeout: 5) { r.settingsSwitch(in: settings) != nil && login.available(.claude) }
        h.check(m.input?.settings.inAppLogin == true, "the setting is not on to begin with")
        r.checkSettings(in: settings, on: true, lines: [(line, AccountLoginText.available(.claude))], "Settings to begin with")
        h.checkWords(AXNode(o: settings.contentView?.superview ?? settings), "Settings")

        // A version of the tool that Ornetic does not know: the line says so, and Log In goes to Terminal. The
        // line is asked to look again through the model, the way opening Settings does.
        r.standIn.set { $0.cli = LoginMade.otherTool }
        login.refreshAvailability()
        r.wait("the line for a tool version that is not known", timeout: 5) { !login.available(.claude) }
        r.checkSettings(in: settings, on: true, lines: [(line, AccountLoginText.notAvailable(.claude))], "Settings with a tool version that is not known")
        var before = r.seen
        h.press(header)
        r.wait("Terminal for a tool version that is not known", timeout: 5) { r.terminals.count == 1 && login.state == .idle }
        h.check(r.terminals == [LoginRig.terminal(slug)], "Log In with a tool version that is not known handed over \(r.terminals)")
        h.check(r.seen.starts == before.starts && r.seen.windows == before.windows && login.window == nil && r.windows.host.window == nil,
                "Log In with a tool version that is not known started a login inside Ornetic")
        r.checkMainWindowClear("Log In with a tool version that is not known")
        r.standIn.set { $0.cli = LoginMade.tool }
        login.refreshAvailability()
        r.wait("the line for the known tool again", timeout: 5) { login.available(.claude) }

        // The switch turned off with its own control: saved, no lines, and the same press opens Terminal.
        r.flipSettingsSwitch(in: settings, to: false, "the switch turned off")
        r.checkSettings(in: settings, on: false, lines: [], "Settings with the switch off")
        h.check(!login.available(.claude), "Claude Code still counts as working inside Ornetic with the switch off")
        before = r.seen
        h.press(header)
        r.wait("Terminal with the switch off", timeout: 5) { r.terminals.count == 2 && login.state == .idle }
        h.check(r.terminals == [LoginRig.terminal(slug), LoginRig.terminal(slug)], "Log In with the switch off handed over \(r.terminals)")
        h.check(r.seen.actions.count == before.actions.count + 1, "Log In with the switch off handed over \(r.seen.actions.dropFirst(before.actions.count))")
        h.check(r.seen.starts == before.starts && r.seen.turns == before.turns && r.seen.windows == before.windows,
                "Log In with the switch off started a login inside Ornetic")
        h.check(login.state == .idle && login.window == nil && r.windows.host.window == nil, "Log In with the switch off put up a login window")
        r.checkMainWindowClear("Log In with the switch off")

        // Settings opened afresh shows what was saved.
        let second = r.host(SettingsView(), size: NSSize(width: 560, height: 520))
        r.wait("Settings opened again", timeout: 5) { r.settingsSwitch(in: second) != nil }
        r.checkSettings(in: second, on: false, lines: [], "Settings opened again with the switch off")
        r.remove(second)

        // The switch turned on again: the line is back and the same press starts a login inside Ornetic.
        r.flipSettingsSwitch(in: settings, to: true, "the switch turned on again")
        r.wait("the line to come back", timeout: 5) { login.available(.claude) }
        r.checkSettings(in: settings, on: true, lines: [(line, AccountLoginText.available(.claude))], "Settings with the switch on again")
        if r.startAttempt(header, slug: slug, name: name, tool: .claude, "Log In with the switch on again") {
            r.cancelAndClose("Log In with the switch on again")
        }
        r.finish()
    }

    /// The switch with both tools: one line each while it is on, none while it is off, and a Codex Log In that
    /// then opens Terminal.
    private static func loginSwitchTwoTools() {
        guard let r = loginRig(.loginSwitchOff, .codex) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m, login = r.login
        guard let account = m.accounts.first(where: { $0.tool == .codex }) else {
            h.fail("the demo data has no Codex account")
            return
        }
        let slug = account.id
        r.standIn.set { $0.evidence[slug] = LoginMade.nothing }
        h.go(.account(slug))
        let settings = r.host(SettingsView(), size: NSSize(width: 560, height: 520))
        r.wait("Settings with two tools", timeout: 5) {
            r.settingsSwitch(in: settings) != nil && login.available(.claude) && login.available(.codex)
        }
        let both = [("settings.inAppLogin.claude", AccountLoginText.available(.claude)),
                    ("settings.inAppLogin.codex", AccountLoginText.available(.codex))]
        r.checkSettings(in: settings, on: true, lines: both, "Settings with two tools")
        r.flipSettingsSwitch(in: settings, to: false, "the switch turned off with two tools")
        r.checkSettings(in: settings, on: false, lines: [], "Settings with two tools and the switch off")
        h.check(!login.available(.claude) && !login.available(.codex), "a tool still counts as working inside Ornetic with the switch off")
        let before = r.seen
        h.press("account.sheet.login")
        r.wait("Terminal for Codex with the switch off", timeout: 5) { r.terminals.count == 1 && login.state == .idle }
        h.check(r.terminals == [LoginRig.terminal(slug)], "a Codex Log In with the switch off handed over \(r.terminals)")
        h.check(r.seen.starts == before.starts && r.seen.windows == before.windows && login.window == nil && r.windows.host.window == nil,
                "a Codex Log In with the switch off started a login inside Ornetic")
        r.checkMainWindowClear("a Codex Log In with the switch off")
        r.finish()
    }

    // MARK: A plugin notice during a login

    static func loginNotice() {
        guard let r = loginRig(.loginNotice, .allSame, plugins: .inSync) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m
        let name = "uitest", notice = "account.pluginNotice"
        r.standIn.set { $0.evidence[name] = LoginMade.nothing }
        let known = Set(m.accounts.map(\.id))
        guard r.newAccount(name, "New Account with plugins about") else { return }
        h.check(h.node("newAccount.logInNow", inSheet: true)?.isOn == true, "Log In Now is not offered, or not on")
        let before = r.seen
        guard let made = r.create(after: known, "New Account with plugins about") else { return }
        let slug = made.id
        guard r.checkStarted(since: before, slug: slug, name: made.name, tool: .claude, quiet: false, "Log In Now with a notice due")
        else { return }

        // The notice is due, and waits for as long as the login window is up, end screen included.
        h.go(.account(slug))
        h.check(m.pluginNoticeSlug == slug, "no plugin notice is due for the new account")
        h.check(m.shownPluginNoticeSlug == nil && h.node(notice) == nil, "the plugin notice is shown while the login runs")
        r.pressInWindow(.cancel)
        if r.expectEnd(AccountLoginText.cancelled, state: .noLogin, buttons: [.close, .terminal, .tryAgain], "Cancel with a notice waiting") {
            h.check(m.pluginNoticeSlug == slug && m.shownPluginNoticeSlug == nil && h.node(notice) == nil,
                    "the plugin notice is shown while the end screen is up")
            r.closeEnd("Close with a notice waiting")
            r.wait("the plugin notice", timeout: 5) { h.node(notice) != nil }
            h.check(m.shownPluginNoticeSlug == slug && h.node(notice) != nil, "the plugin notice did not come after the login window had closed")
            h.press("account.pluginNotice.ok")
            h.check(m.pluginNoticeSlug == nil && h.node(notice) == nil, "the plugin notice stayed after OK")
        }
        r.finish()
    }

    // MARK: Quitting during a login

    /// Quit while a login runs. The quit is the app's own answer to it, asked of the model with a gate of the
    /// scene's own, so nothing ends the program. With the menu bar item off the main window is up and the login
    /// is waiting for its link; with the item on the app can live with no main window, so that window is hidden
    /// first and the quit comes while the browser window is open.
    static func loginQuit(menuBarOn: Bool) {
        guard let r = loginRig(menuBarOn ? .loginQuitMenuBarOn : .loginQuitMenuBarOff, .realClone) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m, login = r.login, tool = r.tool
        let slug = "2-api", other = "personal-home"
        guard let name = r.name(slug), let otherName = r.name(other) else {
            h.fail("the demo data has no accounts \(slug) and \(other)")
            return
        }
        r.standIn.set {
            $0.evidence[slug] = LoginMade.nothing
            $0.evidence[other] = LoginMade.nothing
        }
        // What the setting changes: only with the item off does closing the last window quit the app.
        let was = AppWindows.shared.menuBarOn
        h.check(lastWindowQuits(menuBarOn: menuBarOn) == !menuBarOn,
                "with the menu bar item \(menuBarOn ? "on" : "off"), closing the last window \(menuBarOn ? "quits" : "does not quit") the app")
        h.check(AppWindows.shared.menuBarOn == was, "asking the rule left the menu bar setting changed")

        h.go(.account(slug))
        guard r.startAttempt("account.\(slug).login", slug: slug, name: name, tool: .claude, "Log In before the quit") else { return }
        let dock = DeckDelegate.dockMenu(m)
        let dockRow = dock.items.firstIndex { $0.title == "Log In to \(otherName)" }
        h.check(dockRow != nil, "the Dock menu has no Log In row for \(otherName): \(dock.items.map(\.title))")
        if menuBarOn {
            h.window.orderOut(nil)
            h.check(r.giveLink(), "the relay would not take the link")
            r.wait("the browser window", timeout: 5) { login.state == .browserOpen }
            h.check(login.state == .browserOpen && r.windows.host.window?.isVisible == true, "hiding the main window ended the login")
        }
        /// A Log In press from wherever the person still can press: the page while the main window is up, the
        /// Dock while it is not.
        func pressAgain() {
            if menuBarOn {
                if let dockRow { dock.performActionForItem(at: dockRow) }
            } else {
                h.press("account.sheet.login")
            }
            h.settle(2)
        }

        // The quit: held back, and the login told to stop at once. The stop's work is kept waiting, so the
        // scene can look at the moment in between.
        let gate = QuitGate(), tally = LoginTally()
        let reply: @MainActor () -> Void = {
            tally.count += 1
            tally.stops.append(tool.counts.stops)
        }
        let before = r.seen, closed = r.browser.closedByProgram
        tool.keepWork(true)
        let first = m.quitReply(gate, reply: reply)
        h.check(first == .terminateLater, "the quit was answered at once, with \(first.rawValue)")
        h.check(tally.count == 0, "the quit's answer was given before the login had stopped")
        h.check(login.isQuitting && login.state == .stopping, "the login was not told to stop at once: it is \(login.state)")
        h.check(r.browser.closedByProgram == closed + (menuBarOn ? 1 : 0), "the browser window was closed \(r.browser.closedByProgram - closed) times by the quit")
        h.check(r.windowButtons(r.windowNodes()).isEmpty, "the login window still offers buttons while it stops")
        let second = m.quitReply(gate, reply: reply)
        h.check(second == .terminateLater && tally.count == 0, "a second quit was answered at once, with \(second.rawValue)")
        var mark = r.seen
        pressAgain()
        h.check(r.seen == mark && tool.keptWork == 1 && login.sheet == nil && m.alert == nil && login.state == .stopping,
                "a press during the quit was not dropped: \(r.seen), \(tool.keptWork) pieces of work waiting")

        // The stop comes through: the answer is given, once, and only after the tool was stopped.
        tool.keepWork(false)
        tool.runKept()
        r.wait("the quit's answer", timeout: 5) { tally.count == 1 }
        h.settle(4)
        h.check(tally.count == 1, "the quit was answered \(tally.count) times")
        h.check(tally.stops == [before.stops + 1] && tool.counts.stops == before.stops + 1,
                "the quit was answered with the tool stopped \(tally.stops) times, and it is now \(tool.counts.stops)")
        r.expectEnd(AccountLoginText.cancelled, state: .noLogin, buttons: [.close], "the end screen during a quit")
        let third = m.quitReply(gate, reply: reply)
        h.settle(4)
        h.check(third == .terminateNow && tally.count == 1, "a quit after the answer said \(third.rawValue), and the answer was given \(tally.count) times")

        // Whatever is pressed afterwards is dropped, and Close still works.
        mark = r.seen
        pressAgain()
        h.check(r.seen == mark && login.state == .ended && login.sheet == nil && m.alert == nil, "a press after the quit was not dropped: \(r.seen)")
        r.closeEnd("Close during a quit")
        pressAgain()
        r.checkNothingStarted(since: mark, "a press after the quit and Close")
        h.check(login.sheet == nil && m.alert == nil, "a press after the quit and Close put something up")
        if menuBarOn {
            h.window.orderFrontRegardless()
            h.settle()
        }
        r.finish()
    }

    // MARK: Closing the windows during a login

    static func loginLastWindow() {
        loginLastWindowQuits()
        loginLastWindowStays()
    }

    /// With the menu bar item off: the main window is closed first and the login goes on; then the person
    /// closes the login window, which cancels the login, and with no window left the app asks itself to quit.
    private static func loginLastWindowQuits() {
        guard let r = loginRig(.loginLastWindow, .realClone) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m, login = r.login, tool = r.tool
        let slug = "2-api", header = "account.2-api.login"
        guard let name = r.name(slug) else {
            h.fail("the demo data has no account \(slug)")
            return
        }
        r.standIn.set { $0.evidence[slug] = LoginMade.nothing }
        h.go(.account(slug))
        guard r.startAttempt(header, slug: slug, name: name, tool: .claude, "Log In before the windows close") else { return }

        // The harness hides its main window where a person would close it: closing it for good would end the scene.
        h.window.orderOut(nil)
        h.settle(2)
        h.check(login.state == .waitingForLinkOrCode && tool.counts.stops == 0 && !login.isQuitting, "closing the main window ended the login: \(login.state)")
        h.check(r.windows.host.window?.isVisible == true && r.titledWindowShowing, "no window is left after the main window was closed")

        let gate = QuitGate(), tally = LoginTally()
        let reply: @MainActor () -> Void = {
            tally.count += 1
            tally.stops.append(tool.counts.stops)
        }
        let before = r.seen
        tool.keepWork(true)
        r.closeLoginWindowAsPerson()
        h.check(login.window == nil && r.windows.host.window == nil, "the login window is still up after the person closed it")
        h.check(login.state == .stopping, "closing the login window did not stop the login: it is \(login.state)")
        h.check(!r.titledWindowShowing, "a window is still showing after both were closed")
        h.check(lastWindowQuits(menuBarOn: false), "with the menu bar item off, closing the last window does not quit the app")
        let first = m.quitReply(gate, reply: reply)
        h.check(first == .terminateLater && tally.count == 0, "the quit after the last window closed was answered at once, with \(first.rawValue)")
        tool.keepWork(false)
        tool.runKept()
        r.wait("the quit's answer", timeout: 5) { tally.count == 1 }
        h.settle(4)
        h.check(tally.count == 1 && tally.stops == [before.stops + 1], "the quit was answered \(tally.count) times, with the tool stopped \(tally.stops) times")
        h.check(tool.counts.stops == before.stops + 1, "closing the login window stopped the tool \(tool.counts.stops - before.stops) times")
        h.check(login.state == .idle && login.window == nil && r.windows.host.window == nil && r.windows.titles.count == before.windows,
                "an end screen came after the person closed the login window")
        h.check(m.alert == nil && login.sheet == nil, "something was put up after the person closed the login window")
        let later = m.quitReply(gate, reply: reply)
        h.settle(4)
        h.check(later == .terminateNow && tally.count == 1, "a quit after the answer said \(later.rawValue), and the answer was given \(tally.count) times")
        h.window.orderFrontRegardless()
        h.settle()
        let mark = r.seen
        h.press(header)
        r.checkNothingStarted(since: mark, "a press after the quit")
        r.finish()
    }

    /// With the menu bar item on: the same two closes, and the app stays. No quit is asked, and a row of the
    /// menu bar's menu still starts a login.
    private static func loginLastWindowStays() {
        guard let r = loginRig(.loginLastWindow, .realClone) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m, login = r.login, tool = r.tool
        let slug = "2-api"
        guard let name = r.name(slug) else {
            h.fail("the demo data has no account \(slug)")
            return
        }
        r.standIn.set { $0.evidence[slug] = LoginMade.nothing }
        h.go(.account(slug))
        guard r.startAttempt("account.\(slug).login", slug: slug, name: name, tool: .claude, "Log In before the windows close, menu bar item on") else { return }
        h.window.orderOut(nil)
        h.settle(2)
        h.check(login.state == .waitingForLinkOrCode && tool.counts.stops == 0, "hiding the main window ended the login: \(login.state)")
        let before = r.seen
        r.closeLoginWindowAsPerson()
        r.wait("the login to stop", timeout: 5) { login.state == .idle }
        h.check(login.window == nil && r.windows.host.window == nil && r.windows.titles.count == before.windows,
                "an end screen came after the person closed the login window")
        h.check(r.seen.stops == before.stops + 1, "closing the login window stopped the tool \(r.seen.stops - before.stops) times")
        h.check(m.alert == nil && login.sheet == nil, "something was put up after the person closed the login window")
        h.check(!lastWindowQuits(menuBarOn: true), "with the menu bar item on, closing the last window quits the app")
        h.check(!login.isQuitting, "the login was told of a quit nobody asked for")

        // The app lives on in the menu bar. The menu's rows are built the way the menu builds them, without a
        // menu bar item, and the row for this account is fired the way a click fires it.
        let controller = MenuBarController(model: m, windows: AppWindows())
        let items = MenuBuilder.items(m.menuBar, target: controller, action: #selector(MenuBarController.fire(_:)),
                                      reference: { m.loginReference($0) }).compactMap { $0 as? KeyedMenuItem }
        if let item = items.first(where: { $0.key == .row(slug) }) {
            let mark = r.seen
            controller.fire(item)
            if r.checkStarted(since: mark, slug: slug, name: name, tool: .claude, "a menu bar row with no window left") {
                r.cancelAndClose("a menu bar row with no window left")
            }
        } else {
            h.fail("the menu bar's menu has no row for \(slug)")
        }
        h.window.orderFrontRegardless()
        h.settle()
        r.finish()
    }

    // MARK: Remove Account during a login

    static func loginRemove() {
        guard let r = loginRig(.loginRemove, .realClone) else { return }
        defer { r.cleanup() }
        let h = r.h, m = r.m, login = r.login, tool = r.tool
        let slug = "2-api", other = "personal-home"
        guard let name = r.name(slug) else {
            h.fail("the demo data has no account \(slug)")
            return
        }
        // The lock a removal asks for is never given in this scene. Should the refusal under test be missing,
        // the removal then stops at the lock, and no folder is ever moved anywhere.
        r.standIn.set {
            $0.evidence[slug] = LoginMade.nothing
            $0.evidence[other] = LoginMade.nothing
            $0.removalLock = .failed
        }
        let finishFirst = AccountLoginText.failure(.finishFirst, tool: .claude, account: name)
        let folder = m.identity(slug)?.dir
        h.check(folder.map { FileManager.default.fileExists(atPath: $0.path) } == true, "the account's folder is not there to begin with")

        /// Remove Account, as far as its answer: the sheet, its confirming button, and the sentence that comes back.
        func remove(_ sentence: String, _ when: String) {
            h.press("account.remove")
            let up = r.wait("\(when): the Remove Account sheet", timeout: 5) {
                m.sheet == .removeAccount(slug) && h.node("account.remove.confirm", inSheet: true) != nil
            }
            guard up else { return }
            h.press("account.remove.confirm", inSheet: true)
            r.wait("\(when): the answer to Remove Account", timeout: 5) { h.node("sheet.error", inSheet: true) != nil && !m.busy }
            h.check(r.sheetSays(sentence), "\(when): Remove Account answered \(h.node("sheet.error", inSheet: true)?.all().flatMap(\.texts) ?? []), not \(sentence)")
            h.check(m.sheet == .removeAccount(slug), "\(when): the Remove Account sheet closed as if the account were gone")
            h.check(m.accounts.contains { $0.id == slug } && m.identity(slug) != nil, "\(when): the account is gone")
            h.check(folder.map { FileManager.default.fileExists(atPath: $0.path) } == true, "\(when): the account's folder is gone")
            h.closeSheet()
        }

        h.go(.account(slug))
        guard r.startAttempt("account.\(slug).login", slug: slug, name: name, tool: .claude, "Log In before Remove Account") else { return }

        // While the login waits for its link.
        var mark = r.seen
        remove(finishFirst, "Remove Account during a login")
        h.check(r.seen == mark && login.state == .waitingForLinkOrCode && r.windows.host.window?.isVisible == true,
                "Remove Account disturbed the running login: \(login.state), \(r.seen)")

        // A second Log In, for another account, gets the same sentence, about the account that is logging in.
        h.go(.account(other))
        mark = r.seen
        h.press("account.\(other).login")
        r.expectRefusal(finishFirst, "Log In for another account during a login")
        h.check(r.seen == mark && login.state == .waitingForLinkOrCode && login.window?.name == name,
                "a second Log In disturbed the running login: \(login.state), \(r.seen)")
        h.go(.account(slug))

        // While the login is stopping.
        tool.keepWork(true)
        r.pressInWindow(.cancel)
        h.check(login.state == .stopping, "Cancel did not put the login into stopping: it is \(login.state)")
        mark = r.seen
        remove(finishFirst, "Remove Account while the login stops")
        h.check(r.seen == mark && login.state == .stopping, "Remove Account disturbed the stopping login: \(login.state), \(r.seen)")
        tool.keepWork(false)
        tool.runKept()
        if r.expectEnd(AccountLoginText.cancelled, state: .noLogin, buttons: [.close, .terminal, .tryAgain], "the login cancelled after Remove Account was refused") {
            h.check(tool.counts.stops == 1, "the tool was stopped \(tool.counts.stops) times")
            r.closeEnd("after Remove Account was refused")
        }

        // With the login over, Remove Account is past that refusal and stops at the lock this scene withholds.
        mark = r.seen
        let notSafe = AccountLoginText.failure(.notSafe, tool: .claude, account: name)
        remove(notSafe, "Remove Account after the login")
        r.checkNothingStarted(since: mark, "Remove Account after the login")

        // While a Log In press is being decided and its decision has the lock. The account is given a login, so
        // the decision ends in a warning and gives the lock back itself. That giving back is made to wait, and
        // the decision's work runs away from the main thread, as it does in the app.
        let waiting = LoginWaitingLock()
        r.standIn.set {
            $0.evidence[slug] = LoginMade.loggedIn(.claude)
            $0.lock = .taken(waiting.hold(tool.hold))
            $0.offMain = { job in DispatchQueue.global().async(execute: job) }
        }
        mark = r.seen
        h.press("account.\(slug).login")
        let held = r.wait("the decision to reach giving its lock back", timeout: 5) { waiting.isWaiting }
        h.check(login.state == .deciding, "the Log In press is \(login.state) while its decision has the lock")
        if held {
            // Only now is the removal's lock left to the stand-in, which has to say that a decision has it. It
            // is asked once without any removal, and Remove Account is pressed only when that answer refuses, so
            // a refusal that is missing moves no folder.
            r.standIn.set { $0.removalLock = nil }
            var refuses = false
            switch r.standIn.removalTake() {
            case .heldHere(.decision): refuses = true
            case .taken(let given): given.release()
            default: break
            }
            h.check(refuses, "the lock was not said to be in use for a decision while a decision had it")
            if refuses {
                remove(notSafe, "Remove Account while a Log In press is being decided")
                h.check(r.seen == mark && login.state == .deciding && waiting.isWaiting,
                        "Remove Account disturbed the decision: \(login.state), \(r.seen)")
            }
            r.standIn.set { $0.removalLock = .failed }
        }
        waiting.letGo()
        if r.expectWarning(.claudeHasLogin, name: name, "the warning of the press Remove Account waited behind") {
            h.press("login.sheet.button.cancel", inSheet: true)
            r.expectNoWarning("Cancel on the warning of the press Remove Account waited behind")
        }
        r.checkNothingStarted(since: mark, "the press Remove Account waited behind")
        // With the lock given back, a removal is given it again. It is only asked for here: nothing is removed.
        r.standIn.set { $0.removalLock = nil }
        var free = false
        if case .taken(let given) = r.standIn.removalTake() {
            free = true
            given.release()
        }
        r.standIn.set {
            $0.removalLock = .failed
            $0.evidence[slug] = LoginMade.nothing
            $0.lock = .taken(tool.hold)
            $0.offMain = { tool.take($0) }
        }
        h.check(free, "the lock was not free for a removal once the decision had given it back")
        r.finish()
    }
}
