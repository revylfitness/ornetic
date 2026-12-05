import Foundation
import DeckPresenter

/// Where an installed copy lives: `~/Applications` or `/Applications`.
public enum InstallRule {
    public static func installed(bundlePath: String, home: String) -> Bool {
        guard bundlePath.hasSuffix(".app") else { return false }
        let parent = URL(fileURLWithPath: bundlePath).standardizedFileURL.deletingLastPathComponent().path
        let places = [URL(fileURLWithPath: home).appendingPathComponent("Applications").standardizedFileURL.path, "/Applications"]
        return places.contains(parent)
    }
}

/// Whether the app gets the "Open at login" switch at all: only the app itself, run from a real `.app` where the
/// menu bar can be on. Never the demo or the Debug build (not even with `PD_MENUBAR=1`), tests, `uitest` or
/// `snapshot`, so none of them can ever add a login item.
public enum LoginGate {
    public static func available(face: AppFace, bundleID: String?, bundlePath: String, isDemo: Bool, debugBuild: Bool,
                                 environment: [String: String]) -> Bool {
        MenuBarGate.enabled(face: face, bundleID: bundleID, isDemo: isDemo, debugBuild: debugBuild, environment: environment)
            && bundlePath.hasSuffix(".app") && !isDemo && !debugBuild
    }
}

/// What a normal launch does about open at login (A10). It's registered by itself once, the first time an
/// installed copy runs with the menu bar on; after that only the switch changes it. If you turn it off in System
/// Settings, it stays off. After a reinstall, if you had it on and macOS has forgotten it, it's registered again.
public enum LoginRule {
    public struct Launch: Equatable, Sendable {
        public var register: Bool
        /// The flag to save, or nil to leave it as it is.
        public var flag: LoginFlag?
    }

    public static func atLaunch(flag: LoginFlag?, state: LoginState, menuBar: Bool, installed: Bool, build: String) -> Launch {
        guard let flag else {
            // The first v9 launch. A copy run from somewhere else waits for the installed one.
            guard installed else { return Launch(register: false, flag: nil) }
            guard menuBar else { return Launch(register: false, flag: LoginFlag(wanted: false, build: build)) }
            return Launch(register: state == .off, flag: LoginFlag(wanted: true, build: build))
        }
        guard flag.wanted, menuBar else { return Launch(register: false, flag: nil) }
        switch state {
        case .off where flag.build != build && installed:
            // A reinstall that macOS forgot.
            return Launch(register: true, flag: LoginFlag(wanted: true, build: build))
        case .off:
            // Turned off in System Settings: it stays off.
            return Launch(register: false, flag: LoginFlag(wanted: false, build: flag.build))
        case .on, .needsOK:
            return Launch(register: false, flag: flag.build == build ? nil : LoginFlag(wanted: true, build: build))
        }
    }

    /// The app's version and where it is, so a reinstall shows.
    public static func build(version: String?, bundlePath: String) -> String { "\(version ?? "?") \(bundlePath)" }
}

/// `install.sh` starts the new copy with `--in-menu-bar`: like a login launch, it shows no window.
public enum StartRule {
    public static let inMenuBarArgument = "--in-menu-bar"
    public static func startsInMenuBar(arguments: [String]) -> Bool { arguments.dropFirst().contains(inMenuBarArgument) }
}
