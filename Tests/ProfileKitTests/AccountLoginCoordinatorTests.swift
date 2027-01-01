import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// One timer the coordinator asked for, kept until the test's clock reaches it.
struct CoordTimer {
    var id: Int
    var at: TimeInterval
    var fire: @MainActor () -> Void
}

/// Every outside part of the login coordinator as a fake: a clock the test moves, two queues the test steps,
/// answers the test sets, and one ordered list of what was asked. Nothing here starts a program, opens a file or
/// waits.
final class CoordParts: @unchecked Sendable {   // every stored value is touched only while holding `lock`
    struct Box {
        // What the fakes answer.
        var take: AccountLoginTake?
        var target = AccountLoginProbe.Target.same
        var evidence: AccountLoginProbe.Evidence? = CoordParts.nothing
        /// Answers for the next readings, used before `target` and `evidence`.
        var readings: [AccountLoginProbe.Reading] = []
        var cliFound = true
        var sha: [Identity.Tool: String] = [.claude: CoordParts.sha(.claude), .codex: CoordParts.sha(.codex)]
        var cliInode: UInt64 = 77
        var cliUnchanged = true
        var switchOn = true
        var machine = CoordParts.machine
        var turns = true
        var startFailure: AccountLoginRunner.Failure?
        var stopConfirms = true
        var browserOpens = true
        /// Runs inside the fake start, after the tool was created paused and before it is asked to go on.
        var onStart: (@Sendable () -> Void)?
        // What happened.
        var trace: [String] = []
        var offJobs: [@Sendable () -> Void] = []
        var mainJobs: [@MainActor @Sendable () -> Void] = []
        var now: TimeInterval = 1000
        var timers: [CoordTimer] = []
        var timerCount = 0
        var launches: [AccountLoginLaunch] = []
        var addresses: [URL] = []
        var browserClosed: [@MainActor () -> Void] = []
        var titles: [String] = []
        var windowClosed: [@MainActor () -> Void] = []
        var terminals: [AccountLoginTerminal] = []
        var refusals: [String] = []
        var replies = 0
    }

    let relay = AccountLoginRelayStandIn(confirms: [true])
    private let lock = NSLock()
    private var box = Box()

    func with<T>(_ body: (inout Box) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&box)
    }

    subscript<T>(_ key: WritableKeyPath<Box, T>) -> T {
        get { with { $0[keyPath: key] } }
        set { with { $0[keyPath: key] = newValue } }
    }

    func note(_ what: String) {
        with { $0.trace.append(what) }
    }

    static let nothing = AccountLoginProbe.Evidence(keychain: .notThere, file: .notThere, settings: .plain)
    static let special = AccountLoginProbe.Evidence(keychain: .notThere, file: .notThere, settings: .special)
    static let both = AccountLoginProbe.Evidence(keychain: .there, file: .there, settings: .plain)

    /// A new login where this tool keeps one, and nothing anywhere else.
    static func loggedIn(_ tool: Identity.Tool) -> AccountLoginProbe.Evidence {
        (tool == .codex || tool == .grok)
            ? AccountLoginProbe.Evidence(keychain: .notThere, file: .there, settings: .plain)
            : AccountLoginProbe.Evidence(keychain: .there, file: .notThere, settings: .plain)
    }

    static func sha(_ tool: Identity.Tool) -> String {
        AccountLoginCapabilities.builtIn.clis.first { $0.tool == tool }?.sha256 ?? ""
    }

    static var machine: AccountLoginCapabilities.Machine {
        let window = AccountLoginCapabilities.builtIn.windows[0]
        return AccountLoginCapabilities.Machine(macOSMajor: window.macOSMajor, browser: window.browser,
                                                browserMajor: window.browserMajor)
    }

    static func ref(_ tool: Identity.Tool, slug: String = "work") -> AccountRef {
        AccountRef(slug: slug, tool: tool, isDefault: false, recordedPath: "/fake/\(slug)", realPath: "/fake/\(slug)",
                   folder: DirIdentity(device: 1, inode: 100 + UInt64(slug.utf8.count)))
    }

    static var link: AccountLoginLink? {
        AccountLoginLinkPolicyTests.policy.accept(Array(AccountLoginLinkPolicyTests.link().utf8))
    }

    /// The tool's program as the fake finds it now.
    func cliNow(_ tool: Identity.Tool) -> CLIIdentity {
        with { box in
            CLIIdentity(realPath: "/fake/bin/\(tool)", device: 1, inode: box.cliInode, size: 100, modifiedSeconds: 5,
                        modifiedNanoseconds: 0, sha256: box.sha[tool] ?? "")
        }
    }

    func hold() -> AccountLoginHold {
        AccountLoginHold(
            turnIntoAttempt: {
                self.note("lock.turn")
                return self.with { $0.turns }
            },
            start: { self.start($0) },
            removeRecord: {
                self.note("record.remove")
                return true
            },
            release: { self.note("lock.release") })
    }

    /// The runner's start: the tool is created paused, and goes on only if the coordinator still allows it.
    func start(_ launch: AccountLoginLaunch) -> Result<AccountLoginRunning, AccountLoginRunner.Failure> {
        note("tool.start")
        with { $0.launches.append(launch) }
        if let hook = with({ $0.onStart }) { hook() }
        if let failure = with({ $0.startFailure }) { return .failure(failure) }
        guard launch.mayResume() else {
            note("tool.killedPaused")
            return .failure(AccountLoginRunner.Failure(step: .calledOff, ending: .confirmedGone,
                                                       recordRemains: false))
        }
        note("tool.resumed")
        return .success(AccountLoginRunning(
            tool: AccountLoginRelayServer.Tool(pid: 4242, group: 4242, started: 7),
            stop: {
                self.note("tool.stop")
                return self.with { $0.stopConfirms }
            }))
    }

    var deps: AccountLoginDeps {
        AccountLoginDeps(
            offMain: { job in self.with { $0.offJobs.append(job) } },
            onMain: { job in self.with { $0.mainJobs.append(job) } },
            now: { self.with { $0.now } },
            after: { delay, fire in
                let id = self.with { box -> Int in
                    box.timerCount += 1
                    box.timers.append(CoordTimer(id: box.timerCount, at: box.now + delay, fire: fire))
                    return box.timerCount
                }
                return AccountLoginTimer(cancel: { self.with { $0.timers.removeAll { $0.id == id } } })
            },
            takeLock: {
                self.note("lock.take")
                return self.with { $0.take } ?? .taken(self.hold())
            },
            target: { _ in
                self.note("target")
                return self.with { $0.target }
            },
            reading: { _ in
                self.note("reading")
                return self.with { box in
                    if !box.readings.isEmpty { return box.readings.removeFirst() }
                    return AccountLoginProbe.Reading(target: box.target,
                                                     evidence: box.target == .same ? box.evidence : nil)
                }
            },
            cli: { tool in
                self.note("cli")
                return self.with { $0.cliFound } ? self.cliNow(tool) : nil
            },
            cliUnchanged: { _, _ in
                self.note("cli.unchanged")
                return self.with { $0.cliUnchanged }
            },
            switchOn: { self.with { $0.switchOn } },
            machine: { self.with { $0.machine } },
            capabilities: .builtIn,
            openRelay: { current, result in
                self.note("relay.open")
                guard let opened = self.relay.opener(current, result) else { return nil }
                return AccountLoginRelay(
                    relay: opened.relay, folder: opened.folder,
                    tool: { tool in
                        self.note("relay.tool")
                        opened.tool(tool)
                    },
                    confirm: {
                        self.note("relay.confirm")
                        return opened.confirm()
                    },
                    close: {
                        self.note("relay.close")
                        opened.close()
                    },
                    removeFolder: {
                        self.note("relay.removeFolder")
                        return opened.removeFolder()
                    })
            },
            openBrowser: { address, closed in
                self.note("browser.open")
                guard self.with({ $0.browserOpens }) else { return nil }
                self.with { box in
                    box.addresses.append(address)
                    box.browserClosed.append(closed)
                }
                return AccountLoginBrowser(close: { self.note("browser.close") })
            },
            showWindow: { title, closed in
                self.note("window.show")
                self.with { box in
                    box.titles.append(title)
                    box.windowClosed.append(closed)
                }
            },
            closeWindow: { self.note("window.close") },
            openTerminal: { request in
                self.note("terminal")
                self.with { $0.terminals.append(request) }
            },
            showRefusal: { text in
                self.note("refusal")
                self.with { $0.refusals.append(text) }
            })
    }

    /// Runs the oldest job that waits for the background. False if none waits.
    @discardableResult
    func stepOff() -> Bool {
        let job = with { box -> (@Sendable () -> Void)? in box.offJobs.isEmpty ? nil : box.offJobs.removeFirst() }
        guard let job else { return false }
        job()
        return true
    }

    /// Runs the oldest job that waits for the main thread. False if none waits.
    @MainActor @discardableResult
    func stepMain() -> Bool {
        let job = with { box -> (@MainActor @Sendable () -> Void)? in
            box.mainJobs.isEmpty ? nil : box.mainJobs.removeFirst()
        }
        guard let job else { return false }
        job()
        return true
    }

    /// Takes the oldest job that waits for the background without running it, so a test can let it answer late.
    func takeOff() -> (@Sendable () -> Void)? {
        with { $0.offJobs.isEmpty ? nil : $0.offJobs.removeFirst() }
    }

    /// Takes the oldest job that waits for the main thread without running it, so a test can deliver it late or
    /// more than once.
    func takeMain() -> (@MainActor @Sendable () -> Void)? {
        with { $0.mainJobs.isEmpty ? nil : $0.mainJobs.removeFirst() }
    }

    /// Runs both queues until nothing waits. The clock does not move.
    @MainActor
    func settle() {
        var steps = 0
        while stepMain() || stepOff() {
            steps += 1
            // Work that keeps queueing more work would hang the tests; it is reported as a failure instead.
            guard steps < 10_000 else {
                Issue.record("queued work never came to an end")
                return
            }
        }
    }

    /// Moves the clock on and lets every timer that falls due go off, in the order of their times.
    @MainActor
    func advance(_ seconds: TimeInterval, settling: Bool = true) {
        let end = with { $0.now } + seconds
        var fired = 0
        while true {
            let due = with { box -> CoordTimer? in
                guard let next = box.timers.filter({ $0.at <= end }).min(by: { $0.at < $1.at }) else { return nil }
                box.now = max(box.now, next.at)
                box.timers.removeAll { $0.id == next.id }
                return next
            }
            guard let due else { break }
            fired += 1
            // A timer that is set again for a time already past would go off for ever; that is a failure, not a hang.
            guard fired < 1_000 else {
                Issue.record("a timer kept going off without the clock moving on")
                break
            }
            due.fire()
            if settling { settle() }
        }
        with { $0.now = end }
    }

    /// The Mac slept: the clock moves on, and no timer goes off.
    func sleep(_ seconds: TimeInterval) {
        with { $0.now += seconds }
    }

    /// The person closes the browser window.
    @MainActor
    func closeBrowser() {
        with { $0.browserClosed.last }?()
    }

    /// The person closes the login window.
    @MainActor
    func closeWindow() {
        with { $0.windowClosed.last }?()
    }
}

/// One coordinator on fake parts, with the steps the tests repeat.
@MainActor
struct CoordRig {
    typealias Press = AccountLoginCoordinator.Press
    typealias State = AccountLoginCoordinator.State

    let parts = CoordParts()
    let c: AccountLoginCoordinator
    let ref: AccountRef
    let name = "Work"

    static let active: [State] = [.starting, .waitingForLinkOrCode, .browserOpen, .waitingForCLI]

    init(_ tool: Identity.Tool = .claude) {
        c = AccountLoginCoordinator(parts.deps)
        ref = CoordParts.ref(tool)
    }

    var tool: Identity.Tool { ref.tool }
    var result: String? { c.window?.end?.result }
    var stateLine: String? { c.window?.end?.stateLine }
    var buttons: [AccountLoginWindow.Button]? { c.window?.buttons }
    var trace: [String] { parts[\.trace] }
    var refusals: [String] { parts[\.refusals] }
    var terminals: [AccountLoginTerminal] { parts[\.terminals] }
    var replies: Int { parts[\.replies] }
    var addresses: [String] { parts[\.addresses].map(\.absoluteString) }

    func press(_ press: Press = .logIn) {
        c.press(press, reference: ref, name: name)
    }

    /// A press and everything that follows from it without anything else happening.
    func decide(_ press: Press = .logIn) {
        self.press(press)
        parts.settle()
    }

    func toStarting() {
        press()
        parts.stepOff()
        parts.stepMain()
    }

    func toWaiting() {
        toStarting()
        parts.stepOff()
        parts.stepMain()
    }

    /// The tool hands over what the browser window needs: Claude Code its link, Codex its lines with the code.
    func handOver() {
        if tool == .codex {
            parts[\.launches].last?.output(Data(AccountLoginPromptTests.text().utf8))
        } else if let link = CoordParts.link {
            _ = parts.relay.hand(.link(link))
        }
    }

    func toBrowser() {
        toWaiting()
        handOver()
        parts.settle()
    }

    func to(_ state: State) {
        switch state {
        case .starting: toStarting()
        case .waitingForLinkOrCode: toWaiting()
        case .browserOpen: toBrowser()
        case .waitingForCLI:
            toBrowser()
            parts.closeBrowser()
        case .idle, .deciding, .stopping, .ended: break
        }
    }

    /// The tool ends by itself.
    func toolEnds(_ how: StreamedEnd.How = .exited(0), groupGone: Bool = true) {
        parts[\.launches].last?.ended(StreamedEnd(how: how, groupGone: groupGone))
    }

    /// From now on a reading shows the login this tool makes.
    func logsIn() {
        parts[\.evidence] = CoordParts.loggedIn(tool)
    }

    func quit() {
        c.quit { [parts] in parts.with { $0.replies += 1 } }
    }

    func text(_ failure: AccountLoginFailure) -> String {
        AccountLoginText.failure(failure, tool: tool, account: name)
    }

    /// The Terminal request for a checked login of this account.
    func checked(_ agreed: AccountLoginState) -> AccountLoginTerminal {
        .login(ref: ref, name: name, cli: parts.cliNow(tool), agreed: agreed)
    }

    func count(_ what: String) -> Int {
        trace.filter { $0 == what }.count
    }

    /// What was asked after the last time `marker` was.
    func tail(after marker: String) -> [String] {
        guard let at = trace.lastIndex(of: marker) else { return trace }
        return Array(trace[(at + 1)...])
    }
}

/// The login coordinator on fake parts only: no program, no lock file, no browser, no Keychain and no waiting.
/// The tests move the clock and step the two queues themselves, so they decide the order in which things arrive.
@Suite @MainActor struct AccountLoginCoordinatorTests {
    typealias Ending = AccountLoginEnding
    typealias Evidence = AccountLoginProbe.Evidence
    typealias Reading = AccountLoginProbe.Reading

    static let decision = ["lock.take", "target", "cli", "reading"]
    static let claudeStart = ["window.show", "reading", "cli.unchanged", "lock.turn", "relay.open", "tool.start",
                              "tool.resumed", "relay.tool"]
    static let codexStart = ["window.show", "reading", "cli.unchanged", "lock.turn", "tool.start", "tool.resumed"]

    // MARK: The pure rules

    static func facts(_ tool: Identity.Tool, _ change: (inout Ending.Facts) -> Void = { _ in }) -> Ending.Facts {
        var facts = Ending.Facts(tool: tool, reason: .exited(.exited(0)), browserShown: true, confirmedGone: true,
                                 before: CoordParts.nothing,
                                 snapshot: Reading(target: .same, evidence: CoordParts.loggedIn(tool)))
        change(&facts)
        return facts
    }

    @Test func aLoginCountsAsFinishedOnlyWhenEverythingAgrees() {
        for tool in [Identity.Tool.claude, .codex] {
            #expect(Ending.decide(Self.facts(tool)) == .finished)
        }
        #expect(Ending.decide(Self.facts(.antigravity)) == .failed(.notConfirmed))
    }

    @Test func eachMissingConditionAloneKeepsALoginFromCountingAsFinished() {
        for tool in [Identity.Tool.claude, .codex] {
            func ending(_ change: (inout Ending.Facts) -> Void) -> Ending { Ending.decide(Self.facts(tool, change)) }
            func snapshot(_ evidence: Evidence?) -> Ending {
                ending { $0.snapshot = Reading(target: .same, evidence: evidence) }
            }
            let mine = CoordParts.loggedIn(tool)
            // The browser window was never shown, or the tool did not end with status 0.
            #expect(ending { $0.browserShown = false } == .failed(.stoppedEarly))
            #expect(ending { $0.reason = .exited(.exited(1)) } == .failed(.stoppedEarly))
            #expect(ending { $0.reason = .exited(.signaled(15)) } == .failed(.stoppedEarly))
            #expect(ending { $0.reason = .exited(.lost) } == .failed(.stoppedEarly))
            // The store this tool uses holds nothing new.
            #expect(snapshot(CoordParts.nothing) == .failed(.notConfirmed))
            #expect(snapshot(CoordParts.loggedIn(tool == .codex ? .claude : .codex)) == .failed(.notConfirmed))
            // The other store holds something too.
            #expect(snapshot(CoordParts.both) == .failed(.notConfirmed))
            // An answer that is not exact.
            var loose = mine
            if tool == .codex { loose.keychain = .cantTell } else { loose.file = .cantTell }
            #expect(snapshot(loose) == .failed(.notConfirmed))
            var unread = mine
            unread.settings = .cantTell
            #expect(snapshot(unread) == .failed(.notConfirmed))
            #expect(snapshot(nil) == .failed(.notConfirmed))
            // The settings became special.
            var changed = mine
            changed.settings = .special
            #expect(snapshot(changed) == .failed(.notConfirmed))
            // What was there before was not "no login", or was never read.
            #expect(ending { $0.before = mine } == .failed(.notConfirmed))
            #expect(ending { $0.before = CoordParts.special } == .failed(.notConfirmed))
            #expect(ending { $0.before = .unknown } == .failed(.notConfirmed))
            #expect(ending { $0.before = nil } == .failed(.notConfirmed))
            // The tool is not confirmed gone.
            #expect(ending { $0.confirmedGone = false } == .failed(.stopUnconfirmed))
            // The account is no longer the one that was checked.
            #expect(ending { $0.snapshot = Reading(target: .changed, evidence: nil) } == .failed(.folderChanged))
            #expect(ending { $0.snapshot = Reading(target: .unusable(.pathFails), evidence: nil) }
                == .failed(.folderChanged))
            #expect(ending { $0.snapshot = Reading(target: .changed, evidence: mine) } == .failed(.folderChanged))
        }
    }

    @Test func everyOtherReasonSaysItsOwnSentenceAndAnUnconfirmedStopSaysItsOwnWhateverTheReason() {
        var reasons: [(Ending.Reason, Ending)] = [(.cancelled, .cancelled), (.quit, .cancelled)]
        for failure in AccountLoginFailure.allCases { reasons.append((.failed(failure), .failed(failure))) }
        for (reason, expected) in reasons {
            for evidence in [CoordParts.nothing, CoordParts.loggedIn(.claude), .unknown] {
                let confirmed = Self.facts(.claude) {
                    $0.reason = reason
                    $0.snapshot = Reading(target: .same, evidence: evidence)
                }
                #expect(Ending.decide(confirmed) == expected)
                var unconfirmed = confirmed
                unconfirmed.confirmedGone = false
                #expect(Ending.decide(unconfirmed) == .failed(.stopUnconfirmed))
            }
        }
        #expect(Ending.decide(Self.facts(.claude) { $0.confirmedGone = false }) == .failed(.stopUnconfirmed))
    }

    @Test func theEndScreenButtonsFollowTheirRule() {
        let states: [AccountLoginState?] = [.noLogin, .hasLogin, .cantTell, .specialSettings, nil]
        for confirmed in [true, false] {
            for same in [true, false] {
                for quitting in [true, false] {
                    for state in states {
                        let buttons = Ending.buttons(confirmedGone: confirmed, referenceSame: same,
                                                     quitting: quitting, snapshot: state)
                        let terminal = confirmed && same && !quitting
                        #expect(buttons.openTerminal == terminal)
                        #expect(buttons.tryAgain == (terminal && state == .noLogin))
                    }
                }
            }
        }
        let all = Ending.buttons(confirmedGone: true, referenceSame: true, quitting: false, snapshot: .noLogin)
        #expect(all == Ending.Buttons(openTerminal: true, tryAgain: true))
        #expect(all.shown == [.close, .openTerminal, .tryAgain])
        #expect(Ending.buttons(confirmedGone: true, referenceSame: true, quitting: false, snapshot: .hasLogin).shown
            == [.close, .openTerminal])
        #expect(Ending.buttons(confirmedGone: false, referenceSame: true, quitting: false, snapshot: .noLogin)
            == .none)
        #expect(Ending.buttons(confirmedGone: true, referenceSame: false, quitting: false, snapshot: .noLogin)
            == .none)
        #expect(Ending.buttons(confirmedGone: true, referenceSame: true, quitting: true, snapshot: .noLogin)
            == .none)
        #expect(Ending.Buttons.none.shown == [.close])
        #expect(AccountLoginWindow.Button.close.title == "Close")
        #expect(AccountLoginWindow.Button.cancel.title == "Cancel")
        #expect(AccountLoginWindow.Button.openTerminal.title == "Open Terminal")
        #expect(AccountLoginWindow.Button.tryAgain.title == "Try Again")
    }

    @Test func theResultSentenceAndTheStateLineComeFromTheFixedTexts() {
        #expect(Ending.finished.text(tool: .codex, account: "Work") == AccountLoginText.finished(.codex))
        #expect(Ending.cancelled.text(tool: .claude, account: "Work") == "The login was cancelled.")
        for failure in AccountLoginFailure.allCases {
            #expect(Ending.failed(failure).text(tool: .claude, account: "Work")
                == AccountLoginText.failure(failure, tool: .claude, account: "Work"))
        }
        let none = Reading(target: .same, evidence: CoordParts.nothing)
        let gone = Reading(target: .changed, evidence: CoordParts.nothing)
        let unread = Reading(target: .same, evidence: nil)
        #expect(Ending.state(none) == .noLogin)
        #expect(Ending.state(Reading(target: .same, evidence: CoordParts.loggedIn(.codex))) == .hasLogin)
        #expect(Ending.state(Reading(target: .same, evidence: CoordParts.special)) == .specialSettings)
        #expect(Ending.state(unread) == .cantTell)
        #expect(Ending.state(gone) == nil)
        #expect(Ending.state(Reading(target: .unusable(.pathFails), evidence: nil)) == nil)
        #expect(Ending.stateLine(none) == AccountLoginText.stateLine(.noLogin))
        #expect(Ending.stateLine(unread) == AccountLoginText.stateLine(.cantTell))
        #expect(Ending.stateLine(gone) == AccountLoginText.stateLine(nil))
    }

    @Test func lockAnswersAccountChecksAndTimesReadAsTheRulesExpect() {
        #expect(Ending.lock(.taken(CoordParts().hold())) == .taken)
        #expect(Ending.lock(.heldHere(.attempt)) == .ownAttempt)
        #expect(Ending.lock(.heldHere(.decision)) == .failed)
        #expect(Ending.lock(.heldHere(.removal)) == .failed)
        #expect(Ending.lock(.anotherCopy) == .anotherCopy)
        #expect(Ending.lock(.leftoverProcess) == .leftoverProcess)
        #expect(Ending.lock(.damagedRecord) == .damagedRecord)
        #expect(Ending.lock(.failed) == .failed)
        #expect(Ending.target(.same) == .same)
        #expect(Ending.target(.changed) == .changed)
        #expect(Ending.target(.unusable(.registryUnreadable)) == .unusable)
        #expect(Ending.limit(.claude) == 600)
        #expect(Ending.limit(.codex) == 900)
        #expect(Ending.stepTime(.claude) == 30)
        #expect(Ending.stepTime(.codex) == 60)
        #expect(Ending.afterBrowserClosed == 30)
        #expect(Ending.quitWait == 5)
    }

    @Test func theSharedFlagsKnowOnlyTheCurrentAttemptAndNothingOnceQuitting() {
        let flags = AccountLoginFlags()
        #expect(!flags.isQuitting)
        #expect(!flags.isCurrent(0))
        #expect(!flags.isCurrent(3))
        flags.begin(3, awaitingLink: true)
        #expect(flags.isCurrent(3))
        #expect(!flags.isCurrent(2))
        #expect(flags.wantsLink(3))
        #expect(!flags.wantsLink(2))
        flags.linkArrived(2)
        #expect(flags.wantsLink(3))
        flags.linkArrived(3)
        #expect(!flags.wantsLink(3))
        flags.toolHasEnded(2)
        #expect(!flags.hasToolEnded(3))
        flags.toolHasEnded(3)
        #expect(flags.hasToolEnded(3))
        #expect(!flags.hasToolEnded(2))
        flags.end(2)
        #expect(flags.isCurrent(3))
        flags.end(3)
        #expect(!flags.isCurrent(3))
        #expect(!flags.hasToolEnded(3))
        flags.begin(4, awaitingLink: true)
        #expect(!flags.hasToolEnded(4))
        #expect(flags.isCurrent(4))
        flags.setQuitting()
        #expect(flags.isQuitting)
        #expect(!flags.isCurrent(4))
        #expect(!flags.wantsLink(4))
    }

    // MARK: Presses that are refused

    @Test func aPressWithoutAReferenceIsRefusedAndNothingElseHappens() {
        for press in AccountLoginCoordinator.Press.allCases {
            let r = CoordRig()
            r.c.press(press, reference: nil, name: "Work")
            r.parts.settle()
            #expect(r.refusals == [AccountLoginText.failure(.folderUnknown, tool: .claude, account: "Work")])
            #expect(r.trace == ["refusal"])
            #expect(r.c.state == .idle)
            #expect(r.c.window == nil && r.c.sheet == nil)
        }
    }

    @Test func eachAnswerAboutTheLockRefusesWithItsOwnSentenceAndAsksNothingFurther() {
        let answers: [(AccountLoginTake, AccountLoginFailure)] = [
            (.heldHere(.attempt), .finishFirst), (.anotherCopy, .anotherRunning),
            (.leftoverProcess, .stopUnconfirmed), (.damagedRecord, .damagedRecord), (.failed, .notSafe),
            (.heldHere(.removal), .notSafe), (.heldHere(.decision), .notSafe),
        ]
        for tool in Identity.Tool.allCases {
            for press in [AccountLoginCoordinator.Press.logIn, .logInNow] {
                for (take, failure) in answers {
                    let r = CoordRig(tool)
                    r.parts[\.take] = take
                    r.decide(press)
                    #expect(r.refusals == [r.text(failure)])
                    #expect(r.trace == ["lock.take", "refusal"])
                    #expect(r.c.state == .idle)
                    #expect(r.c.window == nil && r.c.sheet == nil)
                }
            }
        }
    }

    @Test func aChangedOrUnusableAccountIsRefusedBeforeTheToolIsLookedFor() {
        for tool in Identity.Tool.allCases {
            for press in [AccountLoginCoordinator.Press.logIn, .logInNow] {
                let changed = CoordRig(tool)
                changed.parts[\.target] = .changed
                changed.decide(press)
                #expect(changed.refusals == [changed.text(.accountChanged)])
                #expect(changed.trace == ["lock.take", "target", "lock.release", "refusal"])

                let unusable = CoordRig(tool)
                unusable.parts[\.target] = .unusable(.pathFails)
                unusable.decide(press)
                #expect(unusable.refusals == [unusable.text(.folderUnknown)])
                #expect(unusable.trace == ["lock.take", "target", "lock.release", "refusal"])
            }
        }
    }

    @Test func anAccountThatChangesBetweenTheCheckAndTheReadingIsRefused() {
        let r = CoordRig()
        r.parts[\.readings] = [Reading(target: .changed, evidence: nil)]
        r.decide()
        #expect(r.refusals == [r.text(.accountChanged)])
        #expect(r.trace == Self.decision + ["lock.release", "refusal"])
        #expect(r.c.sheet == nil && r.c.window == nil)
    }

    @Test func aMissingToolIsRefusedBeforeAnythingIsRead() {
        for tool in [Identity.Tool.claude, .codex] {
            for press in [AccountLoginCoordinator.Press.logIn, .logInNow] {
                let r = CoordRig(tool)
                r.parts[\.cliFound] = false
                r.decide(press)
                #expect(r.refusals == [r.text(.cliMissing)])
                #expect(r.trace == ["lock.take", "target", "cli", "lock.release", "refusal"])
            }
        }
    }

    @Test func aSecondPressWhileADecisionIsInFlightIsDropped() {
        let r = CoordRig()
        r.parts[\.switchOn] = false
        r.press()
        #expect(r.c.state == .deciding)
        #expect(r.c.isBusy)
        for press in AccountLoginCoordinator.Press.allCases { r.press(press) }
        r.c.press(.logIn, reference: nil, name: "Work")
        #expect(r.parts[\.offJobs].count == 1)
        #expect(r.refusals.isEmpty)
        r.parts.settle()
        #expect(r.count("lock.take") == 1)
        #expect(r.terminals == [r.checked(.noLogin)])
    }

    @Test func aPressWhileAnAttemptRunsOrIsBeingStoppedSaysToFinishFirst() {
        let other = CoordParts.ref(.codex, slug: "other")
        for press in [AccountLoginCoordinator.Press.logIn, .logInNow] {
            let r = CoordRig()
            r.toBrowser()
            r.c.press(press, reference: other, name: "Other")
            r.parts.settle()
            let finishFirst = AccountLoginText.failure(.finishFirst, tool: .codex, account: "Work")
            #expect(r.refusals == [finishFirst])
            #expect(r.c.state == .browserOpen)
            r.c.cancel()
            #expect(r.c.state == .stopping)
            r.c.press(press, reference: other, name: "Other")
            #expect(r.refusals == [finishFirst, finishFirst])
            r.parts.settle()
            #expect(r.count("lock.take") == 1)
            #expect(r.terminals.isEmpty)
        }
    }

    // MARK: Warnings and Terminal

    @Test func eachStateThatIsNotNoLoginShowsItsWarningAndStartsNothing() {
        let rows: [(Identity.Tool, Evidence?, AccountLoginWarning)] = [
            (.claude, CoordParts.loggedIn(.claude), .claudeHasLogin), (.codex, CoordParts.loggedIn(.codex), .codexHasLogin),
            (.claude, .unknown, .cantTell), (.codex, nil, .cantTell),
            (.claude, CoordParts.special, .specialSettings), (.codex, CoordParts.special, .specialSettings),
        ]
        for (tool, evidence, warning) in rows {
            let r = CoordRig(tool)
            r.parts[\.evidence] = evidence
            r.decide()
            #expect(r.c.sheet?.warning == warning)
            #expect(r.c.sheet?.name == "Work")
            #expect(r.c.sheet?.reference == r.ref)
            #expect(r.c.sheet?.text == AccountLoginText.warning(warning))
            // The sheet does not hold the lock, and nothing was started or opened.
            #expect(r.trace == Self.decision + ["lock.release"])
            #expect(r.c.state == .idle)
            #expect(r.c.window == nil)
            #expect(!r.c.isBusy)
        }
    }

    @Test func openTerminalOnAWarningOpensTerminalWhenNothingChanged() {
        for tool in [Identity.Tool.claude, .codex] {
            let r = CoordRig(tool)
            r.logsIn()
            r.decide()
            #expect(r.c.sheet != nil)
            r.decide(.sheetTerminal)
            #expect(r.c.sheet == nil)
            #expect(r.terminals == [r.checked(.hasLogin)])
            #expect(r.trace == Self.decision + ["lock.release"] + Self.decision + ["lock.release", "terminal"])
            #expect(r.refusals.isEmpty)
            #expect(r.c.window == nil)
        }
    }

    @Test func openTerminalOnAWarningClosesTheSheetWhenTheStateChanged() {
        let changes: [Evidence?] = [CoordParts.nothing, .unknown, CoordParts.special]
        for evidence in changes {
            let r = CoordRig()
            r.logsIn()
            r.decide()
            r.parts[\.evidence] = evidence
            r.decide(.sheetTerminal)
            #expect(r.c.sheet == nil)
            #expect(r.terminals.isEmpty)
            #expect(r.refusals == [r.text(.accountChanged)])
            #expect(r.c.window == nil)
        }
    }

    @Test func openTerminalOnAWarningClosesTheSheetWhenTheToolChanged() {
        let inode = CoordRig()
        inode.logsIn()
        inode.decide()
        inode.parts[\.cliInode] = 78
        inode.decide(.sheetTerminal)
        #expect(inode.c.sheet == nil)
        #expect(inode.terminals.isEmpty)
        #expect(inode.refusals == [inode.text(.accountChanged)])

        let hash = CoordRig()
        hash.logsIn()
        hash.decide()
        hash.parts[\.sha] = [.claude: String(repeating: "0", count: 64)]
        hash.decide(.sheetTerminal)
        #expect(hash.c.sheet == nil)
        #expect(hash.terminals.isEmpty)
        #expect(hash.refusals == [hash.text(.accountChanged)])
    }

    @Test func openTerminalOnAWarningClosesTheSheetWhenTheReferenceChanged() {
        // The press brings another reference than the sheet was shown for.
        let pressed = CoordRig()
        pressed.logsIn()
        pressed.decide()
        let other = CoordParts.ref(.claude, slug: "other")
        pressed.c.press(.sheetTerminal, reference: other, name: "Other")
        pressed.parts.settle()
        #expect(pressed.c.sheet == nil)
        #expect(pressed.terminals.isEmpty)
        #expect(pressed.refusals == [AccountLoginText.failure(.accountChanged, tool: .claude, account: "Other")])
        #expect(pressed.count("lock.take") == 1)

        // The account itself is no longer what the reference says.
        let moved = CoordRig()
        moved.logsIn()
        moved.decide()
        moved.parts[\.target] = .changed
        moved.decide(.sheetTerminal)
        #expect(moved.c.sheet == nil)
        #expect(moved.terminals.isEmpty)
        #expect(moved.refusals == [moved.text(.accountChanged)])
    }

    @Test func openTerminalOnAWarningShowsARefusalOfItsOwnDecision() {
        let locked = CoordRig()
        locked.logsIn()
        locked.decide()
        locked.parts[\.take] = .anotherCopy
        locked.decide(.sheetTerminal)
        #expect(locked.c.sheet == nil)
        #expect(locked.terminals.isEmpty)
        #expect(locked.refusals == [locked.text(.anotherRunning)])

        let missing = CoordRig()
        missing.logsIn()
        missing.decide()
        missing.parts[\.cliFound] = false
        missing.decide(.sheetTerminal)
        #expect(missing.c.sheet == nil)
        #expect(missing.terminals.isEmpty)
        #expect(missing.refusals == [missing.text(.cliMissing)])

        let unusable = CoordRig()
        unusable.logsIn()
        unusable.decide()
        unusable.parts[\.target] = .unusable(.pathFails)
        unusable.decide(.sheetTerminal)
        #expect(unusable.terminals.isEmpty)
        #expect(unusable.refusals == [unusable.text(.folderUnknown)])
    }

    @Test func cancelOnAWarningOnlyClosesTheSheet() {
        let r = CoordRig()
        r.logsIn()
        r.decide()
        let before = r.trace
        r.c.cancelSheet()
        #expect(r.c.sheet == nil)
        // With no sheet showing, its button does nothing.
        r.decide(.sheetTerminal)
        #expect(r.trace == before)
        #expect(r.terminals.isEmpty)
        #expect(r.refusals.isEmpty)
    }

    @Test func cancelOnAWarningWinsOverThatSheetsOwnOpenTerminal() {
        for tool in [Identity.Tool.claude, .codex] {
            // "Open Terminal", then "Cancel" after the check has run and before its answer is looked at.
            let late = CoordRig(tool)
            late.logsIn()
            late.decide()
            #expect(late.c.sheet != nil)
            let shown = late.trace
            late.press(.sheetTerminal)
            #expect(late.c.state == .deciding)
            late.parts.stepOff()
            let answer = late.parts.takeMain()
            #expect(answer != nil)
            // The check would have opened Terminal: nothing changed since the sheet was shown.
            #expect(Array(late.trace[shown.count...]) == Self.decision + ["lock.release"])
            late.c.cancelSheet()
            #expect(late.c.sheet == nil)
            #expect(late.c.state == .deciding)
            answer?()
            late.parts.settle()
            #expect(late.terminals.isEmpty)
            #expect(late.refusals.isEmpty)
            #expect(late.c.sheet == nil)
            #expect(late.c.state == .idle)
            #expect(late.c.window == nil)
            #expect(!late.c.isBusy)
            // One decision ran for the press, and its lock was given back once.
            #expect(Array(late.trace[shown.count...]) == Self.decision + ["lock.release"])
            #expect(late.count("lock.take") == 2 && late.count("lock.release") == 2)

            // "Cancel" before the check has run at all.
            let early = CoordRig(tool)
            early.logsIn()
            early.decide()
            let before = early.trace
            early.press(.sheetTerminal)
            early.c.cancelSheet()
            early.parts.settle()
            #expect(early.terminals.isEmpty)
            #expect(early.refusals.isEmpty)
            #expect(early.c.sheet == nil)
            #expect(early.c.state == .idle)
            #expect(Array(early.trace[before.count...]) == Self.decision + ["lock.release"])

            // The check would have refused: after "Cancel" that is not said either.
            let changed = CoordRig(tool)
            changed.logsIn()
            changed.decide()
            changed.parts[\.evidence] = CoordParts.nothing
            changed.press(.sheetTerminal)
            changed.parts.stepOff()
            changed.c.cancelSheet()
            changed.parts.settle()
            #expect(changed.terminals.isEmpty)
            #expect(changed.refusals.isEmpty)
            #expect(!changed.trace.contains("refusal") && !changed.trace.contains("terminal"))
            #expect(changed.c.sheet == nil)
            #expect(changed.c.state == .idle)
            #expect(changed.count("lock.take") == 2 && changed.count("lock.release") == 2)

            // After that the next press is a fresh one, and its sheet's "Open Terminal" still opens Terminal.
            late.decide()
            #expect(late.c.sheet != nil)
            late.decide(.sheetTerminal)
            #expect(late.c.sheet == nil)
            #expect(late.terminals == [late.checked(.hasLogin)])
            #expect(late.refusals.isEmpty)
        }
    }

    @Test func noLoginWithoutTheInAppRoadOpensTerminalThroughTheCheckedLogin() {
        // The switch is off; the tool is a build nobody checked; the browser window was not checked on this Mac.
        let changes: [(CoordParts) -> Void] = [
            { $0[\.switchOn] = false },
            { $0[\.sha] = [.claude: String(repeating: "1", count: 64), .codex: String(repeating: "2", count: 64)] },
            { $0[\.machine] = AccountLoginCapabilities.Machine(macOSMajor: 14, browser: "org.example", browserMajor: 1) },
            { $0[\.machine] = AccountLoginCapabilities.Machine(macOSMajor: nil, browser: nil, browserMajor: nil) },
        ]
        for tool in [Identity.Tool.claude, .codex] {
            for change in changes {
                let r = CoordRig(tool)
                change(r.parts)
                r.decide()
                #expect(r.terminals == [r.checked(.noLogin)])
                #expect(r.trace == Self.decision + ["lock.release", "terminal"])
                #expect(r.c.window == nil && r.c.sheet == nil)
                #expect(r.c.state == .idle)
            }
        }
    }

    @Test func antigravityOpensPlainTerminalAndReadsNothingAboutALogin() {
        for evidence in [CoordParts.nothing, CoordParts.both, .unknown] {
            let r = CoordRig(.antigravity)
            r.parts[\.evidence] = evidence
            r.decide()
            #expect(r.trace == ["lock.take", "target", "lock.release", "terminal"])
            #expect(r.terminals == [.plain(ref: r.ref, name: "Work")])
            #expect(r.c.sheet == nil && r.c.window == nil)
        }
        let now = CoordRig(.antigravity)
        now.decide(.logInNow)
        #expect(now.trace == ["lock.take", "target", "lock.release", "refusal"])
        #expect(now.refusals == [now.text(.logInNowSkipped)])
        #expect(now.terminals.isEmpty)
    }

    @Test func logInNowStartsInTheAppOrSaysItWasSkippedAndNeverOpensTerminalOrASheet() {
        for tool in [Identity.Tool.claude, .codex] {
            let starts = CoordRig(tool)
            starts.decide(.logInNow)
            #expect(starts.c.state == .waitingForLinkOrCode)
            #expect(starts.trace.contains("tool.resumed"))
            #expect(starts.terminals.isEmpty && starts.refusals.isEmpty)

            let rows: [(CoordParts) -> Void] = [
                { $0[\.evidence] = CoordParts.loggedIn(tool) },
                { $0[\.evidence] = .unknown },
                { $0[\.evidence] = CoordParts.special },
                { $0[\.switchOn] = false },
                { $0[\.sha] = [:] },
                { $0[\.machine] = AccountLoginCapabilities.Machine(macOSMajor: nil, browser: nil, browserMajor: nil) },
            ]
            for row in rows {
                let r = CoordRig(tool)
                row(r.parts)
                r.decide(.logInNow)
                #expect(r.refusals == [r.text(.logInNowSkipped)])
                #expect(r.terminals.isEmpty)
                #expect(r.c.sheet == nil && r.c.window == nil)
                #expect(r.trace == Self.decision + ["lock.release", "refusal"])
            }
        }
    }

    // MARK: Both tools from start to end

    @Test func claudeCodeLogsInThroughTheRelay() throws {
        let r = CoordRig()
        r.toStarting()
        #expect(r.c.state == .starting)
        #expect(r.c.isBusy)
        #expect(r.c.windowIsUp)
        let window = try #require(r.c.window)
        #expect(window.title == "Log In — Work")
        #expect(window.reference == r.ref)
        #expect(window.name == "Work")
        #expect(window.lines == [AccountLoginText.whichAccount("Work"), AccountLoginText.checkBrowser])
        #expect(window.hint == AccountLoginText.hint(.claude))
        #expect(window.code == nil)
        #expect(window.codeLines == nil)
        #expect(window.end == nil)
        #expect(window.buttons == [.cancel, .openTerminal])
        #expect(r.parts[\.titles] == ["Log In — Work"])

        r.parts.stepOff()
        r.parts.stepMain()
        #expect(r.c.state == .waitingForLinkOrCode)
        let launch = try #require(r.parts[\.launches].first)
        #expect(launch.ref == r.ref)
        #expect(launch.cli == r.parts.cliNow(.claude))
        #expect(launch.relay != nil)
        #expect(launch.attemptFolder == r.parts.relay.folder)
        #expect(launch.mayResume())
        #expect(r.parts.relay.tool?.pid == 4242)
        #expect(r.parts.relay.asksCurrent() == true)

        r.handOver()
        r.parts.settle()
        #expect(r.c.state == .browserOpen)
        #expect(r.addresses == [AccountLoginLinkPolicyTests.link()])
        // The attempt has its link: a second one is not wanted.
        #expect(r.parts.relay.asksCurrent() == false)
        #expect(r.c.window?.buttons == [.cancel, .openTerminal])

        r.logsIn()
        r.toolEnds()
        r.parts.stepMain()
        #expect(r.c.state == .stopping)
        #expect(r.c.isBusy)
        #expect(r.buttons == [])
        #expect(r.c.window?.end == nil)
        #expect(!launch.mayResume())
        r.parts.settle()
        #expect(r.c.state == .ended)
        #expect(!r.c.isBusy)
        #expect(r.c.windowIsUp)
        #expect(r.result == AccountLoginText.finished(.claude))
        #expect(r.stateLine == AccountLoginText.stateLine(.hasLogin))
        #expect(r.buttons == [.close, .openTerminal])
        #expect(r.trace == Self.decision + Self.claudeStart + [
            "relay.confirm", "target", "browser.open",
            "browser.close", "relay.close", "reading", "relay.removeFolder", "record.remove", "lock.release",
        ])
        #expect(r.refusals.isEmpty && r.terminals.isEmpty)

        r.c.close()
        #expect(r.c.window == nil)
        #expect(!r.c.windowIsUp)
        #expect(r.c.state == .idle)
        #expect(r.trace.last == "window.close")
    }

    @Test func codexLogsInWithItsCodeOnOrneticsOwnAddress() throws {
        let r = CoordRig(.codex)
        r.toWaiting()
        #expect(r.c.window?.hint == AccountLoginText.hint(.codex))
        let launch = try #require(r.parts[\.launches].first)
        #expect(launch.relay == nil)
        #expect(launch.attemptFolder == nil)
        let bytes = Array(AccountLoginPromptTests.text().utf8)
        let cut = bytes.count / 2
        launch.output(Data(bytes[..<cut]))
        r.parts.settle()
        #expect(r.c.state == .waitingForLinkOrCode)
        #expect(r.c.window?.code == nil)
        launch.output(Data(bytes[cut...]))
        r.parts.stepMain()
        // The code is not in the window before the browser window is.
        #expect(r.c.window?.code == nil)
        r.parts.settle()
        #expect(r.c.state == .browserOpen)
        #expect(r.addresses == ["https://auth.openai.com/codex/device"])
        #expect(r.c.window?.code?.shown() == AccountLoginPromptTests.code)
        #expect(r.c.window?.codeLines?.before == AccountLoginText.enterCode)
        #expect(r.c.window?.codeLines?.after == AccountLoginText.onlyIfYouStarted)
        // What Codex says after its code is read and thrown away.
        launch.output(Data("Still waiting for the browser.\n".utf8))
        r.parts.settle()
        r.parts.advance(5)
        #expect(r.c.state == .browserOpen)

        r.logsIn()
        r.toolEnds()
        r.parts.stepMain()
        #expect(r.c.state == .stopping)
        #expect(r.c.window?.code == nil)
        r.parts.settle()
        #expect(r.result == AccountLoginText.finished(.codex))
        #expect(r.stateLine == AccountLoginText.stateLine(.hasLogin))
        #expect(r.buttons == [.close, .openTerminal])
        #expect(r.c.window?.code == nil)
        #expect(r.trace == Self.decision + Self.codexStart + [
            "target", "browser.open", "browser.close", "reading", "record.remove", "lock.release",
        ])
    }

    @Test func theCodeHasNoTextFormInTheWindowContent() throws {
        let r = CoordRig(.codex)
        r.toBrowser()
        let window = try #require(r.c.window)
        #expect(window.code != nil)
        #expect(!String(describing: window).contains(AccountLoginPromptTests.code))
        #expect(!String(reflecting: window).contains(AccountLoginPromptTests.code))
        #expect(!String(reflecting: r.c.window as Any).contains(AccountLoginPromptTests.code))
    }

    @Test func theCodeLeavesTheWindowTheMomentTheAttemptLeavesItsActiveStates() {
        let leaves: [(CoordRig) -> Void] = [
            { $0.c.cancel() },
            { $0.press(.windowTerminal) },
            { $0.quit() },
            { $0.parts.advance(900, settling: false) },
            { r in
                r.toolEnds(.exited(1))
                r.parts.stepMain()
            },
            { r in
                r.parts.closeBrowser()
                r.parts.advance(30, settling: false)
            },
        ]
        for leave in leaves {
            let r = CoordRig(.codex)
            r.toBrowser()
            #expect(r.c.window?.code != nil)
            leave(r)
            #expect(r.c.state == .stopping)
            #expect(r.c.window?.code == nil)
            #expect(r.c.window?.codeLines == nil)
            r.parts.settle()
            #expect(r.c.window?.code == nil)
        }
    }

    // MARK: Each failure

    /// The attempt ended with this failure on its end screen, and stopping gave everything back.
    func expectFailure(_ r: CoordRig, _ failure: AccountLoginFailure) {
        r.parts.settle()
        #expect(r.c.state == .ended)
        #expect(r.result == r.text(failure))
        #expect(r.count("lock.release") == 1)
        #expect(r.refusals.isEmpty)
        #expect(r.terminals.isEmpty)
    }

    @Test func aRelayOrAToolThatCannotBeStartedSaysTheLoginCouldNotStart() {
        let relay = CoordRig()
        relay.parts.relay.script(opens: false)
        relay.decide()
        expectFailure(relay, .couldNotStart)
        // Only what was acquired is given back: there is no relay, no tool and no record.
        #expect(relay.tail(after: "relay.open") == ["reading", "lock.release"])

        for step in [AccountLoginRunner.Step.launch, .record, .resume] {
            let tool = CoordRig()
            tool.parts[\.startFailure] = AccountLoginRunner.Failure(step: step, ending: .confirmedGone,
                                                                    recordRemains: false)
            tool.decide()
            expectFailure(tool, .couldNotStart)
            #expect(tool.tail(after: "tool.start") == ["relay.close", "reading", "relay.removeFolder", "lock.release"])
        }

        let codex = CoordRig(.codex)
        codex.parts[\.startFailure] = AccountLoginRunner.Failure(step: .launch, ending: .nothingStarted,
                                                                 recordRemains: false)
        codex.decide()
        expectFailure(codex, .couldNotStart)
        #expect(codex.tail(after: "tool.start") == ["reading", "lock.release"])
    }

    @Test func theLastChecksUnderTheLockKeepTheToolFromStarting() {
        let rows: [((CoordParts) -> Void, AccountLoginFailure)] = [
            ({ $0[\.readings] = [Reading(target: .same, evidence: CoordParts.nothing),
                                 Reading(target: .changed, evidence: nil)] }, .accountChanged),
            ({ $0[\.readings] = [Reading(target: .same, evidence: CoordParts.nothing),
                                 Reading(target: .unusable(.pathFails), evidence: nil)] }, .folderUnknown),
            ({ $0[\.readings] = [Reading(target: .same, evidence: CoordParts.nothing),
                                 Reading(target: .same, evidence: CoordParts.loggedIn(.codex))] }, .accountChanged),
            ({ $0[\.readings] = [Reading(target: .same, evidence: CoordParts.nothing),
                                 Reading(target: .same, evidence: .unknown)] }, .accountChanged),
            ({ $0[\.readings] = [Reading(target: .same, evidence: CoordParts.nothing),
                                 Reading(target: .same, evidence: CoordParts.special)] }, .accountChanged),
            ({ $0[\.readings] = [Reading(target: .same, evidence: CoordParts.nothing),
                                 Reading(target: .same, evidence: nil)] }, .accountChanged),
            ({ $0[\.cliUnchanged] = false }, .notSafe),
            ({ $0[\.turns] = false }, .notSafe),
        ]
        for tool in [Identity.Tool.claude, .codex] {
            for (row, failure) in rows {
                let r = CoordRig(tool)
                row(r.parts)
                r.decide()
                expectFailure(r, failure)
                #expect(!r.trace.contains("tool.start"))
                #expect(!r.trace.contains("relay.open"))
                #expect(!r.trace.contains("record.remove"))
                #expect(r.parts[\.launches].isEmpty)
            }
        }
    }

    @Test func aToolThatHandsNothingOverInTimeSaysThereWasNoLoginStep() {
        let claude = CoordRig()
        claude.toWaiting()
        claude.parts.advance(29)
        #expect(claude.c.state == .waitingForLinkOrCode)
        claude.parts.advance(1)
        expectFailure(claude, .noLoginStep)
        #expect(claude.tail(after: "relay.tool")
            == ["relay.close", "tool.stop", "reading", "relay.removeFolder", "record.remove", "lock.release"])

        let codex = CoordRig(.codex)
        codex.toWaiting()
        codex.parts.advance(59)
        #expect(codex.c.state == .waitingForLinkOrCode)
        codex.parts.advance(1)
        expectFailure(codex, .noLoginStep)
        #expect(codex.addresses.isEmpty)
    }

    @Test func aLinkOfAnUnknownShapeAndALinkThatFailsItsChecksSayTheirOwnSentences() {
        let unknown = CoordRig()
        unknown.toWaiting()
        #expect(unknown.parts.relay.hand(.refused(.unknownLink)))
        expectFailure(unknown, .unknownLink)
        #expect(unknown.addresses.isEmpty)

        for refusal in [AccountLoginFailure.linkNotConfirmed, .notSafe, .couldNotStart] {
            let r = CoordRig()
            r.toWaiting()
            #expect(r.parts.relay.hand(.refused(refusal)))
            expectFailure(r, .linkNotConfirmed)
            #expect(r.addresses.isEmpty)
        }
    }

    @Test func aLinkTheRelayDoesNotConfirmIsNeverShown() {
        let r = CoordRig()
        r.parts.relay.script(confirms: [false])
        r.toWaiting()
        r.handOver()
        expectFailure(r, .linkNotConfirmed)
        #expect(r.trace.contains("relay.confirm"))
        #expect(!r.trace.contains("browser.open"))
        // An account is not checked for a link that was not confirmed.
        #expect(r.count("target") == 1)
    }

    @Test func aToolThatEndsBeforeTheBrowserWindowOrWithAnErrorSaysItStoppedEarly() {
        for tool in [Identity.Tool.claude, .codex] {
            for how in [StreamedEnd.How.exited(0), .exited(1), .signaled(9)] {
                let early = CoordRig(tool)
                early.toWaiting()
                early.logsIn()
                early.toolEnds(how)
                expectFailure(early, .stoppedEarly)
                #expect(early.addresses.isEmpty)
                #expect(!early.trace.contains("tool.stop"))
            }
            for how in [StreamedEnd.How.exited(1), .exited(255), .signaled(15)] {
                let late = CoordRig(tool)
                late.toBrowser()
                late.logsIn()
                late.toolEnds(how)
                expectFailure(late, .stoppedEarly)
            }
            // Its end arrives while the start's answer is still on its way.
            let starting = CoordRig(tool)
            starting.toStarting()
            starting.parts.stepOff()
            starting.logsIn()
            starting.toolEnds()
            expectFailure(starting, .stoppedEarly)
        }
    }

    @Test func aCodexBlockThatEndsHalfwaySaysTheToolStoppedEarly() throws {
        let r = CoordRig(.codex)
        r.toWaiting()
        let bytes = Array(AccountLoginPromptTests.text().utf8)
        r.parts[\.launches].last?.output(Data(bytes[..<(bytes.count / 2)]))
        r.parts.settle()
        r.toolEnds()
        expectFailure(r, .stoppedEarly)
    }

    @Test func aLoginThatCannotBeSeenAfterwardsIsNotConfirmed() {
        for tool in [Identity.Tool.claude, .codex] {
            let snapshots: [Evidence?] = [
                CoordParts.nothing, CoordParts.both, CoordParts.loggedIn(tool == .codex ? .claude : .codex), .unknown, nil,
            ]
            for snapshot in snapshots {
                let r = CoordRig(tool)
                r.toBrowser()
                r.parts[\.evidence] = snapshot
                r.toolEnds()
                expectFailure(r, .notConfirmed)
            }
        }
    }

    @Test func aStepCodexDidNotShowBeforeStopsTheAttempt() throws {
        // A line that is not one of the recorded ones.
        let strange = CoordRig(.codex)
        strange.toWaiting()
        strange.parts[\.launches].last?.output(Data("Open this page and type your password.\n".utf8))
        expectFailure(strange, .unknownStep)
        #expect(strange.addresses.isEmpty)
        #expect(strange.c.window?.code == nil)

        // A second code after the first one was accepted.
        let second = CoordRig(.codex)
        second.toBrowser()
        second.handOver()
        expectFailure(second, .unknownStep)
        #expect(second.c.window?.code == nil)

        // A block that is not complete ten seconds after it began.
        let slow = CoordRig(.codex)
        slow.toWaiting()
        let lines = AccountLoginPromptTests.lines()
        let address = try #require(lines.firstIndex { $0.contains("auth.openai.com") })
        slow.parts[\.launches].last?.output(Data(AccountLoginPromptTests.text(Array(lines[...address])).utf8))
        slow.parts.settle()
        slow.parts.advance(10)
        #expect(slow.c.state == .waitingForLinkOrCode)
        slow.parts.advance(1)
        expectFailure(slow, .unknownStep)
    }

    @Test func anAccountThatChangedIsFoundBeforeTheBrowserWindowAndAtTheEnd() {
        for tool in [Identity.Tool.claude, .codex] {
            let before = CoordRig(tool)
            before.toWaiting()
            before.parts[\.target] = .changed
            before.handOver()
            expectFailure(before, .folderChanged)
            #expect(!before.trace.contains("browser.open"))
            #expect(before.buttons == [.close])

            let unusable = CoordRig(tool)
            unusable.toWaiting()
            unusable.parts[\.target] = .unusable(.pathFails)
            unusable.handOver()
            expectFailure(unusable, .folderChanged)
            #expect(!unusable.trace.contains("browser.open"))

            let after = CoordRig(tool)
            after.toBrowser()
            after.parts[\.target] = .changed
            after.toolEnds()
            expectFailure(after, .folderChanged)
            #expect(after.stateLine == AccountLoginText.stateLine(nil))
            #expect(after.buttons == [.close])
        }
    }

    @Test func aBrowserWindowThatMacOSCannotShowStopsTheAttempt() {
        for tool in [Identity.Tool.claude, .codex] {
            let r = CoordRig(tool)
            r.parts[\.browserOpens] = false
            r.toWaiting()
            r.handOver()
            expectFailure(r, .noBrowserWindow)
            #expect(r.count("browser.open") == 1)
            #expect(!r.trace.contains("browser.close"))
            #expect(r.c.window?.code == nil)
        }
    }

    @Test func afterTheBrowserWindowWasClosedTheToolHasThirtySecondsToFinish() {
        for tool in [Identity.Tool.claude, .codex] {
            let slow = CoordRig(tool)
            slow.to(.waitingForCLI)
            #expect(slow.c.state == .waitingForCLI)
            slow.parts.advance(29)
            #expect(slow.c.state == .waitingForCLI)
            slow.parts.advance(1)
            expectFailure(slow, .browserClosed)
            #expect(slow.trace.contains("tool.stop"))
            // The person closed the browser window, so there is none left to close.
            #expect(!slow.trace.contains("browser.close"))

            let failed = CoordRig(tool)
            failed.to(.waitingForCLI)
            failed.logsIn()
            failed.toolEnds(.exited(1))
            expectFailure(failed, .browserClosed)

            let finished = CoordRig(tool)
            finished.to(.waitingForCLI)
            finished.logsIn()
            finished.toolEnds()
            finished.parts.settle()
            #expect(finished.result == AccountLoginText.finished(tool))

            let unseen = CoordRig(tool)
            unseen.to(.waitingForCLI)
            unseen.toolEnds()
            expectFailure(unseen, .notConfirmed)
        }
    }

    // MARK: Time

    @Test func theWholeAttemptLimitFiresInEveryActiveState() {
        // Starting: the start's answer has not come back.
        let starting = CoordRig()
        starting.toStarting()
        starting.parts.advance(599)
        #expect(starting.c.state == .starting)
        starting.parts.advance(1, settling: false)
        #expect(starting.c.state == .stopping)
        expectFailure(starting, .tookTooLong)
        #expect(!starting.trace.contains("tool.start"))

        // Waiting for the link, with the check before the browser window in flight.
        let waiting = CoordRig()
        waiting.toWaiting()
        waiting.handOver()
        waiting.parts.stepMain()
        waiting.parts.advance(599, settling: false)
        #expect(waiting.c.state == .waitingForLinkOrCode)
        waiting.parts.advance(1, settling: false)
        #expect(waiting.c.state == .stopping)
        expectFailure(waiting, .tookTooLong)
        #expect(!waiting.trace.contains("browser.open"))

        // The browser window is open.
        let browser = CoordRig()
        browser.toBrowser()
        browser.parts.advance(599)
        #expect(browser.c.state == .browserOpen)
        browser.parts.advance(1, settling: false)
        #expect(browser.c.state == .stopping)
        #expect(browser.trace.last == "browser.close")
        expectFailure(browser, .tookTooLong)

        // Waiting for the tool after the browser window was closed.
        let tool = CoordRig()
        tool.toBrowser()
        tool.parts.advance(590)
        tool.parts.closeBrowser()
        #expect(tool.c.state == .waitingForCLI)
        tool.parts.advance(9)
        #expect(tool.c.state == .waitingForCLI)
        tool.parts.advance(1, settling: false)
        #expect(tool.c.state == .stopping)
        expectFailure(tool, .tookTooLong)

        // Codex has fifteen minutes.
        let codex = CoordRig(.codex)
        codex.toBrowser()
        codex.parts.advance(899)
        #expect(codex.c.state == .browserOpen)
        codex.parts.advance(1)
        expectFailure(codex, .tookTooLong)
    }

    @Test func theLimitCountsFromTheToolsStart() {
        let r = CoordRig()
        r.toStarting()
        r.parts.sleep(100)
        r.parts.stepOff()
        r.parts.stepMain()
        r.handOver()
        r.parts.settle()
        #expect(r.c.state == .browserOpen)
        r.parts.advance(599)
        #expect(r.c.state == .browserOpen)
        r.parts.advance(1)
        expectFailure(r, .tookTooLong)
    }

    @Test func wakingLooksAtTheClockThatKeptRunning() {
        for state in CoordRig.active {
            let r = CoordRig()
            r.to(state)
            r.c.macWoke()
            #expect(r.c.state == state)
            r.parts.sleep(700)
            #expect(r.c.state == state)
            r.c.macWoke()
            #expect(r.c.state == .stopping)
            expectFailure(r, .tookTooLong)
            if state == .browserOpen { #expect(r.trace.contains("browser.close")) }
        }
        // After the browser window was closed, the shorter wait is looked at too.
        let waiting = CoordRig()
        waiting.to(.waitingForCLI)
        waiting.parts.sleep(31)
        waiting.c.macWoke()
        expectFailure(waiting, .browserClosed)
        // With no attempt, waking does nothing.
        let idle = CoordRig()
        idle.c.macWoke()
        #expect(idle.trace.isEmpty)
        #expect(idle.c.state == .idle)
    }

    @Test func wakingAfterTheToolsEndWasTakenChangesNothing() {
        let once = ["browser.close", "record.remove", "lock.release"]
        for tool in [Identity.Tool.claude, .codex] {
            // The tool ended while the Mac slept, and its end was taken before the waking was.
            let done = CoordRig(tool)
            done.toBrowser()
            done.parts.sleep(120)
            done.logsIn()
            done.toolEnds()
            done.parts.settle()
            #expect(done.c.state == .ended)
            #expect(done.result == AccountLoginText.finished(tool))
            let whole = done.trace
            let shown = done.c.window
            done.c.macWoke()
            done.parts.settle()
            #expect(done.trace == whole)
            #expect(done.c.window == shown)
            #expect(done.c.state == .ended)
            for step in once { #expect(done.count(step) == 1) }
            #expect(done.refusals.isEmpty)

            // The waking is taken while stopping is still under way: stopping is not begun a second time.
            let stopping = CoordRig(tool)
            stopping.toBrowser()
            stopping.parts.sleep(120)
            stopping.logsIn()
            stopping.toolEnds()
            stopping.parts.stepMain()
            #expect(stopping.c.state == .stopping)
            let begun = stopping.trace
            stopping.c.macWoke()
            #expect(stopping.c.state == .stopping)
            #expect(stopping.trace == begun)
            stopping.parts.settle()
            #expect(stopping.c.state == .ended)
            #expect(stopping.result == AccountLoginText.finished(tool))
            for step in once { #expect(stopping.count(step) == 1) }

            // Even when the whole limit went by in that sleep, the end that was taken first stays the reason.
            let late = CoordRig(tool)
            late.toBrowser()
            late.parts.sleep(2000)
            late.logsIn()
            late.toolEnds()
            late.parts.stepMain()
            late.c.macWoke()
            late.parts.settle()
            #expect(late.c.state == .ended)
            #expect(late.result == AccountLoginText.finished(tool))
            for step in once { #expect(late.count(step) == 1) }
        }
    }

    @Test func aToolsEndTakenAfterWakingEndsTheAttemptByWhatTheToolDidAndOnce() {
        let once = ["browser.close", "record.remove", "lock.release"]
        for tool in [Identity.Tool.claude, .codex] {
            // The Mac wakes with time left; the tool's end is reported afterwards.
            let r = CoordRig(tool)
            r.toBrowser()
            r.parts.sleep(120)
            let asleep = r.trace
            r.c.macWoke()
            #expect(r.c.state == .browserOpen)
            #expect(r.trace == asleep)
            r.logsIn()
            r.toolEnds()
            r.parts.settle()
            #expect(r.c.state == .ended)
            #expect(r.result == AccountLoginText.finished(tool))
            for step in once { #expect(r.count(step) == 1) }
            #expect(r.refusals.isEmpty)

            // The tool ended during the sleep, but the waking is taken before the tool's end is. With time left
            // the waking ends nothing, and the tool's end, taken next, says how the attempt ended.
            let queued = CoordRig(tool)
            queued.toBrowser()
            queued.parts.sleep(120)
            queued.logsIn()
            queued.toolEnds()
            queued.c.macWoke()
            #expect(queued.c.state == .browserOpen)
            queued.parts.settle()
            #expect(queued.c.state == .ended)
            #expect(queued.result == AccountLoginText.finished(tool))
            for step in once { #expect(queued.count(step) == 1) }

            // A tool that ended badly is told as that, and not as time that ran out.
            let bad = CoordRig(tool)
            bad.toBrowser()
            bad.parts.sleep(120)
            bad.c.macWoke()
            bad.toolEnds(.exited(1))
            expectFailure(bad, .stoppedEarly)
            #expect(bad.count("browser.close") == 1)
        }
    }

    @Test func theBrowserWindowIsNotShownWhenTheLimitPassedWhileItsCheckRan() {
        for tool in [Identity.Tool.claude, .codex] {
            let r = CoordRig(tool)
            r.toWaiting()
            r.handOver()
            r.parts.stepMain()
            r.parts.sleep(tool == .codex ? 901 : 601)
            r.parts.stepOff()
            r.parts.stepMain()
            #expect(r.c.state == .stopping)
            expectFailure(r, .tookTooLong)
            #expect(!r.trace.contains("browser.open"))
            #expect(r.c.window?.code == nil)
        }
    }

    @Test func theBrowserWindowIsNotShownForAToolThatHasAlreadyEnded() {
        for tool in [Identity.Tool.claude, .codex] {
            let r = CoordRig(tool)
            r.toWaiting()
            r.handOver()
            r.parts.stepMain()
            r.parts.stepOff()
            // The check has answered; the tool ends before that answer is looked at.
            r.logsIn()
            r.toolEnds()
            r.parts.stepMain()
            #expect(r.c.state == .stopping)
            expectFailure(r, .stoppedEarly)
            #expect(!r.trace.contains("browser.open"))
        }
    }

    @Test func aToolThatHasAlreadyEndedComesBeforeWhatTheCheckOfItsLinkFound() {
        // The link was not confirmed, but the tool had ended by then: the person is told about the tool.
        let unconfirmed = CoordRig()
        unconfirmed.parts.relay.script(confirms: [false])
        unconfirmed.toWaiting()
        unconfirmed.handOver()
        unconfirmed.parts.stepMain()
        unconfirmed.parts.stepOff()
        unconfirmed.toolEnds(.exited(1))
        unconfirmed.parts.stepMain()
        expectFailure(unconfirmed, .stoppedEarly)
        #expect(!unconfirmed.trace.contains("browser.open"))

        // The same when the account no longer matched at the check.
        for tool in [Identity.Tool.claude, .codex] {
            let changed = CoordRig(tool)
            changed.toWaiting()
            changed.parts[\.target] = .changed
            changed.handOver()
            changed.parts.stepMain()
            changed.parts.stepOff()
            changed.parts[\.target] = .same
            changed.toolEnds(.exited(1))
            changed.parts.stepMain()
            expectFailure(changed, .stoppedEarly)
            #expect(!changed.trace.contains("browser.open"))
        }
    }

    @Test func theToolsEndWinsOverWhatTheBrowserWindowSaysAtTheSameMoment() {
        let r = CoordRig()
        r.toBrowser()
        r.toolEnds(.exited(1))
        r.parts.closeBrowser()
        #expect(r.c.state == .browserOpen)
        expectFailure(r, .stoppedEarly)

        let fine = CoordRig()
        fine.toBrowser()
        fine.logsIn()
        fine.toolEnds()
        fine.parts.closeBrowser()
        fine.parts.settle()
        #expect(fine.result == AccountLoginText.finished(.claude))
    }

    // MARK: Stopping

    @Test func stoppingRunsExactlyOnceWhateverElseArrives() {
        let r = CoordRig()
        r.toBrowser()
        r.c.cancel()
        r.c.cancel()
        r.press(.windowTerminal)
        r.toolEnds()
        r.parts.closeBrowser()
        r.c.macWoke()
        r.parts.advance(700)
        r.c.cancel()
        r.parts.settle()
        #expect(r.c.state == .ended)
        for step in ["browser.close", "relay.close", "tool.stop", "relay.removeFolder", "record.remove", "lock.release"] {
            #expect(r.count(step) == 1)
        }
        // One reading for the decision, one before the start, and one while stopping.
        #expect(r.count("reading") == 3)
        #expect(r.result == AccountLoginText.cancelled)
        #expect(r.terminals.isEmpty)

        let limit = CoordRig()
        limit.toBrowser()
        limit.parts.advance(600, settling: false)
        limit.toolEnds()
        limit.c.cancel()
        limit.parts.closeBrowser()
        limit.parts.settle()
        for step in ["browser.close", "relay.close", "tool.stop", "relay.removeFolder", "record.remove", "lock.release"] {
            #expect(limit.count(step) == 1)
        }
        #expect(limit.count("reading") == 3)
        #expect(limit.result == limit.text(.tookTooLong))

        // The person closes the login window while stopping is already under way.
        let closed = CoordRig()
        closed.toBrowser()
        closed.c.cancel()
        closed.parts.closeWindow()
        closed.parts.closeWindow()
        closed.parts.settle()
        for step in ["browser.close", "relay.close", "tool.stop", "relay.removeFolder", "record.remove", "lock.release"] {
            #expect(closed.count(step) == 1)
        }
        #expect(closed.count("reading") == 3)
        #expect(closed.c.window == nil)
        #expect(!closed.c.isBusy)
    }

    @Test func stoppingKeepsItsOrder() {
        let claude = CoordRig()
        claude.toBrowser()
        claude.c.cancel()
        claude.parts.settle()
        #expect(claude.tail(after: "browser.open") == [
            "browser.close", "relay.close", "tool.stop", "reading", "relay.removeFolder", "record.remove",
            "lock.release",
        ])
        let codex = CoordRig(.codex)
        codex.toBrowser()
        codex.c.cancel()
        codex.parts.settle()
        #expect(codex.tail(after: "browser.open")
            == ["browser.close", "tool.stop", "reading", "record.remove", "lock.release"])
    }

    @Test func eachStoppingStepRunsOnlyForWhatTheAttemptAcquired() {
        // Cancelled before the start ran: there is only the lock.
        let nothing = CoordRig()
        nothing.toStarting()
        nothing.c.cancel()
        nothing.parts.settle()
        #expect(nothing.tail(after: "window.show") == ["reading", "lock.release"])
        #expect(nothing.result == AccountLoginText.cancelled)

        // No browser window yet.
        let waiting = CoordRig()
        waiting.toWaiting()
        waiting.c.cancel()
        waiting.parts.settle()
        #expect(waiting.tail(after: "relay.tool")
            == ["relay.close", "tool.stop", "reading", "relay.removeFolder", "record.remove", "lock.release"])

        // The tool ended by itself and its group was seen empty: it is not stopped again.
        let ended = CoordRig()
        ended.toBrowser()
        ended.toolEnds()
        ended.parts.settle()
        #expect(ended.tail(after: "browser.open")
            == ["browser.close", "relay.close", "reading", "relay.removeFolder", "record.remove", "lock.release"])

        // The tool ended by itself but something of its group may be left: it is stopped.
        for end in [StreamedEnd(how: .exited(0), groupGone: false), StreamedEnd(how: .lost, groupGone: true)] {
            let left = CoordRig()
            left.toBrowser()
            left.toolEnds(end.how, groupGone: end.groupGone)
            left.parts.settle()
            #expect(left.tail(after: "browser.open") == [
                "browser.close", "relay.close", "tool.stop", "reading", "relay.removeFolder", "record.remove",
                "lock.release",
            ])
        }

        // The person closed the browser window: there is none to close.
        let closed = CoordRig(.codex)
        closed.to(.waitingForCLI)
        closed.c.cancel()
        closed.parts.settle()
        #expect(closed.tail(after: "browser.open") == ["tool.stop", "reading", "record.remove", "lock.release"])
    }

    @Test func aToolThatIsGoneBeforeStoppingReachesItIsNotStoppedAgain() {
        for gone in [true, false] {
            let r = CoordRig()
            r.toStarting()
            r.parts.stepOff()
            // The start has answered away from the main thread; its answer is held back while the person cancels
            // and the tool ends by itself.
            let answer = r.parts.takeMain()
            #expect(answer != nil)
            r.c.cancel()
            r.toolEnds(.exited(0), groupGone: gone)
            r.parts.stepMain()
            #expect(r.c.state == .stopping)
            answer?()
            r.parts.settle()
            // The reason stays the first one, and only a tool whose group was not seen empty is stopped.
            #expect(r.result == AccountLoginText.cancelled)
            #expect(r.count("tool.stop") == (gone ? 0 : 1))
            #expect(r.count("record.remove") == 1)
            #expect(r.count("lock.release") == 1)
        }
    }

    @Test func theFirstReasonWins() {
        // Cancel, then the tool ends in a way that would otherwise read "not confirmed".
        let cancelled = CoordRig()
        cancelled.toBrowser()
        cancelled.c.cancel()
        cancelled.toolEnds()
        cancelled.parts.settle()
        #expect(cancelled.result == AccountLoginText.cancelled)

        // Cancel while starting, then the start answers with a failure of its own.
        let starting = CoordRig()
        starting.toStarting()
        starting.c.cancel()
        starting.parts.settle()
        #expect(starting.result == AccountLoginText.cancelled)

        let failing = CoordRig()
        failing.parts.relay.script(opens: false)
        failing.toStarting()
        failing.parts.stepOff()
        failing.c.cancel()
        failing.parts.settle()
        #expect(failing.result == AccountLoginText.cancelled)

        // Cancel before the start has answered, then the tool's own end, which alone would read "not confirmed".
        let early = CoordRig()
        early.toStarting()
        early.parts.stepOff()
        let answer = early.parts.takeMain()
        early.c.cancel()
        early.toolEnds()
        early.parts.stepMain()
        answer?()
        early.parts.settle()
        #expect(early.result == AccountLoginText.cancelled)

        // The limit, then everything else.
        let limit = CoordRig()
        limit.toBrowser()
        limit.parts.advance(600, settling: false)
        limit.c.cancel()
        limit.toolEnds()
        limit.parts.settle()
        #expect(limit.result == limit.text(.tookTooLong))

        // The tool's own end, then Cancel.
        let ended = CoordRig()
        ended.toBrowser()
        ended.logsIn()
        ended.toolEnds()
        ended.parts.stepMain()
        ended.c.cancel()
        ended.parts.settle()
        #expect(ended.result == AccountLoginText.finished(.claude))
    }

    @Test func anUnconfirmedStopSaysSoWhateverTheReason() {
        let reasons: [(CoordRig) -> Void] = [
            { $0.c.cancel() },
            { $0.press(.windowTerminal) },
            { $0.parts.advance(Ending.limit($0.tool), settling: false) },
            { r in
                r.logsIn()
                r.toolEnds(.exited(0), groupGone: false)
            },
            { r in
                r.logsIn()
                r.toolEnds(.lost)
            },
            { $0.toolEnds(.exited(1), groupGone: false) },
            { r in
                r.parts.closeBrowser()
                r.parts.advance(30, settling: false)
            },
        ]
        for tool in [Identity.Tool.claude, .codex] {
            for reason in reasons {
                let r = CoordRig(tool)
                r.parts[\.stopConfirms] = false
                r.toBrowser()
                reason(r)
                r.parts.settle()
                #expect(r.c.state == .ended)
                #expect(r.result == r.text(.stopUnconfirmed))
                #expect(r.buttons == [.close])
                #expect(r.count("tool.stop") == 1)
                // The record stays for the next launch; the lock is given back, because the record guards now.
                #expect(!r.trace.contains("record.remove"))
                #expect(r.count("lock.release") == 1)
                #expect(r.terminals.isEmpty)
                // Buttons that are not offered do nothing.
                let before = r.trace
                r.decide(.windowTerminal)
                r.decide(.tryAgain)
                #expect(r.trace == before)
                #expect(r.c.state == .ended)
            }
        }
    }

    @Test func theEndScreenComesFromTheOneReadingTakenWhileStopping() {
        let r = CoordRig()
        r.toBrowser()
        // The reading while stopping shows the new login; anything read after it would show something else.
        r.parts[\.readings] = [Reading(target: .same, evidence: CoordParts.loggedIn(.claude))]
        r.parts[\.evidence] = .unknown
        r.toolEnds()
        r.parts.settle()
        #expect(r.count("reading") == 3)
        #expect(r.result == AccountLoginText.finished(.claude))
        #expect(r.stateLine == AccountLoginText.stateLine(.hasLogin))
        #expect(r.buttons == [.close, .openTerminal])

        let cancelled = CoordRig()
        cancelled.toBrowser()
        cancelled.parts[\.readings] = [Reading(target: .same, evidence: CoordParts.nothing)]
        cancelled.parts[\.evidence] = CoordParts.both
        cancelled.c.cancel()
        cancelled.parts.settle()
        #expect(cancelled.count("reading") == 3)
        #expect(cancelled.result == AccountLoginText.cancelled)
        #expect(cancelled.stateLine == AccountLoginText.stateLine(.noLogin))
        #expect(cancelled.buttons == [.close, .openTerminal, .tryAgain])

        let special = CoordRig()
        special.toBrowser()
        special.parts[\.evidence] = CoordParts.special
        special.c.cancel()
        special.parts.settle()
        #expect(special.stateLine == AccountLoginText.stateLine(.specialSettings))
        #expect(special.buttons == [.close, .openTerminal])
    }

    @Test func theEndScreenButtonsAreThereOnlyAfterStoppingHasCompleted() {
        let r = CoordRig()
        r.toBrowser()
        r.c.cancel()
        #expect(r.c.state == .stopping)
        #expect(r.buttons == [])
        #expect(r.c.window?.end == nil)
        let before = r.trace
        r.press(.tryAgain)
        r.press(.windowTerminal)
        #expect(r.trace == before)
        #expect(r.parts[\.offJobs].count == 1)
        r.parts.stepOff()
        #expect(r.buttons == [])
        #expect(r.c.window?.end == nil)
        r.parts.stepMain()
        #expect(r.c.state == .ended)
        #expect(r.buttons == [.close, .openTerminal, .tryAgain])
    }

    @Test func buttonsAreWithheldAfterAChangedReferenceAndTryAgainNeedsNoLogin() {
        let changed = CoordRig()
        changed.toBrowser()
        changed.c.cancel()
        changed.parts[\.target] = .changed
        changed.parts.settle()
        #expect(changed.result == AccountLoginText.cancelled)
        #expect(changed.stateLine == AccountLoginText.stateLine(nil))
        #expect(changed.buttons == [.close])
        let before = changed.trace
        changed.decide(.windowTerminal)
        changed.decide(.tryAgain)
        #expect(changed.trace == before)

        let loggedIn = CoordRig()
        loggedIn.toBrowser()
        loggedIn.logsIn()
        loggedIn.c.cancel()
        loggedIn.parts.settle()
        #expect(loggedIn.buttons == [.close, .openTerminal])
        let asked = loggedIn.trace
        loggedIn.decide(.tryAgain)
        #expect(loggedIn.trace == asked)
        #expect(loggedIn.c.state == .ended)
    }

    @Test func tryAgainIsAFreshPressThatLeavesTheEndScreenUpUntilItIsAnswered() {
        let r = CoordRig()
        r.toBrowser()
        r.c.cancel()
        r.parts.settle()
        // A press for another account than the end screen's does nothing.
        r.c.press(.tryAgain, reference: CoordParts.ref(.claude, slug: "other"), name: "Other")
        r.c.press(.windowTerminal, reference: CoordParts.ref(.claude, slug: "other"), name: "Other")
        #expect(r.c.state == .ended)
        let first = r.trace.count
        r.press(.tryAgain)
        // The end screen and its window stay up while the fresh decision is in flight.
        #expect(r.c.window != nil)
        #expect(r.c.state == .deciding)
        r.parts.stepOff()
        r.parts.stepMain()
        r.parts.stepOff()
        r.parts.stepMain()
        r.handOver()
        r.parts.settle()
        #expect(r.c.state == .browserOpen)
        // The new attempt's window takes the place of the end screen's: nothing is closed in between.
        #expect(Array(r.trace[first...]) == Self.decision + Self.claudeStart
            + ["relay.confirm", "target", "browser.open"])
        r.logsIn()
        r.toolEnds()
        r.parts.settle()
        #expect(r.result == AccountLoginText.finished(.claude))
        #expect(r.parts[\.titles].count == 2)
    }

    @Test func openTerminalOnTheEndScreenIsAFreshDecision() {
        let r = CoordRig()
        r.toBrowser()
        r.c.cancel()
        r.parts.settle()
        let asked = r.trace.count
        r.decide(.windowTerminal)
        #expect(r.c.window == nil)
        #expect(r.c.state == .idle)
        #expect(r.terminals == [r.checked(.noLogin)])
        // Terminal opens first, and only then does the end screen go.
        #expect(Array(r.trace[asked...]) == Self.decision + ["lock.release", "terminal", "window.close"])

        // The fresh decision finds a login now: it warns instead of opening Terminal.
        let warned = CoordRig()
        warned.toBrowser()
        warned.logsIn()
        warned.toolEnds()
        warned.parts.settle()
        warned.decide(.windowTerminal)
        #expect(warned.terminals.isEmpty)
        #expect(warned.c.sheet?.warning == .claudeHasLogin)
        // The end screen stays up under the warning.
        #expect(warned.c.window != nil)
        #expect(warned.c.state == .ended)

        // A plain Log In press while an end screen shows leaves it up until Terminal has opened.
        let again = CoordRig()
        again.toBrowser()
        again.c.cancel()
        again.parts.settle()
        again.parts[\.switchOn] = false
        let pressed = again.trace.count
        again.decide(.logIn)
        #expect(again.c.window == nil)
        #expect(Array(again.trace[pressed...]) == Self.decision + ["lock.release", "terminal", "window.close"])
    }

    @Test func openTerminalInTheWindowFirstStopsTheAttemptAndThenDecidesFresh() {
        for state in CoordRig.active {
            let r = CoordRig()
            r.to(state)
            r.press(.windowTerminal)
            #expect(r.c.state == .stopping)
            #expect(r.terminals.isEmpty)
            // While the attempt is being stopped the press is not taken a second time.
            r.press(.windowTerminal)
            r.parts.settle()
            #expect(r.terminals == [r.checked(.noLogin)])
            #expect(r.c.window == nil)
            #expect(r.c.state == .idle)
            #expect(r.count("terminal") == 1)
            // Terminal opens only after the attempt gave its lock back, and the window goes after Terminal opened.
            let asked = r.trace.lastIndex(of: "lock.take") ?? 0
            #expect(Array(r.trace[asked...]) == Self.decision + ["lock.release", "terminal", "window.close"])
            #expect(r.count("lock.release") == 2)
            #expect(r.count("window.close") == 1)
            #expect(r.trace[..<asked].last == "lock.release")
        }

        // A press for another account than the window's is refused and the attempt goes on.
        let other = CoordRig()
        other.toBrowser()
        other.c.press(.windowTerminal, reference: CoordParts.ref(.claude, slug: "other"), name: "Other")
        #expect(other.c.state == .browserOpen)
        #expect(other.refusals == [AccountLoginText.failure(.accountChanged, tool: .claude, account: "Other")])

        // The fresh decision can refuse or warn like any other.
        let warned = CoordRig()
        warned.toBrowser()
        warned.logsIn()
        warned.press(.windowTerminal)
        warned.parts.settle()
        #expect(warned.terminals.isEmpty)
        #expect(warned.c.sheet?.warning == .claudeHasLogin)

        let moved = CoordRig()
        moved.toBrowser()
        moved.press(.windowTerminal)
        moved.parts.stepOff()
        moved.parts[\.target] = .changed
        moved.parts.settle()
        #expect(moved.terminals.isEmpty)
        #expect(moved.refusals == [moved.text(.accountChanged)])
    }

    @Test func closingTheLoginWindowCancelsAndLeavesNoEndScreen() {
        for state in CoordRig.active {
            let r = CoordRig()
            r.to(state)
            r.parts.closeWindow()
            #expect(r.c.window == nil)
            #expect(r.c.state == .stopping)
            #expect(r.c.isBusy)
            r.parts.settle()
            #expect(r.c.state == .idle)
            #expect(r.c.window == nil)
            #expect(r.count("lock.release") == 1)
            // The person closed the window: Ornetic does not close it again, and says nothing.
            #expect(!r.trace.contains("window.close"))
            #expect(r.refusals.isEmpty)
        }

        // A tool that may still be running is said even without a window.
        let left = CoordRig()
        left.parts[\.stopConfirms] = false
        left.toBrowser()
        left.parts.closeWindow()
        left.parts.settle()
        #expect(left.c.state == .idle)
        #expect(left.refusals == [left.text(.stopUnconfirmed)])

        // Closing the window while the attempt is already being stopped.
        let stopping = CoordRig()
        stopping.toBrowser()
        stopping.c.cancel()
        stopping.parts.closeWindow()
        #expect(stopping.c.window == nil)
        stopping.parts.settle()
        #expect(stopping.c.state == .idle)
        #expect(stopping.c.window == nil)

        // Closing the window on its end screen.
        let ended = CoordRig()
        ended.toBrowser()
        ended.c.cancel()
        ended.parts.settle()
        ended.parts.closeWindow()
        #expect(ended.c.window == nil)
        #expect(ended.c.state == .idle)
        #expect(!ended.trace.contains("window.close"))
        ended.decide(.tryAgain)
        #expect(ended.count("lock.take") == 1)
    }

    @Test func aToolThatMayStillRunIsNotSaidWhileTheAppIsQuitting() {
        for state in [AccountLoginCoordinator.State.waitingForLinkOrCode, .browserOpen, .waitingForCLI] {
            // The person closes the login window, and the app is asked to quit before stopping has completed.
            let r = CoordRig()
            r.parts[\.stopConfirms] = false
            r.to(state)
            r.parts.closeWindow()
            #expect(r.c.state == .stopping)
            r.quit()
            #expect(r.replies == 0)
            r.parts.settle()
            #expect(r.refusals.isEmpty)
            #expect(!r.trace.contains("refusal"))
            #expect(r.replies == 1)
            #expect(r.c.state == .idle)
            #expect(r.c.window == nil)
            #expect(!r.c.isBusy)
            #expect(r.count("tool.stop") == 1)
            // The five seconds pass afterwards: nothing is said then either, and nobody is answered twice.
            r.parts.advance(10)
            #expect(r.replies == 1)
            #expect(r.refusals.isEmpty)

            // The other way round: the app is asked to quit, and the person closes the window while the attempt
            // is being stopped for that.
            let quitFirst = CoordRig()
            quitFirst.parts[\.stopConfirms] = false
            quitFirst.to(state)
            quitFirst.quit()
            #expect(quitFirst.c.state == .stopping)
            quitFirst.parts.closeWindow()
            #expect(quitFirst.replies == 0)
            quitFirst.parts.settle()
            #expect(quitFirst.refusals.isEmpty)
            #expect(!quitFirst.trace.contains("refusal"))
            #expect(quitFirst.replies == 1)
            #expect(quitFirst.c.state == .idle)
            quitFirst.parts.advance(10)
            #expect(quitFirst.replies == 1)
            #expect(quitFirst.refusals.isEmpty)
        }
    }

    // MARK: The end screen while a decision is in flight

    /// The three ways a decision is asked for from the login window.
    enum FollowUp: CaseIterable {
        /// "Try Again" on the end screen.
        case tryAgain
        /// "Open Terminal" on the end screen.
        case endTerminal
        /// "Open Terminal" during the attempt: the attempt is stopped first, and then the decision is asked for.
        case attemptTerminal
    }

    /// A cancelled login whose end screen is up, with a decision asked for from the login window and nothing of
    /// that decision run yet. `switchOn` is what Settings says once the first browser window is open.
    static func held(_ road: FollowUp, switchOn: Bool = true) throws -> CoordRig {
        let r = CoordRig()
        r.toBrowser()
        r.parts[\.switchOn] = switchOn
        switch road {
        case .tryAgain, .endTerminal:
            r.c.cancel()
            r.parts.settle()
            try #require(r.c.state == .ended)
            r.press(road == .tryAgain ? .tryAgain : .windowTerminal)
        case .attemptTerminal:
            r.press(.windowTerminal)
            // The attempt is stopped and its end screen comes up; only then is the decision asked for.
            try #require(r.c.state == .stopping)
            r.parts.stepOff()
            r.parts.stepMain()
        }
        try #require(r.c.state == .deciding)
        try #require(r.parts[\.offJobs].count == 1)
        try #require(r.parts[\.mainJobs].isEmpty)
        return r
    }

    /// What was asked from `mark` on, in any order.
    static func since(_ r: CoordRig, _ mark: Int) -> [String] {
        Array(r.trace[mark...]).sorted()
    }

    @Test func theEndScreenStaysUpWhileADecisionAskedInTheWindowIsInFlight() throws {
        for road in FollowUp.allCases {
            let r = try Self.held(road)
            #expect(r.c.isBusy)
            #expect(r.c.windowIsUp)
            #expect(r.result == AccountLoginText.cancelled)
            #expect(r.buttons == [.close, .openTerminal, .tryAgain])
            #expect(r.count("window.close") == 0)
            #expect(r.count("window.show") == 1)
            #expect(r.terminals.isEmpty)
            // The decision's work away from the main thread has run, and its answer has not been looked at yet.
            r.parts.stepOff()
            #expect(r.c.state == .deciding)
            #expect(r.c.windowIsUp)
            #expect(r.result == AccountLoginText.cancelled)
            #expect(r.count("window.close") == 0)
            #expect(r.terminals.isEmpty)
            // While the decision is in flight the end screen's buttons ask for nothing more.
            let before = r.trace
            r.press(.tryAgain)
            r.press(.windowTerminal)
            #expect(r.trace == before)
            #expect(r.parts[\.offJobs].isEmpty)
            #expect(r.parts[\.mainJobs].count == 1)
        }
    }

    @Test func aNewAttemptTakesTheEndScreensPlaceInTheWindow() throws {
        let r = try Self.held(.tryAgain)
        let asked = r.trace.count
        r.parts.stepOff()
        #expect(r.c.window?.end != nil)
        r.parts.stepMain()
        // The window is shown for the new attempt, and nothing was closed in between.
        #expect(Array(r.trace[asked...]) == Self.decision + ["window.show"])
        #expect(r.c.state == .starting)
        #expect(r.c.window?.end == nil)
        #expect(r.buttons == [.cancel, .openTerminal])
        r.parts.settle()
        #expect(r.c.state == .waitingForLinkOrCode)
        #expect(Array(r.trace[asked...]) == Self.decision + Self.claudeStart)
        #expect(r.count("window.close") == 0)
        #expect(r.parts[\.titles].count == 2)
        // The window the end screen was in has nothing more to say to the new attempt.
        r.parts[\.windowClosed].first?()
        #expect(r.c.state == .waitingForLinkOrCode)
        #expect(r.c.windowIsUp)
        // The new attempt ends like any other, on an end screen of its own.
        r.c.cancel()
        r.parts.settle()
        #expect(r.c.state == .ended)
        #expect(r.result == AccountLoginText.cancelled)
        #expect(r.count("window.close") == 0)
    }

    @Test func terminalOpensBeforeTheEndScreenGoes() throws {
        for road in FollowUp.allCases {
            // "Try Again" leads to Terminal when Settings has been switched off by then.
            let r = try Self.held(road, switchOn: road != .tryAgain)
            let asked = r.trace.count
            r.parts.stepOff()
            #expect(Array(r.trace[asked...]) == Self.decision + ["lock.release"])
            #expect(r.c.windowIsUp)
            #expect(r.terminals.isEmpty)
            r.parts.stepMain()
            #expect(Array(r.trace[asked...]) == Self.decision + ["lock.release", "terminal", "window.close"])
            #expect(r.terminals == [r.checked(.noLogin)])
            #expect(r.c.window == nil)
            #expect(r.c.state == .idle)
            #expect(!r.c.isBusy)
            #expect(r.c.sheet == nil)
            #expect(r.refusals.isEmpty)
            // Nothing more follows.
            let after = r.trace
            r.parts.settle()
            #expect(r.trace == after)
            #expect(r.count("window.close") == 1)
            #expect(r.count("window.show") == 1)
        }
    }

    @Test func aRefusalLeavesTheEndScreenUp() throws {
        for road in FollowUp.allCases {
            let r = try Self.held(road)
            let asked = r.trace.count
            // The account is no longer what the end screen was drawn for.
            r.parts[\.target] = .changed
            r.parts.stepOff()
            r.parts.stepMain()
            #expect(Array(r.trace[asked...]) == ["lock.take", "target", "lock.release", "refusal"])
            #expect(r.refusals == [r.text(.accountChanged)])
            #expect(r.c.state == .ended)
            #expect(!r.c.isBusy)
            #expect(r.c.windowIsUp)
            #expect(r.result == AccountLoginText.cancelled)
            #expect(r.buttons == [.close, .openTerminal, .tryAgain])
            #expect(r.terminals.isEmpty)
            #expect(r.c.sheet == nil)
            #expect(r.count("window.close") == 0)
            #expect(r.count("window.show") == 1)
            let after = r.trace
            r.parts.settle()
            #expect(r.trace == after)
            // The end screen is still the person's to close.
            r.c.close()
            #expect(r.c.state == .idle)
            #expect(r.c.window == nil)
            #expect(r.count("window.close") == 1)
            #expect(r.count("refusal") == 1)
        }
    }

    @Test func aWarningLeavesTheEndScreenUpAndItsAnswerSaysWhatBecomesOfIt() throws {
        for road in FollowUp.allCases {
            /// The decision finds a login that was not there when the end screen was drawn, and warns.
            func warned() throws -> CoordRig {
                let r = try Self.held(road)
                r.logsIn()
                r.parts.stepOff()
                r.parts.stepMain()
                #expect(r.c.sheet?.warning == .claudeHasLogin)
                #expect(r.c.sheet?.reference == r.ref)
                #expect(r.c.state == .ended)
                #expect(!r.c.isBusy)
                #expect(r.c.windowIsUp)
                #expect(r.result == AccountLoginText.cancelled)
                #expect(r.buttons == [.close, .openTerminal, .tryAgain])
                #expect(r.terminals.isEmpty)
                #expect(r.refusals.isEmpty)
                #expect(r.count("window.close") == 0)
                #expect(r.count("window.show") == 1)
                return r
            }

            // "Open Terminal" on the warning: Terminal opens, and then the end screen goes.
            let opened = try warned()
            let pressed = opened.trace.count
            opened.press(.sheetTerminal)
            #expect(opened.c.state == .deciding)
            #expect(opened.c.windowIsUp)
            opened.parts.stepOff()
            #expect(opened.c.windowIsUp)
            #expect(opened.count("window.close") == 0)
            opened.parts.stepMain()
            #expect(Array(opened.trace[pressed...]) == Self.decision + ["lock.release", "terminal", "window.close"])
            #expect(opened.terminals == [opened.checked(.hasLogin)])
            #expect(opened.c.sheet == nil)
            #expect(opened.c.window == nil)
            #expect(opened.c.state == .idle)
            #expect(opened.refusals.isEmpty)

            // "Cancel" on the warning: the end screen stays as it was.
            let cancelled = try warned()
            let before = cancelled.trace
            cancelled.c.cancelSheet()
            cancelled.parts.settle()
            #expect(cancelled.c.sheet == nil)
            #expect(cancelled.c.state == .ended)
            #expect(cancelled.c.windowIsUp)
            #expect(cancelled.result == AccountLoginText.cancelled)
            #expect(cancelled.buttons == [.close, .openTerminal, .tryAgain])
            #expect(cancelled.trace == before)
            #expect(cancelled.terminals.isEmpty)

            // A button on the end screen pressed under the warning takes the warning down at once.
            for press in [CoordRig.Press.tryAgain, .windowTerminal] {
                let again = try warned()
                again.press(press)
                #expect(again.c.sheet == nil)
                #expect(again.c.state == .deciding)
                #expect(again.c.windowIsUp)
                again.parts.settle()
                // The login is still there, so the fresh decision warns once more, over the same end screen.
                #expect(again.c.sheet?.warning == .claudeHasLogin)
                #expect(again.c.state == .ended)
                #expect(again.c.windowIsUp)
                #expect(again.terminals.isEmpty)
                #expect(again.count("window.close") == 0)
            }
        }
    }

    @Test func closeDuringADecisionAskedInTheWindowCallsItOff() throws {
        for road in FollowUp.allCases {
            // "Close" before any of the decision has run, and after its work away from the main thread has run.
            for late in [false, true] {
                let r = try Self.held(road)
                let asked = r.trace.count
                let starts = r.count("tool.start")
                if late { r.parts.stepOff() }
                r.c.close()
                #expect(r.c.window == nil)
                // The decision is still in flight, and the app still waits for it.
                #expect(r.c.state == .deciding)
                #expect(r.c.isBusy)
                r.parts.settle()
                #expect(r.c.state == .idle)
                #expect(!r.c.isBusy)
                #expect(r.c.window == nil)
                #expect(r.c.sheet == nil)
                #expect(r.terminals.isEmpty)
                #expect(r.refusals.isEmpty)
                #expect(r.count("tool.start") == starts)
                #expect(r.count("window.show") == 1)
                // One decision ran, its lock was given back once, and the window was closed once.
                #expect(Self.since(r, asked) == (Self.decision + ["lock.release", "window.close"]).sorted())
            }
        }
    }

    @Test func thePersonClosingTheWindowDuringADecisionAskedInItCallsItOff() throws {
        for road in FollowUp.allCases {
            for late in [false, true] {
                let r = try Self.held(road)
                let asked = r.trace.count
                let starts = r.count("tool.start")
                if late { r.parts.stepOff() }
                r.parts.closeWindow()
                #expect(r.c.window == nil)
                #expect(r.c.state == .deciding)
                #expect(r.c.isBusy)
                r.parts.settle()
                #expect(r.c.state == .idle)
                #expect(!r.c.isBusy)
                #expect(r.c.window == nil)
                #expect(r.c.sheet == nil)
                #expect(r.terminals.isEmpty)
                #expect(r.refusals.isEmpty)
                #expect(r.count("tool.start") == starts)
                #expect(r.count("window.show") == 1)
                // One decision ran and its lock was given back once. The person closed the window: Ornetic does
                // not close it again.
                #expect(Self.since(r, asked) == (Self.decision + ["lock.release"]).sorted())
            }
        }
    }

    @Test func quitDuringADecisionAskedInTheWindowIsAnsweredOnceAndOpensNothing() throws {
        for road in FollowUp.allCases {
            for late in [false, true] {
                let r = try Self.held(road)
                let asked = r.trace.count
                let starts = r.count("tool.start")
                if late { r.parts.stepOff() }
                r.quit()
                #expect(r.replies == 0)
                #expect(r.c.isBusy)
                r.parts.settle()
                #expect(r.replies == 1)
                #expect(!r.c.isBusy)
                #expect(r.terminals.isEmpty)
                #expect(r.refusals.isEmpty)
                #expect(r.c.sheet == nil)
                #expect(r.count("tool.start") == starts)
                #expect(r.count("window.show") == 1)
                #expect(r.count("window.close") == 0)
                // The end screen is still up, with "Close" only.
                #expect(r.c.state == .ended)
                #expect(r.result == AccountLoginText.cancelled)
                #expect(r.buttons == [.close])
                // A decision that had taken the lock gave it back once; one that saw the quit first took nothing.
                #expect(Self.since(r, asked) == (late ? (Self.decision + ["lock.release"]).sorted() : []))
                // The five seconds pass: nobody is answered twice.
                r.parts.advance(10)
                #expect(r.replies == 1)
                #expect(r.terminals.isEmpty)
            }
        }
    }

    @Test func aLogInPressElsewhereLeavesTheEndScreenUpUntilItHasItsAnswer() throws {
        let other = CoordParts.ref(.claude, slug: "other")
        /// A cancelled login on its end screen, and a press for another account that waits for its decision.
        func pressed(_ press: CoordRig.Press = .logIn, switchOn: Bool = true) throws -> (r: CoordRig, asked: Int) {
            let r = CoordRig()
            r.toBrowser()
            r.c.cancel()
            r.parts.settle()
            try #require(r.c.state == .ended)
            r.parts[\.switchOn] = switchOn
            let asked = r.trace.count
            r.c.press(press, reference: other, name: "Other")
            // The end screen of the first account is still up while the decision is in flight.
            #expect(r.c.state == .deciding)
            #expect(r.c.window?.reference == r.ref)
            #expect(r.result == AccountLoginText.cancelled)
            #expect(r.buttons == [.close, .openTerminal, .tryAgain])
            #expect(r.count("window.close") == 0)
            return (r, asked)
        }

        // A login that starts in the app takes the end screen's place.
        for press in [CoordRig.Press.logIn, .logInNow] {
            let (r, asked) = try pressed(press)
            r.parts.stepOff()
            #expect(r.c.window?.reference == r.ref)
            r.parts.stepMain()
            #expect(Array(r.trace[asked...]) == Self.decision + ["window.show"])
            #expect(r.c.state == .starting)
            #expect(r.c.window?.reference == other)
            #expect(r.c.window?.name == "Other")
            #expect(r.c.window?.end == nil)
            r.parts.settle()
            #expect(Array(r.trace[asked...]) == Self.decision + Self.claudeStart)
            #expect(r.count("window.close") == 0)
            #expect(r.parts[\.titles] == [AccountLoginText.title("Work"), AccountLoginText.title("Other")])
        }

        // Terminal opens before the end screen goes.
        let (terminal, asked) = try pressed(switchOn: false)
        terminal.parts.stepOff()
        #expect(terminal.c.windowIsUp)
        terminal.parts.stepMain()
        #expect(Array(terminal.trace[asked...]) == Self.decision + ["lock.release", "terminal", "window.close"])
        #expect(terminal.terminals == [.login(ref: other, name: "Other", cli: terminal.parts.cliNow(.claude),
                                              agreed: .noLogin)])
        #expect(terminal.c.window == nil)
        #expect(terminal.c.state == .idle)

        // A refusal leaves the end screen as it was.
        let (refused, from) = try pressed()
        refused.parts[\.target] = .changed
        refused.parts.settle()
        #expect(Array(refused.trace[from...]) == ["lock.take", "target", "lock.release", "refusal"])
        #expect(refused.refusals == [AccountLoginText.failure(.accountChanged, tool: .claude, account: "Other")])
        #expect(refused.c.state == .ended)
        #expect(refused.c.window?.reference == refused.ref)
        #expect(refused.result == AccountLoginText.cancelled)
        #expect(refused.buttons == [.close, .openTerminal, .tryAgain])
        #expect(refused.count("window.close") == 0)

        // "Log In Now" never opens Terminal: it is refused, and the end screen stays.
        let (now, mark) = try pressed(.logInNow, switchOn: false)
        now.parts.settle()
        #expect(Array(now.trace[mark...]) == Self.decision + ["lock.release", "refusal"])
        #expect(now.refusals == [AccountLoginText.failure(.logInNowSkipped, tool: .claude, account: "Other")])
        #expect(now.terminals.isEmpty)
        #expect(now.c.state == .ended)
        #expect(now.c.window?.reference == now.ref)
        #expect(now.count("window.close") == 0)

        // A warning for the other account leaves the end screen up; its "Open Terminal" then closes it after
        // Terminal opened.
        let (warned, start) = try pressed()
        warned.logsIn()
        warned.parts.settle()
        #expect(warned.c.sheet?.reference == other)
        #expect(warned.c.state == .ended)
        #expect(warned.c.window?.reference == warned.ref)
        #expect(warned.count("window.close") == 0)
        warned.c.press(.sheetTerminal, reference: other, name: "Other")
        warned.parts.settle()
        #expect(Array(warned.trace[start...]) == Self.decision + ["lock.release"] + Self.decision
            + ["lock.release", "terminal", "window.close"])
        #expect(warned.terminals == [.login(ref: other, name: "Other", cli: warned.parts.cliNow(.claude),
                                            agreed: .hasLogin)])
        #expect(warned.c.window == nil)
        #expect(warned.c.state == .idle)

        // The press was not made on the end screen, so it goes on when the end screen is closed meanwhile,
        // by "Close" or by the person closing the window.
        for byButton in [true, false] {
            let (r, asked) = try pressed()
            if byButton { r.c.close() } else { r.parts.closeWindow() }
            #expect(r.c.window == nil)
            #expect(r.c.state == .deciding)
            r.parts.settle()
            #expect(r.c.state == .waitingForLinkOrCode)
            #expect(r.c.window?.reference == other)
            #expect(Array(r.trace[asked...]) == (byButton ? ["window.close"] : []) + Self.decision + Self.claudeStart)

            let (t, from) = try pressed(switchOn: false)
            if byButton { t.c.close() } else { t.parts.closeWindow() }
            t.parts.settle()
            #expect(t.terminals.count == 1)
            #expect(t.c.state == .idle)
            #expect(t.c.window == nil)
            // Terminal opens, and the end screen that is already gone is not closed a second time.
            #expect(Array(t.trace[from...]) == (byButton ? ["window.close"] : []) + Self.decision
                + ["lock.release", "terminal"])
        }
    }

    @Test func closingTheWindowWhileOpenTerminalStopsTheAttemptCallsTerminalOff() {
        for state in CoordRig.active {
            // The person closes the window before the stopping work has run, and after it has run.
            for late in [false, true] {
                let r = CoordRig()
                r.to(state)
                r.press(.windowTerminal)
                #expect(r.c.state == .stopping)
                if late { r.parts.stepOff() }
                r.parts.closeWindow()
                #expect(r.c.window == nil)
                r.parts.settle()
                // Closing the window counts as "Cancel": no end screen, no Terminal, and no decision asked for.
                #expect(r.terminals.isEmpty)
                #expect(r.c.window == nil)
                #expect(r.c.state == .idle)
                #expect(!r.c.isBusy)
                #expect(r.c.sheet == nil)
                #expect(r.refusals.isEmpty)
                #expect(r.count("lock.take") == 1)
                #expect(r.count("lock.release") == 1)
                #expect(r.count("window.show") == 1)
                #expect(r.count("window.close") == 0)
            }
        }
    }

    // MARK: What arrives too late

    @Test func whateverAnEndedAttemptStillSendsIsIgnored() throws {
        let r = CoordRig()
        r.toBrowser()
        let old = try #require(r.parts[\.launches].first)
        r.c.cancel()
        r.parts.settle()
        let shown = r.c.window
        old.ended(StreamedEnd(how: .exited(0), groupGone: true))
        old.output(Data("Open this page and type your password.\n".utf8))
        r.parts[\.browserClosed].first?()
        r.parts.settle()
        #expect(r.c.window == shown)
        #expect(r.c.state == .ended)

        // A second attempt runs; the first one's callbacks arrive during it.
        r.press(.tryAgain)
        r.parts.stepOff()
        r.parts.stepMain()
        r.parts.stepOff()
        r.parts.stepMain()
        r.handOver()
        r.parts.settle()
        #expect(r.c.state == .browserOpen)
        old.ended(StreamedEnd(how: .exited(1), groupGone: true))
        old.output(Data("Open this page and type your password.\n".utf8))
        r.parts[\.browserClosed].first?()
        r.parts[\.windowClosed].first?()
        r.parts.settle()
        #expect(r.c.state == .browserOpen)
        #expect(r.c.window != nil)
        #expect(!old.mayResume())
        #expect(r.parts[\.launches].last?.mayResume() == true)
        #expect(r.count("tool.stop") == 1)
        #expect(r.count("browser.close") == 1)
    }

    @Test func aCheckThatAnswersAfterTheAttemptEndedShowsNoBrowserWindow() {
        for tool in [Identity.Tool.claude, .codex] {
            let r = CoordRig(tool)
            r.toWaiting()
            r.handOver()
            r.parts.stepMain()
            r.c.cancel()
            r.parts.settle()
            #expect(r.result == AccountLoginText.cancelled)
            #expect(!r.trace.contains("browser.open"))
            #expect(r.c.window?.code == nil)
        }
        // A link that arrives after the attempt ended.
        let late = CoordRig()
        late.toWaiting()
        late.c.cancel()
        late.handOver()
        late.parts.settle()
        #expect(!late.trace.contains("browser.open"))
        #expect(!late.trace.contains("relay.confirm"))
        // No timer of an ended attempt is left behind.
        #expect(late.parts[\.timers].isEmpty)
        late.parts.advance(2000)
        #expect(late.result == AccountLoginText.cancelled)
    }

    @Test func aTimerOfAnEndedAttemptDoesNothingToTheNextOne() {
        let r = CoordRig()
        r.toWaiting()
        let old = r.parts[\.timers]
        #expect(!old.isEmpty)
        r.c.cancel()
        r.parts.settle()
        r.c.close()
        r.toWaiting()
        // The clock is past the time the new attempt has for its link, but its own timer has not gone off yet.
        r.parts.sleep(31)
        for timer in old { timer.fire() }
        r.parts.settle()
        #expect(r.c.state == .waitingForLinkOrCode)
        #expect(r.count("tool.stop") == 1)
    }

    @Test func theClosedWindowOfAnEarlierAttemptDoesNotCloseALaterEndScreen() {
        let r = CoordRig()
        r.toWaiting()
        r.c.cancel()
        r.parts.settle()
        let first = r.parts[\.windowClosed].first
        r.c.close()
        r.toWaiting()
        r.c.cancel()
        r.parts.settle()
        #expect(r.c.state == .ended)
        first?()
        #expect(r.c.state == .ended)
        #expect(r.c.window != nil)
        #expect(r.result == AccountLoginText.cancelled)
    }

    @Test func aCheckOfAnEarlierAttemptShowsNoBrowserWindowForTheNextOne() {
        for tool in [Identity.Tool.claude, .codex] {
            let r = CoordRig(tool)
            r.toWaiting()
            r.handOver()
            r.parts.stepMain()
            // The check of what the tool handed over is held back until the attempt has ended and another runs.
            let check = r.parts.takeOff()
            #expect(check != nil)
            r.c.cancel()
            r.parts.settle()
            r.c.close()
            r.toWaiting()
            check?()
            r.parts.settle()
            #expect(r.c.state == .waitingForLinkOrCode)
            #expect(!r.trace.contains("browser.open"))
            #expect(r.count("tool.stop") == 1)
        }
    }

    @Test func whatArrivesWhileStoppingIsNotLookedAt() {
        let r = CoordRig()
        r.toWaiting()
        // The link is on its way to the main thread when the person cancels.
        r.handOver()
        r.c.cancel()
        r.parts.stepMain()
        #expect(r.c.state == .stopping)
        r.parts.settle()
        #expect(!r.trace.contains("relay.confirm"))
        #expect(!r.trace.contains("browser.open"))
        #expect(r.result == AccountLoginText.cancelled)
    }

    @Test func anAnswerDeliveredOnceMoreIsIgnored() {
        // The decision.
        let decision = CoordRig()
        decision.press()
        decision.parts.stepOff()
        let decided = decision.parts.takeMain()
        decided?()
        #expect(decision.c.state == .starting)
        decided?()
        #expect(decision.c.state == .starting)
        #expect(decision.count("window.show") == 1)
        decision.parts.settle()
        #expect(decision.count("tool.start") == 1)

        // The start of an earlier attempt, arriving while the next one is still being started.
        let start = CoordRig()
        start.toStarting()
        start.parts.stepOff()
        let started = start.parts.takeMain()
        started?()
        #expect(start.c.state == .waitingForLinkOrCode)
        start.c.cancel()
        start.parts.settle()
        start.c.close()
        start.toStarting()
        started?()
        #expect(start.c.state == .starting)
        start.parts.settle()
        #expect(start.c.state == .waitingForLinkOrCode)
        #expect(start.count("tool.start") == 2)

        // The end of an earlier attempt's stopping, arriving while the next one is being stopped.
        let stop = CoordRig()
        stop.toWaiting()
        stop.c.cancel()
        let stopping = stop.parts.takeOff()
        stopping?()
        stopping?()
        stop.parts.stepMain()
        #expect(stop.c.state == .ended)
        let stopped = stop.parts.takeMain()
        #expect(stopped != nil)
        stop.c.close()
        stop.toWaiting()
        stop.c.cancel()
        let before = stop.count("tool.stop")
        stopped?()
        #expect(stop.c.state == .stopping)
        #expect(stop.c.window?.end == nil)
        stop.parts.settle()
        #expect(stop.c.state == .ended)
        #expect(stop.count("tool.stop") == before + 1)
    }

    // MARK: The lock after a failed start

    @Test func theLockIsKeptWhenAFailedStartLeftNoRecordAndNoConfirmation() {
        let r = CoordRig()
        r.parts[\.startFailure] = AccountLoginRunner.Failure(step: .resume, ending: .notConfirmed,
                                                             recordRemains: false)
        r.decide()
        #expect(r.c.state == .ended)
        #expect(r.result == r.text(.stopUnconfirmed))
        #expect(r.buttons == [.close])
        #expect(!r.trace.contains("lock.release"))
        #expect(!r.trace.contains("record.remove"))
        // From now on no login starts from this app, and the lock is not asked for again.
        r.c.close()
        for press in [AccountLoginCoordinator.Press.logIn, .logInNow] {
            r.decide(press)
            r.c.press(press, reference: CoordParts.ref(.codex, slug: "other"), name: "Other")
        }
        r.parts.settle()
        #expect(r.count("lock.take") == 1)
        #expect(r.refusals == [
            r.text(.stopUnconfirmed), AccountLoginText.failure(.stopUnconfirmed, tool: .claude, account: "Other"),
            r.text(.stopUnconfirmed), AccountLoginText.failure(.stopUnconfirmed, tool: .claude, account: "Other"),
        ])
        #expect(!r.trace.contains("lock.release"))
    }

    @Test func theLockIsGivenBackWhenARecordOrAConfirmationGuardsInItsPlace() {
        // Not confirmed, but the record is there: the record stays, the lock goes.
        let record = CoordRig()
        record.parts[\.startFailure] = AccountLoginRunner.Failure(step: .resume, ending: .notConfirmed,
                                                                  recordRemains: true)
        record.decide()
        #expect(record.result == record.text(.stopUnconfirmed))
        #expect(record.buttons == [.close])
        #expect(!record.trace.contains("record.remove"))
        #expect(record.count("lock.release") == 1)

        // Confirmed gone with a record: the record is deleted before the lock is given back.
        let gone = CoordRig()
        gone.parts[\.startFailure] = AccountLoginRunner.Failure(step: .resume, ending: .confirmedGone,
                                                                recordRemains: true)
        gone.decide()
        #expect(gone.result == gone.text(.couldNotStart))
        #expect(gone.tail(after: "tool.start")
            == ["relay.close", "reading", "relay.removeFolder", "record.remove", "lock.release"])
        #expect(gone.buttons == [.close, .openTerminal, .tryAgain])

        // Nothing was started at all.
        let none = CoordRig()
        none.parts[\.startFailure] = AccountLoginRunner.Failure(step: .launch, ending: .nothingStarted,
                                                                recordRemains: false)
        none.decide()
        #expect(none.result == none.text(.couldNotStart))
        #expect(!none.trace.contains("record.remove"))
        #expect(none.count("lock.release") == 1)
    }

    /// A start that was refused before anything was started wrote no record. A record that is there all the same
    /// was written by something else, an earlier login for one, and it stays where it is.
    @Test func aRecordThisAttemptDidNotWriteStaysAfterARefusedStart() throws {
        // Every step at which the real start refuses without having started anything.
        let steps: [AccountLoginRunner.Step] = [.tool, .lock, .earlierRecord, .toolChanged, .environment, .launch]
        for step in steps {
            for tool in [Identity.Tool.claude, .codex] {
                let r = CoordRig(tool)
                let failure = AccountLoginRunner.Failure(step: step, ending: .nothingStarted, recordRemains: true)
                let said = try #require(failure.shown)
                r.parts[\.startFailure] = failure
                r.decide()
                #expect(r.c.state == .ended, "\(step) \(tool)")
                #expect(r.result == r.text(said), "\(step) \(tool)")
                #expect(!r.trace.contains("record.remove"), "\(step) \(tool)")
                #expect(r.count("lock.release") == 1, "\(step) \(tool)")
                // Stopping still runs in its order, without that one step, and the lock goes last.
                let relayFirst = ["relay.close", "reading", "relay.removeFolder", "lock.release"]
                #expect(r.tail(after: "tool.start") == (tool == .claude ? relayFirst : ["reading", "lock.release"]),
                        "\(step) \(tool)")
                // The lock was given back, so the next press is decided afresh and takes it again.
                #expect(r.buttons == [.close, .openTerminal, .tryAgain], "\(step) \(tool)")
                r.c.close()
                r.parts[\.startFailure] = nil
                r.decide()
                #expect(r.count("lock.take") == 2, "\(step) \(tool)")
                #expect(r.c.state == .waitingForLinkOrCode, "\(step) \(tool)")
            }
        }

        // A record that a failed start of this attempt left is still deleted once the tool is confirmed gone.
        let own = CoordRig()
        own.parts[\.startFailure] = AccountLoginRunner.Failure(step: .resume, ending: .confirmedGone, recordRemains: true)
        own.decide()
        #expect(own.count("record.remove") == 1)
        #expect(own.tail(after: "record.remove") == ["lock.release"])
    }

    // MARK: Quit

    @Test func quitWithNothingRunningAnswersAtOnce() {
        let r = CoordRig()
        #expect(!r.c.isQuitting)
        r.quit()
        #expect(r.c.isQuitting)
        #expect(r.replies == 1)
        #expect(r.parts[\.timers].isEmpty)
        r.quit()
        #expect(r.replies == 2)

        let sheet = CoordRig()
        sheet.logsIn()
        sheet.decide()
        sheet.quit()
        #expect(sheet.c.sheet == nil)
        #expect(sheet.replies == 1)
    }

    @Test func aPressAfterQuitIsDropped() {
        for press in AccountLoginCoordinator.Press.allCases {
            let r = CoordRig()
            r.quit()
            r.press(press)
            r.c.press(press, reference: nil, name: "Work")
            #expect(r.parts[\.offJobs].isEmpty)
            #expect(r.c.state == .idle)
            r.parts.settle()
            r.c.cancel()
            r.c.close()
            r.c.cancelSheet()
            r.c.macWoke()
            r.c.refreshAvailability()
            r.parts.settle()
            #expect(r.trace.isEmpty)
            #expect(r.refusals.isEmpty && r.terminals.isEmpty)
            #expect(r.c.window == nil && r.c.sheet == nil)
            #expect(r.replies == 1)
        }
    }

    @Test func quitWhileADecisionIsInFlightHoldsTheAnswerAndStartsNothing() {
        // Quit arrives before the decision's background half has run: not even the lock is asked for.
        let before = CoordRig()
        before.press()
        before.quit()
        #expect(before.replies == 0)
        #expect(before.c.isBusy)
        before.parts.stepOff()
        #expect(before.trace.isEmpty)
        #expect(before.replies == 0)
        before.parts.stepMain()
        #expect(before.replies == 1)
        #expect(before.c.state == .idle)
        before.parts.settle()
        #expect(before.trace.isEmpty)

        // Quit arrives after the background half said "start": the lock is given back and nothing starts.
        let start = CoordRig()
        start.press()
        start.parts.stepOff()
        #expect(start.trace == Self.decision)
        start.quit()
        #expect(start.replies == 0)
        start.parts.stepMain()
        #expect(start.replies == 1)
        #expect(start.c.window == nil)
        #expect(start.c.state == .idle)
        start.parts.settle()
        #expect(start.trace == Self.decision + ["lock.release"])
        #expect(start.replies == 1)

        // Quit arrives after the background half said "warn": no sheet is shown.
        let warn = CoordRig()
        warn.logsIn()
        warn.press()
        warn.parts.stepOff()
        warn.quit()
        warn.parts.settle()
        #expect(warn.c.sheet == nil)
        #expect(warn.replies == 1)
    }

    @Test func aTerminalLaunchNotYetHandedOverIsDroppedAtQuit() {
        let rigs: [(CoordRig, CoordRig.Press)] = [
            (CoordRig(), .logIn), (CoordRig(.codex), .logIn), (CoordRig(.antigravity), .logIn),
        ]
        for (r, press) in rigs {
            r.parts[\.switchOn] = false
            r.press(press)
            r.parts.stepOff()
            r.quit()
            r.parts.settle()
            #expect(r.terminals.isEmpty)
            #expect(!r.trace.contains("terminal"))
            #expect(r.replies == 1)
        }
        // The same from a warning sheet's button.
        let sheet = CoordRig()
        sheet.logsIn()
        sheet.decide()
        sheet.press(.sheetTerminal)
        sheet.parts.stepOff()
        sheet.quit()
        sheet.parts.settle()
        #expect(sheet.terminals.isEmpty)
        #expect(sheet.c.sheet == nil)
        #expect(sheet.replies == 1)
        // And after "Open Terminal" in the login window, whose attempt was stopped first.
        let window = CoordRig()
        window.toBrowser()
        window.press(.windowTerminal)
        window.parts.stepOff()
        window.parts.stepMain()
        #expect(window.c.state == .deciding)
        window.parts.stepOff()
        window.quit()
        #expect(window.replies == 0)
        window.parts.settle()
        #expect(window.terminals.isEmpty)
        #expect(window.replies == 1)
    }

    @Test func quitInEveryActiveStateStopsTheAttemptAndAnswersWhenStoppingHasCompleted() {
        for tool in [Identity.Tool.claude, .codex] {
            for state in CoordRig.active {
                let r = CoordRig(tool)
                r.to(state)
                r.quit()
                #expect(r.c.state == .stopping)
                #expect(r.c.isBusy)
                #expect(r.replies == 0)
                #expect(r.c.window?.code == nil)
                #expect(r.parts[\.launches].last?.mayResume() != true)
                r.parts.settle()
                #expect(r.replies == 1)
                #expect(r.c.state == .ended)
                #expect(r.result == AccountLoginText.cancelled)
                #expect(r.buttons == [.close])
                #expect(r.count("lock.release") == 1)
                if state == .starting { #expect(!r.trace.contains("tool.start")) }
                // Nothing is offered and nothing is taken any more.
                let before = r.trace
                r.decide(.tryAgain)
                r.decide(.windowTerminal)
                r.decide(.logIn)
                #expect(r.trace == before)
                r.parts.advance(10)
                #expect(r.replies == 1)
            }
        }
    }

    @Test func quitWhileStoppingAndOnAnEndScreen() {
        let stopping = CoordRig()
        stopping.toBrowser()
        stopping.c.cancel()
        stopping.quit()
        #expect(stopping.replies == 0)
        stopping.parts.settle()
        #expect(stopping.replies == 1)
        #expect(stopping.result == AccountLoginText.cancelled)
        #expect(stopping.buttons == [.close])

        let terminal = CoordRig()
        terminal.toBrowser()
        terminal.press(.windowTerminal)
        terminal.quit()
        terminal.parts.settle()
        #expect(terminal.replies == 1)
        #expect(terminal.terminals.isEmpty)
        #expect(terminal.count("lock.take") == 1)
        #expect(terminal.buttons == [.close])

        let ended = CoordRig()
        ended.toBrowser()
        ended.c.cancel()
        ended.parts.settle()
        #expect(ended.buttons == [.close, .openTerminal, .tryAgain])
        ended.quit()
        #expect(ended.replies == 1)
        #expect(ended.buttons == [.close])
        let before = ended.trace
        ended.decide(.tryAgain)
        ended.decide(.windowTerminal)
        #expect(ended.trace == before)
        ended.c.close()
        #expect(ended.c.window == nil)
    }

    @Test func quitWaitsAtMostFiveSecondsAndAnswersExactlyOnce() {
        // Stopping does not complete in time: the record is still there when the app answers.
        let stopping = CoordRig()
        stopping.toBrowser()
        stopping.quit()
        stopping.parts.advance(4, settling: false)
        #expect(stopping.replies == 0)
        stopping.parts.advance(1, settling: false)
        #expect(stopping.replies == 1)
        #expect(!stopping.trace.contains("record.remove"))
        #expect(stopping.c.state == .stopping)
        // Whoever asks after those five seconds is answered at once, and no second wait begins.
        stopping.quit()
        #expect(stopping.replies == 2)
        #expect(stopping.parts[\.timers].isEmpty)
        stopping.parts.settle()
        #expect(stopping.replies == 2)
        #expect(stopping.trace.contains("record.remove"))
        stopping.parts.advance(10)
        #expect(stopping.replies == 2)

        // A decision does not come back in time.
        let deciding = CoordRig()
        deciding.press()
        deciding.quit()
        deciding.parts.advance(4, settling: false)
        #expect(deciding.replies == 0)
        deciding.parts.advance(1, settling: false)
        #expect(deciding.replies == 1)
        deciding.parts.settle()
        deciding.parts.advance(10)
        #expect(deciding.replies == 1)

        // Stopping completes in time: the timer does not answer a second time.
        let quick = CoordRig()
        quick.toBrowser()
        quick.quit()
        quick.parts.settle()
        #expect(quick.replies == 1)
        #expect(quick.parts[\.timers].isEmpty)
        quick.parts.advance(10)
        #expect(quick.replies == 1)
    }

    @Test func quitAskedTwiceTogetherWithOtherWorkAnswersEachAskerOnce() {
        let r = CoordRig()
        r.c.refreshAvailability()
        r.press()
        r.quit()
        r.quit()
        #expect(r.replies == 0)
        r.parts.settle()
        #expect(r.replies == 2)
        // The availability that was being worked out is dropped, and the decision asked for nothing.
        #expect(r.c.availability.isEmpty)
        #expect(r.trace == ["cli", "cli"])
        r.parts.advance(10)
        #expect(r.replies == 2)

        // An attempt being stopped and a second quit while it is.
        let busy = CoordRig()
        busy.toBrowser()
        busy.c.refreshAvailability()
        busy.quit()
        busy.parts.stepOff()
        busy.quit()
        #expect(busy.replies == 0)
        busy.parts.settle()
        #expect(busy.replies == 2)
    }

    @Test func aToolWhoseStartCompletesAfterQuitIsEndedWhileStillPaused() {
        for tool in [Identity.Tool.claude, .codex] {
            let r = CoordRig(tool)
            let c = r.c, parts = r.parts
            parts[\.onStart] = {
                MainActor.assumeIsolated {
                    c.quit { parts.with { $0.replies += 1 } }
                }
            }
            r.toStarting()
            parts.stepOff()
            #expect(r.trace.contains("tool.killedPaused"))
            #expect(!r.trace.contains("tool.resumed"))
            #expect(r.c.state == .stopping)
            #expect(r.replies == 0)
            parts.settle()
            #expect(r.replies == 1)
            #expect(r.result == AccountLoginText.cancelled)
            #expect(r.buttons == [.close])
            #expect(!r.trace.contains("tool.resumed"))
            #expect(r.count("lock.release") == 1)
        }
    }

    @Test func aStartedToolMayGoOnOnlyWhileItsAttemptIsCurrentAndTheAppIsNotQuitting() throws {
        let quit = CoordRig()
        quit.toWaiting()
        let launch = try #require(quit.parts[\.launches].first)
        #expect(launch.mayResume())
        quit.quit()
        #expect(!launch.mayResume())

        let cancelled = CoordRig()
        cancelled.toWaiting()
        let other = try #require(cancelled.parts[\.launches].first)
        #expect(other.mayResume())
        cancelled.c.cancel()
        #expect(!other.mayResume())

        // Cancel arrives while the start is in flight: the tool is ended paused, and never stopped twice.
        let racing = CoordRig()
        let c = racing.c
        racing.parts[\.onStart] = { MainActor.assumeIsolated { c.cancel() } }
        racing.decide()
        #expect(racing.trace.contains("tool.killedPaused"))
        #expect(!racing.trace.contains("tool.resumed"))
        #expect(racing.result == AccountLoginText.cancelled)
    }

    // MARK: Availability and the refusing parts

    @Test func availabilityDependsOnlyOnTheToolTheSwitchAndTheBrowserWindow() {
        let r = CoordRig()
        #expect(r.c.availability.isEmpty)
        #expect(!r.c.available(.claude))
        r.c.refreshAvailability()
        #expect(r.c.availability.isEmpty)
        r.parts.settle()
        #expect(r.c.available(.claude))
        #expect(r.c.available(.codex))
        #expect(!r.c.available(.antigravity))
        // It asks which file each tool is, and nothing about any account or lock.
        #expect(r.trace == ["cli", "cli"])
        #expect(r.c.state == .idle)

        r.parts[\.sha] = [.claude: CoordParts.sha(.claude), .codex: String(repeating: "3", count: 64)]
        r.c.refreshAvailability()
        r.parts.settle()
        #expect(r.c.available(.claude))
        #expect(!r.c.available(.codex))

        r.parts[\.switchOn] = false
        r.c.refreshAvailability()
        r.parts.settle()
        #expect(!r.c.available(.claude))

        r.parts[\.switchOn] = true
        r.parts[\.cliFound] = false
        r.c.refreshAvailability()
        r.parts.settle()
        #expect(!r.c.available(.claude) && !r.c.available(.codex))

        r.parts[\.cliFound] = true
        r.parts[\.sha] = [.claude: CoordParts.sha(.claude), .codex: CoordParts.sha(.codex)]
        r.parts[\.machine] = AccountLoginCapabilities.Machine(macOSMajor: 14, browser: "org.example", browserMajor: 1)
        r.c.refreshAvailability()
        r.parts.settle()
        #expect(!r.c.available(.claude) && !r.c.available(.codex))
        #expect(!r.trace.contains("lock.take") && !r.trace.contains("reading") && !r.trace.contains("target"))
    }

    @Test func theRefusingPartsRefuseEveryPressAndStartNothing() {
        let refusing = AccountLoginDeps.refusing
        var taken = false
        if case .failed = refusing.takeLock() { taken = true }
        #expect(taken)
        #expect(refusing.cli(.claude) == nil)
        #expect(refusing.cli(.codex) == nil)
        #expect(!refusing.cliUnchanged(CoordParts().cliNow(.claude), .claude))
        #expect(!refusing.switchOn())
        #expect(refusing.capabilities.clis.isEmpty)
        #expect(refusing.capabilities.windows.isEmpty)
        #expect(refusing.openRelay({ true }, { _ in }) == nil)
        #expect(refusing.reading(CoordParts.ref(.claude)).evidence == nil)
        #expect(refusing.reading(CoordParts.ref(.claude)).target != .same)
        #expect(refusing.target(CoordParts.ref(.claude)) != .same)

        for tool in Identity.Tool.allCases {
            let parts = CoordParts()
            let fake = parts.deps
            var deps = AccountLoginDeps.refusing
            deps.offMain = fake.offMain
            deps.onMain = fake.onMain
            deps.showRefusal = fake.showRefusal
            let c = AccountLoginCoordinator(deps)
            let ref = CoordParts.ref(tool)
            let notSafe = AccountLoginText.failure(.notSafe, tool: tool, account: "Work")
            for press in [AccountLoginCoordinator.Press.logIn, .logInNow] {
                c.press(press, reference: ref, name: "Work")
                parts.settle()
            }
            #expect(parts[\.refusals] == [notSafe, notSafe])
            for press in [AccountLoginCoordinator.Press.sheetTerminal, .windowTerminal, .tryAgain] {
                c.press(press, reference: ref, name: "Work")
                parts.settle()
            }
            #expect(parts[\.trace] == ["refusal", "refusal"])
            #expect(c.state == .idle)
            #expect(c.window == nil && c.sheet == nil)
            c.refreshAvailability()
            parts.settle()
            #expect(!c.available(tool))
        }
    }
}
