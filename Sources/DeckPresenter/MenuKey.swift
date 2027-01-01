import ProfileKit

/// What a menu item carries. Nothing else is kept from when the menu was built: a click looks its key up in a model
/// made from fresh data, so a stale menu can never run something that's no longer offered.
public enum MenuKey: Hashable, Sendable {
    case result
    case undo
    /// A problem's heading.
    case heading(problem: String)
    /// One of a problem's buttons, by its title.
    case button(problem: String, title: String)
    case more
    case row(String)
    case open
    case settings
    case quit
}

extension MenuBarModel {
    /// What the item with this key does now, or nil when it's no longer offered.
    public func action(for key: MenuKey) -> MenuAction? {
        switch key {
        case .result: return nil
        case .undo: return undo == nil ? nil : .undo
        case .heading(let id):
            return allProblems.first { $0.id == id }.map { $0.headingAction ?? $0.target }
        case .button(let id, let title):
            return allProblems.first { $0.id == id }?.buttons.first { $0.title == title }?.action
        case .more: return .show(nil)
        case .row(let slug): return (claudeRows + codexRows + grokRows + antigravityRows).first { $0.id == slug }?.action
        case .open: return .show(nil)
        case .settings: return .settings
        case .quit: return .quit
        }
    }

    /// Whether the item can be clicked now: fixes wait while something else is going on.
    public func isEnabled(_ action: MenuAction) -> Bool { !action.isFix || fixesEnabled }
}

extension MenuAction {
    /// Whether it brings the main window forward. Fixes apply where they are, opening an account runs in
    /// Terminal, Settings has its own window and Quit quits. A Log In press needs no window of its own either: a
    /// login runs in its own window or in Terminal, and a warning or a refusal brings the main window forward
    /// when it comes. Everything else happens in the main window.
    public var needsWindow: Bool {
        if isFix { return false }
        switch self {
        case .perform(.openAccount), .perform(.logIn), .perform(.history), .settings, .quit: return false
        default: return true
        }
    }
}
