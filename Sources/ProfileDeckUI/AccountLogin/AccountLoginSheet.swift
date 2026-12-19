import SwiftUI
import ProfileKit
import DeckPresenter

/// One warning is told from another by the account it is about, by what it warns of and by the name it shows. A
/// sheet on screen is taken away and put up again when any of the three changes.
extension AccountLoginSheet: Identifiable {
    public struct ID: Hashable, Sendable {
        let reference: AccountRef
        let warning: AccountLoginWarning
        let name: String
    }

    public var id: ID { ID(reference: reference, warning: warning, name: name) }
}

/// The warning sheet a Log In press can get instead of a login. It says which account the press was for and why
/// nothing has been started, and it offers two things: go on in Terminal, or leave it.
///
/// The sheet draws the warning it was made with and holds no state of its own. Both buttons only tell the
/// coordinator, which decides again for "Open Terminal" and takes its warning away for "Cancel". The buttons stay
/// usable while the coordinator is deciding, so Cancel still closes the sheet then.
public struct AccountLoginSheetView: View {
    /// What the person can choose.
    public enum Choice: Sendable, Equatable, CaseIterable { case openTerminal, cancel }

    let shown: AccountLoginSheet
    let coordinator: AccountLoginCoordinator

    public init(_ shown: AccountLoginSheet, coordinator: AccountLoginCoordinator) {
        self.shown = shown
        self.coordinator = coordinator
    }

    /// The identifier of the title line.
    public static let titleIdentifier = "login.sheet.title"
    /// The identifier of the warning's sentence.
    public static let textIdentifier = "login.sheet.text"
    /// The buttons, in the order they are drawn.
    public static let choices: [Choice] = [.openTerminal, .cancel]
    /// The button Return presses. A warning never goes on by a stray key.
    public static let defaultChoice = Choice.cancel

    /// The title line: the account the press was for.
    public static func title(_ shown: AccountLoginSheet) -> String { AccountLoginText.title(shown.name) }

    public static func title(_ choice: Choice) -> String {
        switch choice {
        case .openTerminal: AccountLoginText.openTerminal
        case .cancel: AccountLoginText.cancel
        }
    }

    public static func identifier(_ choice: Choice) -> String {
        switch choice {
        case .openTerminal: "login.sheet.button.terminal"
        case .cancel: "login.sheet.button.cancel"
        }
    }

    /// What a button does. "Open Terminal" is a press of its own, for the account the warning was shown for, and
    /// the coordinator decides it afresh. "Cancel" takes the warning away and starts nothing.
    @MainActor
    public static func press(_ choice: Choice, in shown: AccountLoginSheet, _ coordinator: AccountLoginCoordinator) {
        switch choice {
        case .openTerminal: coordinator.press(.sheetTerminal, reference: shown.reference, name: shown.name)
        case .cancel: coordinator.cancelSheet()
        }
    }

    /// What the main window shows of the coordinator's warning. While that window has something else up, the
    /// warning waits and nothing is shown, so whatever is open there is left alone.
    public static func presented(_ sheet: AccountLoginSheet?, mainWindowBusy: Bool) -> AccountLoginSheet? {
        mainWindowBusy ? nil : sheet
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(Self.title(shown)).font(.title2.weight(.semibold))
                .padding([.horizontal, .top], 20).padding(.bottom, 10)
                .accessibilityIdentifier(Self.titleIdentifier)
            Text(shown.text)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20).padding(.bottom, 16)
                .accessibilityIdentifier(Self.textIdentifier)
            Divider()
            HStack {
                Spacer()
                ForEach(Self.choices, id: \.self) { choice in
                    Button(Self.title(choice)) { Self.press(choice, in: shown, coordinator) }
                        .keyboardShortcut(choice == Self.defaultChoice ? .defaultAction : nil)
                        .accessibilityIdentifier(Self.identifier(choice))
                }
            }
            .padding(16)
        }
        .frame(width: 420, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(EscapeKey { Self.press(.cancel, in: shown, coordinator) })
    }
}

/// Lets Escape do what Cancel does. A button takes one key only, and Cancel has Return, so a second button that
/// nobody can see or reach takes Escape. It is left out of what VoiceOver reads.
private struct EscapeKey: View {
    let action: @MainActor () -> Void

    var body: some View {
        Button("", action: action)
            .keyboardShortcut(.cancelAction)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }
}
