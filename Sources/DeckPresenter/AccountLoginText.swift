import Foundation
import ProfileKit

/// Why a login didn't start, or didn't finish. The numbers are the ones the design uses (F1 to F20).
public enum AccountLoginFailure: Int, Hashable, Sendable, CaseIterable {
    /// F1: the CLI couldn't be started.
    case couldNotStart = 1
    /// F2: the CLI gave no link or code in time.
    case noLoginStep
    /// F3: the link's shape is not the recorded one.
    case unknownLink
    /// F4: the link couldn't be tied to the CLI Ornetic started.
    case linkNotConfirmed
    /// F5: the CLI ended by itself with a failure, or before the browser window was shown.
    case stoppedEarly
    /// F6: Ornetic's own time limit ran out.
    case tookTooLong
    /// F7: the CLI reported success but the account's stores don't show it.
    case notConfirmed
    /// F8: the CLI showed something other than the recorded code step.
    case unknownStep
    /// F9: the account's folder is not the one the press was about any more.
    case folderChanged
    /// F10: macOS gave an error before the browser window appeared.
    case noBrowserWindow
    /// F11: the browser window was closed and the CLI didn't finish.
    case browserClosed
    /// F12: another copy of Ornetic, or a login in Terminal, holds the lock.
    case anotherRunning
    /// F13: this copy's own attempt is still going.
    case finishFirst
    /// F14: the lock couldn't be taken for any other reason.
    case notSafe
    /// F15: the account is not what the control was drawn for.
    case accountChanged
    /// F16: the CLI isn't on this Mac.
    case cliMissing
    /// F17: "Log In Now" couldn't start the login here, and it never does anything else.
    case logInNowSkipped
    /// F18: the account's folder can't be told apart from another, or can't be resolved.
    case folderUnknown
    /// F19: the record of an earlier attempt can't be read.
    case damagedRecord
    /// F20: a CLI from an attempt couldn't be confirmed stopped.
    case stopUnconfirmed

    public var number: Int { rawValue }
}

/// The five warnings before a login in Terminal (W1 to W5).
public enum AccountLoginWarning: Int, Hashable, Sendable, CaseIterable {
    /// W1: a Codex account that has a login.
    case codexHasLogin = 1
    /// W2: a Claude Code account that has a login.
    case claudeHasLogin
    /// W3: Ornetic couldn't check.
    case cantTell
    /// W4: the account's settings change how it logs in.
    case specialSettings
    /// W5: a Grok Build account that has a login.
    case grokHasLogin

    public var number: Int { rawValue }
}

/// Every word of the login window, the warnings and the Settings switch, here so the banned-word test reads them.
public enum AccountLoginText {
    /// The CLI's name as the texts use it.
    public static func cli(_ tool: Identity.Tool) -> String {
        switch tool {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .grok: "Grok Build"
        case .antigravity: "Antigravity"
        }
    }

    // MARK: New Account

    public static let logInNow = "Log In Now"

    // MARK: The login window

    public static func title(_ account: String) -> String { "Log In — \(account)" }
    public static func whichAccount(_ account: String) -> String { "Log in as the account you want for \(account)." }
    public static let checkBrowser = "Check that the browser window shows the account you want before you continue."
    public static let enterCode = "Enter this code in the browser window:"
    public static let onlyIfYouStarted = "Only continue if you started this login here."

    /// What to do when the browser asks for something the window can't help with. Antigravity has no login window.
    public static func hint(_ tool: Identity.Tool) -> String? {
        switch tool {
        case .claude: "If the browser shows a code to paste, close it and press Open Terminal."
        case .codex: "If the browser says device codes are not allowed for this account, close it and press Open Terminal."
        case .grok, .antigravity: nil
        }
    }

    public static let cancel = "Cancel"
    public static let openTerminal = "Open Terminal"
    public static let close = "Close"
    public static let tryAgain = "Try Again"

    // MARK: How an attempt ended

    public static func finished(_ tool: Identity.Tool) -> String { "\(cli(tool)) finished the login." }
    public static let cancelled = "The login was cancelled."

    public static func failure(_ f: AccountLoginFailure, tool: Identity.Tool, account: String) -> String {
        let cli = cli(tool)
        return switch f {
        case .couldNotStart: "Ornetic couldn't start \(cli)."
        case .noLoginStep: "\(cli) didn't reach the login step in time."
        case .unknownLink: "This version of Claude Code uses a login link Ornetic doesn't know."
        case .linkNotConfirmed: "Ornetic couldn't confirm the login page came from Claude Code."
        case .stoppedEarly: "\(cli) stopped before the login finished."
        case .tookTooLong: "The login took too long."
        case .notConfirmed: "Ornetic couldn't confirm the login."
        case .unknownStep: "This version of Codex shows a login step Ornetic doesn't know."
        case .folderChanged: "This account's folder changed during the login."
        case .noBrowserWindow: "macOS couldn't open the browser window."
        case .browserClosed: "The browser window was closed before the login finished."
        case .anotherRunning: "Another login is still running. Try again when it has ended."
        case .finishFirst: "Finish or cancel the login for \(account) first."
        case .notSafe: "Ornetic couldn't start a login safely. Nothing was started."
        case .accountChanged: "This account changed. Nothing was started."
        case .cliMissing: "Ornetic couldn't find \(cli) on this Mac."
        case .logInNowSkipped: "Log In Now was skipped. Press Log In on the account's page."
        case .folderUnknown: "Ornetic can't tell which folder this account uses. Nothing was started."
        case .damagedRecord: "Ornetic found a damaged login record. Restart your Mac, then try again."
        case .stopUnconfirmed: "Ornetic couldn't confirm that \(cli) stopped. Logins stay off until it has."
        }
    }

    /// The line under the result. Everything that isn't a plain yes or no reads as "couldn't check".
    public static func stateLine(_ state: AccountLoginState?) -> String {
        switch state {
        case .hasLogin: "This account has a login."
        case .noLogin: "This account has no login."
        case .cantTell, .specialSettings, nil: "Ornetic couldn't check this account's login."
        }
    }

    // MARK: Warnings

    public static func warning(_ w: AccountLoginWarning) -> String {
        switch w {
        case .codexHasLogin:
            "This account already has a Codex login. Codex removes it as soon as a new login starts. If the new login isn't finished, the account has no login until you log in again."
        case .claudeHasLogin:
            "This account already has a Claude Code login. A new login replaces it. Ornetic hasn't confirmed that the current login is kept if the new one isn't finished."
        case .cantTell:
            "Ornetic couldn't check whether this account has a login. If it has one, a new login can remove it."
        case .specialSettings:
            "This account's settings change how it logs in, so Ornetic can't start the login here and can't check whether the account already has a login. A login in Terminal follows those settings and can replace a login the account has."
        case .grokHasLogin:
            "This account already has a Grok Build login. A new login replaces it. Ornetic hasn't confirmed that the current login is kept if the new one isn't finished."
        }
    }

    // MARK: Settings

    public static let settingsSwitch = "Log in inside Ornetic"
    public static func available(_ tool: Identity.Tool) -> String { "Available for this version of \(cli(tool))." }
    public static func notAvailable(_ tool: Identity.Tool) -> String {
        "Not available for this version of \(cli(tool)). Log In opens Terminal."
    }

    /// Every text above, for the CLIs that have checked or in-app logins, with `account` as the account's name.
    public static func all(account: String) -> [String] {
        let inAppTools: [Identity.Tool] = [.claude, .codex]
        let checkedTools: [Identity.Tool] = [.claude, .codex, .grok]
        var out = [logInNow, title(account), whichAccount(account), checkBrowser, enterCode, onlyIfYouStarted,
                   cancel, openTerminal, close, tryAgain, cancelled, settingsSwitch]
        out += inAppTools.compactMap(hint)
        out += inAppTools.map(finished)
        for f in AccountLoginFailure.allCases { out += checkedTools.map { failure(f, tool: $0, account: account) } }
        out += [AccountLoginState?.none, .hasLogin, .noLogin].map(stateLine)
        out += AccountLoginWarning.allCases.map(warning)
        out += inAppTools.map(available) + inAppTools.map(notAvailable)
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }
}
