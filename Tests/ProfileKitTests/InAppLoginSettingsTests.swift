import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// The switch "Log in inside Ornetic" in Settings: which lines stand under it and what they say, that saving it
/// works the lines out again from the saved value, and that demo data follows the saved switch unless a test has
/// fixed the answer.
@Suite @MainActor struct InAppLoginSettingsTests {
    /// A model on demo data where everything a login inside Ornetic needs is there for Claude Code, and the
    /// switch is left to the saved setting unless `fixed` gives an answer.
    static func ready(_ scenario: DemoScenario = .realClone, actions: CountingActions = CountingActions(),
                      host: AccountLoginWindowHost? = nil, fixed: Bool? = nil) throws -> WiringRig {
        try WiringRig(scenario, actions: actions, host: host) { standIn in
            standIn.set {
                $0.switchOn = fixed
                $0.capabilities = .builtIn
                $0.machine = CoordParts.machine
                $0.cli = CoordParts().cliNow(.claude)
            }
        }
    }

    static func save(_ m: AppModel, _ change: (inout AppSettings) -> Void) throws {
        var s = try #require(m.input?.settings)
        change(&s)
        m.saveShownSettings(s)
    }

    // MARK: The lines under the switch

    @Test func thereAreNoLinesWhileTheSwitchIsOff() {
        for hasCodex in [false, true] {
            for works in [false, true] {
                #expect(GeneralSettings.inAppLoginLines(switchOn: false, hasCodex: hasCodex, available: { _ in works }).isEmpty)
            }
        }
    }

    @Test func claudeCodeAlwaysHasALineAndCodexOnlyWhereItIs() {
        let without = GeneralSettings.inAppLoginLines(switchOn: true, hasCodex: false, available: { _ in true })
        #expect(without.map(\.tool) == [.claude])
        #expect(without.map(\.id) == ["settings.inAppLogin.claude"])
        let with = GeneralSettings.inAppLoginLines(switchOn: true, hasCodex: true, available: { _ in true })
        #expect(with.map(\.tool) == [.claude, .codex])
        #expect(with.map(\.id) == ["settings.inAppLogin.claude", "settings.inAppLogin.codex"])
    }

    @Test func eachLineSaysWhetherItsOwnToolWorks() {
        let table: [(Set<Identity.Tool>, [String])] = [
            ([], [AccountLoginText.notAvailable(.claude), AccountLoginText.notAvailable(.codex)]),
            ([.claude], [AccountLoginText.available(.claude), AccountLoginText.notAvailable(.codex)]),
            ([.codex], [AccountLoginText.notAvailable(.claude), AccountLoginText.available(.codex)]),
            ([.claude, .codex], [AccountLoginText.available(.claude), AccountLoginText.available(.codex)]),
        ]
        for (working, texts) in table {
            let lines = GeneralSettings.inAppLoginLines(switchOn: true, hasCodex: true, available: { working.contains($0) })
            #expect(lines.map(\.text) == texts, "\(working)")
            #expect(GeneralSettings.inAppLoginLines(switchOn: true, hasCodex: false, available: { working.contains($0) }).map(\.text)
                    == [texts[0]], "\(working)")
        }
        // The four sentences are four different ones, so a line cannot say the right thing by accident.
        #expect(Set(table.flatMap(\.1)).count == 4)
        #expect(AccountLoginText.settingsSwitch == "Log in inside Ornetic")
    }

    // MARK: Saving the switch

    @Test func nothingWorksInsideOrneticUntilItHasBeenWorkedOut() throws {
        let rig = try Self.ready()
        defer { rig.cleanUp() }
        #expect(rig.m.input?.settings.inAppLogin == true)
        #expect(rig.m.login.availability.isEmpty)
        for tool in Identity.Tool.allCases { #expect(!rig.m.login.available(tool)) }
        rig.m.login.refreshAvailability()
        #expect(rig.m.login.available(.claude))
        // The tool the stand-in finds is Claude Code's, so nothing else matches.
        #expect(!rig.m.login.available(.codex))
        #expect(!rig.m.login.available(.antigravity))
    }

    @Test func savingTheSwitchWorksTheLinesOutAgainFromTheSavedValue() async throws {
        let rig = try Self.ready()
        defer { rig.cleanUp() }
        rig.m.login.refreshAvailability()
        #expect(rig.m.login.available(.claude))

        try Self.save(rig.m) { $0.inAppLogin = false }
        #expect(rig.m.input?.settings.inAppLogin == false)
        #expect(AppSettings.load(rig.m.env).inAppLogin == false)
        #expect(!rig.m.login.available(.claude))

        try Self.save(rig.m) { $0.inAppLogin = true }
        #expect(rig.m.input?.settings.inAppLogin == true)
        #expect(AppSettings.load(rig.m.env).inAppLogin == true)
        #expect(rig.m.login.available(.claude))
        await breathe()
        #expect(rig.m.login.available(.claude))
        #expect(rig.m.alert == nil)
    }

    @Test func savingSomethingElseSavesItAndLeavesTheLinesAlone() async throws {
        let rig = try Self.ready()
        defer { rig.cleanUp() }
        rig.m.login.refreshAvailability()
        #expect(rig.m.login.available(.claude))
        // The tool has gone, which only a new look would notice. Working it out reads the tool's whole program,
        // so that is not done for every other change in Settings.
        rig.standIn.set { $0.cli = nil }
        let before = try #require(rig.m.input).settings.notifyOutside
        try Self.save(rig.m) { $0.notifyOutside.toggle() }
        #expect(rig.m.input?.settings.notifyOutside == !before)
        #expect(AppSettings.load(rig.m.env).notifyOutside == !before)
        #expect(rig.m.input?.settings.inAppLogin == true)
        #expect(rig.m.login.available(.claude))
        // Moving the switch does look again, and at the saved value.
        try Self.save(rig.m) { $0.inAppLogin = false }
        try Self.save(rig.m) { $0.inAppLogin = true }
        #expect(!rig.m.login.available(.claude))
        await breathe()
    }

    @Test func theSwitchDoesNotChangeWhatAPressDecidesForAnAccountWithALogin() throws {
        for on in [true, false] {
            let actions = CountingActions()
            let rig = try Self.ready(.allSame, actions: actions, host: offScreenLoginHost())
            defer { rig.cleanUp() }
            try Self.save(rig.m) { $0.inAppLogin = on }
            rig.m.logIn("work", reference: try rig.reference("work"))
            // Whatever the switch says, an account that has a login gets the warning and nothing starts.
            #expect(rig.m.login.sheet?.warning == .claudeHasLogin, "\(on)")
            #expect(rig.m.login.window == nil, "\(on)")
            #expect(actions.log.isEmpty, "\(on)")
        }
    }

    // MARK: Demo data follows the saved switch

    @Test func demoDataLogsInInsideOrneticWhileTheSavedSwitchIsOn() throws {
        let actions = CountingActions()
        let host = offScreenLoginHost()
        let rig = try Self.ready(actions: actions, host: host)
        defer { rig.cleanUp() }
        #expect(rig.standIn.answers.switchOn == nil)
        #expect(rig.m.input?.settings.inAppLogin == true)
        let slug = "2-api"
        rig.m.logIn(slug, reference: try rig.reference(slug))
        #expect(host.window != nil)
        #expect(rig.m.login.window?.reference == rig.m.loginReference(slug))
        #expect(rig.m.login.state == .ended)
        #expect(actions.log.isEmpty)
        #expect(rig.m.alert == nil)
    }

    @Test func demoDataOpensTerminalWhileTheSavedSwitchIsOff() throws {
        let actions = CountingActions()
        let host = offScreenLoginHost()
        let rig = try Self.ready(actions: actions, host: host)
        defer { rig.cleanUp() }
        try Self.save(rig.m) { $0.inAppLogin = false }
        let slug = "2-api"
        rig.m.logIn(slug, reference: try rig.reference(slug))
        #expect(actions.log == ["login \(slug)"])
        #expect(host.window == nil)
        #expect(rig.m.login.window == nil)
        #expect(rig.m.login.state == .idle)
        #expect(rig.m.alert == nil)
    }

    @Test func theSavedSwitchIsReadAtEachPress() throws {
        let actions = CountingActions()
        let host = offScreenLoginHost()
        let rig = try Self.ready(actions: actions, host: host)
        defer { rig.cleanUp() }
        rig.m.input?.settings.inAppLogin = false
        rig.m.logIn("2-api", reference: try rig.reference("2-api"))
        #expect(actions.log == ["login 2-api"])
        #expect(host.window == nil)
        rig.m.input?.settings.inAppLogin = true
        rig.m.logIn("personal-home", reference: try rig.reference("personal-home"))
        #expect(actions.log == ["login 2-api"])
        #expect(host.window != nil)
        #expect(rig.m.login.window?.reference == rig.m.loginReference("personal-home"))
    }

    @Test func anAnswerATestFixedBeatsTheSavedSwitch() throws {
        // Fixed on, saved off: the login runs inside Ornetic.
        let onActions = CountingActions()
        let onHost = offScreenLoginHost()
        let on = try Self.ready(actions: onActions, host: onHost, fixed: true)
        defer { on.cleanUp() }
        on.m.input?.settings.inAppLogin = false
        on.m.login.refreshAvailability()
        #expect(on.m.login.available(.claude))
        on.m.logIn("2-api", reference: try on.reference("2-api"))
        #expect(onHost.window != nil)
        #expect(onActions.log.isEmpty)

        // Fixed off, saved on: Terminal opens.
        let offActions = CountingActions()
        let offHost = offScreenLoginHost()
        let off = try Self.ready(actions: offActions, host: offHost, fixed: false)
        defer { off.cleanUp() }
        #expect(off.m.input?.settings.inAppLogin == true)
        off.m.login.refreshAvailability()
        #expect(!off.m.login.available(.claude))
        off.m.logIn("2-api", reference: try off.reference("2-api"))
        #expect(offHost.window == nil)
        #expect(offActions.log == ["login 2-api"])
    }

    @Test func withNoSettingsToAskTheSwitchCountsAsOff() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-wiring-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let m = AppModel(deps: try Deps.demo(.realClone, root: root), actions: CountingActions())
        let standIn = LoginStandIn()
        standIn.set {
            $0.capabilities = .builtIn
            $0.machine = CoordParts.machine
            $0.cli = CoordParts().cliNow(.claude)
        }
        // Nothing has been loaded yet, so there is no saved switch to follow.
        try #require(m.input == nil)
        try #require(m.attachLogin(.standIn, standIn: standIn) == .standIn)
        m.login.refreshAvailability()
        #expect(m.login.availability[.claude] == false)
        m.loadNow()
        #expect(m.input?.settings.inAppLogin == true)
        m.login.refreshAvailability()
        #expect(m.login.availability[.claude] == true)
    }

    @Test func aStandInThatWasToldNothingMakesNothingAvailable() throws {
        // This is the stand-in the demo and the UI test program start with: the saved switch is on, and still
        // nothing works inside Ornetic, so every first login opens Terminal as it did before the switch existed.
        let actions = CountingActions()
        let rig = try WiringRig(actions: actions)
        defer { rig.cleanUp() }
        #expect(rig.standIn.answers.switchOn == nil)
        #expect(rig.m.input?.settings.inAppLogin == true)
        rig.m.login.refreshAvailability()
        #expect(rig.m.login.availability.count == Identity.Tool.allCases.count)
        for tool in Identity.Tool.allCases { #expect(!rig.m.login.available(tool)) }
        rig.m.logIn("2-api", reference: try rig.reference("2-api"))
        #expect(actions.log == ["login 2-api"])
        #expect(rig.m.login.window == nil)
    }
}
