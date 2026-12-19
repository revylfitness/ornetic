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

/// Which parts a login is made of this launch. Demo data only ever gets the stand-in, which starts nothing and
/// reads nothing outside the demo. A Debug build that isn't on demo data without `PD_LIVE=1` (the demo couldn't be
/// built, so the launch went on with live data) gets parts that refuse every press. Everything else gets the real ones.
public enum LoginPartsRule {
    public enum Parts: Equatable, Sendable, CaseIterable { case standIn, refusing, live }

    public static func parts(isDemo: Bool, debugBuild: Bool, environment: [String: String]) -> Parts {
        if isDemo { return .standIn }
        if debugBuild && environment["PD_LIVE"] != "1" { return .refusing }
        return .live
    }
}

/// Quitting waits for a change that's being written, and for a login that's being decided, running or stopping.
public enum QuitRule {
    public static func reply(busy: Bool, loginBusy: Bool) -> NSApplication.TerminateReply {
        busy || loginBusy ? .terminateLater : .terminateNow
    }
}

/// The app's one answer to macOS when it's asked to quit. The login is told at once, the first time only. Its
/// answer is only noted here, because it can come back before the question has returned. While either the login
/// hasn't answered or a change is being written, the answer is "later", and one waiter gives the real answer once.
/// Asked again meanwhile, it says "later" again and starts no second waiter.
@MainActor
public final class QuitGate {
    private var loginTold = false
    private var loginAnswered = false
    private var waiting = false

    public init() {}

    /// What to answer now, and whether the caller has to start the one waiter.
    public func ask(busy: Bool, tellLogin: (@escaping @MainActor () -> Void) -> Void) -> (reply: NSApplication.TerminateReply, startsWaiter: Bool) {
        if !loginTold {
            loginTold = true
            tellLogin { self.loginAnswered = true }
        }
        if waiting { return (.terminateLater, false) }
        guard QuitRule.reply(busy: busy, loginBusy: !loginAnswered) == .terminateLater else { return (.terminateNow, false) }
        waiting = true
        return (.terminateLater, true)
    }

    /// Whether the waiter may answer now. It says yes once, and never again for the same wait.
    public func mayReply(busy: Bool) -> Bool {
        guard waiting, QuitRule.reply(busy: busy, loginBusy: !loginAnswered) == .terminateNow else { return false }
        waiting = false
        return true
    }

    /// The whole of it, for the app delegate: asks, and starts the one waiter when the answer is "later".
    /// `reply` runs at most once per wait, and never before this has returned.
    public func terminate(busy: @escaping @MainActor () -> Bool, tellLogin: (@escaping @MainActor () -> Void) -> Void,
                          pause: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(100)) },
                          reply: @escaping @MainActor () -> Void) -> NSApplication.TerminateReply {
        let answer = ask(busy: busy(), tellLogin: tellLogin)
        if answer.startsWaiter {
            Task { @MainActor in
                while !self.mayReply(busy: busy()) { await pause() }
                reply()
            }
        }
        return answer.reply
    }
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
