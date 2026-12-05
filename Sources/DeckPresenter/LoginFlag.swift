import Foundation
import ProfileKit

/// Open at login, as Ornetic last left it: whether you want it, and the copy of the app that registered it.
/// Kept in the `state` folder, written only by the app, so it's registered by itself once and never again (A10).
public struct LoginFlag: Codable, Equatable, Sendable {
    public var wanted: Bool
    /// The app's version and where it was, the last time this was written: a different one means a reinstall.
    public var build: String

    public init(wanted: Bool, build: String) {
        self.wanted = wanted
        self.build = build
    }

    public static func file(_ env: PDEnvironment) -> URL { env.stateDir.appendingPathComponent("login-item.json") }

    public static func load(_ env: PDEnvironment) -> LoginFlag? { try? FileOps.readJSON(LoginFlag.self, from: file(env)) }

    public func save(_ env: PDEnvironment) throws {
        try env.ensureAppDirs()
        try FileOps.writeJSON(self, to: Self.file(env))
    }
}

/// Words for Settings ▸ General's menu bar switches, here so the banned-word test reads them.
public enum SettingsCopy {
    public static let showInMenuBar = "Show in menu bar"
    public static let openAtLogin = "Open at login"
    public static let notify = "Notify me about changes made outside Ornetic"
    public static let caption = "Ornetic keeps running there when you close its window. If you can't see it, macOS may be hiding it. Opening Ornetic from Finder always brings the window back."
    public static let loginNeedsOK = "Needs your OK in System Settings"
    public static let openLoginItems = "Open Login Items…"
    public static let noticesOff = "Turned off in System Settings"
    public static let openNoticeSettings = "Open Notification Settings…"
    public static func loginFailed(on: Bool, _ reason: String) -> String {
        "Couldn't turn \(on ? "on" : "off") open at login: \(Copy.scrub(reason))"
    }
    public static var all: [String] {
        [showInMenuBar, openAtLogin, notify, caption, loginNeedsOK, openLoginItems, noticesOff, openNoticeSettings,
         loginFailed(on: true, "x"), loginFailed(on: false, "x")]
    }
}
