import AppKit

/// Which of the binary's faces is running.
public enum AppFace: Sendable { case app, pdctl, snapshot, uitest, tests }

/// The one rule for whether there's a menu bar icon at all (and so whether closing the window can leave the app
/// running). Only the app itself, run from a real `.app`, ever gets one. The demo and Debug builds get one only with
/// `PD_MENUBAR=1`. The "Show in menu bar" switch comes on top of this.
public enum MenuBarGate {
    public static func enabled(face: AppFace, bundleID: String?, isDemo: Bool, debugBuild: Bool, environment: [String: String]) -> Bool {
        guard face == .app, let id = bundleID, !id.isEmpty else { return false }
        if isDemo || debugBuild { return environment["PD_MENUBAR"] == "1" }
        return true
    }

    #if DEBUG
    public static let debugBuild = true
    #else
    public static let debugBuild = false
    #endif
}

/// Which notifier the app gets (C4). macOS can crash an app that touches notifications without a real `.app`, so
/// only the app itself, run from a `.app` in `~/Applications` or `/Applications` where the menu bar can be on, gets
/// macOS's. The demo and Debug builds get a file for the live check (`PD_NOTIFY_FILE`, a full path) or nothing.
/// Tests, `uitest` and `snapshot` never get one. "Show in menu bar" and "Notify me" come on top of this.
public enum NoticeGate {
    public enum Sink: Equatable, Sendable { case none, system, file(String) }

    public static func sink(face: AppFace, bundleID: String?, bundlePath: String, home: String, isDemo: Bool,
                            debugBuild: Bool, environment: [String: String]) -> Sink {
        guard MenuBarGate.enabled(face: face, bundleID: bundleID, isDemo: isDemo, debugBuild: debugBuild, environment: environment),
              bundlePath.hasSuffix(".app") else { return .none }
        if isDemo || debugBuild {
            guard let f = environment["PD_NOTIFY_FILE"], f.hasPrefix("/") else { return .none }
            return .file(f)
        }
        return InstallRule.installed(bundlePath: bundlePath, home: home) ? .system : .none
    }
}

/// Quitting waits for a change that's being written.
public enum QuitRule {
    public static func reply(busy: Bool) -> NSApplication.TerminateReply { busy ? .terminateLater : .terminateNow }
}

/// The Dock icon shows while any Ornetic window is on screen or minimised. Without the menu bar icon it always shows.
public enum DockRule {
    public static func policy(menuBarOn: Bool, windowsShowing: Bool) -> NSApplication.ActivationPolicy {
        !menuBarOn || windowsShowing ? .regular : .accessory
    }
}

/// How often the files are checked: every 2 s while a window is open, about every 15 s while closed.
public enum CheckRule {
    public static func interval(windowShowing: Bool) -> TimeInterval { windowShowing ? 2 : 15 }

    /// Whether the files are watched at all. The demo's files don't change by themselves, except in the Debug copy's
    /// menu bar (`PD_MENUBAR=1`), where changing them by hand is how its notifications are tried out.
    public static func watches(isDemo: Bool, menuBarAvailable: Bool) -> Bool { !isDemo || menuBarAvailable }
}

/// Whether macOS started the app as a login item, from the open-application event it sends with every launch.
public enum LaunchRule {
    public static func isLogin(eventID: AEEventID?, launchedAs: OSType?) -> Bool {
        eventID == AEEventID(kAEOpenApplication) && launchedAs == OSType(keyAELaunchedAsLogInItem)
    }

    @MainActor public static func current() -> Bool {
        guard let ev = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return isLogin(eventID: ev.eventID, launchedAs: ev.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue)
    }
}
