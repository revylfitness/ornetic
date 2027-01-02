import Foundation
import SwiftUI
import ProfileKit
import DeckPresenter

/// What other threads report while an attempt runs. Each is brought to the main thread before it is looked at.
private enum AttemptEvent: Sendable {
    case relay(AccountLoginRelayServer.Outcome)
    case output(Data)
    case toolEnded(StreamedEnd)
}

/// What the tool handed over for the browser window: Claude Code's link, or Codex's code. It lives only inside the
/// check that runs before the browser window is shown.
private enum HandedOver: Sendable {
    case link(AccountLoginLink)
    case code(AccountLoginCode)
}

/// One in-app login attempt, from the moment the decision said "start" until stopping has completed.
@MainActor
private final class Attempt {
    let generation: UInt64
    let ref: AccountRef
    let name: String
    let cli: CLIIdentity
    let route: AccountLoginCapabilities.Route
    let hold: AccountLoginHold
    /// Why the attempt left its active states. Set once.
    var reason: AccountLoginEnding.Reason?
    /// Whether the start's answer has come back. Stopping waits for it, because it carries what must be stopped.
    var startReturned = false
    var relay: AccountLoginRelay?
    var running: AccountLoginRunning?
    var runnerFailure: AccountLoginRunner.Failure?
    var before: AccountLoginProbe.Evidence?
    var toolEnd: StreamedEnd?
    var browser: AccountLoginBrowser?
    var browserShown = false
    var prompt: AccountLoginPrompt?
    /// When the whole attempt has taken too long.
    var limitAt: TimeInterval = 0
    /// When the current wait has taken too long: for the link or the code, or for the tool after the browser
    /// window was closed.
    var stepAt: TimeInterval?
    /// When to ask the Codex reader again about a line that was left standing.
    var quietAt: TimeInterval?
    var timer: AccountLoginTimer?
    /// What arrived before the start's answer, in the order it arrived.
    var pending: [AttemptEvent] = []
    /// A check before the browser window is in flight.
    var checking = false
    /// "Open Terminal" was pressed in the login window: a fresh decision follows a confirmed stop.
    var followUp = false
    /// The person closed the login window, so no end screen can be shown.
    var windowClosed = false

    init(generation: UInt64, ref: AccountRef, name: String, cli: CLIIdentity,
         route: AccountLoginCapabilities.Route, hold: AccountLoginHold) {
        self.generation = generation
        self.ref = ref
        self.name = name
        self.cli = cli
        self.route = route
        self.hold = hold
    }
}

/// The blocking halves of the coordinator's work. Each runs away from the main thread and returns a value.
private enum AccountLoginJobs {
    struct Ask: Sendable {
        var press: AccountLoginRules.Press
        var ref: AccountRef
        var switchOn: Bool
        /// The warning sheet whose "Open Terminal" was pressed, if this decision is for one.
        var shown: AccountLoginSheet?
    }

    struct Decision: Sendable {
        var result: AccountLoginRules.Result
        /// The lock, still held, only when the result is to start in the app.
        var hold: AccountLoginHold?
        var cli: CLIIdentity?
        var state: AccountLoginState?
        var route: AccountLoginCapabilities.Route?
    }

    /// One fresh decision: the lock without waiting, the account, the tool, then what is there. Each step is
    /// asked only if every step before it passed, and the lock is given back before returning unless an in-app
    /// attempt is to start. Antigravity stops after the account check: nothing is read about its login.
    static func decide(_ ask: Ask, _ deps: AccountLoginDeps, _ flags: AccountLoginFlags) -> Decision {
        let tool = ask.ref.tool
        var lock = AccountLoginRules.Lock.taken
        var target = AccountLoginRules.Target.same
        var cliFound = true
        var state = AccountLoginState.cantTell
        var cliMatches = false
        var windowMatches = false
        var sameCLI = false
        func facts() -> AccountLoginRules.Facts {
            AccountLoginRules.Facts(quittingOrBusy: flags.isQuitting, lock: lock, target: target, cliFound: cliFound,
                                    state: state, switchOn: ask.switchOn, cliMatches: cliMatches,
                                    windowMatches: windowMatches)
        }
        func early() -> AccountLoginRules.Result? { AccountLoginRules.early(tool: tool, facts()) }
        func rule() -> AccountLoginRules.Result {
            if let shown = ask.shown {
                return AccountLoginRules.sheetTerminal(tool: tool, facts(), shownState: shown.shownState,
                                                       sameCLI: sameCLI)
            }
            return AccountLoginRules.decide(ask.press, tool: tool, facts())
        }

        if let refused = early() { return Decision(result: refused) }
        let take = deps.takeLock()
        var hold: AccountLoginHold?
        if case .taken(let held) = take { hold = held }
        /// Gives the lock back and answers without an attempt.
        func leave(_ result: AccountLoginRules.Result) -> Decision {
            hold?.release()
            return Decision(result: result == .startInApp ? .refuse(.notSafe) : result)
        }
        lock = AccountLoginEnding.lock(take)
        if let refused = early() { return leave(refused) }
        target = AccountLoginEnding.target(deps.target(ask.ref))
        if let refused = early() { return leave(refused) }
        if tool == .antigravity { return leave(rule()) }
        guard let cli = deps.cli(tool) else {
            cliFound = false
            return leave(early() ?? .refuse(.cliMissing))
        }
        let reading = deps.reading(ask.ref)
        target = AccountLoginEnding.target(reading.target)
        if let refused = early() { return leave(refused) }
        state = (reading.evidence ?? .unknown).state
        let entry = deps.capabilities.cli(tool, sha256: cli.sha256)
        cliMatches = entry != nil
        windowMatches = deps.capabilities.windowMatches(deps.machine())
        sameCLI = ask.shown?.shownCLI == cli
        var result = rule()
        if result == .startInApp, entry == nil || hold == nil { result = .refuse(.notSafe) }
        if result != .startInApp {
            hold?.release()
            hold = nil
        }
        return Decision(result: result, hold: hold, cli: cli, state: state, route: entry?.route)
    }

    struct StartInput: Sendable {
        var ref: AccountRef
        var cli: CLIIdentity
        var wantsRelay: Bool
        var hold: AccountLoginHold
        var generation: UInt64
    }

    struct Started: Sendable {
        /// What the end screen says if the tool is not running; nil when it is.
        var failure: AccountLoginFailure?
        var relay: AccountLoginRelay?
        var running: AccountLoginRunning?
        var runnerFailure: AccountLoginRunner.Failure?
        var before: AccountLoginProbe.Evidence?
    }

    /// The last checks under the lock, then the relay, then the tool. Nothing is started unless the account is
    /// still the same, still shows no login at all, the tool's file is unchanged, and the attempt is still the
    /// current one in an app that is not quitting.
    static func start(_ i: StartInput, _ deps: AccountLoginDeps, _ flags: AccountLoginFlags,
                      _ deliver: @escaping @Sendable (AttemptEvent) -> Void) -> Started {
        var out = Started()
        let generation = i.generation
        guard flags.isCurrent(generation) else {
            out.failure = .notSafe
            return out
        }
        let reading = deps.reading(i.ref)
        switch reading.target {
        case .same: break
        case .changed:
            out.failure = .accountChanged
            return out
        case .unusable:
            out.failure = .folderUnknown
            return out
        }
        guard let before = reading.evidence, before.state == .noLogin else {
            out.failure = .accountChanged
            return out
        }
        out.before = before
        guard deps.cliUnchanged(i.cli, i.ref.tool) else {
            out.failure = .notSafe
            return out
        }
        guard flags.isCurrent(generation), i.hold.turnIntoAttempt() else {
            out.failure = .notSafe
            return out
        }
        if i.wantsRelay {
            guard let relay = deps.openRelay({ flags.wantsLink(generation) }, { deliver(.relay($0)) }) else {
                out.failure = .couldNotStart
                return out
            }
            out.relay = relay
        }
        let launch = AccountLoginLaunch(
            ref: i.ref, cli: i.cli, relay: out.relay?.relay, attemptFolder: out.relay?.folder,
            mayResume: { flags.isCurrent(generation) },
            output: { deliver(.output($0)) },
            ended: { deliver(.toolEnded($0)) })
        switch i.hold.start(launch) {
        case .success(let running):
            out.running = running
            out.relay?.tool(running.tool)
        case .failure(let failure):
            out.runnerFailure = failure
            out.failure = failure.shown ?? .couldNotStart
        }
        return out
    }

    struct StopInput: Sendable {
        var ref: AccountRef
        var reason: AccountLoginEnding.Reason
        var browserShown: Bool
        var before: AccountLoginProbe.Evidence?
        var relay: AccountLoginRelay?
        var running: AccountLoginRunning?
        /// The tool ended by itself and its group was seen empty then.
        var endConfirmed: Bool
        var runnerFailure: AccountLoginRunner.Failure?
        var hold: AccountLoginHold
    }

    struct Stopped: Sendable {
        var ending: AccountLoginEnding
        var confirmed: Bool
        var snapshot: AccountLoginProbe.Reading
        /// The lock was not given back, because nothing else keeps a second login from starting.
        var lockKept: Bool
    }

    /// The blocking steps of stopping, in their fixed order, each only for what the attempt really has: close
    /// the relay; end the tool and confirm its group is empty; read what is there, once, still under the lock;
    /// decide the end screen from that one reading; remove the attempt's folder; delete the record if the group
    /// is confirmed gone; give the lock back.
    static func stop(_ i: StopInput, _ deps: AccountLoginDeps) -> Stopped {
        i.relay?.close()
        let confirmed: Bool
        if let running = i.running {
            confirmed = i.endConfirmed || running.stop()
        } else if let failure = i.runnerFailure {
            confirmed = failure.ending != .notConfirmed
        } else {
            confirmed = true
        }
        let snapshot = deps.reading(i.ref)
        let ending = AccountLoginEnding.decide(AccountLoginEnding.Facts(
            tool: i.ref.tool, reason: i.reason, browserShown: i.browserShown, confirmedGone: confirmed,
            before: i.before, snapshot: snapshot))
        if let relay = i.relay { _ = relay.removeFolder() }
        // A start that was refused before anything was started wrote no record. A record that is there all the
        // same was written by something else, and it stays.
        let ownRecord = i.runnerFailure.map { $0.recordRemains && $0.ending != .nothingStarted } ?? false
        let recordExists = i.running != nil || ownRecord
        if recordExists, confirmed { _ = i.hold.removeRecord() }
        // A start that failed without a record and without confirming the tool gone leaves only this lock
        // between that tool and a second login, so the lock stays held for as long as the app runs.
        let keep = !confirmed && !recordExists
        if !keep { i.hold.release() }
        return Stopped(ending: ending, confirmed: confirmed, snapshot: snapshot, lockKept: keep)
    }
}

/// The one object that takes every "Log In" press. Each press is one fresh decision under the login lock. At most
/// one in-app attempt runs at a time; it moves through a fixed set of states, is stopped in a fixed order exactly
/// once, and its end screen is decided from one reading taken while stopping. Everything here runs on the main
/// thread; whatever waits is handed to `AccountLoginDeps.offMain` and its answer comes back through `onMain`.
@MainActor @Observable
public final class AccountLoginCoordinator {
    public enum State: Sendable, Equatable, CaseIterable {
        case idle
        case deciding
        case starting
        case waitingForLinkOrCode
        case browserOpen
        case waitingForCLI
        case stopping
        case ended

        /// "Starting" through "waiting for the CLI". Leaving this set always passes through `stopping`, once.
        public var isActive: Bool {
            switch self {
            case .starting, .waitingForLinkOrCode, .browserOpen, .waitingForCLI: true
            case .idle, .deciding, .stopping, .ended: false
            }
        }
    }

    public enum Press: Sendable, Equatable, CaseIterable {
        /// "Log In" or "Log In Again" on an account.
        case logIn
        /// "Log In Now" after an account was created. It never opens Terminal and never shows a warning.
        case logInNow
        /// "Open Terminal" on a warning sheet.
        case sheetTerminal
        /// "Open Terminal" in the login window, during an attempt or on its end screen.
        case windowTerminal
        /// "Try Again" on an end screen.
        case tryAgain
    }

    /// Where the coordinator is.
    public private(set) var state: State = .idle
    /// The warning sheet to show, if any.
    public private(set) var sheet: AccountLoginSheet?
    /// What the login window shows; nil when no login window is up.
    public private(set) var window: AccountLoginWindow?
    /// Per tool, whether the in-app road is available on this Mac. Empty until `refreshAvailability` answered.
    public private(set) var availability: [Identity.Tool: Bool] = [:]

    /// A decision is in flight, or an attempt is running or being stopped. While this is true the app holds its
    /// answer to macOS at quit, and holds a plugin notice for the account.
    public var isBusy: Bool { state == .deciding || state == .stopping || state.isActive }
    /// The login window is up, during an attempt or with its end screen.
    public var windowIsUp: Bool { window != nil }
    /// Whether the in-app road is available for this tool, as last refreshed.
    public func available(_ tool: Identity.Tool) -> Bool { availability[tool] ?? false }

    private struct EndScreen {
        var generation: UInt64
        var ref: AccountRef
        var name: String
        var buttons: AccountLoginEnding.Buttons
    }

    @ObservationIgnored private let deps: AccountLoginDeps
    @ObservationIgnored private let flags = AccountLoginFlags()
    @ObservationIgnored private var attempt: Attempt?
    @ObservationIgnored private var lastGeneration: UInt64 = 0
    @ObservationIgnored private var endScreen: EndScreen?
    /// A lock that is never given back, after a start that left a tool Ornetic could not confirm gone.
    @ObservationIgnored private var kept: (hold: AccountLoginHold, tool: Identity.Tool)?
    @ObservationIgnored private var quitReplies: [@MainActor () -> Void] = []
    @ObservationIgnored private var quitTimer: AccountLoginTimer?
    /// The five seconds the app waits at quit have passed; whoever asks from now on is answered at once.
    @ObservationIgnored private var quitWaitOver = false

    /// A little later than the Codex reader's own deadline, so that asking it then finds the deadline passed.
    private static let slack: TimeInterval = 0.05

    public init(_ deps: AccountLoginDeps) {
        self.deps = deps
    }

    // MARK: Presses

    /// Every press comes here with the account as the pressing view knew it. A press without a reference is
    /// refused, because nothing can be checked against it. While the app is quitting or a decision is in flight
    /// the press is dropped without a word.
    public func press(_ press: Press, reference: AccountRef?, name: String) {
        guard !flags.isQuitting, state != .deciding else { return }
        guard let ref = reference else {
            refuse(.folderUnknown, tool: .claude, account: name)
            return
        }
        switch press {
        case .logIn, .logInNow:
            if let running = attempt {
                refuse(.finishFirst, tool: ref.tool, account: running.name)
                return
            }
            if let kept {
                refuse(.stopUnconfirmed, tool: kept.tool, account: name)
                return
            }
            // An end screen that is up stays where it is until this press has its answer.
            sheet = nil
            decide(press == .logIn ? .logIn : .logInNow, ref, name, shown: nil)
        case .sheetTerminal:
            guard let shown = sheet else { return }
            guard shown.reference == ref, attempt == nil, kept == nil else {
                sheet = nil
                refuse(.accountChanged, tool: ref.tool, account: name)
                return
            }
            decide(.logIn, ref, shown.name, shown: shown)
        case .windowTerminal:
            if let running = attempt {
                // The button is offered only while the attempt runs; while it is being stopped there is none.
                guard state.isActive else { return }
                guard running.ref == ref else {
                    refuse(.accountChanged, tool: ref.tool, account: name)
                    return
                }
                running.followUp = true
                finish(running, .cancelled)
                return
            }
            guard let end = endScreen, end.buttons.openTerminal, end.ref == ref else { return }
            sheet = nil
            decide(.windowTerminal, ref, end.name, shown: nil, endScreen: end.generation)
        case .tryAgain:
            guard let end = endScreen, end.buttons.tryAgain, end.ref == ref else { return }
            sheet = nil
            decide(.logIn, ref, end.name, shown: nil, endScreen: end.generation)
        }
    }

    /// "Cancel" on a warning sheet.
    public func cancelSheet() {
        sheet = nil
    }

    /// "Cancel" in the login window during an attempt.
    public func cancel() {
        guard let running = attempt, state.isActive else { return }
        finish(running, .cancelled)
    }

    /// "Close" on an end screen.
    public func close() {
        closeEndScreen()
    }

    /// Takes the end screen and its window down. A decision in flight stays in flight.
    private func closeEndScreen() {
        guard endScreen != nil else { return }
        endScreen = nil
        window = nil
        if state == .ended { state = .idle }
        deps.closeWindow()
    }

    private func refuse(_ failure: AccountLoginFailure, tool: Identity.Tool, account: String) {
        deps.showRefusal(AccountLoginText.failure(failure, tool: tool, account: account))
    }

    private func release(_ hold: AccountLoginHold?) {
        guard let hold else { return }
        deps.offMain { hold.release() }
    }

    // MARK: Decision

    /// Asks for one fresh decision. An end screen that is up stays up, with its window, while the decision is in
    /// flight, so that the app is never left without a window in between. `owner` is the end screen the press
    /// was made on, for "Try Again" and "Open Terminal" in the login window; nil for a press made elsewhere.
    private func decide(_ rule: AccountLoginRules.Press, _ ref: AccountRef, _ name: String,
                        shown: AccountLoginSheet?, endScreen owner: UInt64? = nil) {
        state = .deciding
        let ask = AccountLoginJobs.Ask(press: rule, ref: ref, switchOn: deps.switchOn(), shown: shown)
        let logInNow = rule == .logInNow
        let fromSheet = shown != nil
        deps.offMain { [deps, flags] in
            let answer = AccountLoginJobs.decide(ask, deps, flags)
            deps.onMain {
                self.decided(answer, ref, name, logInNow: logInNow, fromSheet: fromSheet, endScreen: owner)
            }
        }
    }

    /// The decision came back. The quit flag is looked at again here, immediately before anything is shown,
    /// handed to Terminal or started: a Terminal launch not yet handed over when the app began quitting is dropped.
    /// An end screen that is still up stays up after a refusal, a warning or a dropped press; Terminal opens
    /// before it is closed; a new attempt takes its place in the window.
    private func decided(_ d: AccountLoginJobs.Decision, _ ref: AccountRef, _ name: String, logInNow: Bool,
                         fromSheet: Bool, endScreen owner: UInt64?) {
        guard state == .deciding else {
            release(d.hold)
            return
        }
        state = endScreen == nil ? .idle : .ended
        defer { answerQuitIfFree() }
        if fromSheet {
            // "Cancel" on the sheet wins over the sheet's own "Open Terminal": with the sheet gone, the lock is
            // given back and nothing else happens.
            guard sheet != nil else {
                release(d.hold)
                return
            }
            sheet = nil
        }
        if let owner, endScreen?.generation != owner {
            // The press was made on an end screen, and that end screen has gone since: "Close" was pressed, or
            // the person closed the window. That counts as calling the press off.
            release(d.hold)
            return
        }
        guard !flags.isQuitting else {
            release(d.hold)
            sheet = nil
            return
        }
        switch d.result {
        case .dropped:
            break
        case .refuse(let failure):
            refuse(failure, tool: ref.tool, account: name)
        case .warn(let warning):
            guard !logInNow, !fromSheet, let cli = d.cli, let shown = d.state else {
                refuse(logInNow ? .logInNowSkipped : .notSafe, tool: ref.tool, account: name)
                return
            }
            sheet = AccountLoginSheet(warning: warning, name: name, reference: ref, shownState: shown, shownCLI: cli)
        case .terminal:
            guard !logInNow, let cli = d.cli, let agreed = d.state else {
                refuse(logInNow ? .logInNowSkipped : .notSafe, tool: ref.tool, account: name)
                return
            }
            deps.openTerminal(.login(ref: ref, name: name, cli: cli, agreed: agreed))
            closeEndScreen()
        case .terminalUnchecked:
            guard !logInNow else {
                refuse(.logInNowSkipped, tool: ref.tool, account: name)
                return
            }
            deps.openTerminal(.plain(ref: ref, name: name))
            closeEndScreen()
        case .startInApp:
            guard !fromSheet, let hold = d.hold, let cli = d.cli, let route = d.route else {
                release(d.hold)
                refuse(.notSafe, tool: ref.tool, account: name)
                return
            }
            // The end screen is dropped without closing its window: the new attempt is shown in its place.
            endScreen = nil
            begin(ref, name, cli, route, hold)
        }
    }

    // MARK: Attempt

    private func begin(_ ref: AccountRef, _ name: String, _ cli: CLIIdentity,
                       _ route: AccountLoginCapabilities.Route, _ hold: AccountLoginHold) {
        lastGeneration += 1
        let generation = lastGeneration
        let made = Attempt(generation: generation, ref: ref, name: name, cli: cli, route: route, hold: hold)
        var wantsLink = false
        switch route {
        case .claudeLink: wantsLink = true
        case .codexPrompt(let recorded): made.prompt = AccountLoginPrompt(recorded)
        }
        attempt = made
        flags.begin(generation, awaitingLink: wantsLink)
        state = .starting
        let title = AccountLoginText.title(name)
        window = AccountLoginWindow(
            title: title, reference: ref, name: name,
            lines: [AccountLoginText.whichAccount(name), AccountLoginText.checkBrowser],
            code: nil, hint: AccountLoginText.hint(ref.tool), end: nil, buttons: [.cancel, .openTerminal])
        deps.showWindow(title) { [weak self] in self?.windowClosedByUser(generation) }
        // The limit counts from the tool's start. Until the start has answered it counts from here, so that no
        // active state is without it.
        made.limitAt = deps.now() + AccountLoginEnding.limit(ref.tool)
        arm(made)
        let deliver: @Sendable (AttemptEvent) -> Void = { [deps, flags] event in
            if case .toolEnded = event { flags.toolHasEnded(generation) }
            deps.onMain { self.event(generation, event) }
        }
        let input = AccountLoginJobs.StartInput(ref: ref, cli: cli, wantsRelay: wantsLink, hold: hold,
                                                generation: generation)
        deps.offMain { [deps, flags] in
            let answer = AccountLoginJobs.start(input, deps, flags, deliver)
            deps.onMain { self.startReturned(generation, answer) }
        }
    }

    /// The start's answer. It is always taken, even when the attempt is already being stopped, because it says
    /// what there is to stop.
    private func startReturned(_ generation: UInt64, _ answer: AccountLoginJobs.Started) {
        guard let running = attempt, running.generation == generation, !running.startReturned else { return }
        running.startReturned = true
        running.relay = answer.relay
        running.running = answer.running
        running.runnerFailure = answer.runnerFailure
        running.before = answer.before
        if state == .stopping {
            // Something else ended the attempt while the start ran. Whatever the start says came later, so the
            // reason recorded first stays; stopping can begin now that it is known what was started.
            runStop(running)
            return
        }
        guard state == .starting else { return }
        if let failure = answer.failure {
            finish(running, .failed(failure))
            return
        }
        let now = deps.now()
        state = .waitingForLinkOrCode
        running.limitAt = now + AccountLoginEnding.limit(running.ref.tool)
        running.stepAt = now + AccountLoginEnding.stepTime(running.ref.tool)
        arm(running)
        let arrived = running.pending
        running.pending = []
        for event in arrived { handle(running, event) }
    }

    /// Something arrived from another thread. It counts only for the attempt that is running now.
    private func event(_ generation: UInt64, _ event: AttemptEvent) {
        guard let running = attempt, running.generation == generation else { return }
        if state == .starting {
            running.pending.append(event)
            return
        }
        handle(running, event)
    }

    private func handle(_ running: Attempt, _ event: AttemptEvent) {
        switch event {
        case .toolEnded(let end):
            // Noted even while stopping: a tool that is gone needs no stopping, and the reason stays as it is.
            running.toolEnd = end
            if state == .waitingForCLI, end.how != .exited(0) {
                // The person closed the browser window and the tool did not end well afterwards.
                finish(running, .failed(.browserClosed))
            } else {
                finish(running, .exited(end.how))
            }
        case .relay(let outcome):
            guard state == .waitingForLinkOrCode, !running.checking else { return }
            switch outcome {
            case .refused(let failure):
                finish(running, .failed(failure == .unknownLink ? .unknownLink : .linkNotConfirmed))
            case .link(let link):
                flags.linkArrived(running.generation)
                checkThenShow(running, .link(link))
            }
        case .output(let data):
            guard var prompt = running.prompt else { return }
            let now = deps.now()
            let step = prompt.read(data, at: now)
            running.prompt = prompt
            switch step {
            case .refused:
                finish(running, .failed(.unknownStep))
            case .more:
                running.quietAt = prompt.isComplete ? now + AccountLoginPrompt.quietSeconds : nil
                arm(running)
            case .accepted(let code):
                running.quietAt = now + AccountLoginPrompt.quietSeconds
                guard state == .waitingForLinkOrCode, !running.checking else {
                    arm(running)
                    return
                }
                checkThenShow(running, .code(code))
            }
        }
    }

    /// The link or the code is here. Before the browser window may be shown, the relay confirms that the tool
    /// itself waits for the link's answer, and the account is checked once more. Both wait, so both run away
    /// from the main thread.
    private func checkThenShow(_ running: Attempt, _ what: HandedOver) {
        running.checking = true
        running.stepAt = nil
        arm(running)
        let generation = running.generation
        let ref = running.ref
        let confirm: (@Sendable () -> Bool)?
        switch what {
        case .link:
            // A link without the relay that checked it is never shown.
            let ask: @Sendable () -> Bool = running.relay?.confirm ?? { @Sendable in false }
            confirm = ask
        case .code: confirm = nil
        }
        deps.offMain { [deps] in
            let confirmed = confirm?() ?? true
            let target: AccountLoginProbe.Target = confirmed ? deps.target(ref) : .changed
            deps.onMain { self.show(generation, what, confirmed: confirmed, target: target) }
        }
    }

    /// Shows the browser window, if the attempt is still the current one, its tool is alive and its limit has
    /// not passed. The window opens on the checked link, or for Codex on Ornetic's own fixed address; never on
    /// anything the tool said.
    private func show(_ generation: UInt64, _ what: HandedOver, confirmed: Bool,
                      target: AccountLoginProbe.Target) {
        guard let running = attempt, running.generation == generation, state == .waitingForLinkOrCode else { return }
        running.checking = false
        // A tool that has already ended comes first, even if its end has not reached the main thread yet.
        guard flags.isCurrent(generation), running.toolEnd == nil, !flags.hasToolEnded(generation) else {
            finish(running, .failed(.stoppedEarly))
            return
        }
        guard confirmed else {
            finish(running, .failed(.linkNotConfirmed))
            return
        }
        guard target == .same else {
            finish(running, .failed(.folderChanged))
            return
        }
        guard deps.now() < running.limitAt else {
            finish(running, .failed(.tookTooLong))
            return
        }
        let address: URL?
        switch what {
        case .link(let link): address = link.handOver()
        case .code: address = URL(string: AccountLoginPrompt.address)
        }
        guard let address else {
            finish(running, .failed(.linkNotConfirmed))
            return
        }
        guard let browser = deps.openBrowser(address, { [weak self] in self?.browserClosed(generation) }) else {
            finish(running, .failed(.noBrowserWindow))
            return
        }
        running.browser = browser
        running.browserShown = true
        state = .browserOpen
        if case .code(let code) = what { window?.code = code }
        arm(running)
    }

    /// The person closed the browser window, or macOS ended it after it appeared. The tool gets a short while to
    /// finish by itself. If the tool has already ended, its end is on its way here and wins: this is ignored.
    private func browserClosed(_ generation: UInt64) {
        guard let running = attempt, running.generation == generation, state == .browserOpen,
              !flags.hasToolEnded(generation) else { return }
        running.browser = nil
        state = .waitingForCLI
        running.stepAt = deps.now() + AccountLoginEnding.afterBrowserClosed
        arm(running)
    }

    /// The person closed the login window themselves.
    private func windowClosedByUser(_ generation: UInt64) {
        if let running = attempt, running.generation == generation {
            running.windowClosed = true
            window = nil
            finish(running, .cancelled)
            return
        }
        if let end = endScreen, end.generation == generation {
            endScreen = nil
            window = nil
            if state == .ended { state = .idle }
        }
    }

    // MARK: Time

    /// Sets the one timer for whichever deadline comes first.
    private func arm(_ running: Attempt) {
        running.timer?.cancel()
        running.timer = nil
        guard state.isActive else { return }
        var next = running.limitAt
        if let step = running.stepAt { next = min(next, step) }
        if let quiet = running.quietAt { next = min(next, quiet) }
        if let block = running.prompt?.deadline { next = min(next, block + Self.slack) }
        let generation = running.generation
        running.timer = deps.after(max(0, next - deps.now())) { [weak self] in self?.tick(generation) }
    }

    /// Looks at every deadline against the clock as it is now. The timer calls this, and so does waking.
    private func tick(_ generation: UInt64) {
        guard let running = attempt, running.generation == generation, state.isActive else { return }
        let now = deps.now()
        if now >= running.limitAt {
            finish(running, .failed(.tookTooLong))
            return
        }
        if let step = running.stepAt, now >= step {
            finish(running, .failed(state == .waitingForCLI ? .browserClosed : .noLoginStep))
            return
        }
        if let quiet = running.quietAt, now >= quiet { running.quietAt = nil }
        if var prompt = running.prompt {
            let step = prompt.time(now)
            running.prompt = prompt
            if step == .refused {
                finish(running, .failed(.unknownStep))
                return
            }
        }
        arm(running)
    }

    /// The Mac woke. Timers may have slept; the clock has not. If the attempt's time is up, the browser window
    /// is closed and stopping runs. That the tool has ended is not looked at here: the tool's end is reported
    /// by its own end event, which is delivered once whether or not the Mac slept, so waking only has to look
    /// at the clock.
    public func macWoke() {
        guard let running = attempt, state.isActive else { return }
        tick(running.generation)
    }

    // MARK: Stopping

    /// Why the attempt ended. The first reason recorded wins; nothing recorded later replaces it.
    private func record(_ running: Attempt, _ reason: AccountLoginEnding.Reason) {
        if running.reason == nil { running.reason = reason }
    }

    /// Records why the attempt ends, unless a reason is already recorded, and begins stopping, unless stopping
    /// has begun. The main-thread steps happen here at once: the attempt stops being the current one, so that
    /// whatever still arrives for it is ignored; the code leaves the window; the browser window closes.
    private func finish(_ running: Attempt, _ reason: AccountLoginEnding.Reason) {
        record(running, reason)
        guard state.isActive else { return }
        state = .stopping
        flags.end(running.generation)
        running.timer?.cancel()
        running.timer = nil
        running.pending = []
        running.stepAt = nil
        running.quietAt = nil
        running.prompt = nil
        window?.code = nil
        window?.buttons = []
        if let browser = running.browser {
            running.browser = nil
            browser.close()
        }
        if running.startReturned { runStop(running) }
    }

    private func runStop(_ running: Attempt) {
        let input = AccountLoginJobs.StopInput(
            ref: running.ref, reason: running.reason ?? .failed(.notSafe), browserShown: running.browserShown,
            before: running.before, relay: running.relay, running: running.running,
            endConfirmed: running.toolEnd?.confirmed == true, runnerFailure: running.runnerFailure,
            hold: running.hold)
        let generation = running.generation
        deps.offMain { [deps] in
            let done = AccountLoginJobs.stop(input, deps)
            deps.onMain { self.stopped(generation, done) }
        }
    }

    /// Stopping has completed. Only now are the end screen's buttons there.
    private func stopped(_ generation: UInt64, _ done: AccountLoginJobs.Stopped) {
        guard let ended = attempt, ended.generation == generation, state == .stopping else { return }
        attempt = nil
        if done.lockKept { kept = (ended.hold, ended.ref.tool) }
        defer { answerQuitIfFree() }
        let quitting = flags.isQuitting
        let tool = ended.ref.tool
        if ended.windowClosed {
            // No window is left to show an end screen in, and closing it called off an "Open Terminal" pressed
            // in it. A tool that may still be running is said anyway, unless the app is quitting, when nothing
            // more is put in front of the person.
            state = .idle
            if !done.confirmed, !quitting { refuse(.stopUnconfirmed, tool: tool, account: ended.name) }
            return
        }
        let buttons = AccountLoginEnding.buttons(
            confirmedGone: done.confirmed, referenceSame: done.snapshot.target == .same, quitting: quitting,
            snapshot: AccountLoginEnding.state(done.snapshot))
        endScreen = EndScreen(generation: generation, ref: ended.ref, name: ended.name, buttons: buttons)
        window?.end = AccountLoginWindow.End(result: done.ending.text(tool: tool, account: ended.name),
                                             stateLine: AccountLoginEnding.stateLine(done.snapshot))
        window?.buttons = buttons.shown
        state = .ended
        if ended.followUp, done.confirmed, !quitting {
            // "Open Terminal" was pressed in the window during the attempt, and the attempt is confirmed
            // stopped: a fresh decision says whether Terminal may open. The end screen stays up meanwhile, and
            // the decision is its own, as if the button had been pressed on it.
            decide(.windowTerminal, ended.ref, ended.name, shown: nil, endScreen: generation)
        }
    }

    // MARK: Quit

    /// The app is quitting. The flag is set at once and never cleared: every later press is dropped, nothing
    /// more is started, a Terminal launch not yet handed over is dropped, and a tool whose start completes
    /// afterwards is ended while still paused. An attempt that is running is stopped. `reply` is called exactly
    /// once: now if nothing holds the app, otherwise when the decision in flight has come back and stopping has
    /// completed, or after five seconds, whichever is first. After five seconds the record of the tool is still
    /// there for the next launch to deal with.
    public func quit(_ reply: @escaping @MainActor () -> Void) {
        flags.setQuitting()
        sheet = nil
        if let running = attempt, state.isActive { finish(running, .quit) }
        if endScreen != nil { window?.buttons = [.close] }
        quitReplies.append(reply)
        answerQuitIfFree()
        if !quitReplies.isEmpty, quitTimer == nil {
            quitTimer = deps.after(AccountLoginEnding.quitWait) { [weak self] in self?.answerQuit(waitOver: true) }
        }
    }

    /// Whether the app is quitting, as other threads see it too.
    public var isQuitting: Bool { flags.isQuitting }

    private func answerQuitIfFree() {
        guard flags.isQuitting, !isBusy || quitWaitOver else { return }
        answerQuit()
    }

    private func answerQuit(waitOver: Bool = false) {
        if waitOver { quitWaitOver = true }
        quitTimer?.cancel()
        quitTimer = nil
        let replies = quitReplies
        quitReplies = []
        for reply in replies { reply() }
    }

    // MARK: Availability

    /// Works out again, away from the main thread, whether the in-app road is available for each tool. It needs
    /// no account and runs no tool: it looks at the Settings switch, at which file the tool's program is, and at
    /// what this Mac's browser window is.
    public func refreshAvailability() {
        guard !flags.isQuitting else { return }
        let on = deps.switchOn()
        deps.offMain { [deps, flags] in
            let machine = deps.machine()
            var found: [Identity.Tool: Bool] = [:]
            for tool in Identity.Tool.allCases {
                found[tool] = tool != .antigravity && tool != .grok
                    && deps.capabilities.available(tool, switchOn: on, sha256: deps.cli(tool)?.sha256,
                                                   machine: machine)
            }
            let result = found
            deps.onMain { [flags] in
                guard !flags.isQuitting else { return }
                self.availability = result
            }
        }
    }
}
