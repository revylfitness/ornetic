import Foundation
import ProfileKit
import DeckPresenter

/// What the end screen of one in-app login says, and the fixed rules that decide it. Everything here is a plain
/// function of its inputs, so each rule can be tested by itself.
public enum AccountLoginEnding: Sendable, Equatable {
    /// The tool ended by itself and everything Ornetic can see agrees that the login is there.
    case finished
    /// The person stopped it, or the app is quitting.
    case cancelled
    /// One of the fixed failure sentences.
    case failed(AccountLoginFailure)

    /// Why an attempt left its active states. The first reason recorded stays; nothing later replaces it.
    public enum Reason: Sendable, Equatable {
        /// Cancel, closing the login window, or "Open Terminal" in it.
        case cancelled
        /// The app is quitting.
        case quit
        /// A specific failure.
        case failed(AccountLoginFailure)
        /// The tool ended by itself. Only this reason is judged by `decide`.
        case exited(StreamedEnd.How)
    }

    /// Everything the end screen is decided from.
    public struct Facts: Sendable, Equatable {
        public var tool: Identity.Tool
        public var reason: Reason
        /// Whether the browser window was shown at any time during the attempt.
        public var browserShown: Bool
        /// Whether stopping confirmed that the tool and everything it started are gone.
        public var confirmedGone: Bool
        /// What was there immediately before the tool was started; nil if that was never read.
        public var before: AccountLoginProbe.Evidence?
        /// The one reading taken while stopping, under the lock.
        public var snapshot: AccountLoginProbe.Reading

        public init(tool: Identity.Tool, reason: Reason, browserShown: Bool, confirmedGone: Bool,
                    before: AccountLoginProbe.Evidence?, snapshot: AccountLoginProbe.Reading) {
            self.tool = tool
            self.reason = reason
            self.browserShown = browserShown
            self.confirmedGone = confirmedGone
            self.before = before
            self.snapshot = snapshot
        }
    }

    /// The end of an attempt. A stop that could not be confirmed is said first, whatever the reason was, because
    /// a tool may still be running. Otherwise every reason but the tool's own end says its own sentence. The
    /// tool's own end counts as a finished login only if it ended with status 0 after the browser window was
    /// shown, the account is still the same, nothing was there before, and now exactly the store this tool uses
    /// holds an entry, the other store holds none, every answer is exact and the settings are still plain.
    public static func decide(_ f: Facts) -> AccountLoginEnding {
        guard f.confirmedGone else { return .failed(.stopUnconfirmed) }
        let how: StreamedEnd.How
        switch f.reason {
        case .cancelled, .quit: return .cancelled
        case .failed(let failure): return .failed(failure)
        case .exited(let ended): how = ended
        }
        guard how == .exited(0) else { return .failed(.stoppedEarly) }
        guard f.browserShown else { return .failed(.stoppedEarly) }
        guard f.snapshot.target == .same else { return .failed(.folderChanged) }
        guard let before = f.before, before.state == .noLogin else { return .failed(.notConfirmed) }
        guard let now = f.snapshot.evidence, now.isExact else { return .failed(.notConfirmed) }
        guard expected(f.tool, now) == .there else { return .failed(.notConfirmed) }
        guard other(f.tool, now) == .notThere else { return .failed(.notConfirmed) }
        guard now.settings != .special else { return .failed(.notConfirmed) }
        return .finished
    }

    /// The answer for the store this tool keeps a new login in: the Keychain for Claude Code, the login file in
    /// the account's folder for Codex. Antigravity has no in-app login, so nothing counts for it.
    static func expected(_ tool: Identity.Tool, _ e: AccountLoginProbe.Evidence) -> AccountLoginProbe.Answer {
        switch tool {
        case .claude: e.keychain
        case .codex: e.file
        case .grok, .antigravity: .cantTell
        }
    }

    /// The answer for the store this tool must have left alone.
    static func other(_ tool: Identity.Tool, _ e: AccountLoginProbe.Evidence) -> AccountLoginProbe.Answer {
        switch tool {
        case .claude: e.file
        case .codex: e.keychain
        case .grok, .antigravity: .cantTell
        }
    }

    /// The sentence the end screen shows for this ending.
    public func text(tool: Identity.Tool, account: String) -> String {
        switch self {
        case .finished: AccountLoginText.finished(tool)
        case .cancelled: AccountLoginText.cancelled
        case .failed(let failure): AccountLoginText.failure(failure, tool: tool, account: account)
        }
    }

    /// The state the snapshot shows, or nil when the account is no longer the one that was checked: then nothing
    /// may be said about its login.
    public static func state(_ snapshot: AccountLoginProbe.Reading) -> AccountLoginState? {
        guard snapshot.target == .same else { return nil }
        return (snapshot.evidence ?? .unknown).state
    }

    /// The line under the result, from the snapshot alone.
    public static func stateLine(_ snapshot: AccountLoginProbe.Reading) -> String {
        AccountLoginText.stateLine(state(snapshot))
    }

    /// Which buttons the end screen offers besides "Close", which is always there.
    public struct Buttons: Sendable, Equatable {
        public var openTerminal: Bool
        public var tryAgain: Bool

        public init(openTerminal: Bool, tryAgain: Bool) {
            self.openTerminal = openTerminal
            self.tryAgain = tryAgain
        }

        /// The end screen's buttons in the order they are shown. "Close" is always there.
        public var shown: [AccountLoginWindow.Button] {
            var all: [AccountLoginWindow.Button] = [.close]
            if openTerminal { all.append(.openTerminal) }
            if tryAgain { all.append(.tryAgain) }
            return all
        }

        public static let none = Buttons(openTerminal: false, tryAgain: false)
    }

    /// "Open Terminal" needs a confirmed stop, the same account and an app that is not quitting. "Try Again"
    /// needs all of that and a snapshot that shows no login.
    public static func buttons(confirmedGone: Bool, referenceSame: Bool, quitting: Bool,
                               snapshot: AccountLoginState?) -> Buttons {
        let terminal = confirmedGone && referenceSame && !quitting
        return Buttons(openTerminal: terminal, tryAgain: terminal && snapshot == .noLogin)
    }

    /// How an answer about the lock reads in the decision rules. A lock this app holds for an attempt means a
    /// login is running here. A lock it holds for anything else, such as removing an account, is simply not safe
    /// to work beside.
    public static func lock(_ take: AccountLoginTake) -> AccountLoginRules.Lock {
        switch take {
        case .taken: .taken
        case .heldHere(.attempt): .ownAttempt
        case .heldHere: .failed
        case .anotherCopy: .anotherCopy
        case .leftoverProcess: .leftoverProcess
        case .damagedRecord: .damagedRecord
        case .failed: .failed
        }
    }

    /// How the account check reads in the decision rules.
    public static func target(_ target: AccountLoginProbe.Target) -> AccountLoginRules.Target {
        switch target {
        case .same: .same
        case .changed: .changed
        case .unusable: .unusable
        }
    }

    /// The longest one attempt may take from the tool's start, in seconds.
    public static func limit(_ tool: Identity.Tool) -> TimeInterval { tool == .codex ? 900 : 600 }
    /// How long the tool has to hand over its link, or to show its code, in seconds.
    public static func stepTime(_ tool: Identity.Tool) -> TimeInterval { tool == .codex ? 60 : 30 }
    /// How long the tool has to finish after the person closed the browser window, in seconds.
    public static let afterBrowserClosed: TimeInterval = 30
    /// How long quitting waits for a decision or a stop before the app answers macOS anyway, in seconds.
    public static let quitWait: TimeInterval = 5
}

/// A warning sheet that is showing. The sheet does not hold the lock; "Open Terminal" on it decides again.
public struct AccountLoginSheet: Sendable, Equatable {
    public var warning: AccountLoginWarning
    /// The account's name, for the sheet's title.
    public var name: String
    /// The account the warning is about. The sheet hands it back with its "Open Terminal" press.
    public var reference: AccountRef
    /// The state and the tool the warning was decided from. Terminal opens only if both are still so.
    var shownState: AccountLoginState
    var shownCLI: CLIIdentity

    /// The warning's sentence.
    public var text: String { AccountLoginText.warning(warning) }
}

/// What the login window shows. It is nil on the coordinator when no login window is up.
public struct AccountLoginWindow: Equatable {
    public enum Button: Sendable, Equatable {
        case cancel
        case openTerminal
        case close
        case tryAgain

        public var title: String {
            switch self {
            case .cancel: AccountLoginText.cancel
            case .openTerminal: AccountLoginText.openTerminal
            case .close: AccountLoginText.close
            case .tryAgain: AccountLoginText.tryAgain
            }
        }
    }

    /// The end screen: one result sentence and one line about the state.
    public struct End: Sendable, Equatable {
        public var result: String
        public var stateLine: String
    }

    public var title: String
    /// The account the window is about. The window hands both back with every button press.
    public var reference: AccountRef
    public var name: String
    /// The sentences shown during an attempt.
    public var lines: [String]
    /// Codex only: the code to type into the browser window. It is here only while the attempt is running and
    /// the browser window was shown; it is taken away the moment the attempt stops. Only the login window
    /// asks the code for its characters, to draw them; they are kept nowhere else.
    public var code: AccountLoginCode?
    /// A further sentence some tools get.
    public var hint: String?
    /// Nil during an attempt and while it is being stopped.
    public var end: End?
    /// The buttons to offer now. Empty while the attempt is being stopped.
    public var buttons: [Button]

    /// The two sentences that go with the code.
    public var codeLines: (before: String, after: String)? {
        code == nil ? nil : (AccountLoginText.enterCode, AccountLoginText.onlyIfYouStarted)
    }

    public static func == (a: AccountLoginWindow, b: AccountLoginWindow) -> Bool {
        a.title == b.title && a.reference == b.reference && a.name == b.name && a.lines == b.lines
            && a.code == b.code && a.hint == b.hint && a.end == b.end && a.buttons == b.buttons
    }
}

/// The few facts that threads other than the main one ask about: whether the app is quitting, which attempt is
/// the current one, and whether that attempt still waits for its link.
final class AccountLoginFlags: @unchecked Sendable {   // every stored value is touched only while holding `lock`
    private let lock = NSLock()
    private var quitting = false
    private var generation: UInt64 = 0
    private var awaitingLink = false
    private var toolEnded = false

    /// From now on nothing may be started. There is no way back.
    func setQuitting() {
        lock.lock()
        quitting = true
        lock.unlock()
    }

    var isQuitting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return quitting
    }

    /// A new attempt is the current one.
    func begin(_ attempt: UInt64, awaitingLink wants: Bool) {
        lock.lock()
        generation = attempt
        awaitingLink = wants
        toolEnded = false
        lock.unlock()
    }

    /// The attempt is over. Whatever still arrives for it is ignored.
    func end(_ attempt: UInt64) {
        lock.lock()
        if generation == attempt {
            generation = 0
            awaitingLink = false
        }
        lock.unlock()
    }

    /// The attempt has its link; a second one is not wanted.
    func linkArrived(_ attempt: UInt64) {
        lock.lock()
        if generation == attempt { awaitingLink = false }
        lock.unlock()
    }

    /// The attempt's tool has ended. This is noted on the thread that saw it end, before the news travels to the
    /// main thread, so that anything the browser window says at the same moment comes second.
    func toolHasEnded(_ attempt: UInt64) {
        lock.lock()
        if generation == attempt { toolEnded = true }
        lock.unlock()
    }

    /// Whether this attempt's tool is known to have ended.
    func hasToolEnded(_ attempt: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == attempt && toolEnded
    }

    /// Whether this attempt may still start or let go its tool: it is the current one and the app is not quitting.
    func isCurrent(_ attempt: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !quitting && attempt != 0 && generation == attempt
    }

    /// Whether this attempt still waits for a link.
    func wantsLink(_ attempt: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !quitting && attempt != 0 && generation == attempt && awaitingLink
    }
}
