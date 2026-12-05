import Foundation
import ProfileKit
import DeckPresenter

/// Open at login as macOS reports it.
public enum LoginState: Equatable, Sendable { case on, off, needsOK }

/// Registers Ornetic to open at login. Only `SystemLoginItem` talks to macOS; the app gets one only from
/// `LoginGate`.
@MainActor public protocol LoginItem: AnyObject {
    var state: LoginState { get }
    func register() throws
    func unregister() throws
    func openSystemSettings()
}

/// Keeps what would have been registered, for tests.
@MainActor public final class RecordedLoginItem: LoginItem {
    public var state: LoginState
    /// What macOS reports after a register: `.needsOK` when it wants your OK first.
    public var afterRegister: LoginState = .on
    public var error: Error?
    public private(set) var registers = 0
    public private(set) var unregisters = 0
    public private(set) var opened = 0

    public init(state: LoginState = .off) { self.state = state }

    public func register() throws {
        registers += 1
        if let error { throw error }
        state = afterRegister
    }

    public func unregister() throws {
        unregisters += 1
        if let error { throw error }
        state = .off
    }

    public func openSystemSettings() { opened += 1 }
}

/// Open at login and the other switches Settings ▸ General shows for the menu bar.
extension AppModel {
    /// After launch. A login launch only reads macOS's state; a normal one registers the first time (A10).
    public func loginAtLaunch(login: Bool) {
        defer { readLogin() }
        guard let item = loginItem, !login else { return }
        let settings = input?.settings ?? AppSettings.load(env)
        let flag = LoginFlag.load(env)
        let r = LoginRule.atLaunch(flag: flag, state: item.state, menuBar: settings.showInMenuBar,
                                   installed: appInstalled, build: appBuild)
        if r.register { try? item.register() }
        if let f = r.flag { try? f.save(env) }
    }

    /// The switch.
    public func setOpenAtLogin(_ on: Bool) {
        guard let item = loginItem else { return }
        loginMessage = nil
        do {
            if on { try item.register() } else { try item.unregister() }
        } catch {
            // Already on (or already off) counts as done.
            let done = on ? item.state != .off : item.state == .off
            if !done { loginMessage = SettingsCopy.loginFailed(on: on, error.localizedDescription) }
        }
        try? LoginFlag(wanted: on, build: appBuild).save(env)
        readLogin()
    }

    /// macOS's state, read again whenever Settings appears or the app comes forward (C7).
    public func readSystemStates() async {
        readLogin()
        if let notifier { noticePermission = await notifier.permission() }
    }

    func readLogin() {
        guard let item = loginItem else { return }
        let st = item.state
        if loginState != st { loginState = st }
        // macOS's "Reopen windows when logging back in" would start a second copy without the login notice.
        relaunchOptOut(st == .on)
    }

    /// "Show in menu bar" changed in Settings: the delegate adds or takes away the icon, and turning it off turns
    /// open at login off too (A10).
    func menuBarSwitched(_ on: Bool) {
        menuBarChanged?(on)
        if !on, loginItem != nil, loginState != .off { setOpenAtLogin(false) }
    }
}
