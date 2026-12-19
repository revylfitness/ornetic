import AppKit
import SwiftUI
import ProfileKit
import DeckPresenter

/// Puts the login window on screen and takes it away again.
///
/// The window is an ordinary one: a title bar, a close button, and the login's sentences and buttons inside. Who
/// makes it and where it goes are handed in, so that a test can keep it off screen. When the person closes the
/// window, `closed` runs once. When the program closes it, `closed` does not run.
@MainActor
public final class AccountLoginWindowHost {
    private let makeWindow: @MainActor () -> NSWindow
    private let place: @MainActor (NSWindow) -> Void
    private var watcher: AccountLoginWindowCloseWatcher?

    /// What goes inside the window. It is asked for each time a window is shown, and may have nothing to give.
    public var content: (@MainActor () -> NSViewController?)?
    /// The window that is up, for the browser window to sit in front of. Nil when none is up.
    public private(set) var window: NSWindow?

    public init(makeWindow: @escaping @MainActor () -> NSWindow = { AccountLoginWindowHost.plainWindow() },
                place: @escaping @MainActor (NSWindow) -> Void = { AccountLoginWindowHost.centredInFront($0) }) {
        self.makeWindow = makeWindow
        self.place = place
    }

    /// An ordinary window with a title bar and a close button, not yet on screen.
    public static func plainWindow() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 260), styleMask: [.titled, .closable],
                 backing: .buffered, defer: true)
    }

    /// Centres the window and brings it to the front.
    public static func centredInFront(_ window: NSWindow) {
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    /// The login's view for this coordinator, ready to go into the window. The window follows its size.
    public static func controller(for coordinator: AccountLoginCoordinator) -> NSViewController {
        let made = NSHostingController(rootView: AccountLoginWindowView(coordinator: coordinator))
        made.sizingOptions = [.preferredContentSize]
        return made
    }

    /// Shows a new login window. A window that is still up stays until the new one is in its place, so that there
    /// is no moment without a login window; then it is taken away, without a word to its `closed`.
    public func show(title: String, closed: @escaping @MainActor () -> Void) {
        // The window that is up has nothing more to say from here on. It is closed at the end.
        let old = window
        watcher?.closed = nil
        old?.delegate = nil
        let made = makeWindow()
        // The inside goes in before the title, so that the title asked for is the one given last.
        if let inside = content?() { made.contentViewController = inside }
        made.title = title
        made.isRestorable = false
        made.isReleasedWhenClosed = false
        let watch = AccountLoginWindowCloseWatcher()
        watch.closed = { [weak self, weak made] in
            guard let self, let made, self.window === made else { return }
            made.delegate = nil
            self.window = nil
            self.watcher = nil
            closed()
        }
        made.delegate = watch
        watcher = watch
        window = made
        place(made)
        if let old, old !== made { old.close() }
    }

    /// Takes the window away. Its `closed` does not run, because the person did not close it.
    public func close() {
        guard let shown = window else { return }
        watcher?.closed = nil
        shown.delegate = nil
        window = nil
        watcher = nil
        shown.close()
    }
}

/// Hears the window say it is closing, and passes that on once.
@MainActor
private final class AccountLoginWindowCloseWatcher: NSObject, NSWindowDelegate {
    var closed: (@MainActor () -> Void)?

    func windowWillClose(_ notification: Notification) {
        let job = closed
        closed = nil
        job?()
    }
}

/// The inside of the login window: the coordinator's sentences, the one-time code, and the buttons it allows.
///
/// Every sentence and every button title comes from the coordinator's window value. The code is shown and kept
/// nowhere else: it cannot be selected, and there is no button that copies it.
public struct AccountLoginWindowView: View {
    /// One piece of text in the window.
    public struct Row: Identifiable, Equatable {
        public enum Kind: Equatable {
            case line
            /// The one-time code. Its characters are asked for only where the text is drawn.
            case code(AccountLoginCode)
            case hint
            case result
            case state
        }

        /// The accessibility identifier, which is also what tells the rows apart.
        public var id: String
        /// The sentence. Empty for the code.
        public var text: String
        public var kind: Kind
    }

    let coordinator: AccountLoginCoordinator

    public init(coordinator: AccountLoginCoordinator) {
        self.coordinator = coordinator
    }

    /// What the window shows, from top to bottom. During an attempt: the sentences, the code between its two
    /// sentences if there is one, and the hint. Once the attempt has ended: the result and the state, nothing else.
    public static func rows(_ shown: AccountLoginWindow) -> [Row] {
        if let end = shown.end {
            return [Row(id: "login.window.result", text: end.result, kind: .result),
                    Row(id: "login.window.state", text: end.stateLine, kind: .state)]
        }
        var out = shown.lines.enumerated().map { Row(id: "login.window.line.\($0.offset)", text: $0.element, kind: .line) }
        if let code = shown.code, let around = shown.codeLines {
            out.append(Row(id: "login.window.code.before", text: around.before, kind: .line))
            out.append(Row(id: "login.window.code", text: "", kind: .code(code)))
            out.append(Row(id: "login.window.code.after", text: around.after, kind: .line))
        }
        if let hint = shown.hint { out.append(Row(id: "login.window.hint", text: hint, kind: .hint)) }
        return out
    }

    public static func identifier(_ button: AccountLoginWindow.Button) -> String {
        switch button {
        case .cancel: "login.window.button.cancel"
        case .openTerminal: "login.window.button.terminal"
        case .close: "login.window.button.close"
        case .tryAgain: "login.window.button.tryAgain"
        }
    }

    /// What a button does. The two that start something hand back the account the window was drawn for.
    @MainActor
    public static func press(_ button: AccountLoginWindow.Button, in shown: AccountLoginWindow,
                             _ coordinator: AccountLoginCoordinator) {
        switch button {
        case .cancel: coordinator.cancel()
        case .openTerminal: coordinator.press(.windowTerminal, reference: shown.reference, name: shown.name)
        case .close: coordinator.close()
        case .tryAgain: coordinator.press(.tryAgain, reference: shown.reference, name: shown.name)
        }
    }

    public var body: some View {
        if let shown = coordinator.window {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Self.rows(shown)) { row in
                    text(row).accessibilityIdentifier(row.id)
                }
                HStack(spacing: 8) {
                    Spacer()
                    ForEach(Array(shown.buttons.enumerated()), id: \.offset) { _, button in
                        Button(button.title) { Self.press(button, in: shown, coordinator) }
                            .accessibilityIdentifier(Self.identifier(button))
                    }
                }
            }
            .padding(20)
            .frame(width: 460, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func text(_ row: Row) -> some View {
        switch row.kind {
        case .line:
            Text(row.text).fixedSize(horizontal: false, vertical: true)
        case .code(let code):
            Text(code.shown())
                .font(.system(size: 28, weight: .semibold, design: .monospaced))
                .textSelection(.disabled)
        case .hint:
            Text(row.text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .result:
            Text(row.text).font(.headline).fixedSize(horizontal: false, vertical: true)
        case .state:
            Text(row.text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
