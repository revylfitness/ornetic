import AppKit
import ProfileKit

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
        // `claude /login`, or `codex login` for that home. The app never runs these itself or reads their output.
        try Launcher.open(i, cwd: nil, env: env, terminalApp: terminal, extraArgs: [i.isCodex ? "login" : "/login"])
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
