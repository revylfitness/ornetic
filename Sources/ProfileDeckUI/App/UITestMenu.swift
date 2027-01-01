import AppKit
import ProfileKit
import DeckPresenter

/// The menu bar's menu, checked the way AppKit gets it: the items `MenuBuilder` makes from each scenario's data,
/// in a plain `NSMenu`. No menu bar icon is ever made here.
extension UITest {
    final class Sink: NSObject { @objc func fire(_ sender: Any?) {} }

    static func checkMenu(_ h: Harness) {
        guard let input = h.model.input else { return }
        let sink = Sink()
        let fire = #selector(Sink.fire(_:))
        let ignore = h.names
        let first = input.visible.first?.slug
        let states: [(String, MenuBarState)] = [
            ("idle", MenuBarState()),
            ("blocked", .init(busy: .blocked)),
            ("updating", .init(busy: .updating(first))),
            ("result and Undo", .init(result: .failed("Add to All Accounts", reason: "It couldn't be saved"),
                                      undo: MenuUndo(button: "Add to All Accounts", subtitle: "notion", kind: .change(planId: "p1")))),
            ("Undo while busy", .init(busy: .updating(nil), undo: MenuUndo(button: "Leave As Is", subtitle: "notion", kind: .change(planId: "p2")))),
        ]
        for (name, st) in states {
            let m = Presenter.menuBar(input, state: st)
            checkItems(h, m, MenuBuilder.items(m, target: sink, action: fire), "menu (\(name))", target: sink, action: fire, ignore: ignore)
        }
        // Before the first scan.
        let empty = Presenter.menuBar(nil)
        let items = MenuBuilder.items(empty, target: sink, action: fire)
        checkItems(h, empty, items, "menu before the first scan", target: sink, action: fire, ignore: ignore)
        h.check(items.first?.title == "Checking…" && items.first?.isEnabled == false, "before the first scan the menu should start with a grey Checking…")
        h.check(items.filter { $0.isSectionHeader }.map(\.title) == ["Accounts"], "before the first scan the menu should show one Accounts heading")

        // The icon and its label.
        let m = h.model.menuBar
        let plain = MenuBuilder.statusIcon(dot: false), dotted = MenuBuilder.statusIcon(dot: true)
        h.check(plain.isTemplate && dotted.isTemplate, "the menu bar icon must be a template image")
        h.check(plain.tiffRepresentation != dotted.tiffRepresentation, "the icon looks the same with and without the dot")
        h.check(plain.size.height <= 22 && dotted.size.height <= 22 && plain.size.width > 0, "the menu bar icon is \(dotted.size), too tall")
        h.check(m.dot == !m.allProblems.isEmpty, "the dot doesn't match the problems")
        h.check(m.accessibilityLabel == "Ornetic" ? !m.dot : m.accessibilityLabel.hasPrefix("Ornetic, "),
                "VoiceOver reads the icon as “\(m.accessibilityLabel)”")
        let dim = MenuBuilder.monogram("Work", dim: true), lit = MenuBuilder.monogram("Work")
        h.check(dim.size == NSSize(width: 22, height: 22) && dim.tiffRepresentation != lit.tiffRepresentation, "a logged-out row's picture isn't fainter")
    }

    private static func checkItems(_ h: Harness, _ m: MenuBarModel, _ items: [NSMenuItem], _ where_: String,
                                   target: AnyObject, action: Selector, ignore: [String]) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for i in items { menu.addItem(i) }
        h.check(menu.items.count == items.count && !items.isEmpty, "\(where_): the menu has \(menu.items.count) items")

        // Separators: never first, never two in a row.
        h.check(items.first?.isSeparatorItem == false, "\(where_): starts with a separator")
        h.check(!zip(items, items.dropFirst()).contains { $0.isSeparatorItem && $1.isSeparatorItem }, "\(where_): two separators in a row")

        // The app's own items, at the bottom.
        let tail = Array(items.suffix(4))
        h.check(tail.count == 4 && tail[2].isSeparatorItem, "\(where_): Quit isn't set apart at the bottom")
        if tail.count == 4 {
            h.check(tail[0].title == MenuBarModel.openTitle && tail[0].keyEquivalent.isEmpty && tail[0].isEnabled, "\(where_): no Open Ornetic")
            h.check(tail[1].title == MenuBarModel.settingsTitle && tail[1].keyEquivalent == "," && tail[1].keyEquivalentModifierMask == .command,
                    "\(where_): Settings… should be ⌘,")
            h.check(tail[3].title == MenuBarModel.quitTitle && tail[3].keyEquivalent == "q" && tail[3].keyEquivalentModifierMask == .command,
                    "\(where_): Quit should be ⌘Q")
        }

        // Every item either carries a key that the same model still knows, or is grey and does nothing.
        for i in items where !i.isSeparatorItem && !i.isSectionHeader {
            if let key = (i as? KeyedMenuItem)?.key {
                let a = m.action(for: key)
                h.check(a != nil, "\(where_): “\(i.title)” has a key the menu doesn't know")
                h.check(i.target === target && i.action == action, "\(where_): “\(i.title)” doesn't reach the click handler")
                if let a { h.check(i.isEnabled == m.isEnabled(a), "\(where_): “\(i.title)” is \(i.isEnabled ? "on" : "off")") }
            } else {
                h.check(!i.isEnabled && i.action == nil, "\(where_): “\(i.title)” looks clickable but does nothing")
            }
            for t in [i.title, i.subtitle, i.toolTip].compactMap({ $0 }) {
                if let w = Copy.bannedWord(in: t, ignoring: ignore) { h.fail("\(where_): “\(t)” uses “\(w)”") } else { UITest.passes += 1 }
            }
        }
        let keyed = items.compactMap { $0 as? KeyedMenuItem }
        func item(_ k: MenuKey) -> KeyedMenuItem? { keyed.first { $0.key == k } }

        // The top lines.
        var top: [String] = []
        if let r = m.result { top.append(r.title) }
        if let u = m.undo { top.append(u.title) }
        if let b = m.busyLine { top.append(b) }
        h.check(items.prefix(top.count).map(\.title) == top, "\(where_): the top lines are \(items.prefix(top.count).map(\.title)), not \(top)")
        if let r = m.result {
            h.check(items.first?.isEnabled == false && items.first?.subtitle == r.subtitle, "\(where_): the result line should be grey with its reason")
        }
        if let u = m.undo {
            let row = item(.undo)
            h.check(row?.title == u.title && row?.subtitle == u.subtitle, "\(where_): the Undo row is missing")
            h.check(row?.isEnabled == m.fixesEnabled, "\(where_): Undo should be \(m.fixesEnabled ? "on" : "off")")
        }

        // Problems: a heading with the warning symbol, then its buttons, indented.
        let headings = keyed.filter { if case .heading = $0.key { true } else { false } }
        h.check(headings.count == m.problems.count && m.problems.count <= 3, "\(where_): \(headings.count) problems shown for \(m.problems.count)")
        for p in m.problems {
            guard let hd = item(.heading(problem: p.id)), let at = items.firstIndex(of: hd) else { h.fail("\(where_): no heading for \(p.id)"); continue }
            h.check(hd.title == p.heading && hd.subtitle == p.subtitle, "\(where_): \(p.id)'s heading reads “\(hd.title)”")
            h.check(hd.image != nil && hd.toolTip == "Show in Ornetic" && hd.indentationLevel == 0 && hd.isEnabled,
                    "\(where_): \(p.id)'s heading lacks its symbol, its tip or its click")
            let after = items[(at + 1)...].prefix(p.buttons.count)
            h.check(after.map(\.title) == p.buttons.map(\.title), "\(where_): \(p.id)'s buttons are \(after.map(\.title))")
            h.check(after.allSatisfy { $0.indentationLevel == 1 && $0.image == nil }, "\(where_): \(p.id)'s buttons aren't indented under it")
            for b in p.buttons {
                h.check(item(.button(problem: p.id, title: b.title))?.isEnabled == m.isEnabled(b.action),
                        "\(where_): “\(b.title)” should be \(m.isEnabled(b.action) ? "on" : "off")")
            }
        }
        h.check((item(.more) != nil) == (m.more != nil) && item(.more)?.title == m.more, "\(where_): the Show More line is wrong")
        if let c = m.allClear {
            h.check(items.contains { $0.title == c && !$0.isEnabled }, "\(where_): no grey all-clear line")
            h.check(headings.isEmpty, "\(where_): all clear but problems shown")
        }

        // Accounts, under their headings, each with its grey picture.
        var want: [String] = []
        if !m.claudeRows.isEmpty || (m.codexRows.isEmpty && m.grokRows.isEmpty && m.antigravityRows.isEmpty) { want.append(m.claudeHeading) }
        if !m.codexRows.isEmpty { want.append(m.codexHeading) }
        if !m.grokRows.isEmpty { want.append(m.grokHeading) }
        if !m.antigravityRows.isEmpty { want.append(m.antigravityHeading) }
        h.check(items.filter(\.isSectionHeader).map(\.title) == want, "\(where_): account headings are \(items.filter(\.isSectionHeader).map(\.title))")
        let rows = keyed.filter { if case .row = $0.key { true } else { false } }
        h.check(rows.map(\.title) == (m.claudeRows + m.codexRows + m.grokRows + m.antigravityRows).map(\.name), "\(where_): account rows are \(rows.map(\.title))")
        for r in m.claudeRows + m.codexRows + m.grokRows + m.antigravityRows {
            let i = item(.row(r.id))
            h.check(i?.subtitle == r.subtitle && i?.toolTip == r.tooltip && i?.image?.size == NSSize(width: 22, height: 22) && i?.isEnabled == true,
                    "\(where_): \(r.name)'s row is wrong")
        }
    }
}
