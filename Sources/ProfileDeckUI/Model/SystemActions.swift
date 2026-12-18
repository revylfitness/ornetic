import AppKit
import ProfileKit

/// The arguments Ornetic gives a command-line tool when it starts a first login itself: one fixed list for
/// each tool, and nothing is ever added to either. They stand here, beside the Terminal login, so that the
/// word that starts a login is passed from this file alone.
public enum LoginArguments {
    public static let claudeCode = ["auth", "login"]
    public static let codex = ["login", "--device-auth"]
}

/// Everything that reaches outside the app's own files: terminals, Finder, folder pickers, Settings.
/// The demo and the tests record these instead of doing them.
@MainActor
public protocol SystemActions: AnyObject {
    func open(_ i: Identity, folder: URL?, env: PDEnvironment, terminal: String) throws
    func logIn(_ i: Identity, env: PDEnvironment, terminal: String) throws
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
        // `claude /login`, `codex login`, or `agy login`, typed into Terminal for you. Ornetic may start two
        // commands itself, `claude auth login` and `codex login --device-auth`, and only for an account's
        // first login; of what they give back it reads only the link or the one-time code. Terminal stays for
        // everything else.
        try Launcher.open(i, cwd: nil, env: env, terminalApp: terminal, extraArgs: [i.isClaude ? "/login" : "login"])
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
    public func reveal(_ url: URL) { log.append("reveal \(url.path)") }
    public func chooseFolder(prompt: String) -> URL? { log.append("choose \(prompt)"); return chosenFolder }
    public func openSettings() { log.append("settings") }
}
