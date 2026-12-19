import AppKit
import SwiftUI
import Observation
import ProfileKit
import DeckPresenter
import GatewayControl
import GatewayCore

/// The menu bar icon and its menu. This is the only place a status item is made, and the app delegate makes one
/// only when `MenuBarGate` allows it, so tests, the demo, `uitest` and `snapshot` never get one.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    /// How many status items were ever made (the UI test checks it stays at 0).
    private(set) static var statusItemsCreated = 0

    private let model: AppModel
    private let windows: AppWindows
    private var item: NSStatusItem?
    private let menu = NSMenu()
    private var isOpen = false
    private var built: MenuBarModel?
    private var builtGatewayKey: String?
    private var shownDot: Bool?
    private var gatewayState: ControlSnapshot?
    private var gatewayBusy = false
    private var gatewayFetchingQuotas = false

    init(model: AppModel, windows: AppWindows) {
        self.model = model
        self.windows = windows
    }

    func install() {
        guard item == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        Self.statusItemsCreated += 1
        let carrier = NSHostingView(rootView: MenuCarrier())
        carrier.frame = .zero
        item.button?.addSubview(carrier)
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        self.item = item
        follow()
        refreshGateway(fetchQuotasIfStale: false)
    }

    /// "Show in menu bar" turned off.
    func uninstall() {
        guard let item else { return }
        if isOpen { menu.cancelTracking() }
        NSStatusBar.system.removeStatusItem(item)
        self.item = nil
    }

    /// Keeps the icon's dot and label, and the menu while it's open, in step with the model.
    private func follow() {
        let m = withObservationTracking { model.menuBar } onChange: { [weak self] in
            Task { @MainActor in self?.follow() }
        }
        if shownDot != m.dot {
            shownDot = m.dot
            item?.button?.image = MenuBuilder.statusIcon(dot: m.dot)
        }
        item?.button?.setAccessibilityLabel(m.accessibilityLabel)
        if isOpen { rebuild(m) }
    }

    private var gatewayKey: String {
        guard let gw = gatewayState, gw.configured else { return "none" }
        let q = gw.quotas.map { "\($0.id):\(Int($0.fetchedAt.timeIntervalSince1970)):\($0.error ?? "")" }.joined(separator: ",")
        let c = gw.cooldowns.count + gw.modelCooldowns.values.reduce(0) { $0 + $1.count }
        return "\(gw.state)|\(gw.runningPort ?? -1)|\(gw.revision)|\(c)|\(gatewayBusy)|\(gatewayFetchingQuotas)|\(q)"
    }

    private func rebuild(_ m: MenuBarModel) {
        let gwKey = gatewayKey
        guard m != built || gwKey != builtGatewayKey else { return }
        built = m
        builtGatewayKey = gwKey
        menu.removeAllItems()
        let model = model
        var items = MenuBuilder.items(m, target: self, action: #selector(fire(_:)), reference: { model.loginReference($0) })
        if let gw = gatewayState, gw.configured {
            let gwItems = MenuBuilder.gatewayItems(gw, busy: gatewayBusy, fetchingQuotas: gatewayFetchingQuotas, target: self, action: #selector(fireGateway(_:)))
            if !gwItems.isEmpty {
                let insertAt = items.firstIndex(where: \.isSectionHeader) ?? max(0, items.count - 4)
                var block = gwItems
                block.append(.separator())
                if insertAt > 0 && !items[insertAt - 1].isSeparatorItem {
                    block.insert(.separator(), at: 0)
                }
                items.insert(contentsOf: block, at: insertAt)
            }
        }
        for i in items { menu.addItem(i) }
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) { built = nil; builtGatewayKey = nil; rebuild(model.menuBar) }

    func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
        windows.menuOpen = true
        model.menuOpened()
        refreshGateway(fetchQuotasIfStale: true)
    }

    func menuDidClose(_ menu: NSMenu) {
        isOpen = false
        windows.menuOpen = false
        model.menuClosed()
    }

    private func refreshGateway(fetchQuotasIfStale: Bool) {
        guard !model.deps.isDemo, GatewayRegistration.enabled else { return }
        Task { @MainActor [weak self] in
            let reply = await GatewayClientConnection.perform(.init(.status, fields: ["includeActivity": "false"]))
            guard let self, let snap = reply.snapshot else { return }
            self.gatewayState = snap
            if self.isOpen { self.rebuild(self.model.menuBar) }
            guard fetchQuotasIfStale, snap.configured, !self.gatewayFetchingQuotas else { return }
            let newest = snap.quotas.map(\.fetchedAt).max()
            let stale = newest.map { Date().timeIntervalSince($0) >= 600 } ?? true
            let hasSource = snap.accounts.contains { $0.enabled && [.claude, .codex, .antigravity].contains($0.provider) }
                || self.model.accounts.contains { self.model.identity($0.id)?.isAntigravity == true }
            if stale && hasSource {
                self.fetchGatewayQuotas()
            }
        }
    }

    private func fetchGatewayQuotas() {
        guard !gatewayFetchingQuotas else { return }
        gatewayFetchingQuotas = true
        if isOpen { rebuild(model.menuBar) }
        Task { @MainActor [weak self] in
            let reply = await GatewayClientConnection.perform(.init(.fetchQuotas))
            guard let self else { return }
            self.gatewayFetchingQuotas = false
            if let snap = reply.snapshot { self.gatewayState = snap }
            if self.isOpen { self.rebuild(self.model.menuBar) }
        }
    }

    @objc func fireGateway(_ sender: NSMenuItem) {
        guard let act = (sender as? GatewayMenuItem)?.gatewayAction else { return }
        switch act {
        case .open:
            windows.showMain(at: .localAPI)
        case .toggle:
            guard !gatewayBusy, let gw = gatewayState, gw.configured else { return }
            let verb: ControlVerb = gw.runningPort != nil ? .stop : .start
            let rev = gw.revision
            gatewayBusy = true
            if isOpen { rebuild(model.menuBar) }
            Task { @MainActor [weak self] in
                let reply = await GatewayClientConnection.perform(.init(verb, revision: rev))
                guard let self else { return }
                self.gatewayBusy = false
                if let snap = reply.snapshot { self.gatewayState = snap }
                if self.isOpen { self.rebuild(self.model.menuBar) }
            }
        case .refreshQuotas:
            fetchGatewayQuotas()
        }
    }

    // MARK: Clicks

    /// Looks the item's key up in a model made from fresh data, so a menu left open never runs something that's no
    /// longer offered. A fix runs straight away, without bringing a window forward.
    @objc func fire(_ sender: NSMenuItem) {
        guard let key = (sender as? KeyedMenuItem)?.key else { return }
        let m = model.menuBar
        guard let action = m.action(for: key), m.isEnabled(action) else { return }
        if action.isFix {
            let model = model
            Task { await model.menuFix(key) }
            return
        }
        if Self.logIn(action, from: sender, model: model) { return }
        Self.run(action, model: model, windows: windows)
    }

    /// A Log In from the menu goes with the reference its item was made with, not with one looked up now. False
    /// when the action is something else, and then nothing was done.
    static func logIn(_ action: MenuAction, from sender: NSMenuItem, model: AppModel) -> Bool {
        guard case .perform(.logIn(let slug)) = action else { return false }
        model.logIn(slug, reference: (sender as? KeyedMenuItem)?.reference)
        return true
    }

    static func run(_ action: MenuAction, model: AppModel, windows: AppWindows) {
        switch action {
        case .show(let item): windows.showMain(at: item)
        case .settings: windows.showSettings()
        case .quit: NSApp.terminate(nil)
        case .perform(.history):
            model.settingsTab = .history
            windows.showSettings()
        case .perform(let intent):
            if action.needsWindow { windows.showMain() }
            model.perform(intent)
        case .decide, .update, .useShared, .keepSeparate, .undo:
            // Fixes go through `AppModel.menuFix` with their key; without one, the window is where they're offered.
            windows.showMain()
        }
    }
}
