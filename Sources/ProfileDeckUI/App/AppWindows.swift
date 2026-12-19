import AppKit
import SwiftUI
import ProfileKit
import DeckPresenter

/// Ornetic's windows while it lives in the menu bar: closing the main window only hides it, every way back
/// goes through `showMain`, and one function sets the Dock icon from what's on screen.
@MainActor
final class AppWindows {
    static let shared = AppWindows()

    /// Whether the menu bar icon is on. Without it nothing here changes how the app behaves.
    var menuBarOn = false
    /// Whether it can be turned on at all (`MenuBarGate`): the main window is then always watched, so the
    /// "Show in menu bar" switch works without a restart.
    var available = false
    weak var model: AppModel?
    /// The open sessions are read only while a window or the menu is showing.
    let sessionGate = SessionGate()
    /// Whether the menu bar's menu is open.
    var menuOpen = false { didSet { if menuOpen != oldValue { update() } } }

    /// SwiftUI's own window actions, handed over by the carrier inside the menu bar icon.
    private var openMain: (() -> Void)?
    private var openSettingsAction: (() -> Void)?
    private var pendingShow = false
    private var pendingSettings = false
    /// A window was asked for and may not be on screen yet: it counts as showing until then.
    private var openingUntil: Date?
    private var interceptors: [ObjectIdentifier: CloseInterceptor] = [:]
    private var observers: [NSObjectProtocol] = []
    private var fallbackCarrier: NSWindow?

    static func isMain(_ w: NSWindow) -> Bool { w.identifier?.rawValue.hasPrefix("main") == true }
    private var mains: [NSWindow] { NSApp.windows.filter(Self.isMain) }
    /// Titled windows on screen or minimised: the main window, Settings or a sheet.
    private var windowsShowing: Bool {
        NSApp.windows.contains { $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized) }
    }

    /// A Ornetic window is in front: the app is active and one of its titled windows is on screen.
    var windowInFront: Bool {
        NSApp.isActive && NSApp.windows.contains {
            $0.styleMask.contains(.titled) && $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible)
        }
    }

    // MARK: Ways back

    /// The carrier appeared: from now on windows open through SwiftUI.
    func carrierReady(openMain: @escaping () -> Void, openSettings: @escaping () -> Void) {
        self.openMain = openMain
        openSettingsAction = openSettings
        (model?.actions as? LiveActions)?.openSettingsHook = { [weak self] in self?.showSettings() }
        if pendingShow { pendingShow = false; showMain() }
        if pendingSettings { pendingSettings = false; showSettings() }
    }

    /// The main window's view reports its window as soon as it has one.
    func adopt(_ w: NSWindow) {
        guard available, Self.isMain(w), interceptors[ObjectIdentifier(w)] == nil else { return }
        let i = CloseInterceptor(original: w.delegate)
        interceptors[ObjectIdentifier(w)] = i
        w.delegate = i
    }

    /// Brings the main window forward, ready to type into, optionally on a page or an account.
    func showMain(at item: SidebarItem? = nil) {
        if let item { model?.go(.item(item)) }
        opening()
        if let w = mains.first {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
        } else if let open = openMain {
            open()
        } else {
            pendingShow = true
            startFallbackCarrier()
        }
        update()
        recheck { $0.mains.first?.makeKeyAndOrderFront(nil) }
    }

    func showSettings() {
        opening()
        if let open = openSettingsAction {
            open()
        } else {
            pendingSettings = true
            startFallbackCarrier()
        }
        update()
        recheck { _ in }
    }

    /// Brings another window of the app's to the front, centred and ready to type into, in the same order as the
    /// main window: the Dock icon, the app, then the window. A press in the menu bar's menu leaves the app in the
    /// background, where a window that is only ordered to the front opens behind other apps' windows and takes
    /// no keys.
    func showInFront(_ window: NSWindow) {
        opening()
        window.center()
        window.makeKeyAndOrderFront(nil)
        update()
        // A window that was closed in the meantime stays closed.
        recheck { [weak window] _ in if let window, window.isVisible { window.makeKeyAndOrderFront(nil) } }
    }

    /// The order that works (C6): the Dock icon first, then bring the app forward, then the window.
    private func opening() {
        openingUntil = Date().addingTimeInterval(1)
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.activate()
    }

    /// macOS sometimes doesn't bring the app forward the first time: try again a moment later, and settle the
    /// Dock icon once the window has had time to appear.
    private func recheck(_ again: @escaping @MainActor (AppWindows) -> Void) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self else { return }
            if !NSApp.isActive { NSApp.activate(); again(self) }
            try? await Task.sleep(for: .milliseconds(800))
            self.update()
        }
    }

    /// "Show in menu bar" turned off: the Dock icon stays, and the window comes back so the app isn't left with
    /// nothing on screen.
    func menuBarTurnedOff() {
        menuBarOn = false
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        if !mains.contains(where: { $0.isVisible || $0.isMiniaturized }) { showMain() }
        update()
    }

    // MARK: The Dock icon

    /// One function for the Dock icon, the background checks and the open-sessions gate.
    func update() {
        let shown = windowsShowing || (openingUntil.map { Date() < $0 } ?? false)
        if menuBarOn {
            let want = DockRule.policy(menuBarOn: true, windowsShowing: shown)
            if NSApp.activationPolicy() != want { NSApp.setActivationPolicy(want) }
        }
        sessionGate.isOpen = !menuBarOn || shown || menuOpen
        model?.windowShowing(!menuBarOn || shown)
    }

    func startObserving() {
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification, NSWindow.didBecomeKeyNotification,
        ]
        for name in names {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                // After the window has finished changing.
                DispatchQueue.main.async { MainActor.assumeIsolated { AppWindows.shared.update() } }
            })
        }
    }

    /// If macOS hides the menu bar icon, the carrier inside it may never appear. Then it lives in a window that is
    /// never seen and takes no clicks.
    private func startFallbackCarrier() {
        guard fallbackCarrier == nil else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, self.openMain == nil, self.fallbackCarrier == nil else { return }
            let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1, height: 1), styleMask: .borderless, backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.alphaValue = 0
            w.ignoresMouseEvents = true
            w.hidesOnDeactivate = false
            w.collectionBehavior = [.transient, .ignoresCycle]
            w.contentView = NSHostingView(rootView: MenuCarrier())
            w.orderFrontRegardless()
            self.fallbackCarrier = w
        }
    }
}

/// Stands in front of SwiftUI's own window delegate. While the menu bar icon is on, closing hides the window, so
/// it comes back with its page, Back list and ⌘Z history. Everything else goes to SwiftUI's delegate.
@MainActor
final class CloseInterceptor: NSObject, NSWindowDelegate {
    nonisolated(unsafe) let original: NSWindowDelegate?
    init(original: NSWindowDelegate?) { self.original = original }

    nonisolated override func responds(to sel: Selector!) -> Bool {
        super.responds(to: sel) || (original?.responds(to: sel) ?? false)
    }
    nonisolated override func forwardingTarget(for sel: Selector!) -> Any? {
        (original?.responds(to: sel) ?? false) ? original : nil
    }
    func windowShouldClose(_ w: NSWindow) -> Bool {
        guard AppWindows.shared.menuBarOn else { return original?.windowShouldClose?(w) ?? true }
        w.orderOut(nil)
        AppWindows.shared.update()
        return false
    }
}

/// Reports the main window to `AppWindows` as soon as SwiftUI has made it.
struct WindowAdopter: NSViewRepresentable {
    final class V: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let w = window { AppWindows.shared.adopt(w) }
        }
    }
    func makeNSView(context: Context) -> V { V() }
    func updateNSView(_ v: V, context: Context) {}
}

/// Sits, invisible, inside the menu bar icon and hands over SwiftUI's `openWindow` and `openSettings`.
struct MenuCarrier: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onAppear {
                let ow = openWindow, os = openSettings
                AppWindows.shared.carrierReady(openMain: { ow(id: "main") }, openSettings: { os() })
            }
    }
}
