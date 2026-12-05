import SwiftUI
import AppKit
import ProfileKit
import DeckPresenter

/// The window's right column: the page for whatever the sidebar (or a row) opened, with Back and Forward.
struct DetailView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.input == nil {
                ProgressView("Looking at your accounts…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                switch model.place {
                case .item(.localAPI): GatewayPage(isDemo: model.deps.isDemo)
                case .item(.page(.servers)): ServersPage()
                case .item(.page(.plugins)): PluginsPage()
                case .item(.page(let page)): SharedPage(page: page).id(page)
                case .item(.account(let slug)): AccountPage(slug: slug).id(slug)
                case .server(let name): ServerPage(name: name).id(name)
                }
            }
        }
        .formStyle(.grouped)
        .modifier(HardTop())
        // The first card starts 12pt under the toolbar's line, as in Settings.
        .contentMargins(.top, -8, for: .scrollContent)
        // A page that opens with its name in a card doesn't repeat it in the toolbar; a server's page has no card.
        .toolbar(removing: model.place.isServer ? nil : .title)
        .navigationTitle(model.title)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { model.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!model.canGoBack)
                    .help("Back (⌘[)")
                    .accessibilityLabel("Back")
                    .accessibilityIdentifier("nav.back")
                Button { model.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!model.canGoForward)
                    .help("Forward (⌘])")
                    .accessibilityLabel("Forward")
                    .accessibilityIdentifier("nav.forward")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let note = model.result { ResultBar(note: note) }
        }
    }
}

extension Place {
    var isServer: Bool { if case .server = self { true } else { false } }
}

/// A plain line under the toolbar where the page scrolls beneath it, instead of a soft fade.
struct HardTop: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) { content.scrollEdgeEffectStyle(.hard, for: .top) } else { content }
    }
}

/// What a change that touched several accounts did, with Undo. Goes away after a few seconds.
struct ResultBar: View {
    @Environment(AppModel.self) private var model
    var note: ResultNote

    var body: some View {
        HStack(spacing: 10) {
            Text(note.text).lineLimit(2).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("result.text")
            Spacer(minLength: 8)
            Button("Undo") { Task { await model.undoResult() } }
                .disabled(model.busy)
                .accessibilityIdentifier("result.undo")
            Button { model.dismissResult() } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Dismiss")
                .accessibilityLabel("Dismiss")
                .accessibilityIdentifier("result.close")
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .task(id: note.planId) {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { model.dismissResult() }
        }
    }
}

/// Keeps the window the way System Settings keeps its own: a sidebar that can't be dragged or hidden, and no
/// full screen. SwiftUI has no setting for either, so this reaches the split view behind `NavigationSplitView`.
struct WindowSetup: NSViewRepresentable {
    /// Settings' own sizes.
    static let windowWidth: CGFloat = 740
    static let sidebarWidth: CGFloat = 232

    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ view: NSView, context: Context) { (view as? Probe)?.apply() }

    final class Probe: NSView {
        private var watching: NSObjectProtocol?
        private weak var split: NSSplitView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let watching { NotificationCenter.default.removeObserver(watching) }
            watching = nil
            split = nil
            guard let window else { return }
            // SwiftUI puts its own settings back when the page changes, so these are kept after every update.
            watching = NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            }
            apply()
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        /// Runs after every window update, so it changes nothing that is already right.
        func apply() {
            guard let window else { return }
            if !window.collectionBehavior.contains(.fullScreenNone) {
                window.collectionBehavior.remove(.fullScreenPrimary)
                window.collectionBehavior.insert(.fullScreenNone)
            }
            if split?.window !== window { split = Self.splitView(in: window.contentView) }
            guard let split, let controller = split.delegate as? NSSplitViewController,
                  let sidebar = controller.splitViewItems.first, controller.splitViewItems.count > 1 else { return }
            if sidebar.minimumThickness != WindowSetup.sidebarWidth || sidebar.maximumThickness != WindowSetup.sidebarWidth {
                sidebar.minimumThickness = WindowSetup.sidebarWidth
                sidebar.maximumThickness = WindowSetup.sidebarWidth
            }
            // Settings draws no line down the sidebar's edge.
            for v in split.subviews where !v.isHidden && NSStringFromClass(type(of: v)) == "NSSplitDividerView" { v.isHidden = true }
            if sidebar.canCollapse { sidebar.canCollapse = false }
            if sidebar.isCollapsed { sidebar.isCollapsed = false }
        }

        static func splitView(in view: NSView?) -> NSSplitView? {
            guard let view else { return nil }
            if let s = view as? NSSplitView { return s }
            for sub in view.subviews { if let s = splitView(in: sub) { return s } }
            return nil
        }
    }
}
