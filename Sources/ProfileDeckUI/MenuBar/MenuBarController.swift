import AppKit
import SwiftUI
import Observation
import ProfileKit
import DeckPresenter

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
    private var shownDot: Bool?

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

    private func rebuild(_ m: MenuBarModel) {
        guard m != built else { return }
        built = m
        menu.removeAllItems()
        for i in MenuBuilder.items(m, target: self, action: #selector(fire(_:))) { menu.addItem(i) }
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) { built = nil; rebuild(model.menuBar) }

    func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
        windows.menuOpen = true
        model.menuOpened()
    }

    func menuDidClose(_ menu: NSMenu) {
        isOpen = false
        windows.menuOpen = false
        model.menuClosed()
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
        Self.run(action, model: model, windows: windows)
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
