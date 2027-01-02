import AppKit
import ProfileKit
import DeckPresenter

/// The arguments Ornetic gives a command-line tool when it starts a first login itself: one fixed list for
/// each tool, and nothing is ever added to either. They stand here, beside the Terminal login, so that the
/// word that starts a login is passed from this file alone.
public enum LoginArguments {
    public static let claudeCode = ["auth", "login"]
    public static let codex = ["login", "--device-auth"]
}

/// A Terminal login that was checked before it was asked for: which account, under which name, which program
/// file, and what was known about the stored login when the person agreed.
public struct CheckedLogin: Sendable, Equatable {
    public var ref: AccountRef
    public var name: String
    public var cli: CLIIdentity
    public var agreed: AccountLoginState

    public init(ref: AccountRef, name: String, cli: CLIIdentity, agreed: AccountLoginState) {
        self.ref = ref
        self.name = name
        self.cli = cli
        self.agreed = agreed
    }

    /// What Terminal is asked to run: `/login` for Claude Code, `login` for Codex and Grok Build. Antigravity has no checked login.
    public var launch: Launcher.LoginLaunch? {
        switch ref.tool {
        case .claude: Launcher.LoginLaunch(ref: ref, name: name, cli: cli, agreed: agreed, argument: "/login")
        case .codex, .grok: Launcher.LoginLaunch(ref: ref, name: name, cli: cli, agreed: agreed, argument: "login")
        case .antigravity: nil
        }
    }
}

/// Everything that reaches outside the app's own files: terminals, Finder, folder pickers, Settings.
/// The demo and the tests record these instead of doing them.
@MainActor
public protocol SystemActions: AnyObject {
    func open(_ i: Identity, folder: URL?, env: PDEnvironment, terminal: String) throws
    /// Opens Terminal on a login without a check of its own. Only an Antigravity account's login goes this way.
    func logIn(_ i: Identity, env: PDEnvironment, terminal: String) throws
    /// Opens Terminal on a login that was checked first. What Terminal runs checks the account's folder, the
    /// program and the stored login once more, and only then starts the program.
    func logIn(_ checked: CheckedLogin, env: PDEnvironment, terminal: String) throws
    func reveal(_ url: URL)
    func chooseFolder(prompt: String) -> URL?
    func openSettings()
    var log: [String] { get }
}

@MainActor
public final class LiveActions: SystemActions {
    /// Set by the window (SwiftUI's openSettings action).
    public var openSettingsHook: (() -> Void)?
    public private(set) var log: [String] = []
    public init() {}

    public func open(_ i: Identity, folder: URL?, env: PDEnvironment, terminal: String) throws {
        try Launcher.open(i, cwd: folder, env: env, terminalApp: terminal)
    }
    public func logIn(_ i: Identity, env: PDEnvironment, terminal: String) throws {
        // `agy login`, typed into Terminal for you. Any other tool's login has to come checked.
        guard i.isAntigravity else { throw PDError.precondition(AccountLoginText.failure(.notSafe, tool: i.tool, account: i.displayName)) }
        try Launcher.open(i, cwd: nil, env: env, terminalApp: terminal, extraArgs: ["login"])
    }
    public func logIn(_ checked: CheckedLogin, env: PDEnvironment, terminal: String) throws {
        // `claude /login` or `codex login`, typed into Terminal for you after the last check. Ornetic may start
        // two commands itself, `claude auth login` and `codex login --device-auth`, and only for an account's
        // first login; of what they give back it reads only the link or the one-time code. Terminal stays for
        // everything else.
        guard let launch = checked.launch, let program = Bundle.main.executableURL?.path else {
            throw PDError.precondition(AccountLoginText.failure(.notSafe, tool: checked.ref.tool, account: checked.name))
        }
        try Launcher.openLogin(launch, env: env, terminalApp: terminal, appProgram: program)
    }
    public func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    public func chooseFolder(prompt: String) -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.prompt = prompt
        return p.runModal() == .OK ? p.url : nil
    }
    public func openSettings() { openSettingsHook?() }
}

/// Records what would have happened. Used by the demo, snapshots and `uitest`.
@MainActor
public final class RecordedActions: SystemActions {
    public private(set) var log: [String] = []
    public var chosenFolder: URL?
    public init(chosenFolder: URL? = nil) { self.chosenFolder = chosenFolder }

    public func open(_ i: Identity, folder: URL?, env: PDEnvironment, terminal: String) throws {
        log.append("open \(i.slug) \(folder?.path ?? "-")")
    }
    public func logIn(_ i: Identity, env: PDEnvironment, terminal: String) throws { log.append("login \(i.slug)") }
    public func logIn(_ checked: CheckedLogin, env: PDEnvironment, terminal: String) throws { log.append("login \(checked.ref.slug)") }
    public func reveal(_ url: URL) { log.append("reveal \(url.path)") }
    public func chooseFolder(prompt: String) -> URL? { log.append("choose \(prompt)"); return chosenFolder }
    public func openSettings() { log.append("settings") }
}
