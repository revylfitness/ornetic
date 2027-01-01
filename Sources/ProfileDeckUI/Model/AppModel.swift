import SwiftUI
import Observation
import ProfileKit
import DeckPresenter

/// What the model needs from the outside world.
public struct Deps: Sendable {
    public var env: PDEnvironment
    public var runner: ClaudeRunning
    public var store: SecretStore
    public var probes: Probes
    /// Where "Search the MCP registry" asks.
    public var registry: RegistrySearching
    public var isDemo: Bool

    public static func live() -> Deps {
        var env = PDEnvironment.live()
        let s = AppSettings.load(env)
        if let o = s.claudePathOverride, !o.isEmpty { env.claudePath = URL(fileURLWithPath: o) }
        return Deps(env: env, runner: ClaudeCLI(env: env), store: AppKeychain(), probes: .live(env), registry: LiveRegistry(), isDemo: false)
    }

    /// A made-up home under the temporary folder, with keys held in memory. `plugins` adds one of the Plugins page's states.
    public static func demo(_ s: DemoScenario, root: URL, plugins: PluginDemoScene? = nil) throws -> Deps {
        let w = try DemoScenario.build(s, root: root)
        if let plugins { try PluginDemo.apply(plugins, env: w.env) }
        let d = Deps(env: w.env, runner: w.runner, store: MemorySecretStore(w.secrets), probes: w.probes, registry: FixtureRegistry(), isDemo: true)
        d.assertSafe()
        return d
    }

    /// Test and demo modes must never point at real files or the real Keychain.
    public func assertSafe() {
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let home = env.home.resolvingSymlinksInPath().path
        precondition(home.hasPrefix(tmp) || home.hasPrefix("/tmp/") || home.hasPrefix("/private/tmp/"), "demo home must be under the temporary folder")
        precondition(env.codexPathsAreInside(tmp) || env.codexPathsAreInside("/private/tmp/"), "the demo must never run the real Codex or find the real ChatGPT app")
        precondition(store is MemorySecretStore, "demo keys must be in memory")
        precondition(registry is FixtureRegistry, "the demo must never ask the real registry")
    }

    /// Debug builds start in the demo unless PD_LIVE=1, so development never touches real accounts.
    @MainActor
    public static func forLaunch() -> (Deps, SystemActions) {
        #if DEBUG
        let pe = ProcessInfo.processInfo.environment
        if pe["PD_LIVE"] != "1" {
            let s = pe["PD_DEMO"].flatMap(DemoScenario.init(rawValue:)) ?? .realClone
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-demo-app")
            if let d = try? demo(s, root: root, plugins: pe["PD_PLUGINS"].flatMap(PluginDemoScene.init(rawValue:))) {
                return (d, RecordedActions(chosenFolder: root))
            }
        }
        #endif
        return (live(), LiveActions())
    }
}

public enum Sheet: Identifiable, Equatable, Sendable {
    case newAccount
    case server(String?)
    case review
    case removeAccount(String)
    /// The plugin review sheet for a saved plugin plan.
    case plugins(String)

    public var id: String {
        switch self {
        case .newAccount: "newAccount"
        case .server(let s): "server.\(s ?? "new")"
        case .review: "review"
        case .removeAccount(let s): "remove.\(s)"
        case .plugins(let id): "plugins.\(id)"
        }
    }
}

/// Holds the id of a change that finishes later, so Redo can find it.
final class PlanBox { var id: String?; var failed = false }

public enum SettingsTab: String, Hashable, Sendable { case general, history }

/// Read-only bits the change builders get, computed fresh inside the background task.
struct Ctx: Sendable {
    var env: PDEnvironment
    var scan: MachineScan
    var catalog: Catalog?
    var settings: AppSettings
    var runner: ClaudeRunning
    var secrets: Set<String>
    var plugins: [String: [PluginServer]]
    func report(_ c: Catalog) -> DriftReport {
        DeckInput.report(env: env, scan: scan, catalog: c, runner: runner, secrets: secrets, plugins: plugins)
    }
    var kept: Set<String> {
        guard let c = catalog else { return [] }
        return Set(scan.identities.map(\.slug).filter { !settings.isHidden($0) && c.profiles[$0] != nil })
    }
}

public enum PluginProviderTab: String, CaseIterable, Sendable {
    case claude, codex, grok
}

@MainActor @Observable
public final class AppModel {
    public var pluginProviderTab: PluginProviderTab = .claude
    public let deps: Deps
    public let actions: SystemActions
    public var env: PDEnvironment { deps.env }

    public internal(set) var input: DeckInput?
    public var sheet: Sheet? { didSet { rescanIfPending(); pushAutoBusy(); mainSheetChanged(from: oldValue) } }
    public var settingsTab: SettingsTab = .general
    public internal(set) var busy = false {
        didSet {
            // macOS may not end the app silently while a change is being written.
            if busy != oldValue { busy ? ProcessInfo.processInfo.disableSuddenTermination() : ProcessInfo.processInfo.enableSuddenTermination() }
            // The rescan right after Ornetic's own change doesn't notify what it finds.
            if busy != oldValue { ownChangeAt = now() }
            rescanIfPending()
            pushAutoBusy()
        }
    }
    /// The last error, shown in the open sheet's banner (or in an alert when no sheet is open).
    public private(set) var lastError: String?
    /// An error to show in an alert over the main window.
    public var alert: String? { didSet { pushAutoBusy() } }
    /// What the last change said ("Updated 4 accounts."), announced to VoiceOver.
    public private(set) var lastMessage: String?
    /// What the sidebar's search field holds. While it isn't empty the sidebar lists results.
    public var search = ""
    /// What the detail column shows.
    public private(set) var place: Place = .item(.page(.servers))
    @ObservationIgnored private var backStack: [Place] = []
    @ObservationIgnored private var forwardStack: [Place] = []
    public private(set) var canGoBack = false
    public private(set) var canGoForward = false
    /// A question waiting for an answer (shown as an alert over the window). Dropping it puts back the switch
    /// that asked.
    public var ask: Ask? {
        didSet {
            if let key = oldValue?.key, oldValue?.id != ask?.id { flipping[key] = nil }
            pushAutoBusy()
        }
    }
    /// The one-line note under the page after a change that touched several accounts.
    public private(set) var result: ResultNote?
    /// Switches that are mid-change: which one, and where the user put it.
    public internal(set) var flipping: [String: Bool] = [:] { didSet { pushAutoBusy() } }
    /// Set to move the cursor into the sidebar's search field.
    public var focusSearch = false
    /// The sidebar's selected row. A server's page counts as the MCP Servers page.
    public var selection: SidebarItem? {
        get { switch place { case .item(let i): i; case .server: .page(.servers) } }
        set { if let newValue { go(.item(newValue)) } }
    }
    /// The main window's undo manager: each change registers its undo here (Edit ▸ Undo).
    @ObservationIgnored public weak var undoManager: UndoManager?
    /// The Add Server sheet's state while it's open, so tests can drive it without a keyboard.
    @ObservationIgnored public weak var quickAdd: QuickAddModel?

    @ObservationIgnored private var watcher: ChangeWatcher?
    @ObservationIgnored private var started = false
    /// Whether a Ornetic window is on screen or minimised. Always true without the menu bar icon.
    @ObservationIgnored public private(set) var showingWindow = true
    /// "Add Codex" / "Add Grok Build" waits for the first window after a login launch.
    @ObservationIgnored private var adoptionWaiting = false
    /// How a rescan reads the machine (tests slow it down or count it).
    @ObservationIgnored var loader: @Sendable (Deps) -> DeckInput = { d in
        DeckInput.load(env: d.env, runner: d.runner, store: d.store, probes: d.probes)
    }
    /// The newest rescan, and the one waiting behind it (rescans run one at a time, in order).
    @ObservationIgnored private var lastLoad: Task<Void, Never>?
    @ObservationIgnored private var nextLoad: Task<Void, Never>?
    /// The watcher saw a change while a change was running or a sheet was open.
    @ObservationIgnored private(set) var rescanPending = false
    /// How many rescans finished (tests wait on it).
    @ObservationIgnored private(set) var loads = 0

    /// Posts notifications while in the menu bar. Nil in tests, the demo and anything not run from an installed
    /// `.app` (`NoticeGate`).
    @ObservationIgnored public var notifier: Notifier?
    /// Whether a Ornetic window is in front: what it shows then is recorded, not notified.
    @ObservationIgnored public var windowInFront: () -> Bool = { false }
    /// Only the app keeps `state/known-accounts.json`, never `pdctl`.
    @ObservationIgnored public var keepsKnownAccounts = false
    /// The clock notifications go by (tests move it).
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored var noticeLog: NoticeLog?
    @ObservationIgnored var noticeLogCleared = false
    @ObservationIgnored var ownChangeAt: Date?
    @ObservationIgnored var noticeRecheck: Task<Void, Never>?

    /// Plugin sync's background installs, updates and checks. Nil in the demo and tests.
    @ObservationIgnored public internal(set) var pluginAuto: PluginAutoCoordinator?
    /// What the coordinator finished that no notification has covered yet.
    @ObservationIgnored var pluginDone: [PluginAutoCoordinator.Done] = []
    @ObservationIgnored var pluginNoticeRetry: Task<Void, Never>?
    /// A new account is being made: its folder exists before the change that sets it up starts.
    @ObservationIgnored var creatingAccount = false { didSet { pushAutoBusy() } }
    /// The plugin review sheet's run: what each step said and what the review skipped.
    public internal(set) var pluginRun = PluginRunState()
    /// A new account whose settings list plugins: its page says how to get them.
    public internal(set) var pluginNoticeSlug: String?

    /// Every login goes through this. Until parts are attached to it, it refuses each press.
    public internal(set) var login = AccountLoginCoordinator(.refusing)
    /// Each account's reference as the last load made it. A Log In control is drawn with one and hands it back.
    public internal(set) var loginReferences: [String: AccountRef] = [:]
    @ObservationIgnored var loginWiring = LoginWiring()

    /// Open at login. Nil in tests, the demo, the Debug build and anything not run from a `.app` (`LoginGate`).
    @ObservationIgnored public var loginItem: LoginItem?
    /// Open at login as macOS last reported it, and why the switch couldn't change it.
    public internal(set) var loginState: LoginState = .off
    public internal(set) var loginMessage: String?
    /// Whether macOS lets Ornetic notify, as last read.
    public internal(set) var noticePermission: NoticePermission = .notAsked
    /// Whether Settings shows the menu bar switches at all (`MenuBarGate`).
    @ObservationIgnored public var menuBarAvailable = false
    /// The delegate adds or takes away the menu bar icon.
    @ObservationIgnored public var menuBarChanged: ((Bool) -> Void)?
    /// Opts out of macOS reopening the app at login while open at login is on.
    @ObservationIgnored public var relaunchOptOut: (Bool) -> Void = { _ in }
    /// The app's version and where it is, and whether that's an Applications folder (`LoginRule`).
    @ObservationIgnored public var appBuild = ""
    @ObservationIgnored public var appInstalled = false

    /// The menu's first line after a fix from it didn't finish, until the menu has been opened once.
    public internal(set) var menuResult: MenuResult?
    /// The newest change, while it came from the menu and can still be undone.
    public internal(set) var menuUndo: MenuUndo?
    /// The one account a fix from the menu is writing ("Updating work…").
    public internal(set) var updatingSlug: String?
    /// A fix from the menu is running: its errors go to the menu, not an alert, while no window is showing.
    @ObservationIgnored var menuChangeRunning = false
    @ObservationIgnored var menuIsOpen = false
    /// The result line was on screen in the open menu, so it goes when the menu closes.
    @ObservationIgnored var menuResultSeen = false

    public init(deps: Deps, actions: SystemActions) {
        self.deps = deps
        self.actions = actions
        login = AccountLoginCoordinator(refusingLoginParts())
    }

    // MARK: Derived (presenter output only)

    public var status: StatusLine? { input.map(Presenter.statusLine) }
    public var accounts: [AccountRow] { input.map(Presenter.accountRows) ?? [] }
    public var servers: [ServerRow] { input.map { Presenter.serverRows($0) } ?? [] }
    public var attention: Attention { input.map(Presenter.attention) ?? Attention() }
    public var reviewRows: [ReviewRow] { input.map(Presenter.reviewRows) ?? [] }
    public func identity(_ slug: String) -> Identity? { input?.identity(slug) }
    public var lastUndoable: ChangePlan? {
        input?.plans.first { ($0.status == .applied || $0.status == .partial) && $0.undoes == nil && !undone($0) }
    }
    func undone(_ p: ChangePlan) -> Bool { input?.plans.contains { $0.undoes == p.id && $0.status != .failed && $0.status != .pending } ?? false }

    // MARK: Loading

    /// Runs once, from the app delegate. `deferCodex` (a login launch): adoption waits until a window shows.
    public func start(deferCodex: Bool = false) async {
        guard !started else { return }
        started = true
        if !deps.isDemo { Launcher.cleanup(env); CodexCheck.cleanLeftovers(env); GrokCheck.cleanLeftovers(env) }
        await refresh()
        if !deps.isDemo {
            let d = deps
            let notes = await Task.detached { () -> [String] in
                var reg = Registry.load(d.env)
                let s = MachineScan.run(d.env, registry: &reg, probes: d.probes)
                return PlanExecutor(env: d.env, runner: d.runner, identities: s.identities).reconcile()
            }.value
            if !notes.isEmpty { await refresh() }
        }
        if deferCodex && !showingWindow { adoptionWaiting = true }
        else { await adoptCodexIfNeeded(); await adoptGrokIfNeeded() }
        guard !deps.isDemo else {
            if CheckRule.watches(isDemo: true, menuBarAvailable: menuBarAvailable) { startWatching() }
            return
        }
        startWatching()
        startPluginAuto()
    }

    /// Rescans. Only one rescan runs at a time, so an older one can never land after a newer one and bring back
    /// something just fixed. This waits for the one running, then starts a new one, which callers that arrive
    /// meanwhile share. Either way, when it returns `input` was read after the call.
    public func refresh() async {
        if let waiting = nextLoad { await waiting.value; return }
        let before = lastLoad
        let t = Task { [self] in
            await before?.value
            nextLoad = nil
            await loadOnce()
        }
        nextLoad = t
        lastLoad = t
        await t.value
    }

    /// ⌘R: also forgets the saved comparisons of own copies, so every file is read again.
    public func reload() async {
        TreeHashCache.shared.removeAll()
        await refresh()
    }

    private func loadOnce() async {
        rescanPending = false
        // The watcher's snapshot comes first, so a change made while this reads is still seen afterwards.
        await watcher?.rebase()
        let d = deps, load = loader
        // The accounts' login references are made by the same read, so they describe the same moment.
        let (fresh, references) = await Task.detached { () -> (DeckInput, [String: AccountRef]) in
            let fresh = load(d)
            return (fresh, AppModel.captureLoginReferences(fresh, d.env))
        }.value
        // Claude Code rewrites `.claude.json` all day, mostly without changing anything shown: no redraw then.
        if input.map({ !$0.sameContent(as: fresh) }) ?? true { input = fresh }
        storeLoginReferences(references)
        loads += 1
        fixSelection()
        dropStaleMenuUndo()
        afterLoad()
    }

    /// The watcher saw a change. While a change is running or a sheet is open, the rescan waits until that ends.
    func changeSeen() {
        guard !busy, sheet == nil else { rescanPending = true; return }
        Task { await refresh() }
    }

    private func rescanIfPending() {
        guard rescanPending, !busy, sheet == nil else { return }
        rescanPending = false
        Task { await refresh() }
    }

    /// Synchronous load for snapshots and tests.
    public func loadNow() {
        let fresh = DeckInput.load(env: deps.env, runner: deps.runner, store: deps.store, probes: deps.probes)
        input = fresh
        storeLoginReferences(Self.captureLoginReferences(fresh, deps.env))
        fixSelection()
        afterLoad()
    }

    /// Moves off an account or a server that's gone (without adding to the Back list).
    func fixSelection() {
        guard let input, !exists(place) else { return }
        switch place {
        case .item(let item): place = .item(Presenter.validSelection(input, item))
        case .server: place = .item(.page(.servers))
        }
        trimHistory()
    }

    // MARK: Where the window is

    /// Whether there's still something to show there.
    public func exists(_ p: Place) -> Bool {
        guard let input else { return true }
        switch p {
        case .item(.page), .item(.localAPI): return true
        case .item(.account(let slug)): return input.visible.contains { $0.slug == slug }
        case .server(let name):
            let list = Presenter.serversList(input)
            return (list.shared + list.found).contains { $0.name == name }
        }
    }

    /// Shows a page, an account or a server, remembering where the window was for Back.
    public func go(_ p: Place) {
        guard p != place else { return }
        backStack.append(place)
        if backStack.count > 50 { backStack.removeFirst() }
        forwardStack = []
        place = p
        trimHistory()
    }

    public func goBack() {
        trimHistory()
        guard let p = backStack.popLast() else { return }
        forwardStack.append(place)
        place = p
        trimHistory()
    }

    public func goForward() {
        trimHistory()
        guard let p = forwardStack.popLast() else { return }
        backStack.append(place)
        place = p
        trimHistory()
    }

    /// Drops remembered places that are gone, so Back never lands on an empty page.
    private func trimHistory() {
        backStack.removeAll { !exists($0) }
        forwardStack.removeAll { !exists($0) }
        while backStack.last == place { backStack.removeLast() }
        while forwardStack.last == place { forwardStack.removeLast() }
        canGoBack = !backStack.isEmpty
        canGoForward = !forwardStack.isEmpty
    }

    /// What the toolbar says.
    public var title: String {
        switch place {
        case .item(.localAPI): "Local API"
        case .item(.page(let p)): p.title
        case .item(.account(let slug)): input?.name(slug) ?? slug
        case .server(let name): name
        }
    }

    private func startWatching() {
        let env = deps.env
        let w = ChangeWatcher(files: { ChangeWatcher.currentFiles(env) }, onChange: { [weak self] in
            Task { @MainActor in self?.changeSeen() }
        })
        w.start(interval: CheckRule.interval(windowShowing: showingWindow))
        watcher = w
    }

    // MARK: Menu bar

    /// A window opened or the last one closed. Checks slow down while closed. On opening, a rescan counts the open
    /// sessions again (they aren't read in the background) and a waiting "Add Codex" runs.
    public func windowShowing(_ shown: Bool) {
        guard shown != showingWindow else { return }
        showingWindow = shown
        watcher?.setInterval(CheckRule.interval(windowShowing: shown))
        if !shown { notifier?.askIfNeeded() }
        guard shown, started else { return }
        Task {
            await refresh()
            if adoptionWaiting {
                adoptionWaiting = false
                await adoptCodexIfNeeded()
                await adoptGrokIfNeeded()
            }
        }
    }

    /// Opening the menu checks the files at once.
    public func checkNow() { watcher?.checkNow() }

    /// What the menu knows that isn't in the files.
    public var menuBarState: MenuBarState {
        var st = MenuBarState(result: menuResult, undo: menuUndo)
        if busy { st.busy = .updating(updatingSlug) } else if sheet != nil || ask != nil || !flipping.isEmpty { st.busy = .blocked }
        return st
    }

    /// The menu bar's menu, from the same data as the window.
    public var menuBar: MenuBarModel { Presenter.menuBar(input, state: menuBarState) }

    // MARK: Intents

    public func perform(_ intent: Intent) {
        switch intent {
        case .useAll: Task { await useAll() }
        case .sync: Task { await sync() }
        case .review: sheet = .review
        case .history: settingsTab = .history; actions.openSettings()
        case .addServer: sheet = .server(nil)
        case .addAccount: sheet = .newAccount
        case .addKey(let id), .editServer(let id): sheet = .server(id)
        case .accountDetails(let slug): selection = .account(slug)
        case .openAccount(let slug): open(slug, folder: nil)
        case .logIn(let slug):
            // No control carried a reference here, and none is looked up now: a name alone does not say which
            // folder the press was made for. The coordinator refuses a press that comes without one.
            logIn(slug, reference: nil)
        case .undo(let id): Task { await undo(id) }
        case .codexSkills(let slug): Task { await addNewCodexSkills(slug) }
        case .grokSkills(let slug): Task { await addNewGrokSkills(slug) }
        case .grokAgents(let slug): Task { await addNewGrokAgents(slug) }
        case .antigravitySkills(let slug): Task { await addNewAntigravitySkills(slug) }
        }
    }

    /// Opens Claude for the account in a folder (the last one used if nil).
    public func open(_ slug: String, folder: URL?) {
        guard let i = identity(slug) else { return }
        var s = input?.settings ?? AppSettings.load(env)
        let f = folder ?? URL(fileURLWithPath: Presenter.lastFolder(s, home: env.home))
        do {
            try actions.open(i, folder: f, env: env, terminal: s.terminalApp)
            Presenter.remember(f.path, in: &s)
            s.lastAccount = slug
            try? s.save(env)
            input?.settings = s
        } catch { show(error) }
    }

    public func openMenu(_ slug: String) -> [OpenMenuItem] {
        Presenter.openMenuItems(input?.settings ?? AppSettings(), home: env.home)
    }

    public func chooseAndOpen(_ slug: String) {
        if let u = actions.chooseFolder(prompt: "Open Here") { open(slug, folder: u) }
    }

    // MARK: Changes

    /// Builds a change from fresh data in the background, applies it, and registers its undo.
    @discardableResult
    func execute(undoable: Bool = true, _ build: @escaping @Sendable (Ctx) throws -> (plan: ChangePlan, catalog: Catalog?)?) async -> Bool {
        await run(undoable: undoable, build).ok
    }

    /// Like `execute`, also returning the applied change. `ok` is true when there was nothing to do.
    /// `quietIfPartial` leaves a change that only half happened unannounced and out of Edit ▸ Undo, for a
    /// caller that takes it back itself; `failure` is then why it stopped.
    func run(undoable: Bool = true, quietIfPartial: Bool = false,
             _ build: @escaping @Sendable (Ctx) throws -> (plan: ChangePlan, catalog: Catalog?)?) async -> (ok: Bool, plan: ChangePlan?, failure: String?) {
        guard !busy else { show(message: "Another change is still running."); return (false, nil, nil) }
        busy = true
        lastError = nil
        self.result = nil
        defer { busy = false }
        let d = deps
        let result = await Task.detached { () -> Result<(ChangePlan, ApplyReport)?, Error> in
            do {
                try d.env.ensureAppDirs()
                var reg = Registry.load(d.env)
                let scan = MachineScan.run(d.env, registry: &reg, probes: d.probes)
                let secrets = Set(d.store.list().map { r in r.identitySlug.map { "\($0)/\(r.name)" } ?? r.name })
                var plugins: [String: [PluginServer]] = [:]
                for i in scan.identities { plugins[i.slug] = PluginInventory.read(identity: i).pluginServers }
                let ctx = Ctx(env: d.env, scan: scan, catalog: Catalog.load(d.env), settings: AppSettings.load(d.env),
                              runner: d.runner, secrets: secrets, plugins: plugins)
                guard let (p, c) = try build(ctx) else { return .success(nil) }
                var plan = p
                if !d.isDemo { try BackupStore.ensureInitialSnapshot(d.env, identities: scan.identities) }
                ChangePlan.replacePending(d.env, except: plan.id)
                let rep = PlanExecutor(env: d.env, runner: d.runner, identities: scan.identities).apply(&plan, newCatalog: c)
                return .success((plan, rep))
            } catch { return .failure(error) }
        }.value
        await refresh()
        switch result {
        case .success(nil): return (true, nil, nil)
        case .success(let (plan, rep)?):
            let applied = plan.status == .applied || plan.status == .partial
            let failure = (rep.error ?? rep.failures.first?.message).map(Copy.scrub)
            // A change made in the window is newer than the menu's: its Undo row goes.
            if applied && !menuChangeRunning { menuUndo = nil }
            if quietIfPartial && plan.status == .partial { return (false, plan, failure) }
            if undoable && applied { registerUndo(plan) }
            if let input {
                let text = Presenter.doneText(rep, plan: plan, input)
                announce(text)
                // Quiet when one account changed (the switch itself shows it); a line with Undo when several did.
                if undoable && applied && rep.error == nil,
                   Set(Deck.writes(plan).map(\.identitySlug)).count > 1 || plan.status == .partial {
                    self.result = ResultNote(text: text, planId: plan.id)
                }
            }
            if let e = rep.error { show(message: Copy.scrub(e)) }
            return (rep.error == nil, applied ? plan : nil, failure)
        case .failure(let e):
            show(e); return (false, nil, nil)
        }
    }

    // MARK: Undo

    /// Edit ▸ Undo “title” undoes this change; Redo undoes the undo.
    func registerUndo(_ plan: ChangePlan) { registerUndo(plan.id, title: plan.title) }

    func registerUndo(_ id: String, title: String) {
        guard let um = undoManager else { return }
        um.registerUndo(withTarget: self) { m in MainActor.assumeIsolated { m.undoFromManager(id, title: title) } }
        um.setActionName(title)
    }

    /// Called by the undo manager while it's undoing (or redoing): registers the way back now, fills in its id when done.
    func undoFromManager(_ id: String, title: String) {
        let box = PlanBox()
        let redoing = undoManager?.isRedoing ?? false
        if let um = undoManager {
            um.registerUndo(withTarget: self) { m in
                MainActor.assumeIsolated {
                    if let next = box.id { m.undoFromManager(next, title: title) }
                    else if box.failed { m.registerUndo(id, title: title) }
                }
            }
            um.setActionName(title)
        }
        Task {
            box.id = await undo(id)
            // It didn't happen (something changed since, or another change was running). The step the undo
            // manager just used up goes back where it was, unless this change can never be undone.
            guard box.id == nil, let um = undoManager, !um.isUndoing, !um.isRedoing else { return }
            box.failed = canStillUndo(id)
            if redoing { if um.canUndo { um.undo() } } else if um.canRedo { um.redo() }
        }
    }

    /// False once a change is gone, already undone, or its backup has expired.
    func canStillUndo(_ planId: String) -> Bool {
        guard let input, let p = try? ChangePlan.load(env, id: planId), !undone(p) else { return false }
        return PlanExecutor(env: env, runner: deps.runner, identities: input.scan.identities).undoBlock(for: p)?.final != true
    }

    /// A change to the server list (and/or extra steps), applied to every account it touches.
    @discardableResult
    public func change(_ title: String, catalog new: Catalog?, extra: [PlanOp] = [], before old: Catalog? = nil) async -> Bool {
        await changeRun(title, catalog: new, extra: extra, before: old).ok
    }

    /// Like `change`, also returning the applied change; `undoable: false` leaves it out of Edit ▸ Undo.
    func changeRun(_ title: String, catalog new: Catalog?, extra: [PlanOp] = [], before old: Catalog? = nil,
                   undoable: Bool = true) async -> (ok: Bool, plan: ChangePlan?, failure: String?) {
        await run(undoable: undoable) { ctx in
            let base = old ?? ctx.catalog
            guard let target = new ?? base else {
                return extra.isEmpty ? nil : (ChangePlan(title: title, ops: extra), nil)
            }
            let plan = Deck.changePlan(scan: ctx.scan, old: base.map(ctx.report), new: ctx.report(target), title: title, extra: extra)
            return (plan, new)
        }
    }

    /// "Add Codex", once: the default Codex home keeps in step with the shared list, and nothing is written to
    /// its file or to Claude's (only the app's own records change). Needs the shared list; never runs again, even
    /// after Undo, because the flag is saved once it has run.
    public func adoptCodexIfNeeded() async {
        guard let input, let catalog = input.catalog, !input.settings.codexAdded,
              let codex = input.scan.identities.first(where: { $0.isCodex && $0.isDefault }),
              let st = input.scan.status(codex.slug), case .ok = st.config.status else { return }
        let slug = codex.slug
        var ok = true
        if catalog.profiles[slug] == nil {
            ok = await execute { ctx in
                guard let base = ctx.catalog, base.profiles[slug] == nil,
                      let new = Deck.adoptCodex(slug, scan: ctx.scan, catalog: base, report: ctx.report) else { return nil }
                let plan = Deck.changePlan(scan: ctx.scan, old: ctx.report(base), new: ctx.report(new), title: "Add Codex")
                return (plan, new)
            }
        }
        guard ok else { return }
        var s = AppSettings.load(env)
        s.codexAdded = true
        do { try s.save(env); self.input?.settings = s } catch { show(error) }
    }

    /// "Add Grok Build", once: the default `~/.grok` home keeps in step with the shared list without writing
    /// anything to disk. Never re-runs even after Undo; skips silently if kept separate.
    public func adoptGrokIfNeeded() async {
        guard let input, let catalog = input.catalog, !input.settings.grokAdded,
              let grok = input.scan.identities.first(where: { $0.isGrok && $0.isDefault }),
              let st = input.scan.status(grok.slug), case .ok = st.config.status else { return }
        let slug = grok.slug
        var ok = true
        if catalog.profiles[slug] == nil && !input.settings.keptSeparate.contains(slug) {
            ok = await execute { ctx in
                guard let base = ctx.catalog, base.profiles[slug] == nil,
                      !ctx.settings.keptSeparate.contains(slug),
                      let new = Deck.adoptGrok(slug, scan: ctx.scan, catalog: base, report: ctx.report) else { return nil }
                let plan = Deck.changePlan(scan: ctx.scan, old: ctx.report(base), new: ctx.report(new), title: "Add Grok Build")
                return (plan, new)
            }
        }
        guard ok else { return }
        var s = AppSettings.load(env)
        s.grokAdded = true
        do { try s.save(env); self.input?.settings = s } catch { show(error) }
    }

    /// Keeps an account's servers in step with the shared list, or stops. Stopping removes nothing from the
    /// account; starting adds the shared servers it lacks, as "Use an existing folder…" does. Stopping also
    /// remembers the account is kept separate on purpose, so the menu doesn't ask about it; starting forgets that.
    @discardableResult
    public func keepServersInStep(_ slug: String, on: Bool, undoable: Bool = true) async -> (ok: Bool, plan: ChangePlan?, failure: String?) {
        guard let before = input?.catalog, (before.profiles[slug] != nil) != on else { return (true, nil, nil) }
        var cat = before
        Deck.setKeepInStep(slug, on: on, catalog: &cat)
        let name = input?.name(slug) ?? slug
        let r = await changeRun(on ? "Use shared servers on \(name)" : "Stop using shared servers on \(name)", catalog: cat, before: before,
                                undoable: undoable)
        if (input?.catalog?.profiles[slug] != nil) == on { rememberKeptSeparate(slug, !on) }
        return r
    }

    func useAll() async {
        await execute { ctx in
            let imp = Deck.simpleImport(scan: ctx.scan, settings: ctx.settings)
            let title = imp.serverCount == 1 ? "Use 1 server on every account" : "Use all \(imp.serverCount) on every account"
            return (Deck.changePlan(scan: ctx.scan, old: nil, new: ctx.report(imp.catalog), title: title), imp.catalog)
        }
    }

    func sync() async {
        await execute { ctx in
            guard let c = ctx.catalog else { return nil }
            let p = Deck.syncPlan(scan: ctx.scan, report: ctx.report(c), only: ctx.kept)
            return Deck.writes(p).isEmpty ? nil : (p, nil)
        }
    }

    /// Undoes a change; returns the id of the change that undid it.
    @discardableResult
    func undo(_ planId: String) async -> String? {
        await run(undoable: false) { ctx in
            let ex = PlanExecutor(env: ctx.env, runner: ctx.runner, identities: ctx.scan.identities)
            guard let p = try? ChangePlan.load(ctx.env, id: planId) else { throw PDError.precondition("That change can't be found.") }
            if let why = ex.undoBlocker(for: p) { throw PDError.precondition("Can't undo: \(why)") }
            guard var u = ex.undoPlan(for: p) else { throw PDError.precondition("There's nothing to undo.") }
            u.title = "Undo “\(p.title)”"
            return (u, nil)
        }.plan?.id
    }

    public func undoBlocker(_ p: ChangePlan) -> String? {
        guard let input else { return nil }
        if undone(p) { return "It was already undone." }
        return PlanExecutor(env: env, runner: deps.runner, identities: input.scan.identities).undoBlocker(for: p)
    }

    public func resolve(_ item: Deck.ReviewItem, _ d: Deck.Decision) async {
        guard let input else { return }
        let r = Deck.resolve(item, d, scan: input.scan, report: input.report, catalog: input.catalog, settings: input.settings)
        if let s = r.settings { try? s.save(env); menuUndo = nil }
        if r.catalog == nil && r.ops.isEmpty { await refresh(); return }
        await change(r.title, catalog: r.catalog, extra: r.ops)
    }

    public func saveSecrets(_ values: [(name: String, slug: String?, value: String)]) throws {
        for v in values where !v.value.isEmpty {
            try deps.store.set(v.name, value: v.value, identitySlug: v.slug)
            try? SecretChanges.recordSet(env, store: deps.store, name: v.name, slug: v.slug, value: v.value)
        }
    }

    // MARK: Accounts

    public func rename(_ slug: String, to name: String?, color: Int?) async {
        guard !busy else { return }
        if let name, accounts.contains(where: { $0.id != slug && $0.name.localizedCaseInsensitiveCompare(name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame }) {
            show(message: "An account already uses this name."); return
        }
        var reg = Registry.load(env)
        guard let idx = reg.entries.firstIndex(where: { $0.slug == slug }) else { return }
        if let n = name?.trimmingCharacters(in: .whitespaces), !n.isEmpty { reg.entries[idx].displayName = n }
        if let color { reg.entries[idx].colorIndex = color }
        do { try reg.save(env) } catch { show(error) }
        await refresh()
    }

    /// Creates `~/.claude_<name>` (or `~/.codex_<name>`); the new account gets every server. Throws a plain-words
    /// error for the sheet. With the shared setup, a Codex account also gets the shared instructions (its AGENTS.md)
    /// and a link to each shared skill. The answer is the new account's login reference, as the load after the change
    /// made it, and whether the change was applied. When it was not applied there is no reference.
    @discardableResult
    public func createAccount(name: String, useShared: Bool = true, tool: Identity.Tool = .claude) async throws -> (reference: AccountRef?, applied: Bool) {
        creatingAccount = true
        defer { creatingAccount = false }
        guard !accounts.contains(where: { $0.name.localizedCaseInsensitiveCompare(name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame }) else { throw PDError.precondition("An account already uses this name.") }
        try env.ensureAppDirs()
        var reg = Registry.load(env)
        let before = Catalog.load(env)
        var cat = before ?? Catalog()
        Deck.ensureMainSet(&cat)
        let i: Identity
        var extra: [PlanOp] = []
        if tool == .codex {
            i = try CodexAccountMaker.create(name: name, env: env, registry: &reg, catalog: &cat, keepInStep: useShared)
            if useShared { extra = Self.codexSharedOps(env, i) }
        } else if tool == .grok {
            i = try GrokAccountMaker.create(name: name, env: env, registry: &reg, catalog: &cat, keepInStep: useShared)
            if useShared { extra = Self.grokSharedOps(env, i) }
        } else {
            let cfg = LinkConfig.load(env)
            i = try ProfileManager.create(name: name, env: env, registry: &reg, catalog: &cat, linkItems: useShared ? cfg.enabledItems : [], linkSource: cfg.source)
        }
        if !useShared { cat.profiles[i.slug] = nil }
        let applied = await change("New account \(i.displayName)", catalog: before == nil && cat.servers.isEmpty ? nil : cat, extra: extra, before: before)
        if !useShared { rememberKeptSeparate(i.slug, true) }
        selection = .account(i.slug)
        if tool == .claude, input?.plugins.listsPlugins(i.slug) == true { pluginNoticeSlug = i.slug }
        return (applied ? loginReference(i.slug) : nil, applied)
    }

    /// A new Codex account's shared setup: its AGENTS.md linked to the shared CLAUDE.md (when there is one), and a
    /// link to each shared skill.
    nonisolated static func codexSharedOps(_ env: PDEnvironment, _ i: Identity) -> [PlanOp] {
        let source = LinkConfig.load(env).source
        var ops: [PlanOp] = []
        if FileOps.exists(source.appendingPathComponent(CodexSkills.sharedInstructions)),
           LinkInspector.status(name: CodexSkills.instructions, folder: i.dir, source: source, sourceName: CodexSkills.sharedInstructions) == .missing {
            var op = PlanOp(kind: .link, identitySlug: i.slug, name: CodexSkills.instructions, sourcePath: source.path)
            op.linkSourceName = CodexSkills.sharedInstructions
            ops.append(op)
        }
        let s = CodexSkills.survey(env, codexHome: i.dir)
        if s.folderProblem == nil {
            var op = PlanOp(kind: .linkList, identitySlug: i.slug, name: "skills", argument: "on")
            op.linkItems = CodexSkills.linkItems(s.free)
            ops.append(op)
        }
        return ops
    }

    /// A new Grok Build account's shared setup: `AGENTS.md` → `CLAUDE.md`, per-skill links, and per-agent links.
    nonisolated static func grokSharedOps(_ env: PDEnvironment, _ i: Identity) -> [PlanOp] {
        let source = LinkConfig.load(env).source
        var ops: [PlanOp] = []
        if FileOps.exists(source.appendingPathComponent(CodexSkills.sharedInstructions)),
           LinkInspector.status(name: CodexSkills.instructions, folder: i.dir, source: source, sourceName: CodexSkills.sharedInstructions) == .missing {
            var op = PlanOp(kind: .link, identitySlug: i.slug, name: CodexSkills.instructions, sourcePath: source.path)
            op.linkSourceName = CodexSkills.sharedInstructions
            ops.append(op)
        }
        let skills = CodexSkills.survey(env, codexHome: i.dir, tool: .grok)
        if skills.folderProblem == nil {
            var op = PlanOp(kind: .linkList, identitySlug: i.slug, name: "skills", argument: "on")
            op.linkItems = CodexSkills.linkItems(skills.free)
            ops.append(op)
        }
        let agents = GrokAgents.survey(env, grokHome: i.dir)
        if agents.folderProblem == nil {
            var op = PlanOp(kind: .linkList, identitySlug: i.slug, name: "agents", argument: "on")
            op.linkItems = GrokAgents.linkItems(agents.free)
            ops.append(op)
        }
        return ops
    }

    /// Whether `name` has anything in it to name an account with.
    public static func isNamed(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Where a new account named `name` would live.
    public func newFolder(for name: String, tool: Identity.Tool = .claude) -> String {
        if tool == .codex { return CodexAccountMaker.folderText(forName: name) }
        if tool == .grok { return GrokAccountMaker.folderText(forName: name) }
        // An empty name still makes a slug, so ask the name itself.
        guard AppModel.isNamed(name) else { return "~/.claude_name" }
        return "~/.claude_" + Slug.sanitize(name).replacingOccurrences(of: "-", with: "_")
    }

    /// Adds a folder chosen by the user as an account. Returns false if they cancelled.
    public func addExistingFolder(preferredTool: Identity.Tool = .claude) async throws -> Bool {
        guard let url = actions.chooseFolder(prompt: "Add Account") else { return false }
        try env.ensureAppDirs()
        var reg = Registry.load(env)
        let path = url.standardizedFileURL.path
        guard !reg.entries.contains(where: { $0.path == path }) else { throw PDError.precondition("That folder is already an account.") }
        let tool = ProfileScanner.kind(ofFolder: url, fallback: preferredTool)
        let slug = Slug.unique(Slug.make(forFolder: url, home: env.home, isDefault: false, tool: tool),
                               taken: Set(reg.entries.map(\.slug)).union(Slug.reserved).union(["claude-explicit"]))
        reg.entries.append(Registry.Entry(path: path, slug: slug, displayName: url.lastPathComponent, colorIndex: reg.entries.count % 8, manual: true, tool: tool))
        try reg.save(env)
        let before = Catalog.load(env)
        if var cat = before {
            Deck.setKeepInStep(slug, on: true, catalog: &cat)
            await change("Add \(url.lastPathComponent)", catalog: cat, before: before)
        } else { await refresh() }
        selection = .account(slug)
        return true
    }

    // MARK: Servers

    /// The server list to edit: the saved one, or (before there is one) an empty list that every account follows.
    func editableCatalog() -> Catalog {
        if let c = input?.catalog { return c }
        guard let input else { return Catalog() }
        var c = Deck.simpleImport(scan: input.scan, settings: input.settings).catalog
        c.servers = [:]
        for k in c.sets.keys { c.sets[k]!.serverIds = [] }
        return c
    }

    /// Saves a server (new when `id` is nil) and updates every account it's on. `accounts` nil = leave as is.
    @discardableResult
    public func saveServer(id: String?, name: String, def: JSONValue, notes: String?, accounts: Set<String>?) async -> Bool {
        var c = editableCatalog()
        let sid: String
        if let id, c.servers[id] != nil {
            sid = id
            c.servers[id]!.name = name; c.servers[id]!.def = def; c.servers[id]!.notes = notes
        } else {
            sid = Deck.addServer(name: name, def: def, catalog: &c)
            c.servers[sid]!.notes = notes
        }
        if let accounts, Deck.isExpressible(sid, catalog: c) { Deck.setAccounts(sid, to: accounts, catalog: &c) }
        let old = id.flatMap { input?.catalog?.servers[$0]?.name }
        let title = id == nil ? "Add \(name)" : (old != nil && old != name ? "Rename \(old!) to \(name)" : "Update \(name)")
        let wasOn = place
        let ok = await change(title, catalog: c)
        // A renamed server's page follows it.
        if ok, let old, old != name, wasOn == .server(old), !exists(.server(old)), exists(.server(name)) {
            place = .server(name)
            trimHistory()
        }
        return ok
    }

    /// Adds several new servers as one change (one Undo step). Refuses a name that's taken or unusable.
    @discardableResult
    public func addServers(_ items: [(name: String, def: JSONValue)], accounts: Set<String>?) async -> Bool {
        var c = editableCatalog()
        var taken = Set(c.servers.values.map(\.name))
        for it in items {
            guard Resolver.isValidName(it.name) else { show(message: "Names can use letters, numbers, dots, - and _ only."); return false }
            guard taken.insert(it.name).inserted else { show(message: "There's already a server called \(it.name)."); return false }
            let sid = Deck.addServer(name: it.name, def: it.def, catalog: &c)
            if let accounts, Deck.isExpressible(sid, catalog: c) { Deck.setAccounts(sid, to: accounts, catalog: &c) }
        }
        guard let first = items.first else { return false }
        return await change(items.count == 1 ? "Add \(first.name)" : "Add \(items.count) Servers", catalog: c)
    }

    /// Whether `value` is already saved under `name` for every account. Compares fingerprints; never reads the saved key.
    public func savedKey(_ name: String, matches value: String) -> Bool {
        SecretChanges.matchesSaved(env, store: deps.store, name: name, value: value)
    }

    @discardableResult
    public func deleteServer(_ id: String) async -> Bool {
        guard var c = input?.catalog, let s = c.servers[id] else { return false }
        Deck.deleteServer(id, catalog: &c)
        return await change("Delete \(s.name)", catalog: c)
    }

    /// What deleting a server would do, without doing it.
    public func deletePreview(_ id: String) -> ChangePlan? {
        guard let input, var c = input.catalog, let s = c.servers[id] else { return nil }
        Deck.deleteServer(id, catalog: &c)
        let new = DeckInput.report(env: input.env, scan: input.scan, catalog: c, runner: deps.runner,
                                   secrets: input.secrets, plugins: input.pluginServers)
        return Deck.changePlan(scan: input.scan, old: input.report, new: new, title: "Delete \(s.name)")
    }

    @discardableResult
    public func makeSameEverywhere(_ id: String) async -> Bool {
        guard var c = input?.catalog, let s = c.servers[id] else { return false }
        Deck.makeSameEverywhere(id, catalog: &c)
        return await change("Make \(s.name) the same everywhere", catalog: c)
    }

    /// Kept-in-step accounts that get this server.
    public func accounts(on id: String) -> [String] {
        guard let input, let c = input.catalog else { return [] }
        return Deck.accounts(for: id, catalog: c, slugs: input.keptInStep)
    }

    /// Removes an account while holding the login lock. The answer is why it was not removed, or nil.
    public func removeAccount(_ slug: String, deleteLogin: Bool) async -> String? {
        guard let input, let i = identity(slug) else { return nil }
        guard !LinkInspector.isSource(folder: i.dir, source: input.shared.folder) else { return "This account holds the shared files and cannot be removed." }
        guard !busy else { return "Another change is still running." }
        return await underRemovalLock(i) { await self.removeNow(slug, deleteLogin: deleteLogin) }
    }

    /// The removal itself. It looks the account up again, because other work ran while the lock was asked for.
    private func removeNow(_ slug: String, deleteLogin: Bool) async -> String? {
        guard let input, let i = identity(slug) else { return nil }
        guard !LinkInspector.isSource(folder: i.dir, source: input.shared.folder) else { return "This account holds the shared files and cannot be removed." }
        guard !busy else { return "Another change is still running." }
        guard let appLock = AppLock.tryAcquire(env).lock else { return AppLock.busyMessage }
        defer { appLock.release() }
        do {
            var reg = Registry.load(env)
            var cat = Catalog.load(env) ?? Catalog()
            let plan = ProfileManager.removalPlan(i, scan: input.scan)
            let notes = try ProfileManager.remove(i, plan: plan, deleteLogin: deleteLogin, env: env, registry: &reg, catalog: &cat)
            if Catalog.load(env) != nil { try cat.save(env) }
            selection = .page(.servers)
            await refresh()
            announce(notes.isEmpty ? "Removed \(Copy.name(i))." : notes.map(Copy.scrub).joined(separator: ". ") + ".")
            return nil
        } catch { return Copy.scrub(error.localizedDescription) }
    }

    public func reveal(_ url: URL) { actions.reveal(url) }

    public func saveSettings(_ s: AppSettings) {
        let menuBarWas = (input?.settings ?? AppSettings.load(env)).showInMenuBar
        ownChangeAt = now()
        do { try env.ensureAppDirs(); try s.save(env) } catch { show(error) }
        input?.settings = s
        if s.showInMenuBar != menuBarWas { menuBarSwitched(s.showInMenuBar) }
        Task { await refresh() }
    }

    // MARK: Messages

    func announce(_ text: String) {
        lastMessage = text
        AccessibilityNotification.Announcement(text).post()
    }

    func show(_ error: Error) { show(message: Copy.scrub(error.localizedDescription)) }

    /// Errors go to the open sheet's banner, or to an alert over the window.
    func show(message text: String) {
        lastError = text
        // A fix from the menu with no window showing says so in the menu instead.
        if sheet == nil && !(menuChangeRunning && !showingWindow) { alert = text }
    }

    public func clearError() { lastError = nil }

    /// Puts the cursor in the sidebar's search field.
    public func find() { focusSearch = true }

    // MARK: Questions and the result line

    public func answer(_ a: Ask, _ yes: Bool) async {
        if ask?.id == a.id { ask = nil }
        if yes { await a.run() }
    }

    public func dismissResult() { result = nil }

    /// The result line's Undo. It's always the newest change, so Edit ▸ Undo does the same thing.
    public func undoResult() async {
        guard let r = result else { return }
        result = nil
        if let um = undoManager, um.canUndo { um.undo() } else { await undo(r.planId) }
    }
}

/// A question the window asks before a change that replaces or removes something.
public struct Ask: Identifiable {
    public let id = UUID()
    public var confirmation: Confirmation
    /// The switch that's waiting on the answer, shown where the user put it meanwhile.
    public var key: String?
    public var run: @MainActor () async -> Void

    public init(confirmation: Confirmation, key: String? = nil, run: @escaping @MainActor () async -> Void) {
        self.confirmation = confirmation; self.key = key; self.run = run
    }
}

/// What a change that touched several accounts did, with the way to take it back.
public struct ResultNote: Equatable, Sendable {
    public var text: String
    public var planId: String
}
