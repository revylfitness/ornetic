import SwiftUI
import AppKit
import ProfileKit
import DeckPresenter

/// The login scenes of the UI test program. Each one presses the real controls against a login made of stand-in
/// parts: no tool is started, no browser is opened, and the login window stays as far from every display as the
/// main one.
enum LoginScene: String, CaseIterable {
    /// Claude Code's road: the link, each way a login can end, and what the end screen then offers.
    case loginLink
    /// Codex's road: the one-time code, a browser that can't be had, and a browser closed too early.
    case loginCode
    /// The Settings switch and its lines, and the same press with the switch off.
    case loginSwitchOff
    /// "Log In Again" for each warning, each way of leaving the sheet, and "Open Terminal" on it.
    case loginWarnings
    /// "Open Terminal" on a sheet after the account changed underneath it, and an account whose folder can't be told.
    case loginChanged
    /// A Dock row, a menu bar row and every button, pressed after their account's name came to mean another account.
    case loginOldRows
    /// New Account with "Log In Now": when it is offered, when it runs, and when it is skipped.
    case loginNow
    /// A plugin notice that comes due while a login runs.
    case loginNotice
    /// Quitting during a login, with the menu bar item on.
    case loginQuitMenuBarOn
    /// Quitting during a login, with the menu bar item off.
    case loginQuitMenuBarOff
    /// Closing the windows during a login, with the menu bar item off and on.
    case loginLastWindow
    /// Remove Account, and a second Log In, during a login.
    case loginRemove
}

extension UITest {
    /// The made-up values the login scenes share. None of them is a real address, a real code or a real tool.
    enum LoginMade {
        /// The tool the stand-in finds, and the only one the scenes' list of what works inside Ornetic knows.
        static let tool = identity(String(repeating: "ab", count: 32))
        /// A tool that list does not know.
        static let otherTool = identity(String(repeating: "cd", count: 32))
        static let machine = AccountLoginCapabilities.Machine(macOSMajor: 27, browser: "com.apple.Safari", browserMajor: 27)
        /// The shape a made-up login link must have.
        static let policy = AccountLoginLinkPolicy(host: "example.invalid", path: "/login", parameters: [
            AccountLoginLinkPolicy.Parameter("redirect_uri", .redirect(before: "http%3A%2F%2Flocalhost%3A", after: "%2Fcallback")),
            AccountLoginLinkPolicy.Parameter("state", .token(min: 20, max: 200)),
        ])
        static let linkText = "https://example.invalid/login?redirect_uri=http%3A%2F%2Flocalhost%3A54321%2Fcallback&state=made-up-state-0000000000"
        static let code = "TEST-00000"

        static func identity(_ hash: String) -> CLIIdentity {
            CLIIdentity(realPath: "/stand-in/tool", device: 0, inode: 0, size: 0, modifiedSeconds: 0, modifiedNanoseconds: 0, sha256: hash)
        }

        /// What works inside Ornetic in a login scene: one browser window, and one version of each tool. Both
        /// versions carry the same made-up hash, because the stand-in finds one tool whichever is asked for.
        static var capabilities: AccountLoginCapabilities {
            AccountLoginCapabilities(
                windows: [AccountLoginCapabilities.Window(macOSMajor: 27, browser: "com.apple.Safari", browserMajor: 27)],
                clis: [
                    AccountLoginCapabilities.CLI(tool: .claude, sha256: tool.sha256, version: "0.0.0", basis: "made up for the UI test",
                                                 route: .claudeLink(policy)),
                    AccountLoginCapabilities.CLI(tool: .codex, sha256: tool.sha256, version: "0.0.0", basis: "made up for the UI test",
                                                 route: .codexPrompt(.codex_0_180_0)),
                ])
        }

        /// The made-up link, checked the way a real one is.
        static var link: AccountLoginLink? { policy.accept(Array(linkText.utf8)) }

        /// What Codex writes when it reaches its code step, with the made-up code in it.
        static var codePrompt: Data {
            let r = AccountLoginPrompt.Recorded.codex_0_180_0
            let lines = r.before + [r.address, "", r.instruction, r.codeStart + code, "", r.closing, ""]
            return Data(lines.map { $0 + "\n" }.joined().utf8)
        }

        static let nothing = AccountLoginProbe.Evidence(keychain: .notThere, file: .notThere, settings: .plain)
        static let special = AccountLoginProbe.Evidence(keychain: .notThere, file: .notThere, settings: .special)
        static let unclear = AccountLoginProbe.Evidence(keychain: .cantTell, file: .notThere, settings: .plain)
        static func loggedIn(_ tool: Identity.Tool) -> AccountLoginProbe.Evidence {
            (tool == .codex || tool == .grok) ? AccountLoginProbe.Evidence(keychain: .notThere, file: .there, settings: .plain)
                           : AccountLoginProbe.Evidence(keychain: .there, file: .notThere, settings: .plain)
        }
    }

    /// The tool of a login scene. Nothing is started: a start is written down and answered, and the scene then
    /// says by hand what the tool writes and how it ends.
    final class LoginFakeTool: @unchecked Sendable {   // every stored value is touched only while holding `lock`
        struct Counts: Equatable {
            var turns = 0
            var starts = 0
            var stops = 0
            var records = 0
            var releases = 0
        }

        private struct Box {
            var counts = Counts()
            var launches: [AccountLoginLaunch] = []
            var stopConfirms = true
            var keeps = false
            var kept: [@Sendable () -> Void] = []
        }

        private let lock = NSLock()
        private var box = Box()

        private func with<T>(_ body: (inout Box) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&box)
        }

        var counts: Counts { with { $0.counts } }
        var launches: [AccountLoginLaunch] { with { $0.launches } }

        /// What the stop answers: whether the tool and everything it started are gone.
        func stopConfirms(_ yes: Bool) { with { $0.stopConfirms = yes } }

        /// The lock a press is given. Every press gets this one, so the counts run on over a whole scene.
        var hold: AccountLoginHold {
            AccountLoginHold(
                turnIntoAttempt: { self.with { $0.counts.turns += 1 }; return true },
                start: { self.start($0) },
                removeRecord: { self.with { $0.counts.records += 1 }; return true },
                release: { self.with { $0.counts.releases += 1 } })
        }

        private func start(_ launch: AccountLoginLaunch) -> Result<AccountLoginRunning, AccountLoginRunner.Failure> {
            with { $0.counts.starts += 1; $0.launches.append(launch) }
            guard launch.mayResume() else {
                return .failure(AccountLoginRunner.Failure(step: .calledOff, ending: .confirmedGone, recordRemains: false))
            }
            return .success(AccountLoginRunning(
                tool: AccountLoginRelayServer.Tool(pid: 4242, group: 4242, started: 7),
                stop: { self.with { $0.counts.stops += 1; return $0.stopConfirms } }))
        }

        /// The tool writes this.
        func says(_ data: Data) { launches.last?.output(data) }

        /// The tool ends by itself, and everything it started is gone.
        func ends(_ how: StreamedEnd.How) { launches.last?.ended(StreamedEnd(how: how, groupGone: true)) }

        /// From now on, work that would wait away from the main thread is kept here until `runKept`.
        func keepWork(_ on: Bool) { with { $0.keeps = on } }
        var keepsWork: Bool { with { $0.keeps } }
        var keptWork: Int { with { $0.kept.count } }
        func take(_ job: @escaping @Sendable () -> Void) {
            let run = with { box -> Bool in
                if box.keeps { box.kept.append(job); return false }
                return true
            }
            if run { job() }
        }

        /// Runs the kept work, oldest first, and whatever that work keeps in turn while keeping is off.
        func runKept() {
            while let job = with({ $0.kept.isEmpty ? nil : $0.kept.removeFirst() }) { job() }
        }
    }

    /// Makes a lock whose giving back waits until the scene lets it go, so the scene can press things while a
    /// decision still has the lock. The giving back must be asked for away from the main thread, which is where
    /// the scene does its letting go.
    final class LoginWaitingLock: @unchecked Sendable {   // `reached` is touched only while holding `guardian`
        private let guardian = NSLock()
        private var reached = false
        private let gate = DispatchSemaphore(value: 0)

        /// Whether a giving back was reached and is waiting.
        var isWaiting: Bool { guardian.withLock { reached } }

        /// Lets the giving back go on. When none is waiting, the next one does not wait.
        func letGo() { gate.signal() }

        /// This lock, with a giving back that waits here before it does its own.
        func hold(_ inner: AccountLoginHold) -> AccountLoginHold {
            var hold = inner
            hold.release = {
                self.guardian.withLock { self.reached = true }
                self.gate.wait()
                self.guardian.withLock { self.reached = false }
                inner.release()
            }
            return hold
        }
    }

    /// The browser window of a login scene: it writes down what it was asked to show and shows nothing.
    @MainActor final class LoginFakeBrowser {
        /// Whether a window can be had at all.
        var opens = true
        private(set) var opened: [URL] = []
        private(set) var closedByProgram = 0
        private var closed: (@MainActor () -> Void)?

        func open(_ address: URL, _ closed: @escaping @MainActor () -> Void) -> AccountLoginBrowser? {
            guard opens else { return nil }
            opened.append(address)
            self.closed = closed
            return AccountLoginBrowser(close: { [weak self] in self?.closedByProgram += 1 })
        }

        /// The person closes the browser window.
        func closedByPerson() {
            let job = closed
            closed = nil
            job?()
        }
    }

    /// Makes the login windows of a login scene and remembers each one that was shown. A window is put where the
    /// main window is, far from every display, and brought forward there without the app being activated.
    @MainActor final class LoginWindows {
        private(set) var titles: [String] = []
        /// Runs the moment a window is shown, before anything else can happen.
        var whenShown: (@MainActor () -> Void)?
        private(set) lazy var host = AccountLoginWindowHost(
            makeWindow: {
                FarWindow(contentRect: NSRect(origin: FarWindow.place, size: NSSize(width: 460, height: 260)),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
            },
            place: { [weak self] window in
                window.setFrameOrigin(FarWindow.place)
                window.orderFrontRegardless()
                self?.titles.append(window.title)
                self?.whenShown?()
            })
    }

    /// Everything a login scene has: the harness with the real screen, and the stand-in's parts for it to step.
    @MainActor final class LoginRig {
        let h: Harness
        let standIn = LoginStandIn()
        let tool = LoginFakeTool()
        let relay = AccountLoginRelayStandIn(confirms: [true])
        let browser = LoginFakeBrowser()
        let windows = LoginWindows()
        var m: AppModel { h.model }
        var login: AccountLoginCoordinator { h.model.login }

        /// Every answer the parts give is in place before the model is made, so no press can meet a part that is
        /// not there yet. The switch is left open: what Settings has saved decides.
        init(_ scene: LoginScene, _ s: DemoScenario = .allSame, plugins: PluginDemoScene? = nil,
             capabilities: AccountLoginCapabilities = LoginMade.capabilities) throws {
            let tool = tool, relay = relay, browser = browser
            standIn.set {
                $0.capabilities = capabilities
                $0.machine = LoginMade.machine
                $0.cli = LoginMade.tool
                $0.lock = .taken(tool.hold)
                $0.openRelay = relay.opener
                $0.openBrowser = { address, closed in browser.open(address, closed) }
                $0.offMain = { tool.take($0) }
            }
            h = try Harness(s, plugins: plugins, loginScene: scene.rawValue, standIn: standIn, loginHost: windows.host)
            h.model.bringMainWindowForward = { [weak self] in self?.forwards += 1 }
            // A tall window, so every row of an account's page is drawn and can be pressed.
            h.resize(height: 1600)
        }

        // MARK: What a scene can look at

        /// How often the main window was asked to come forward.
        private(set) var forwards = 0
        /// The windows a scene put up besides the main one and the login window.
        private var extras: [NSWindow] = []

        /// Everything that moves when a login starts or stops, or when something is handed to Terminal.
        struct Seen: Equatable {
            var turns = 0
            var starts = 0
            var stops = 0
            var records = 0
            var actions: [String] = []
            var windows = 0
            var browser = 0
            var relay = 0
        }

        var seen: Seen {
            let c = tool.counts
            return Seen(turns: c.turns, starts: c.starts, stops: c.stops, records: c.records, actions: h.actions.log,
                        windows: windows.titles.count, browser: browser.opened.count, relay: relay.calls.count)
        }

        /// The Terminal logins handed over so far, each as the line the stand-in actions keep for it.
        var terminals: [String] { h.actions.log.filter { $0.hasPrefix("login ") } }

        /// The line the stand-in actions keep for a Terminal login to this account.
        static func terminal(_ slug: String) -> String { "login \(slug)" }

        func offDisplay(_ window: NSWindow) -> Bool { !NSScreen.screens.contains { $0.frame.intersects(window.frame) } }

        /// Whether a window with a title bar is showing, which is what the app goes by when it asks itself whether
        /// any window is left.
        var titledWindowShowing: Bool {
            NSApp.windows.contains { $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized) }
        }

        /// Nothing was started, stopped or handed to Terminal since `before`, and the login is at rest with no
        /// window of its own.
        func checkNothingStarted(since before: Seen, _ when: String) {
            h.settle(2)
            h.check(seen == before, "\(when): something was started or handed over: \(seen), where it was \(before)")
            h.check(login.state == .idle, "\(when): the login is \(login.state), not at rest")
            h.check(login.window == nil && windows.host.window == nil, "\(when): a login window is up")
        }

        /// True when the node is there and everything it says is this text.
        func shows(_ node: AXNode?, _ text: String) -> Bool {
            guard let texts = node?.texts, !texts.isEmpty else { return false }
            return texts.allSatisfy { $0 == text }
        }

        /// What each of these buttons reads. A button drawn by SwiftUI gives its words as its label and one drawn
        /// by AppKit as its title, so everything a button says is taken, and a button that says one thing gives
        /// exactly that.
        func words(_ buttons: [AXNode]) -> [String] {
            buttons.map { button in
                var said: [String] = []
                for text in button.texts where !said.contains(text) { said.append(text) }
                return said.joined(separator: " / ")
            }
        }

        // MARK: The login window

        /// The login window's buttons, by the identifiers they are drawn with. The identifiers are written out
        /// here, so a button drawn under another one's name is noticed.
        enum WindowButton: String {
            case cancel, terminal, close, tryAgain

            var id: String { "login.window.button." + rawValue }
            var title: String {
                switch self {
                case .cancel: AccountLoginText.cancel
                case .terminal: AccountLoginText.openTerminal
                case .close: AccountLoginText.close
                case .tryAgain: AccountLoginText.tryAgain
                }
            }
        }

        /// Everything the login window draws under an identifier of its own. Empty when no window is up.
        func windowNodes() -> [AXNode] {
            guard let content = windows.host.window?.contentView else { return [] }
            content.layoutSubtreeIfNeeded()
            return AXNode(o: content.superview ?? content).all().filter { $0.id.hasPrefix("login.window.") }
        }

        /// The login window's buttons from left to right.
        func windowButtons(_ nodes: [AXNode]) -> [AXNode] {
            nodes.filter { $0.id.hasPrefix("login.window.button.") }.sorted { $0.frame.minX < $1.frame.minX }
        }

        /// The login window's lines of text, from the top down, by identifier.
        func windowRows(_ nodes: [AXNode]) -> [String] {
            nodes.filter { !$0.id.hasPrefix("login.window.button.") }.map(\.id)
        }

        @discardableResult
        func pressInWindow(_ button: WindowButton) -> Bool {
            guard let node = windowNodes().first(where: { $0.id == button.id }) else {
                h.fail("the login window has no button \(button.id)")
                return false
            }
            _ = node.press()
            h.settle(2)
            return true
        }

        /// A login has started and its window is up: the title, the two lines, the tool's hint and the two buttons
        /// of a running login, and nothing of a code or an end. False when no login got that far.
        func expectAttempt(name: String, tool kind: Identity.Tool, _ when: String) -> Bool {
            let up = wait("\(when): the login window", timeout: 5) {
                login.state == .waitingForLinkOrCode && windows.host.window != nil
            }
            guard up, let window = windows.host.window else { return false }
            let title = AccountLoginText.title(name)
            h.check(windows.titles.last == title, "\(when): the login window was shown as \(windows.titles.last ?? "nothing"), not \(title)")
            h.check(window.title == title, "\(when): the login window is titled \(window.title), not \(title)")
            h.check(window.isVisible && offDisplay(window), "\(when): the login window is not up, or is on a display, at \(window.frame.origin)")
            h.check(login.window?.name == name, "\(when): the login is for \(login.window?.name ?? "nobody"), not \(name)")
            let nodes = windowNodes()
            func node(_ id: String) -> AXNode? { nodes.first { $0.id == id } }
            h.check(shows(node("login.window.line.0"), AccountLoginText.whichAccount(name)),
                    "\(when): the first line reads \(node("login.window.line.0")?.texts ?? [])")
            h.check(shows(node("login.window.line.1"), AccountLoginText.checkBrowser),
                    "\(when): the second line reads \(node("login.window.line.1")?.texts ?? [])")
            let hint = AccountLoginText.hint(kind)
            h.check(hint != nil && shows(node("login.window.hint"), hint ?? ""),
                    "\(when): the hint reads \(node("login.window.hint")?.texts ?? [])")
            h.check(windowRows(nodes) == ["login.window.line.0", "login.window.line.1", "login.window.hint"],
                    "\(when): the login window shows \(windowRows(nodes))")
            let buttons = windowButtons(nodes)
            h.check(buttons.map(\.id) == [WindowButton.cancel.id, WindowButton.terminal.id],
                    "\(when): the login window's buttons are \(buttons.map(\.id))")
            h.check(words(buttons) == [WindowButton.cancel.title, WindowButton.terminal.title],
                    "\(when): the login window's buttons read \(words(buttons))")
            return true
        }

        /// The login has ended and its window says so: one result, one line about the account, and exactly these
        /// buttons. False when no end screen came.
        @discardableResult
        func expectEnd(_ result: String, state: AccountLoginState?, buttons wanted: [WindowButton], _ when: String) -> Bool {
            let up = wait("\(when): the end screen", timeout: 5) { login.state == .ended }
            guard up else { return false }
            let nodes = windowNodes()
            func node(_ id: String) -> AXNode? { nodes.first { $0.id == id } }
            h.check(shows(node("login.window.result"), result), "\(when): the result reads \(node("login.window.result")?.texts ?? []), not \(result)")
            h.check(shows(node("login.window.state"), AccountLoginText.stateLine(state)),
                    "\(when): the line about the account reads \(node("login.window.state")?.texts ?? [])")
            h.check(windowRows(nodes) == ["login.window.result", "login.window.state"], "\(when): the end screen shows \(windowRows(nodes))")
            let buttons = windowButtons(nodes)
            h.check(buttons.map(\.id) == wanted.map(\.id), "\(when): the end screen's buttons are \(buttons.map(\.id)), not \(wanted.map(\.id))")
            h.check(words(buttons) == wanted.map(\.title), "\(when): the end screen's buttons read \(words(buttons))")
            h.check(windows.host.window.map(offDisplay) == true, "\(when): the end screen is not up, or is on a display")
            return true
        }

        /// Close on the end screen takes the window away and leaves the login at rest.
        func closeEnd(_ when: String) {
            pressInWindow(.close)
            wait("\(when): the login window to go", timeout: 5) { login.state == .idle && windows.host.window == nil }
            h.check(login.window == nil && windowNodes().isEmpty, "\(when): the login window is still there after Close")
        }

        // MARK: The warning sheet and the alert

        /// A warning sheet is up on the main window: whose it is, its one sentence, and its two buttons in the
        /// order they are drawn. The identifiers are written out here. False when no warning came. Behind the
        /// warning the login is at rest with no window, or, when the press was made on an end screen, that end
        /// screen is still up.
        func expectWarning(_ warning: AccountLoginWarning, name: String, overEndScreen: Bool = false, _ when: String) -> Bool {
            let up = wait("\(when): the warning", timeout: 5) {
                login.sheet != nil && h.sheetRoot?.all().contains { $0.id == "login.sheet.text" } == true
            }
            guard up else { return false }
            h.check(login.sheet?.warning == warning, "\(when): the warning is \(String(describing: login.sheet?.warning)), not \(warning)")
            h.check(login.sheet?.name == name, "\(when): the warning is for \(login.sheet?.name ?? "nobody"), not \(name)")
            h.check(m.shownLoginSheet != nil && h.window.attachedSheet?.sheetParent === h.window,
                    "\(when): the warning is not a sheet on the main window")
            let nodes = h.sheetRoot?.all() ?? []
            func node(_ id: String) -> AXNode? { nodes.first { $0.id == id } }
            h.check(shows(node("login.sheet.title"), AccountLoginText.title(name)), "\(when): the sheet's title reads \(node("login.sheet.title")?.texts ?? [])")
            h.check(shows(node("login.sheet.text"), AccountLoginText.warning(warning)),
                    "\(when): the sheet reads \(node("login.sheet.text")?.texts ?? []), not \(AccountLoginText.warning(warning))")
            let buttons = nodes.filter { $0.role == "AXButton" }.sorted { $0.frame.minX < $1.frame.minX }
            h.check(buttons.map(\.id) == ["login.sheet.button.terminal", "login.sheet.button.cancel"],
                    "\(when): the sheet's buttons are \(buttons.map(\.id))")
            h.check(words(buttons) == [AccountLoginText.openTerminal, AccountLoginText.cancel],
                    "\(when): the sheet's buttons read \(words(buttons))")
            if overEndScreen {
                h.check(login.state == .ended && login.window != nil && windows.host.window != nil,
                        "\(when): the login is \(login.state) behind the warning, where its end screen should still be up")
            } else {
                h.check(login.state == .idle && login.window == nil && windows.host.window == nil,
                        "\(when): the login is \(login.state) behind the warning")
            }
            return true
        }

        /// The warning sheet has gone and nothing is left of it.
        func expectNoWarning(_ when: String) {
            wait("\(when): the warning to go", timeout: 5) { login.sheet == nil && h.window.attachedSheet == nil }
            h.check(m.shownLoginSheet == nil, "\(when): the model still shows a warning")
        }

        /// A key for the sheet on the main window, handed straight to that sheet: no event is posted anywhere.
        @discardableResult
        func key(_ characters: String, code: UInt16) -> Bool {
            guard let sheet = h.window.attachedSheet,
                  let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                               windowNumber: sheet.windowNumber, context: nil, characters: characters,
                                               charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
            else { return false }
            let taken = sheet.performKeyEquivalent(with: event)
            h.settle(2)
            return taken
        }

        /// The alert over the main window, when one is up: what it says and its OK button.
        private func alertParts() -> (texts: [String], ok: NSButton)? {
            guard let content = h.window.attachedSheet?.contentView else { return nil }
            var texts: [String] = [], buttons: [NSButton] = []
            func walk(_ view: NSView) {
                if let button = view as? NSButton { buttons.append(button) } else if let text = view as? NSTextField { texts.append(text.stringValue) }
                for inner in view.subviews { walk(inner) }
            }
            walk(content)
            guard let ok = buttons.first(where: { $0.title == "OK" }) else { return nil }
            return (texts, ok)
        }

        /// Waits the way the harness waits. A step that does not expect an alert gives up as soon as one comes,
        /// says what the alert reads and answers it. An alert left up over the harness's window while a step
        /// waits for something that will not come has been seen to bring that window onto a display.
        @discardableResult
        func wait(_ what: String, timeout: TimeInterval, alertExpected: Bool = false, _ cond: () -> Bool) -> Bool {
            if alertExpected { return h.wait(what, timeout: timeout, cond) }
            guard h.wait(what, timeout: timeout, { cond() || m.alert != nil }) else { return false }
            if cond() { return true }
            h.fail("\(what): an alert came instead, saying \(m.alert ?? "nothing")")
            answerAlert(what)
            return false
        }

        /// Answers an alert no step asked for: through its OK button when that can be reached, and through the
        /// model when not. Should the harness's window have come onto a display meanwhile, that is written down
        /// here and the window is sent back to where no display is.
        func answerAlert(_ when: String) {
            var end = Date().addingTimeInterval(2)
            while Date() < end, m.alert != nil, alertParts() == nil { h.settle(1) }
            alertParts()?.ok.performClick(nil)
            end = Date().addingTimeInterval(2)
            while Date() < end, m.alert != nil { h.settle(1) }
            if m.alert != nil { m.alert = nil }
            h.settle()
            if !offDisplay(h.window) {
                h.fail("\(when): the test's window is on a display, at \(h.window.frame.origin)")
                h.window.setFrameOrigin(FarWindow.place)
            }
        }

        /// A login's sentence is up as an alert over the main window, with exactly this text. The alert is then
        /// answered through its OK button, so nothing is left up for the next step.
        func expectRefusal(_ text: String, _ when: String) {
            h.wait("\(when): the alert", timeout: 5) { m.alert != nil && alertParts() != nil }
            h.check(m.alert == text, "\(when): the alert says \(m.alert ?? "nothing"), not \(text)")
            let parts = alertParts()
            h.check(parts?.texts.contains(text) == true, "\(when): the alert on screen reads \(parts?.texts ?? [])")
            h.check(h.window.attachedSheet?.sheetParent === h.window, "\(when): the alert is not over the main window")
            parts?.ok.performClick(nil)
            h.wait("\(when): the alert to go", timeout: 5) { m.alert == nil && h.window.attachedSheet == nil }
            if m.alert != nil {
                m.alert = nil
                h.settle()
            }
        }

        /// Nothing is up over the main window: no warning, no alert, no sheet.
        func checkMainWindowClear(_ when: String) {
            h.settle(2)
            h.check(login.sheet == nil && m.shownLoginSheet == nil && m.alert == nil && m.sheet == nil && h.window.attachedSheet == nil,
                    "\(when): something is up over the main window: the alert \(m.alert ?? "none"), the warning "
                        + "\(String(describing: login.sheet?.warning)), the sheet \(String(describing: m.sheet))")
            if m.alert != nil { answerAlert(when) }
        }

        // MARK: Other windows and controls

        /// Puts a view of the app in a window of its own, as far from every display as the main one.
        func host<V: View>(_ view: V, size: NSSize) -> NSWindow {
            let window = FarWindow(contentRect: NSRect(origin: FarWindow.place, size: size), styleMask: [.titled, .closable],
                                   backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: view.environment(m))
            window.setFrameOrigin(FarWindow.place)
            window.orderFrontRegardless()
            extras.append(window)
            h.settle()
            window.contentView?.layoutSubtreeIfNeeded()
            return window
        }

        func nodes(in window: NSWindow) -> [AXNode] {
            guard let content = window.contentView else { return [] }
            h.settle(2)
            content.layoutSubtreeIfNeeded()
            return AXNode(o: content.superview ?? content).all()
        }

        /// Takes one of the scene's own windows away again.
        func remove(_ window: NSWindow) {
            window.orderOut(nil)
            extras.removeAll { $0 === window }
        }

        /// The switch drawn where a node says it is, in one of the scene's own windows.
        func switchControl(at frame: CGRect, in window: NSWindow) -> NSSwitch? {
            var all: [NSSwitch] = []
            func find(_ view: NSView) {
                if let control = view as? NSSwitch { all.append(control) }
                for inner in view.subviews { find(inner) }
            }
            if let content = window.contentView { find(content) }
            return all.first { window.convertToScreen($0.convert($0.bounds, to: nil)).intersects(frame) }
        }

        /// Types a name into the one field the sheet on the main window has, the way the field hears typing.
        func typeInSheet(_ text: String) -> Bool {
            var found: [NSTextField] = []
            func find(_ view: NSView) {
                if let field = view as? NSTextField, field.isEditable { found.append(field) }
                for inner in view.subviews { find(inner) }
            }
            if let content = h.window.attachedSheet?.contentView { find(content) }
            guard found.count == 1, let field = found.first else { return false }
            field.stringValue = text
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            h.settle(2)
            return true
        }

        /// The menu a secondary click on an account's row in the sidebar gives. The list is asked for it directly:
        /// no event is posted and no menu is shown.
        func sidebarMenu(_ name: String) -> NSMenu? {
            guard let outline = h.outline else { return nil }
            for row in 0..<outline.numberOfRows {
                guard let view = outline.rowView(atRow: row, makeIfNecessary: false),
                      AXNode(o: view).all().contains(where: { $0.texts.contains(name) })
                else { continue }
                let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
                guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                                     windowNumber: h.window.windowNumber, context: nil, eventNumber: 0,
                                                     clickCount: 1, pressure: 1)
                else { return nil }
                return outline.menu(for: event)
            }
            return nil
        }

        // MARK: The account underneath

        /// Makes an account's name mean another account, the way a load finds it after the folder was taken away
        /// and one with the same name was made: the kept reference gets another folder. No folder is touched.
        /// `m.loadNow()` puts the real reference back.
        @discardableResult
        func reuse(_ slug: String) -> Bool {
            guard var changed = m.loginReference(slug) else { return false }
            changed.folder = DirIdentity(device: changed.folder.device, inode: changed.folder.inode + 1)
            var table = m.loginReferences
            table[slug] = changed
            m.storeLoginReferences(table)
            return true
        }

        // MARK: Between the parts of a scene, and at its end

        /// Brings the login back to rest, whatever a part of a scene left behind, so the next part starts from
        /// nothing. When the part before went well there is nothing to do here.
        func rest() {
            tool.keepWork(false)
            tool.runKept()
            if login.sheet != nil { login.cancelSheet() }
            if login.state.isActive { login.cancel() }
            if login.state != .idle {
                let end = Date().addingTimeInterval(3)
                while Date() < end, login.state != .idle, login.state != .ended { h.settle(1) }
                login.close()
            }
            if m.sheet != nil { m.sheet = nil }
            if m.alert != nil { m.alert = nil }
            h.settle(2)
        }

        /// What every login scene ends on: the app was never activated and no window came near a display.
        func finish() {
            h.check(!NSApp.isActive, "the app was activated")
            h.check(offDisplay(h.window), "the test's window is on a display, at \(h.window.frame.origin)")
            h.check(windows.host.window.map(offDisplay) ?? true, "the login window is on a display")
            h.check(extras.allSatisfy(offDisplay), "one of the scene's windows is on a display")
        }

        func cleanup() {
            rest()
            windows.host.close()
            for window in extras { window.orderOut(nil) }
            h.cleanup()
        }
    }

    // MARK: Running the scenes

    static func runLoginScene(_ scene: LoginScene) {
        switch scene {
        case .loginLink: loginLink()
        case .loginCode: loginCode()
        case .loginSwitchOff: loginSwitchOff()
        case .loginWarnings: loginWarnings()
        case .loginChanged: loginChanged()
        case .loginOldRows: loginOldRows()
        case .loginNow: loginNow()
        case .loginNotice: loginNotice()
        case .loginQuitMenuBarOn: loginQuit(menuBarOn: true)
        case .loginQuitMenuBarOff: loginQuit(menuBarOn: false)
        case .loginLastWindow: loginLastWindow()
        case .loginRemove: loginRemove()
        }
    }

    /// The rig of a scene, or nil with a failure written down when the demo data could not be made.
    static func loginRig(_ scene: LoginScene, _ s: DemoScenario, plugins: PluginDemoScene? = nil,
                         capabilities: AccountLoginCapabilities = LoginMade.capabilities) -> LoginRig? {
        do {
            let rig = try LoginRig(scene, s, plugins: plugins, capabilities: capabilities)
            guard rig.m.input != nil else {
                rig.h.fail("didn't load")
                rig.cleanup()
                return nil
            }
            return rig
        } catch {
            failures.append("[\(scene.rawValue)] couldn't build: \(error)")
            return nil
        }
    }
}
