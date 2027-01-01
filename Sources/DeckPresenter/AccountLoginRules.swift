import Foundation
import ProfileKit

/// The one decision behind every Log In press. Pure: the app gathers the facts in order and asks here what they
/// mean, so the same facts always give the same answer and every answer is one of the five in `Result`.
///
/// The order is fixed. A press is first dropped if Ornetic is quitting or busy with another decision; then the
/// lock, then the account, then the CLI, then what the account's stores and settings say. The first step that
/// refuses ends the decision, and nothing after it is looked at.
public enum AccountLoginRules {
    /// The presses the table covers. "Open Terminal" on a warning has its own rule, `sheetTerminal`.
    public enum Press: Hashable, Sendable, CaseIterable {
        /// Log In, Log In Again, and Try Again on an end screen.
        case logIn
        /// "Open Terminal" in the login window.
        case windowTerminal
        /// "Log In Now" after creating an account.
        case logInNow
    }

    /// What taking the lock found.
    public enum Lock: Hashable, Sendable, CaseIterable {
        case taken
        /// Held by this copy's own attempt.
        case ownAttempt
        /// Held by another copy of Ornetic, or by a login that Terminal is about to start.
        case anotherCopy
        /// A process from an earlier attempt that can't be confirmed stopped.
        case leftoverProcess
        case damagedRecord
        /// Any other error.
        case failed
    }

    /// What resolving the account again found.
    public enum Target: Hashable, Sendable, CaseIterable {
        /// Every field equals the reference the press carries, and the folder can be used.
        case same
        /// A field differs, or the account is gone.
        case changed
        /// The folder can't be resolved exactly, is Ornetic's own, or is shared with another account.
        case unusable
    }

    public enum Result: Hashable, Sendable {
        /// Quitting or busy. Nothing is shown and nothing starts.
        case dropped
        /// The login starts in Ornetic's own window.
        case startInApp
        /// Terminal opens with the login script, which checks the account again just before the CLI starts.
        case terminal
        /// Terminal opens the way it does for a tool Ornetic reads no login for. Antigravity only.
        case terminalUnchecked
        case warn(AccountLoginWarning)
        case refuse(AccountLoginFailure)

        /// True when this answer starts something. A warning or a refusal starts nothing.
        public var starts: Bool {
            switch self {
            case .startInApp, .terminal, .terminalUnchecked: true
            case .dropped, .warn, .refuse: false
            }
        }
    }

    // MARK: The steps

    /// Step 2. Nil lets the press go on.
    public static func refusal(_ lock: Lock) -> AccountLoginFailure? {
        switch lock {
        case .taken: nil
        case .ownAttempt: .finishFirst
        case .anotherCopy: .anotherRunning
        case .leftoverProcess: .stopUnconfirmed
        case .damagedRecord: .damagedRecord
        case .failed: .notSafe
        }
    }

    /// Step 3. A changed account is reported before an unusable folder. Neither ever reaches a warning.
    public static func refusal(_ target: Target) -> AccountLoginFailure? {
        switch target {
        case .same: nil
        case .changed: .accountChanged
        case .unusable: .folderUnknown
        }
    }

    /// Step 4.
    public static func refusal(cliFound: Bool) -> AccountLoginFailure? { cliFound ? nil : .cliMissing }

    /// The in-app route is open only when all three hold. The switch never bypasses anything else.
    public static func inAppAvailable(switchOn: Bool, cliMatches: Bool, windowMatches: Bool) -> Bool {
        switchOn && cliMatches && windowMatches
    }

    /// Step 6, the table, for Claude Code and Codex.
    ///
    /// - "Can't tell" never starts anything.
    /// - "Log In Now" starts the login here or does nothing: it never opens Terminal and never warns.
    /// - "Open Terminal" in the login window never starts the login here.
    public static func table(_ press: Press, tool: Identity.Tool, state: AccountLoginState, inApp: Bool) -> Result {
        if tool == .antigravity { return press == .logInNow ? .refuse(.logInNowSkipped) : .terminalUnchecked }
        let canInApp = inApp && tool != .grok
        if press == .logInNow { return state == .noLogin && canInApp ? .startInApp : .refuse(.logInNowSkipped) }
        switch state {
        case .hasLogin:
            let warning: AccountLoginWarning = switch tool {
            case .codex: .codexHasLogin
            case .grok: .grokHasLogin
            case .claude, .antigravity: .claudeHasLogin
            }
            return .warn(warning)
        case .cantTell: return .warn(.cantTell)
        case .specialSettings: return .warn(.specialSettings)
        case .noLogin: return press == .logIn && canInApp ? .startInApp : .terminal
        }
    }

    // MARK: One press

    /// Everything a decision can look at. The later facts are read only if the earlier steps let the press go on,
    /// so a value given for a step that isn't reached changes nothing.
    public struct Facts: Hashable, Sendable {
        public var quittingOrBusy: Bool
        public var lock: Lock
        public var target: Target
        public var cliFound: Bool
        public var state: AccountLoginState
        public var switchOn: Bool
        /// The CLI's hash has an entry whose every bound value matches.
        public var cliMatches: Bool
        /// The private browser window is known for this macOS and this default browser.
        public var windowMatches: Bool

        public init(quittingOrBusy: Bool = false, lock: Lock = .taken, target: Target = .same, cliFound: Bool = true,
                    state: AccountLoginState, switchOn: Bool, cliMatches: Bool, windowMatches: Bool) {
            self.quittingOrBusy = quittingOrBusy
            self.lock = lock
            self.target = target
            self.cliFound = cliFound
            self.state = state
            self.switchOn = switchOn
            self.cliMatches = cliMatches
            self.windowMatches = windowMatches
        }
    }

    /// Steps 1 to 4, in order. Nil lets the press go on to the evidence. Antigravity stops after step 3: no CLI is
    /// looked for and no evidence is read for it.
    public static func early(tool: Identity.Tool, _ f: Facts) -> Result? {
        if f.quittingOrBusy { return .dropped }
        if let r = refusal(f.lock) { return .refuse(r) }
        if let r = refusal(f.target) { return .refuse(r) }
        if tool != .antigravity, let r = refusal(cliFound: f.cliFound) { return .refuse(r) }
        return nil
    }

    /// A Log In, "Open Terminal" in the login window, or "Log In Now" press.
    public static func decide(_ press: Press, tool: Identity.Tool, _ f: Facts) -> Result {
        if let r = early(tool: tool, f) { return r }
        let inApp = inAppAvailable(switchOn: f.switchOn, cliMatches: f.cliMatches, windowMatches: f.windowMatches)
        return table(press, tool: tool, state: f.state, inApp: inApp)
    }

    /// "Open Terminal" on a warning. It is a new press and is not decided by the table: after the same four
    /// steps, Terminal opens only if the state and the CLI are what the warning was showing. The reference was
    /// already compared in step 3. Anything else closes the warning with "This account changed."
    ///
    /// No warning is ever shown for "no login" or for Antigravity, so a press that claims one is refused too.
    public static func sheetTerminal(tool: Identity.Tool, _ f: Facts, shownState: AccountLoginState,
                                     sameCLI: Bool) -> Result {
        if let r = early(tool: tool, f) { return r }
        if tool == .antigravity || shownState == .noLogin { return .refuse(.accountChanged) }
        return f.state == shownState && sameCLI ? .terminal : .refuse(.accountChanged)
    }
}
