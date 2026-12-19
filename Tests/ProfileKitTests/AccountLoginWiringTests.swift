import AppKit
import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// A count and a list of notes that closures on the main thread can change.
@MainActor final class WiringCount {
    var n = 0
    var notes: [String] = []
}

/// Actions that keep what they were asked for, and can be told to fail after noting it.
@MainActor final class CountingActions: SystemActions {
    private(set) var log: [String] = []
    private(set) var checked: [CheckedLogin] = []
    private(set) var plain: [Identity] = []
    private(set) var terminals: [String] = []
    var fails: String?

    func open(_ i: Identity, folder: URL?, env: PDEnvironment, terminal: String) throws { log.append("open \(i.slug)") }
    func logIn(_ i: Identity, env: PDEnvironment, terminal: String) throws {
        plain.append(i)
        terminals.append(terminal)
        log.append("login \(i.slug)")
        if let fails { throw PDError.precondition(fails) }
    }
    func logIn(_ checked: CheckedLogin, env: PDEnvironment, terminal: String) throws {
        self.checked.append(checked)
        terminals.append(terminal)
        log.append("login \(checked.ref.slug)")
        if let fails { throw PDError.precondition(fails) }
    }
    func reveal(_ url: URL) { log.append("reveal") }
    func chooseFolder(prompt: String) -> URL? { nil }
    func openSettings() { log.append("settings") }
}

/// A model on demo data in a temporary folder, loaded once, with the stand-in login parts attached unless asked
/// otherwise. Nothing in it can reach a tool, a browser, the Keychain or the app's real data folder.
@MainActor struct WiringRig {
    let m: AppModel
    let standIn = LoginStandIn()
    let root: URL

    init(_ scenario: DemoScenario = .realClone, actions: SystemActions? = nil, attach: Bool = true,
         host: AccountLoginWindowHost? = nil, prepare: (LoginStandIn) -> Void = { _ in }) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-wiring-" + UUID().uuidString)
        m = AppModel(deps: try Deps.demo(scenario, root: root), actions: actions ?? RecordedActions(chosenFolder: nil))
        m.loadNow()
        prepare(standIn)
        guard attach else { return }
        // A press is only ever made after the stand-in parts are known to be the ones in place.
        try #require(m.attachLogin(.standIn, standIn: standIn, host: host) == .standIn)
        try #require(m.loginWiring.parts == .standIn)
        try #require(m.loginWiring.standIn === standIn)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
    func reference(_ slug: String) throws -> AccountRef { try #require(m.loginReference(slug)) }
    func name(_ slug: String) -> String { m.input?.name(slug) ?? slug }
    var log: [String] { m.actions.log }
}

/// The same reference, pointing at another folder: what a control drawn earlier holds once the slug names a new folder.
func staleCopy(_ r: AccountRef) -> AccountRef {
    AccountRef(slug: r.slug, tool: r.tool, isDefault: r.isDefault, recordedPath: r.recordedPath, realPath: r.realPath,
               folder: DirIdentity(device: r.folder.device, inode: r.folder.inode &+ 1))
}

/// Puts a copy of the account's folder in its place, so the same slug now names another folder. The old folder
/// is deleted for good inside the temporary folder; nothing is moved anywhere else.
@MainActor func replaceFolder(_ m: AppModel, _ slug: String) throws {
    let dir = try #require(m.identity(slug)).dir
    try #require(dir.standardizedFileURL.path.hasPrefix(m.env.home.standardizedFileURL.path + "/"))
    let aside = dir.deletingLastPathComponent().appendingPathComponent(".aside-" + UUID().uuidString)
    try FileManager.default.copyItem(at: dir, to: aside)
    try FileManager.default.removeItem(at: dir)
    try FileManager.default.moveItem(at: aside, to: dir)
}

/// Adds an Antigravity account to what the model has loaded, with a reference of its own. No demo data has one.
@MainActor func addAntigravity(_ m: AppModel) throws -> AccountRef {
    let dir = m.env.home.appendingPathComponent(".agy-test")
    try #require(m.input != nil)
    m.input?.scan.identities.append(Identity(slug: "agy", dir: dir, isDefault: false, displayName: "Agy", tool: .antigravity))
    let reference = AccountRef(slug: "agy", tool: .antigravity, isDefault: false, recordedPath: dir.path, realPath: dir.path,
                               folder: DirIdentity(device: 7, inode: 7))
    var table = m.loginReferences
    table["agy"] = reference
    m.storeLoginReferences(table)
    return reference
}

/// Lets anything that was queued, on the main thread or elsewhere, run.
@MainActor func breathe() async {
    for _ in 0..<5 { await Task.yield() }
    try? await Task.sleep(for: .milliseconds(30))
    for _ in 0..<5 { await Task.yield() }
}

/// A window host whose windows are made but never put on screen. Its windows start out restorable, so a host
/// that forgets to switch that off is seen.
@MainActor func offScreenLoginHost(_ placed: WiringCount? = nil) -> AccountLoginWindowHost {
    AccountLoginWindowHost(
        makeWindow: {
            let made = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200), styleMask: [.titled, .closable],
                                backing: .buffered, defer: true)
            made.isRestorable = true
            return made
        },
        place: { _ in placed?.n += 1 })
}

/// Every item of a menu, with the items of its submenus.
@MainActor func allMenuItems(_ items: [NSMenuItem]) -> [NSMenuItem] {
    items.flatMap { [$0] + allMenuItems($0.submenu?.items ?? []) }
}

/// Does what a click on the item does, without a menu on screen.
@MainActor func fireMenuItem(_ item: NSMenuItem) throws {
    let action = try #require(item.action)
    let target = try #require(item.target as? NSObject)
    _ = target.perform(action)
}

/// How the model, its controls and its menus reach the login coordinator: which parts a model gets, that every
/// Log In press carries the account's reference as it was when the control was drawn, and that a Terminal login
/// ends in the model's actions exactly once.
@Suite @MainActor struct AccountLoginWiringTests {
    typealias Failure = AccountLoginFailure

    static func text(_ failure: Failure, _ account: String, _ tool: Identity.Tool = .claude) -> String {
        AccountLoginText.failure(failure, tool: tool, account: account)
    }

    // MARK: Which parts a model gets

    @Test func thePartsFollowTheDataAndTheBuild() {
        let table: [(String?, LoginPartsRule.Parts)] = [(nil, .refusing), ("1", .live), ("0", .refusing), ("", .refusing), ("true", .refusing)]
        for (value, debugAnswer) in table {
            let environment = value.map { ["PD_LIVE": $0] } ?? [:]
            #expect(LoginPartsRule.parts(isDemo: true, debugBuild: true, environment: environment) == .standIn)
            #expect(LoginPartsRule.parts(isDemo: true, debugBuild: false, environment: environment) == .standIn)
            #expect(LoginPartsRule.parts(isDemo: false, debugBuild: false, environment: environment) == .live)
            #expect(LoginPartsRule.parts(isDemo: false, debugBuild: true, environment: environment) == debugAnswer)
        }
        #expect(LoginPartsRule.parts(isDemo: false, debugBuild: true, environment: ["PD_DEMO": "1", "PD_LIVE_X": "1"]) == .refusing)
        #expect(LoginPartsRule.Parts.allCases == [.standIn, .refusing, .live])
    }

    @Test func aModelWithoutPartsRefusesAPressAndStartsNothing() async throws {
        let rig = try WiringRig(attach: false)
        defer { rig.cleanUp() }
        let slug = "2-api"
        #expect(rig.m.loginWiring.parts == nil)
        rig.m.logIn(slug, reference: try rig.reference(slug))
        await waitUntil("the refusal") { rig.m.alert != nil }
        await breathe()
        #expect(rig.m.alert == Self.text(.notSafe, rig.name(slug)))
        #expect(rig.log.isEmpty)
        #expect(rig.m.login.state == .idle)
        #expect(rig.m.login.window == nil)
        #expect(rig.m.login.sheet == nil)
    }

    @Test func refusingPartsRefuseEveryPress() async throws {
        // Live parts asked for on demo data are narrowed to refusing parts.
        for asked in [LoginPartsRule.Parts.refusing, .live] {
            let rig = try WiringRig(attach: false)
            defer { rig.cleanUp() }
            try #require(rig.m.attachLogin(asked) == .refusing)
            try #require(rig.m.loginWiring.parts == .refusing)
            #expect(rig.m.loginWiring.host == nil)
            #expect(rig.m.loginWiring.standIn == nil)
            let slug = "personal-home"
            rig.m.logIn(slug, reference: try rig.reference(slug))
            await waitUntil("the refusal") { rig.m.alert != nil }
            await breathe()
            #expect(rig.m.alert == Self.text(.notSafe, rig.name(slug)))
            #expect(rig.log.isEmpty)
            #expect(rig.m.login.state == .idle)
            #expect(rig.m.login.window == nil)
            #expect(rig.m.login.sheet == nil)
        }
    }

    @Test func standInPartsAreOnlyForDemoData() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-wiring-" + UUID().uuidString)
        var deps = try Deps.demo(.realClone, root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        deps.isDemo = false
        let m = AppModel(deps: deps, actions: RecordedActions(chosenFolder: nil))
        m.loadNow()
        try #require(m.attachLogin(.standIn) == .refusing)
        #expect(m.loginWiring.standIn == nil)
        m.logIn("2-api", reference: m.loginReference("2-api"))
        await waitUntil("the refusal") { m.alert != nil }
        await breathe()
        #expect(m.alert == Self.text(.notSafe, m.input?.name("2-api") ?? ""))
        #expect(m.actions.log.isEmpty)
    }

    @Test func livePartsComeWithAWindowHostOfTheirOwn() throws {
        // Only what was attached is looked at. Nothing is pressed here, because live parts ask the machine.
        // Live parts on data that is not demo data are safe in this test for two reasons: every folder the model
        // knows lies under a temporary folder that is deleted at the end, and the part that looks for a stored
        // login in the Keychain is only asked by a press, and no press is made.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-wiring-" + UUID().uuidString)
        var deps = try Deps.demo(.realClone, root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        deps.isDemo = false
        let m = AppModel(deps: deps, actions: RecordedActions(chosenFolder: nil))
        let before = m.login
        #expect(m.attachLogin(.live) == .live)
        #expect(m.loginWiring.parts == .live)
        #expect(m.loginWiring.host != nil)
        #expect(m.loginWiring.host?.content != nil)
        #expect(m.loginWiring.host?.window == nil)
        #expect(m.loginWiring.standIn == nil)
        #expect(m.login !== before)
        let given = offScreenLoginHost()
        #expect(m.attachLogin(.live, host: given) == .live)
        #expect(m.loginWiring.host === given)
        #expect(given.content != nil)
    }

    @Test func partsAreAttachedOnlyBeforeAPress() throws {
        let rig = try WiringRig()
        defer { rig.cleanUp() }
        let first = rig.m.login
        #expect(rig.m.attachLogin(.standIn, standIn: rig.standIn) == .standIn)
        let second = rig.m.login
        #expect(second !== first)
        rig.m.logIn("2-api", reference: try rig.reference("2-api"))
        #expect(rig.m.loginWiring.pressed)
        #expect(rig.m.attachLogin(.standIn) == nil)
        #expect(rig.m.attachLogin(.refusing) == nil)
        #expect(rig.m.attachLogin(.live) == nil)
        #expect(rig.m.login === second)
        #expect(rig.m.loginWiring.parts == .standIn)
        #expect(rig.m.loginWiring.standIn === rig.standIn)
    }

    @Test func partsAreNotAttachedWhileALoginShowsOrRuns() throws {
        // A warning that was raised without the model's own press function.
        let sheet = try WiringRig(.allSame)
        defer { sheet.cleanUp() }
        let held = sheet.m.login
        held.press(.logIn, reference: try sheet.reference("work"), name: "Work")
        #expect(held.sheet != nil)
        #expect(!sheet.m.loginWiring.pressed)
        #expect(sheet.m.attachLogin(.standIn) == nil)
        #expect(sheet.m.login === held)

        for stage in ["deciding", "window", "stopping", "end", "quitting"] {
            let rig = try WiringRig(.allSame, attach: false)
            defer { rig.cleanUp() }
            let r = CoordRig()
            rig.m.login = r.c
            switch stage {
            case "deciding": r.press()
            case "window": r.toBrowser()
            case "stopping": r.toBrowser(); r.c.cancel()
            case "end": r.toBrowser(); r.c.cancel(); r.toolEnds(); r.parts.settle()
            default: r.quit()
            }
            #expect(rig.m.attachLogin(.standIn) == nil, "\(stage)")
            #expect(rig.m.attachLogin(.refusing) == nil, "\(stage)")
            #expect(rig.m.login === r.c, "\(stage)")
            #expect(rig.m.loginWiring.parts == nil, "\(stage)")
        }
    }

    // MARK: A press with the stand-in parts

    @Test func aPressForAnAccountWithoutALoginOpensTerminalOnce() throws {
        for slug in ["2-api", "personal-home"] {
            let actions = CountingActions()
            let rig = try WiringRig(actions: actions)
            defer { rig.cleanUp() }
            #expect(rig.m.accounts.first { $0.id == slug }?.primary == .logIn)
            rig.m.input?.settings.terminalApp = "Shell"
            let reference = try rig.reference(slug)
            rig.m.logIn(slug, reference: reference)
            // The stand-in runs its steps in place, so everything has happened when the press returns.
            #expect(actions.log == ["login \(slug)"])
            #expect(actions.checked == [CheckedLogin(ref: reference, name: rig.name(slug), cli: LoginStandIn.tool, agreed: .noLogin)])
            #expect(actions.plain.isEmpty)
            #expect(actions.terminals == ["Shell"])
            #expect(rig.m.alert == nil)
            #expect(rig.m.login.sheet == nil)
            #expect(rig.m.login.window == nil)
            #expect(rig.m.login.state == .idle)
            #expect(!rig.m.login.isBusy)
        }
    }

    @Test func theDemoRecordsOneLoginForThePress() async throws {
        let rig = try WiringRig()
        defer { rig.cleanUp() }
        rig.m.logIn("2-api", reference: try rig.reference("2-api"))
        #expect(rig.log == ["login 2-api"])
        await breathe()
        #expect(rig.log == ["login 2-api"])
        #expect(rig.m.alert == nil)
    }

    @Test func anAccountWithALoginGetsTheWarningAndNothingStarts() throws {
        let cases: [(DemoScenario, String, Identity.Tool, AccountLoginWarning)] = [
            (.allSame, "work", .claude, .claudeHasLogin), (.codex, "codex", .codex, .codexHasLogin), (.realClone, "default", .claude, .claudeHasLogin),
        ]
        for (scenario, slug, tool, warning) in cases {
            let rig = try WiringRig(scenario)
            defer { rig.cleanUp() }
            #expect(rig.m.accounts.first { $0.id == slug }?.primary == .open)
            let reference = try rig.reference(slug)
            #expect(reference.tool == tool)
            rig.m.logIn(slug, reference: reference)
            let sheet = try #require(rig.m.login.sheet)
            #expect(sheet.warning == warning)
            #expect(sheet.reference == reference)
            #expect(sheet.name == rig.name(slug))
            #expect(sheet.text == AccountLoginText.warning(warning))
            #expect(rig.log.isEmpty)
            #expect(rig.m.alert == nil)
            #expect(rig.m.login.window == nil)
            rig.m.login.cancelSheet()
            #expect(rig.m.login.sheet == nil)
            #expect(rig.log.isEmpty)
        }
    }

    @Test func openTerminalOnTheWarningOpensTerminalOnce() throws {
        let actions = CountingActions()
        let rig = try WiringRig(.allSame, actions: actions)
        defer { rig.cleanUp() }
        let reference = try rig.reference("work")
        rig.m.logIn("work", reference: reference)
        let sheet = try #require(rig.m.login.sheet)
        #expect(actions.log.isEmpty)
        rig.m.logIn("work", reference: sheet.reference, press: .sheetTerminal)
        #expect(actions.log == ["login work"])
        #expect(actions.checked == [CheckedLogin(ref: reference, name: rig.name("work"), cli: LoginStandIn.tool, agreed: .hasLogin)])
        #expect(rig.m.login.sheet == nil)
        #expect(rig.m.alert == nil)
    }

    @Test func aReferenceToAnotherFolderIsRefused() throws {
        let rig = try WiringRig()
        defer { rig.cleanUp() }
        let slug = "2-api"
        rig.m.logIn(slug, reference: staleCopy(try rig.reference(slug)))
        #expect(rig.m.alert == Self.text(.accountChanged, rig.name(slug)))
        #expect(rig.log.isEmpty)
        #expect(rig.m.login.sheet == nil)
        #expect(rig.m.login.window == nil)
        #expect(rig.m.login.state == .idle)
    }

    @Test func aPressWithoutAReferenceIsRefused() throws {
        let rig = try WiringRig()
        defer { rig.cleanUp() }
        let slug = "2-api"
        rig.m.logIn(slug, reference: nil)
        #expect(rig.m.alert == Self.text(.folderUnknown, rig.name(slug)))
        #expect(rig.log.isEmpty)
        // Another account's reference counts as none.
        rig.m.alert = nil
        rig.m.logIn(slug, reference: try rig.reference("personal-home"))
        #expect(rig.m.alert == Self.text(.folderUnknown, rig.name(slug)))
        #expect(rig.log.isEmpty)
        // An account nobody knows is named by what was asked for.
        rig.m.alert = nil
        rig.m.logIn("nobody", reference: nil)
        #expect(rig.m.alert == Self.text(.folderUnknown, "nobody"))
        #expect(rig.log.isEmpty)
        #expect(rig.m.login.state == .idle)
    }

    @Test func theStandInsLockAnswerDecidesThePress() throws {
        let slug = "2-api"
        let answers: [(AccountLoginTake, Failure)] = [
            (.anotherCopy, .anotherRunning), (.leftoverProcess, .stopUnconfirmed), (.damagedRecord, .damagedRecord),
            (.failed, .notSafe), (.heldHere(.decision), .notSafe), (.heldHere(.attempt), .finishFirst),
        ]
        for (answer, failure) in answers {
            let rig = try WiringRig()
            defer { rig.cleanUp() }
            rig.standIn.set { $0.lock = answer }
            rig.m.logIn(slug, reference: try rig.reference(slug))
            #expect(rig.m.alert == Self.text(failure, rig.name(slug)), "\(failure)")
            #expect(rig.log.isEmpty)
            #expect(rig.m.login.state == .idle)
        }
    }

    @Test func theStandInsOtherAnswersDecideThePress() throws {
        let slug = "2-api"
        let changed = try WiringRig()
        defer { changed.cleanUp() }
        changed.standIn.set { $0.target = .changed }
        changed.m.logIn(slug, reference: try changed.reference(slug))
        #expect(changed.m.alert == Self.text(.accountChanged, changed.name(slug)))
        #expect(changed.log.isEmpty)

        let missing = try WiringRig()
        defer { missing.cleanUp() }
        missing.standIn.set { $0.cli = nil }
        missing.m.logIn(slug, reference: try missing.reference(slug))
        #expect(missing.m.alert == Self.text(.cliMissing, missing.name(slug)))
        #expect(missing.log.isEmpty)

        let evidence: [(AccountLoginProbe.Evidence, AccountLoginWarning)] = [
            (AccountLoginProbe.Evidence(keychain: .notThere, file: .notThere, settings: .special), .specialSettings),
            (.unknown, .cantTell),
            (AccountLoginProbe.Evidence(keychain: .there, file: .notThere, settings: .plain), .claudeHasLogin),
        ]
        for (given, warning) in evidence {
            let rig = try WiringRig()
            defer { rig.cleanUp() }
            rig.standIn.set { $0.evidence[slug] = given }
            rig.m.logIn(slug, reference: try rig.reference(slug))
            #expect(rig.m.login.sheet?.warning == warning)
            #expect(rig.log.isEmpty)
            #expect(rig.m.alert == nil)
        }

        // An account that the demo shows with a login can be told to have none.
        let none = try WiringRig(.allSame)
        defer { none.cleanUp() }
        none.standIn.set { $0.evidence["work"] = AccountLoginProbe.Evidence(keychain: .notThere, file: .notThere, settings: .plain) }
        none.m.logIn("work", reference: try none.reference("work"))
        #expect(none.log == ["login work"])
        #expect(none.m.login.sheet == nil)
    }

    @Test func theStandInsSwitchIsOffUntilToldOtherwise() throws {
        // Everything an in-app login needs is there and the saved setting is on, and the stand-in was told its
        // switch is off: Terminal opens.
        let host = offScreenLoginHost()
        let rig = try WiringRig(host: host) { standIn in
            standIn.set {
                $0.switchOn = false
                $0.capabilities = .builtIn
                $0.machine = CoordParts.machine
                $0.cli = CoordParts().cliNow(.claude)
            }
        }
        defer { rig.cleanUp() }
        #expect(rig.standIn.answers.switchOn == false)
        let slug = "2-api"
        rig.m.logIn(slug, reference: try rig.reference(slug))
        #expect(rig.log == ["login \(slug)"])
        #expect(host.window == nil)
        #expect(rig.m.login.window == nil)
        #expect(rig.m.login.state == .idle)
        #expect(rig.m.alert == nil)
    }

    @Test func anAccountThatChangedComesBeforeAMissingTool() throws {
        let slug = "2-api"
        // The reference is an old one and the tool is missing: the press is refused for the account.
        let stale = try WiringRig()
        defer { stale.cleanUp() }
        stale.standIn.set { $0.cli = nil }
        stale.m.logIn(slug, reference: staleCopy(try stale.reference(slug)))
        #expect(stale.m.alert == Self.text(.accountChanged, stale.name(slug)))
        #expect(stale.log.isEmpty)

        // The same when the stand-in is told that the account changed.
        let told = try WiringRig()
        defer { told.cleanUp() }
        told.standIn.set {
            $0.cli = nil
            $0.target = .changed
        }
        told.m.logIn(slug, reference: try told.reference(slug))
        #expect(told.m.alert == Self.text(.accountChanged, told.name(slug)))
        #expect(told.log.isEmpty)
    }

    // MARK: The table of references

    @Test func loadingGivesEveryAccountAReference() throws {
        for scenario in DemoScenario.allCases {
            let rig = try WiringRig(scenario, attach: false)
            defer { rig.cleanUp() }
            let input = try #require(rig.m.input)
            #expect(!input.scan.identities.isEmpty)
            for i in input.scan.identities {
                let reference = try #require(rig.m.loginReference(i.slug), "\(scenario) \(i.slug)")
                #expect(reference.slug == i.slug)
                #expect(reference.tool == i.tool)
                #expect(reference.isDefault == i.isDefault)
                #expect(rig.m.loginReference(for: .logIn(slug: i.slug)) == reference)
            }
            #expect(Set(rig.m.loginReferences.keys) == Set(input.scan.identities.map(\.slug)))
            #expect(rig.m.loginReference("no-such-account") == nil)
        }
    }

    @Test func aModelThatHasNotLoadedHasNoReferences() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-wiring-" + UUID().uuidString)
        let m = AppModel(deps: try Deps.demo(.realClone, root: root), actions: RecordedActions(chosenFolder: nil))
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(m.loginReferences.isEmpty)
        #expect(m.loginReference("2-api") == nil)
        m.loadNow()
        #expect(m.loginReference("2-api") != nil)
    }

    @Test func aReloadRefreshesTheTable() async throws {
        let rig = try WiringRig()
        defer { rig.cleanUp() }
        let slug = "2-api"
        let old = try rig.reference(slug)
        try replaceFolder(rig.m, slug)
        #expect(rig.m.loginReference(slug) == old)
        rig.m.loadNow()
        let fresh = try rig.reference(slug)
        try #require(fresh != old)
        #expect(fresh.folder != old.folder)
        #expect(fresh.slug == old.slug)

        // What was drawn before the reload is refused; what is drawn after it is accepted.
        rig.m.logIn(slug, reference: old)
        #expect(rig.m.alert == Self.text(.accountChanged, rig.name(slug)))
        #expect(rig.log.isEmpty)
        rig.m.alert = nil
        rig.m.logIn(slug, reference: fresh)
        #expect(rig.log == ["login \(slug)"])
        #expect(rig.m.alert == nil)

        // The load that runs off the main thread makes the references too.
        try replaceFolder(rig.m, slug)
        await rig.m.refresh()
        let third = try rig.reference(slug)
        #expect(third != fresh)
        #expect(third != old)
        try replaceFolder(rig.m, slug)
        await rig.m.reload()
        #expect(try rig.reference(slug) != third)
    }

    @Test func anAccountTheRecordsDescribeDifferentlyGetsNoReference() throws {
        let rig = try WiringRig()
        defer { rig.cleanUp() }
        let input = try #require(rig.m.input)
        let slug = "2-api"
        let whole = AppModel.captureLoginReferences(input, rig.m.env)
        #expect(whole[slug] != nil)
        #expect(whole[slug] == rig.m.loginReference(slug))

        // The list names another tool than the records do: that account gets no reference.
        let at = try #require(input.scan.identities.firstIndex { $0.slug == slug })
        var otherTool = input
        otherTool.scan.identities[at].tool = input.scan.identities[at].tool == .codex ? .claude : .codex
        let first = AppModel.captureLoginReferences(otherTool, rig.m.env)
        #expect(first[slug] == nil)
        #expect(first.count == whole.count - 1)

        // The list and the records disagree about whether it is the default account: no reference either.
        var otherKind = input
        otherKind.scan.identities[at].isDefault.toggle()
        let second = AppModel.captureLoginReferences(otherKind, rig.m.env)
        #expect(second[slug] == nil)
        #expect(second.count == whole.count - 1)
    }

    // MARK: Presses that come without a drawn control, and presses that carry a reference

    @Test func aLogInIntentWithoutAReferenceIsRefused() throws {
        let rig = try WiringRig(attach: false)
        defer { rig.cleanUp() }
        let parts = CoordParts()
        parts[\.switchOn] = false
        rig.m.login = AccountLoginCoordinator(parts.deps)
        let slug = "2-api"
        // The last load made a reference for this account, so only looking it up now could let the press through.
        #expect(rig.m.loginReference(slug) != nil)
        rig.m.perform(.logIn(slug: slug))
        // The coordinator has answered by now: a refusal is said during the press itself.
        #expect(parts[\.refusals] == [Self.text(.folderUnknown, rig.name(slug))])
        #expect(rig.m.loginWiring.pressed)
        #expect(rig.m.login.state == .idle)
        parts.settle()
        // The refusal is all the parts were asked for: no lock, no look at the account, no tool.
        #expect(parts[\.trace] == ["refusal"])
        #expect(parts[\.terminals].isEmpty)
        #expect(parts[\.refusals].count == 1)
        #expect(rig.m.login.window == nil)
        #expect(rig.m.login.sheet == nil)
        #expect(rig.log.isEmpty)

        // An account nobody knows is handed over the same way, and the coordinator refuses it.
        rig.m.perform(.logIn(slug: "nobody"))
        parts.settle()
        #expect(parts[\.refusals] == [Self.text(.folderUnknown, rig.name(slug)), Self.text(.folderUnknown, "nobody")])
        #expect(parts[\.trace] == ["refusal", "refusal"])
        #expect(parts[\.terminals].isEmpty)
        #expect(rig.log.isEmpty)
    }

    @Test func aLogInIntentWithItsReferenceGoesThroughTheCoordinator() throws {
        let rig = try WiringRig(attach: false)
        defer { rig.cleanUp() }
        let parts = CoordParts()
        parts[\.switchOn] = false
        rig.m.login = AccountLoginCoordinator(parts.deps)
        let slug = "2-api"
        let reference = try rig.reference(slug)
        rig.m.perform(.logIn(slug: slug), carrying: reference)
        #expect(rig.m.login.state == .deciding)
        parts.settle()
        #expect(parts[\.trace].filter { $0 == "lock.take" }.count == 1)
        #expect(parts[\.terminals] == [.login(ref: reference, name: rig.name(slug), cli: parts.cliNow(.claude), agreed: .noLogin)])
        #expect(parts[\.refusals].isEmpty)
        #expect(rig.log.isEmpty)

        // A reference made for another account counts as none.
        rig.m.perform(.logIn(slug: "personal-home"), carrying: reference)
        parts.settle()
        #expect(parts[\.refusals] == [Self.text(.folderUnknown, rig.name("personal-home"))])
        #expect(parts[\.trace].filter { $0 == "lock.take" }.count == 1)
        #expect(parts[\.terminals].count == 1)
        #expect(rig.log.isEmpty)
    }

    @Test func aCarriedReferenceIsTheOneThatCounts() throws {
        let rig = try WiringRig()
        defer { rig.cleanUp() }
        let slug = "2-api"
        rig.m.perform(.logIn(slug: slug), carrying: staleCopy(try rig.reference(slug)))
        #expect(rig.m.alert == Self.text(.accountChanged, rig.name(slug)))
        #expect(rig.log.isEmpty)
        rig.m.alert = nil
        rig.m.perform(.logIn(slug: slug), carrying: nil)
        #expect(rig.m.alert == Self.text(.folderUnknown, rig.name(slug)))
        #expect(rig.log.isEmpty)
        rig.m.alert = nil
        rig.m.perform(.logIn(slug: slug), carrying: try rig.reference(slug))
        #expect(rig.log == ["login \(slug)"])
        #expect(rig.m.alert == nil)
    }

    @Test func otherIntentsAreNotALoginPress() throws {
        let actions = CountingActions()
        let rig = try WiringRig(.allSame, actions: actions)
        defer { rig.cleanUp() }
        rig.m.perform(.openAccount(slug: "work"), carrying: try rig.reference("work"))
        #expect(actions.log == ["open work"])
        #expect(!rig.m.loginWiring.pressed)
        #expect(rig.m.login.sheet == nil)
        #expect(rig.m.alert == nil)
        #expect(rig.m.loginReference(for: .openAccount(slug: "work")) == nil)
        #expect(rig.m.loginReference(for: .accountDetails(slug: "work")) == nil)
        #expect(rig.m.loginReference(for: .logIn(slug: "work")) == rig.m.loginReference("work"))
        #expect(rig.m.loginReference(for: .logIn(slug: "nobody")) == nil)
    }

    // MARK: Terminal

    @Test func bothTerminalRequestsReachTheActionsOnce() throws {
        let actions = CountingActions()
        let rig = try WiringRig(actions: actions)
        defer { rig.cleanUp() }
        let reference = try rig.reference("2-api")
        rig.m.openLoginTerminal(.login(ref: reference, name: "Shown", cli: LoginStandIn.tool, agreed: .cantTell))
        #expect(actions.checked == [CheckedLogin(ref: reference, name: "Shown", cli: LoginStandIn.tool, agreed: .cantTell)])
        #expect(actions.plain.isEmpty)
        #expect(actions.log == ["login 2-api"])
        #expect(actions.terminals == ["Terminal"])

        let agy = try addAntigravity(rig.m)
        rig.m.input?.settings.terminalApp = "Shell"
        rig.m.openLoginTerminal(.plain(ref: agy, name: "Agy"))
        #expect(actions.plain.map(\.slug) == ["agy"])
        #expect(actions.plain.first?.tool == .antigravity)
        #expect(actions.checked.count == 1)
        #expect(actions.log == ["login 2-api", "login agy"])
        #expect(actions.terminals == ["Terminal", "Shell"])
        #expect(rig.m.alert == nil)
    }

    @Test func anAntigravityPressOpensTerminalThePlainWay() throws {
        let actions = CountingActions()
        let rig = try WiringRig(actions: actions)
        defer { rig.cleanUp() }
        let agy = try addAntigravity(rig.m)
        #expect(rig.m.loginReference("agy") == agy)
        rig.m.logIn("agy", reference: agy)
        #expect(actions.log == ["login agy"])
        #expect(actions.plain.map(\.slug) == ["agy"])
        #expect(actions.checked.isEmpty)
        #expect(rig.m.alert == nil)
        #expect(rig.m.login.sheet == nil)

        let recorded = try WiringRig()
        defer { recorded.cleanUp() }
        let other = try addAntigravity(recorded.m)
        recorded.m.logIn("agy", reference: other)
        #expect(recorded.log == ["login agy"])
    }

    @Test func aPlainRequestNeedsTheAccountAsItWasLoaded() throws {
        let actions = CountingActions()
        let rig = try WiringRig(actions: actions)
        defer { rig.cleanUp() }
        let agy = try addAntigravity(rig.m)

        rig.m.openLoginTerminal(.plain(ref: staleCopy(agy), name: "Agy"))
        #expect(rig.m.alert == Self.text(.accountChanged, "Agy", .antigravity))
        #expect(actions.log.isEmpty)

        // An account of another tool never goes the unchecked way.
        rig.m.alert = nil
        rig.m.openLoginTerminal(.plain(ref: try rig.reference("2-api"), name: "Other"))
        #expect(rig.m.alert == Self.text(.accountChanged, "Other", .claude))
        #expect(actions.log.isEmpty)

        rig.m.alert = nil
        let ghost = AccountRef(slug: "ghost", tool: .antigravity, isDefault: false, recordedPath: "/nowhere", realPath: "/nowhere",
                               folder: DirIdentity(device: 1, inode: 1))
        rig.m.openLoginTerminal(.plain(ref: ghost, name: "Ghost"))
        #expect(rig.m.alert == Self.text(.accountChanged, "Ghost", .antigravity))
        #expect(actions.log.isEmpty)

        // A reference that says another tool than the loaded account has.
        rig.m.alert = nil
        let mixed = AccountRef(slug: agy.slug, tool: .codex, isDefault: agy.isDefault, recordedPath: agy.recordedPath,
                               realPath: agy.realPath, folder: agy.folder)
        rig.m.openLoginTerminal(.plain(ref: mixed, name: "Agy"))
        #expect(rig.m.alert == Self.text(.accountChanged, "Agy", .codex))
        #expect(actions.log.isEmpty)
        #expect(actions.plain.isEmpty)
        #expect(actions.checked.isEmpty)
    }

    @Test func aLaunchThatFailsIsShownAndNotRepeated() async throws {
        let said = "Terminal did not answer."
        let shown = Copy.scrub(PDError.precondition(said).localizedDescription)
        let actions = CountingActions()
        actions.fails = said
        let rig = try WiringRig(actions: actions)
        defer { rig.cleanUp() }
        rig.m.logIn("2-api", reference: try rig.reference("2-api"))
        #expect(actions.log == ["login 2-api"])
        #expect(rig.m.alert == shown)
        #expect(rig.m.lastError == shown)
        #expect(rig.m.login.state == .idle)
        await breathe()
        #expect(actions.log == ["login 2-api"])

        rig.m.alert = nil
        let agy = try addAntigravity(rig.m)
        rig.m.openLoginTerminal(.plain(ref: agy, name: "Agy"))
        #expect(actions.log == ["login 2-api", "login agy"])
        #expect(rig.m.alert == shown)
        await breathe()
        #expect(actions.log == ["login 2-api", "login agy"])
    }

    @Test func aCheckedLoginNamesTheWordOfItsTool() {
        let cli = LoginStandIn.tool
        let words: [(Identity.Tool, String)] = [(.claude, "/login"), (.codex, "login")]
        for (tool, word) in words {
            let ref = CoordParts.ref(tool)
            let checked = CheckedLogin(ref: ref, name: "Work", cli: cli, agreed: .cantTell)
            #expect(checked.launch == Launcher.LoginLaunch(ref: ref, name: "Work", cli: cli, agreed: .cantTell, argument: word))
        }
        #expect(CheckedLogin(ref: CoordParts.ref(.antigravity), name: "Agy", cli: cli, agreed: .noLogin).launch == nil)
    }

    @Test func recordedActionsNoteBothKindsOfLogin() throws {
        let rig = try WiringRig(attach: false)
        defer { rig.cleanUp() }
        let recorded = RecordedActions(chosenFolder: nil)
        try recorded.logIn(CheckedLogin(ref: CoordParts.ref(.codex), name: "Work", cli: LoginStandIn.tool, agreed: .noLogin),
                           env: rig.m.env, terminal: "Terminal")
        try recorded.logIn(Identity(slug: "agy", dir: rig.root, isDefault: false, displayName: "Agy", tool: .antigravity),
                           env: rig.m.env, terminal: "Terminal")
        #expect(recorded.log == ["login work", "login agy"])
    }

    // MARK: A new account

    @Test func aNewAccountComesWithItsReference() async throws {
        let rig = try WiringRig(.allSame)
        defer { rig.cleanUp() }
        let made = try await rig.m.createAccount(name: "Client")
        #expect(made.applied)
        let slug = try #require(rig.m.input?.visible.first { $0.displayName == "Client" }).slug
        let reference = try #require(made.reference)
        #expect(reference == rig.m.loginReference(slug))
        #expect(reference.slug == slug)
        #expect(reference.tool == .claude)
        #expect(!reference.isDefault)
    }

    @Test func anAccountWhoseChangeWasNotAppliedHasNoReference() async throws {
        let rig = try WiringRig(.allSame)
        defer { rig.cleanUp() }
        // The table already knows the slug the new account will get, so only the answer can say there is none.
        var table = rig.m.loginReferences
        table["client"] = AccountRef(slug: "client", tool: .claude, isDefault: false, recordedPath: "/nowhere", realPath: "/nowhere",
                                     folder: DirIdentity(device: 1, inode: 1))
        rig.m.storeLoginReferences(table)
        // Another change is still running, so this one is turned away.
        rig.m.busy = true
        let made = try await rig.m.createAccount(name: "Client")
        rig.m.busy = false
        #expect(!made.applied)
        #expect(made.reference == nil)
        #expect(rig.m.loginReference("client") != nil)
        #expect(rig.m.alert == "Another change is still running.")
    }

    // MARK: The plugin notice and the Mac waking

    @Test func thePluginNoticeWaitsWhileTheLoginWindowIsUp() throws {
        let rig = try WiringRig(.allSame, attach: false)
        defer { rig.cleanUp() }
        rig.m.pluginNoticeSlug = "work"
        #expect(rig.m.shownPluginNoticeSlug == "work")
        let r = CoordRig()
        rig.m.login = r.c
        #expect(rig.m.shownPluginNoticeSlug == "work")
        r.toBrowser()
        #expect(r.c.windowIsUp)
        #expect(rig.m.shownPluginNoticeSlug == nil)
        r.c.cancel()
        r.toolEnds()
        r.parts.settle()
        #expect(r.c.state == .ended)
        #expect(rig.m.shownPluginNoticeSlug == nil)
        r.c.close()
        #expect(!r.c.windowIsUp)
        #expect(rig.m.shownPluginNoticeSlug == "work")
        #expect(rig.m.pluginNoticeSlug == "work")
        rig.m.pluginNoticeSlug = nil
        #expect(rig.m.shownPluginNoticeSlug == nil)
    }

    @Test func theMacWakingReachesTheLogin() throws {
        let rig = try WiringRig(.allSame, attach: false)
        defer { rig.cleanUp() }
        let r = CoordRig()
        rig.m.login = r.c
        r.to(.browserOpen)
        r.parts.sleep(700)
        #expect(r.c.state == .browserOpen)
        rig.m.macWoke()
        #expect(r.c.state == .stopping)
    }

    // MARK: The window host behind the stand-in

    @Test func anInAppLoginShowsTheHostsWindowAndEndsOnItsEndScreen() throws {
        let placed = WiringCount()
        let host = offScreenLoginHost(placed)
        let rig = try WiringRig(host: host) { standIn in
            standIn.set {
                $0.switchOn = true
                $0.capabilities = .builtIn
                $0.machine = CoordParts.machine
                $0.cli = CoordParts().cliNow(.claude)
            }
        }
        defer { rig.cleanUp() }
        #expect(rig.m.loginWiring.host === host)
        rig.m.pluginNoticeSlug = "work"
        let slug = "2-api"
        rig.m.logIn(slug, reference: try rig.reference(slug))
        // The stand-in starts no tool, so the login has already ended, with its window still up.
        let window = try #require(host.window)
        #expect(window.title == AccountLoginText.title(rig.name(slug)))
        #expect(!window.isRestorable)
        #expect(!window.isVisible)
        #expect(window.contentViewController != nil)
        #expect(placed.n == 1)
        #expect(rig.m.login.state == .ended)
        #expect(rig.m.login.window?.end?.result == Self.text(.couldNotStart, rig.name(slug)))
        #expect(rig.m.login.window?.reference == rig.m.loginReference(slug))
        #expect(rig.m.loginWiring.attemptName == rig.name(slug))
        #expect(rig.m.shownPluginNoticeSlug == nil)
        #expect(rig.log.isEmpty)
        #expect(rig.m.alert == nil)

        rig.m.login.close()
        #expect(host.window == nil)
        #expect(rig.m.login.state == .idle)
        #expect(rig.m.login.window == nil)
        #expect(rig.m.shownPluginNoticeSlug == "work")
    }

    @Test func closingTheHostsWindowEndsTheEndScreen() throws {
        let host = offScreenLoginHost()
        let rig = try WiringRig(host: host) { standIn in
            standIn.set {
                $0.switchOn = true
                $0.capabilities = .builtIn
                $0.machine = CoordParts.machine
                $0.cli = CoordParts().cliNow(.claude)
            }
        }
        defer { rig.cleanUp() }
        let slug = "personal-home"
        rig.m.logIn(slug, reference: try rig.reference(slug))
        let window = try #require(host.window)
        #expect(rig.m.login.state == .ended)
        window.close()
        #expect(host.window == nil)
        #expect(rig.m.login.window == nil)
        #expect(rig.m.login.state == .idle)

        // The end screen's Open Terminal goes through a fresh decision and ends in the actions.
        rig.m.logIn(slug, reference: try rig.reference(slug))
        let shown = try #require(rig.m.login.window)
        #expect(shown.buttons.contains(.openTerminal))
        AccountLoginWindowView.press(.openTerminal, in: shown, rig.m.login)
        #expect(rig.log == ["login \(slug)"])
        #expect(host.window == nil)
        #expect(rig.m.login.window == nil)
    }

    // MARK: Menus

    @Test func menuBarItemsCarryTheReferenceOfAnAccountThatIsNotLoggedIn() throws {
        let rig = try WiringRig()
        defer { rig.cleanUp() }
        let rows = rig.m.menuBar.claudeRows + rig.m.menuBar.codexRows
        #expect(rows.contains { $0.loggedOut })
        #expect(rows.contains { !$0.loggedOut })
        let asked = WiringCount()
        let items = MenuBuilder.items(rig.m.menuBar, target: nil, action: nil) { slug in
            asked.notes.append(slug)
            return rig.m.loginReference(slug)
        }
        let keyed = allMenuItems(items).compactMap { $0 as? KeyedMenuItem }
        for row in rows {
            let item = try #require(keyed.first { $0.key == .row(row.id) })
            #expect(item.reference == (row.loggedOut ? rig.m.loginReference(row.id) : nil), "\(row.id)")
            #expect(!row.loggedOut || item.reference != nil, "\(row.id)")
        }
        #expect(asked.notes.sorted() == rows.filter { $0.loggedOut }.map(\.id).sorted())
        #expect(keyed.filter { $0.reference != nil }.count == rows.filter { $0.loggedOut }.count)

        let bare = MenuBuilder.items(rig.m.menuBar, target: nil, action: nil)
        let carried = allMenuItems(bare).compactMap { ($0 as? KeyedMenuItem)?.reference }
        #expect(carried.isEmpty)
    }

    @Test func aMenuBarPressUsesTheReferenceOfItsItem() throws {
        let rig = try WiringRig()
        defer { rig.cleanUp() }
        let slug = "2-api"
        func item() throws -> KeyedMenuItem {
            let items = MenuBuilder.items(rig.m.menuBar, target: nil, action: nil) { rig.m.loginReference($0) }
            return try #require(allMenuItems(items).compactMap { $0 as? KeyedMenuItem }.first { $0.key == .row(slug) })
        }
        let drawn = try item()
        let action = try #require(rig.m.menuBar.action(for: .row(slug)))
        #expect(action == .perform(.logIn(slug: slug)))

        // The slug names another folder by the time the item drawn earlier is clicked.
        try replaceFolder(rig.m, slug)
        rig.m.loadNow()
        #expect(MenuBarController.logIn(action, from: drawn, model: rig.m))
        #expect(rig.m.alert == Self.text(.accountChanged, rig.name(slug)))
        #expect(rig.log.isEmpty)

        rig.m.alert = nil
        #expect(MenuBarController.logIn(action, from: try item(), model: rig.m))
        #expect(rig.log == ["login \(slug)"])
        #expect(rig.m.alert == nil)

        // An item that carries nothing is refused; the account is not looked up again for it.
        #expect(MenuBarController.logIn(action, from: NSMenuItem(title: "x", action: nil, keyEquivalent: ""), model: rig.m))
        #expect(rig.m.alert == Self.text(.folderUnknown, rig.name(slug)))
        #expect(rig.log == ["login \(slug)"])
    }

    @Test func otherMenuBarActionsAreNotALoginPress() throws {
        let rig = try WiringRig()
        defer { rig.cleanUp() }
        let item = KeyedMenuItem(title: "x", action: nil, keyEquivalent: "")
        item.reference = try rig.reference("2-api")
        let others: [MenuAction] = [.settings, .quit, .undo, .show(nil), .perform(.openAccount(slug: "2-api")), .perform(.history)]
        for action in others {
            #expect(!MenuBarController.logIn(action, from: item, model: rig.m))
        }
        #expect(!rig.m.loginWiring.pressed)
        #expect(rig.log.isEmpty)
        #expect(rig.m.alert == nil)
    }

    @Test func theDockMenuCarriesEachAccountsReference() throws {
        let rig = try WiringRig()
        defer { rig.cleanUp() }
        let menu = DeckDelegate.dockMenu(rig.m)
        #expect(menu.items.map(\.title) == rig.m.accounts.map { $0.primary == .open ? "Open \($0.name)" : "Log In to \($0.name)" })
        let slug = "2-api"
        let index = try #require(rig.m.accounts.firstIndex { $0.id == slug })
        #expect(menu.items[index].title == "Log In to \(rig.m.accounts[index].name)")

        // The slug names another folder by the time the item drawn earlier is clicked.
        try replaceFolder(rig.m, slug)
        rig.m.loadNow()
        try fireMenuItem(menu.items[index])
        #expect(rig.m.alert == Self.text(.accountChanged, rig.name(slug)))
        #expect(rig.log.isEmpty)

        rig.m.alert = nil
        let fresh = DeckDelegate.dockMenu(rig.m)
        try fireMenuItem(fresh.items[index])
        #expect(rig.log == ["login \(slug)"])
        #expect(rig.m.alert == nil)

        let open = try #require(rig.m.accounts.firstIndex { $0.primary == .open })
        try fireMenuItem(fresh.items[open])
        #expect(rig.log.count == 2)
        #expect(rig.log.last?.hasPrefix("open \(rig.m.accounts[open].id) ") == true)
    }
}
