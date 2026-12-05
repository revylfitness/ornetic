import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// Open at login: registered by itself once, never again after you turn it off, back after a reinstall macOS
/// forgot, the switch's results, the menu bar switch taking it with it, which builds get the switch at all, and
/// the words Settings shows.
@Suite @MainActor struct LoginTests {
    static let build = "abc123 /Applications/Ornetic.app"

    // MARK: The rule

    @Test func theFirstInstalledLaunchRegistersOnce() {
        let r = LoginRule.atLaunch(flag: nil, state: .off, menuBar: true, installed: true, build: Self.build)
        #expect(r == .init(register: true, flag: LoginFlag(wanted: true, build: Self.build)))
        let again = LoginRule.atLaunch(flag: r.flag, state: .on, menuBar: true, installed: true, build: Self.build)
        #expect(again == .init(register: false, flag: nil))
    }

    @Test func alreadyOnIsntRegisteredAgain() {
        let r = LoginRule.atLaunch(flag: nil, state: .on, menuBar: true, installed: true, build: Self.build)
        #expect(r == .init(register: false, flag: LoginFlag(wanted: true, build: Self.build)))
    }

    @Test func aCopyOutsideApplicationsWaits() {
        #expect(LoginRule.atLaunch(flag: nil, state: .off, menuBar: true, installed: false, build: "x /tmp/P.app")
            == .init(register: false, flag: nil))
    }

    @Test func theMenuBarOffAtTheFirstLaunchMeansNever() {
        let r = LoginRule.atLaunch(flag: nil, state: .off, menuBar: false, installed: true, build: Self.build)
        #expect(r == .init(register: false, flag: LoginFlag(wanted: false, build: Self.build)))
        #expect(LoginRule.atLaunch(flag: r.flag, state: .off, menuBar: true, installed: true, build: Self.build).register == false)
    }

    @Test func turnedOffInSystemSettingsStaysOff() {
        let on = LoginFlag(wanted: true, build: Self.build)
        let r = LoginRule.atLaunch(flag: on, state: .off, menuBar: true, installed: true, build: Self.build)
        #expect(r == .init(register: false, flag: LoginFlag(wanted: false, build: Self.build)))
        #expect(LoginRule.atLaunch(flag: r.flag, state: .off, menuBar: true, installed: true, build: "new /Applications/Ornetic.app")
            == .init(register: false, flag: nil), "not even after a reinstall")
    }

    @Test func aReinstallMacOSForgotIsRegisteredAgain() {
        let on = LoginFlag(wanted: true, build: Self.build)
        let new = "def456 /Applications/Ornetic.app"
        #expect(LoginRule.atLaunch(flag: on, state: .off, menuBar: true, installed: true, build: new)
            == .init(register: true, flag: LoginFlag(wanted: true, build: new)))
        #expect(LoginRule.atLaunch(flag: on, state: .on, menuBar: true, installed: true, build: new)
            == .init(register: false, flag: LoginFlag(wanted: true, build: new)), "kept: only the flag moves on")
        #expect(LoginRule.atLaunch(flag: on, state: .off, menuBar: true, installed: false, build: "def456 /tmp/Ornetic.app")
            == .init(register: false, flag: LoginFlag(wanted: false, build: Self.build)), "a moved copy isn't registered by itself")
    }

    @Test func needsYourOKIsLeftAlone() {
        let on = LoginFlag(wanted: true, build: Self.build)
        #expect(LoginRule.atLaunch(flag: on, state: .needsOK, menuBar: true, installed: true, build: Self.build)
            == .init(register: false, flag: nil))
    }

    @Test func buildNamesTheVersionAndThePlace() {
        #expect(LoginRule.build(version: "abc", bundlePath: "/Applications/P.app") == "abc /Applications/P.app")
        #expect(LoginRule.build(version: nil, bundlePath: "/x") == "? /x")
    }

    // MARK: Which builds

    @Test func onlyTheRealAppGetsTheSwitch() {
        let id = "dev.local.profiledeck", app = "/Users/u/Applications/Ornetic.app"
        func gate(_ face: AppFace = .app, id: String? = id, path: String = app, demo: Bool = false, debug: Bool = false,
                  env: [String: String] = [:]) -> Bool {
            LoginGate.available(face: face, bundleID: id, bundlePath: path, isDemo: demo, debugBuild: debug, environment: env)
        }
        #expect(gate())
        #expect(gate(path: "/tmp/build/Ornetic.app"), "a moved copy still gets the switch")
        #expect(!gate(.uitest) && !gate(.snapshot) && !gate(.tests) && !gate(.pdctl))
        #expect(!gate(id: nil) && !gate(path: "/repo/.build/debug/ProfileDeck"))
        #expect(!gate(demo: true, env: ["PD_MENUBAR": "1"]), "not the demo, even with the menu bar")
        #expect(!gate(debug: true, env: ["PD_MENUBAR": "1"]), "not the Debug build")
    }

    @Test func installedMeansAnApplicationsFolder() {
        #expect(InstallRule.installed(bundlePath: "/Users/u/Applications/Ornetic.app", home: "/Users/u"))
        #expect(InstallRule.installed(bundlePath: "/Applications/Ornetic.app", home: "/Users/u"))
        #expect(!InstallRule.installed(bundlePath: "/Users/u/Developer/build/Ornetic.app", home: "/Users/u"))
        #expect(!InstallRule.installed(bundlePath: "/Applications/Tools/Ornetic.app", home: "/Users/u"))
        #expect(!InstallRule.installed(bundlePath: "/Applications/ProfileDeck", home: "/Users/u"))
    }

    @Test func installShStartsItInTheMenuBar() {
        #expect(StartRule.startsInMenuBar(arguments: ["/A/Ornetic.app/Contents/MacOS/ProfileDeck", "--in-menu-bar"]))
        #expect(!StartRule.startsInMenuBar(arguments: ["/A/Ornetic.app/Contents/MacOS/ProfileDeck"]))
        #expect(!StartRule.startsInMenuBar(arguments: ["--in-menu-bar"]), "argument 0 is the program")
    }

    // MARK: The model

    @MainActor final class Box {
        let model: AppModel
        let root: URL
        let item: RecordedLoginItem
        var relaunch: [Bool] = []
        var menuBar: [Bool] = []
        init(_ item: RecordedLoginItem = RecordedLoginItem(), menuBar on: Bool = true, installed: Bool = true,
             build: String = LoginTests.build) throws {
            self.item = item
            root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-login-\(UUID().uuidString.prefix(6))")
            let deps = try Deps.demo(.allSame, root: root)
            var st = AppSettings.load(deps.env)
            st.showInMenuBar = on
            try st.save(deps.env)
            model = AppModel(deps: deps, actions: RecordedActions(chosenFolder: nil))
            model.loginItem = item
            model.menuBarAvailable = true
            model.appInstalled = installed
            model.appBuild = build
            model.relaunchOptOut = { [weak self] in self?.relaunch.append($0) }
            model.menuBarChanged = { [weak self] in self?.menuBar.append($0) }
            model.loadNow()
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        var flag: LoginFlag? { LoginFlag.load(model.env) }
    }

    @Test func aNormalLaunchRegistersAndALoginLaunchOnlyReads() throws {
        let b = try Box(); defer { b.remove() }
        b.model.loginAtLaunch(login: true)
        #expect(b.item.registers == 0 && b.flag == nil, "a login launch never registers")
        b.model.loginAtLaunch(login: false)
        #expect(b.item.registers == 1 && b.model.loginState == .on)
        #expect(b.flag == LoginFlag(wanted: true, build: Self.build))
        #expect(b.relaunch.last == true, "opts out of reopened windows while on")

        // The next launch, after it was turned off in System Settings.
        let next = RecordedLoginItem(state: .off)
        b.model.loginItem = next
        b.model.loginAtLaunch(login: false)
        #expect(next.registers == 0, "turned off in System Settings: it stays off")
        #expect(b.flag?.wanted == false && b.model.loginState == .off)
        #expect(b.relaunch.last == false)
    }

    @Test func theSwitchTurnsItOffAndOn() throws {
        let b = try Box(RecordedLoginItem(state: .on)); defer { b.remove() }
        b.model.readLogin()
        b.model.setOpenAtLogin(false)
        #expect(b.item.unregisters == 1 && b.model.loginState == .off && b.flag?.wanted == false)
        b.model.setOpenAtLogin(true)
        #expect(b.item.registers == 1 && b.model.loginState == .on && b.flag?.wanted == true)
        #expect(b.model.loginMessage == nil)
    }

    @Test func needsYourOKShowsAsOnWithANote() throws {
        let item = RecordedLoginItem()
        item.afterRegister = .needsOK
        let b = try Box(item); defer { b.remove() }
        b.model.setOpenAtLogin(true)
        #expect(b.model.loginState == .needsOK && b.model.loginMessage == nil)
    }

    struct Refused: LocalizedError { var errorDescription: String? { "Operation not permitted" } }

    @Test func alreadyOnCountsAsDone() throws {
        let item = RecordedLoginItem(state: .on)
        item.error = Refused()
        let b = try Box(item); defer { b.remove() }
        b.model.setOpenAtLogin(true)
        #expect(b.model.loginMessage == nil && b.model.loginState == .on)
    }

    @Test func aFailureSaysSo() throws {
        let item = RecordedLoginItem(state: .off)
        item.error = Refused()
        let b = try Box(item); defer { b.remove() }
        b.model.setOpenAtLogin(true)
        #expect(b.model.loginMessage == "Couldn't turn on open at login: Operation not permitted")
        #expect(b.model.loginState == .off)
    }

    @Test func theMenuBarOffTakesOpenAtLoginWithIt() throws {
        let b = try Box(RecordedLoginItem(state: .on)); defer { b.remove() }
        b.model.readLogin()
        var s = try #require(b.model.input?.settings)
        s.notifyOutside.toggle()
        b.model.saveSettings(s)
        #expect(b.menuBar.isEmpty, "only a change to the menu bar switch counts")
        s.showInMenuBar = false
        b.model.saveSettings(s)
        #expect(b.menuBar == [false])
        #expect(b.item.unregisters == 1 && b.model.loginState == .off && b.flag?.wanted == false)
        s.showInMenuBar = true
        b.model.saveSettings(s)
        #expect(b.menuBar == [false, true])
        #expect(b.item.registers == 0, "turning the menu bar back on leaves open at login to you")
    }

    @Test func noLoginItemMeansNothingHappens() throws {
        let b = try Box(); defer { b.remove() }
        b.model.loginItem = nil
        b.model.loginAtLaunch(login: false)
        b.model.setOpenAtLogin(true)
        #expect(b.item.registers == 0 && b.flag == nil && b.relaunch.isEmpty)
    }

    @Test func settingsReadsMacOSAgain() async throws {
        let item = RecordedLoginItem(state: .off)
        let b = try Box(item); defer { b.remove() }
        let notes = RecordedNotifier()
        notes.answer = .denied
        b.model.notifier = notes
        item.state = .needsOK
        await b.model.readSystemStates()
        #expect(b.model.loginState == .needsOK && b.model.noticePermission == .denied)
        b.model.notifier?.openSettings()
        #expect(notes.openedSettings == 1)
    }

    // MARK: Words

    @Test func settingsWordsAvoidTheBannedOnes() {
        for t in SettingsCopy.all { #expect(Copy.bannedWord(in: t) == nil, "\"\(t)\"") }
        #expect(SettingsCopy.loginFailed(on: false, "x") == "Couldn't turn off open at login: x")
    }
}
