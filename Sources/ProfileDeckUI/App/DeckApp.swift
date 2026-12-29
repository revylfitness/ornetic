import SwiftUI
import AppKit
import ProfileKit
import DeckPresenter
import GatewayControl

public struct DeckApp: App {
    @State private var model: AppModel
    @NSApplicationDelegateAdaptor(DeckDelegate.self) private var delegate
    /// Whether Ornetic lives in the menu bar this launch: closing the window then leaves it running.
    private let menuBarOn: Bool

    public init() {
        var (deps, actions) = Deps.forLaunch()
        let environment = ProcessInfo.processInfo.environment
        let bundle = Bundle.main
        let available = MenuBarGate.enabled(face: .app, bundleID: bundle.bundleIdentifier, isDemo: deps.isDemo,
                                            debugBuild: MenuBarGate.debugBuild, environment: environment)
        let on = available && AppSettings.load(deps.env).showInMenuBar
        // In the background, other processes' arguments and environment are never read. (While the menu bar
        // switch is off, the gate stays open.)
        if available { deps.probes = AppWindows.shared.sessionGate.wrap(deps.probes) }
        let m = AppModel(deps: deps, actions: actions)
        // Demo data gets the stand-in login parts, real data the real ones. A Debug build that meant to show the
        // demo and ended up on real data refuses every login. The login window comes forward the way the main
        // window does, so it is in front even when the press came from the menu bar's menu.
        m.attachLogin(LoginPartsRule.parts(isDemo: deps.isDemo, debugBuild: MenuBarGate.debugBuild, environment: environment),
                      host: AccountLoginWindowHost(place: { AppWindows.shared.showInFront($0) }))
        // A warning or a refusal for a Log In from the menu bar or the Dock is shown over the main window.
        m.bringMainWindowForward = { AppWindows.shared.showMain() }
        m.keepsKnownAccounts = true
        m.windowInFront = { AppWindows.shared.windowInFront }
        m.menuBarAvailable = available
        m.menuBarChanged = { DeckDelegate.current?.setMenuBar($0) }
        if LoginGate.available(face: .app, bundleID: bundle.bundleIdentifier, bundlePath: bundle.bundlePath, isDemo: deps.isDemo,
                               debugBuild: MenuBarGate.debugBuild, environment: environment) {
            m.loginItem = SystemLoginItem()
            m.appInstalled = InstallRule.installed(bundlePath: bundle.bundlePath, home: NSHomeDirectory())
            m.appBuild = LoginRule.build(version: bundle.infoDictionary?["CFBundleVersion"] as? String, bundlePath: bundle.bundlePath)
            m.relaunchOptOut = { on in on ? NSApp.disableRelaunchOnLogin() : NSApp.enableRelaunchOnLogin() }
        }
        switch NoticeGate.sink(face: .app, bundleID: Bundle.main.bundleIdentifier, bundlePath: Bundle.main.bundlePath,
                               home: NSHomeDirectory(), isDemo: deps.isDemo, debugBuild: MenuBarGate.debugBuild, environment: environment) {
        case .system:
            let n = SystemNotifier()
            n.windowInFront = { AppWindows.shared.windowInFront }
            m.notifier = n
            DeckDelegate.systemNotifier = n
        case .file(let path): m.notifier = RecordedNotifier(file: URL(fileURLWithPath: path))
        case .none: break
        }
        _model = State(initialValue: m)
        menuBarOn = on
        DeckDelegate.model = m
        DeckDelegate.menuBarOn = on
        DeckDelegate.menuBarAvailable = available
    }

    public var body: some Scene {
        Window(model.deps.isDemo ? "Ornetic (Demo)" : "Ornetic", id: "main") {
            MainWindow().environment(model)
        }
        .defaultSize(width: WindowSetup.windowWidth, height: 640)
        .windowResizability(.contentSize)
        // In the menu bar the delegate decides when the window first shows (not at a login launch).
        .defaultLaunchBehavior(menuBarOn ? .suppressed : .automatic)
        .restorationBehavior(menuBarOn ? .disabled : .automatic)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Account…") { model.perform(.addAccount) }.keyboardShortcut("n", modifiers: .command)
                Button("New Server…") { model.perform(.addServer) }.keyboardShortcut("n", modifiers: [.command, .shift])
            }
            CommandGroup(after: .textEditing) {
                Button("Find") { model.find() }.keyboardShortcut("f", modifiers: .command)
            }
            CommandGroup(before: .toolbar) {
                Button("Back") { model.goBack() }.keyboardShortcut("[", modifiers: .command).disabled(!model.canGoBack)
                Button("Forward") { model.goForward() }.keyboardShortcut("]", modifiers: .command).disabled(!model.canGoForward)
                Button("Refresh") { Task { await model.reload() } }.keyboardShortcut("r", modifiers: .command).disabled(model.busy)
                Divider()
            }
            CommandMenu("Accounts") { AccountsMenu().environment(model) }
            CommandGroup(before: .windowArrangement) {
                Button("History…") { model.perform(.history) }.keyboardShortcut("y", modifiers: .command)
                Divider()
            }
        }

        Settings { SettingsView().environment(model) }
    }
}

/// The main window, and the hook that lets the model open Settings (the menu bar's carrier sets it otherwise).
struct MainWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        HomeView()
            .frame(minWidth: WindowSetup.windowWidth, maxWidth: WindowSetup.windowWidth, minHeight: 480, maxHeight: .infinity)
            .onAppear { model.undoManager = undoManager }
            .onChange(of: undoManager) { _, u in model.undoManager = u }
            .background(WindowAdopter())
            .task {
                guard !AppWindows.shared.menuBarOn else { return }
                let open = openSettings
                (model.actions as? LiveActions)?.openSettingsHook = { open() }
            }
    }
}

/// The Accounts menu: open any account with ⌘1–9, or the selected one with ⌘O.
struct AccountsMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let selected = model.selection?.slug.flatMap { s in model.accounts.first { $0.id == s } }
        // Each item takes along the login reference its account has while the menu is drawn.
        let selectedReference = selected.flatMap { model.loginReference($0.id) }
        Button(selected?.primary == .logIn ? "Log In to Selected Account" : "Open Selected Account") {
            if let selected { model.perform(primaryIntent(selected), carrying: selectedReference) }
        }
        .keyboardShortcut("o", modifiers: .command)
        .disabled(selected == nil)
        Divider()
        ForEach(Array(model.accounts.enumerated()), id: \.element.id) { n, row in
            let reference = model.loginReference(row.id)
            let b = Button(row.primary == .open ? "Open \(row.name)" : "Log In to \(row.name)") { model.perform(primaryIntent(row), carrying: reference) }
            if n < 9 { b.keyboardShortcut(KeyEquivalent(Character("\(n + 1)")), modifiers: .command) } else { b }
        }
    }
}

/// Launching, quitting and reopening, and the Dock menu.
@MainActor
final class DeckDelegate: NSObject, NSApplicationDelegate {
    static weak var model: AppModel?
    /// Set by `DeckApp` before launch.
    static var menuBarOn = false
    static var menuBarAvailable = false
    /// The delegate SwiftUI made, for the "Show in menu bar" switch.
    static weak var current: DeckDelegate?
    /// macOS's notifications, when `NoticeGate` allows them.
    static var systemNotifier: SystemNotifier?
    private var menuBar: MenuBarController?
    private var showObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var launchedAtLogin = false
    /// Answers a quit once, however often it is asked while a change or a login is still ending.
    private lazy var quitGate = QuitGate()

    /// A second copy posts this to hand over to the first.
    private static var showNotice: Notification.Name? {
        Bundle.main.bundleIdentifier.flatMap { $0.isEmpty ? nil : Notification.Name("\($0).show") }
    }

    func applicationWillFinishLaunching(_ n: Notification) {
        // One copy at a time: a second copy brings the first forward and quits.
        if let id = Bundle.main.bundleIdentifier, let notice = Self.showNotice,
           let first = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { $0.processIdentifier != getpid() }) {
            DistributedNotificationCenter.default().postNotificationName(notice, object: nil, deliverImmediately: true)
            NSApp.yieldActivation(to: first)
            exit(0)
        }
        Self.current = self
        launchedAtLogin = LaunchRule.current()
        if let n = Self.systemNotifier {
            n.clicked = { keys, failed in
                Task { @MainActor in
                    guard let model = DeckDelegate.model else { return }
                    if model.input == nil { await model.refresh() }
                    MenuBarController.run(model.noticeTarget(keys: keys, failed: failed), model: model, windows: .shared)
                }
            }
            n.install()
        }
        // The Info.plist marks the app as menu-bar-only so nothing flashes in the Dock at login.
        if !Self.menuBarOn { NSApp.setActivationPolicy(.regular) }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        guard let model = Self.model else { return }
        let login = launchedAtLogin || LaunchRule.current()
        // `install.sh` starts the new copy in the menu bar too: no window, like a login launch.
        let noWindow = login || StartRule.startsInMenuBar(arguments: CommandLine.arguments)
        let windows = AppWindows.shared
        windows.model = model
        windows.available = Self.menuBarAvailable
        if let notice = Self.showNotice {
            showObserver = DistributedNotificationCenter.default().addObserver(forName: notice, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AppWindows.shared.showMain() }
            }
        }
        if Self.menuBarAvailable {
            windows.startObserving()
            if Self.menuBarOn { setMenuBar(true) }
            windows.update()
            if Self.menuBarOn && !noWindow { windows.showMain() }
        }
        // Plugin sync's timers stop while the Mac sleeps, so it looks again on wake. A login that was waiting is
        // told too.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DeckDelegate.model?.macWoke() }
        }
        if !model.deps.isDemo, GatewayRegistration.enabled {
            Task {
                _ = await GatewayClientConnection.perform(.init(.refreshModels, fields: ["onLaunch": "true", "includeActivity": "false"]))
            }
        }
        model.loginAtLaunch(login: login)
        Task { await model.start(deferCodex: Self.menuBarOn && noWindow) }
    }

    /// Adds or takes away the menu bar icon, at launch and from Settings.
    func setMenuBar(_ on: Bool) {
        guard Self.menuBarAvailable, let model = Self.model else { return }
        let windows = AppWindows.shared
        if on {
            guard menuBar == nil else { return }
            windows.menuBarOn = true
            ProcessInfo.processInfo.disableAutomaticTermination("Ornetic keeps running in the menu bar")
            for w in NSApp.windows where AppWindows.isMain(w) { windows.adopt(w) }
            let c = MenuBarController(model: model, windows: windows)
            c.install()
            menuBar = c
            windows.update()
        } else {
            guard let c = menuBar else { return }
            c.uninstall()
            menuBar = nil
            ProcessInfo.processInfo.enableAutomaticTermination("Ornetic keeps running in the menu bar")
            windows.menuBarTurnedOff()
        }
    }

    /// ⌘Q and "Quit Ornetic" quit for real, after any change being written has finished and any login has ended.
    /// Closing the last window without the menu bar icon comes through here too. The login is told at once.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = Self.model else { return .terminateNow }
        return model.quitReply(quitGate) { NSApp.reply(toApplicationShouldTerminate: true) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !AppWindows.shared.menuBarOn }

    /// A Dock click, or opening the app from Finder or Spotlight, with no window showing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard AppWindows.shared.menuBarOn else { return true }
        if !flag { AppWindows.shared.showMain() }
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        Self.model.map(Self.dockMenu)
    }

    /// The Dock menu: one item for each account, which opens it or logs it in.
    static func dockMenu(_ model: AppModel) -> NSMenu {
        let menu = NSMenu()
        for row in model.accounts {
            // The item takes along the login reference the account has while the menu is built.
            let reference = model.loginReference(row.id)
            let item = ClosureMenuItem(title: row.primary == .open ? "Open \(row.name)" : "Log In to \(row.name)") {
                model.perform(row.primary == .open ? .openAccount(slug: row.id) : .logIn(slug: row.id), carrying: reference)
            }
            menu.addItem(item)
        }
        return menu
    }

}

final class ClosureMenuItem: NSMenuItem {
    private let run: @MainActor () -> Void
    init(title: String, run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @MainActor @objc private func fire() { run() }
}
