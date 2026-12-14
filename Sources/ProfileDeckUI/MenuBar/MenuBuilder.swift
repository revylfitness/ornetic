import AppKit
import ProfileKit
import DeckPresenter

/// A menu item that carries only its key. What it does is looked up when it's clicked.
final class KeyedMenuItem: NSMenuItem {
    var key: MenuKey?
}

/// Draws the menu bar's menu from a `MenuBarModel`. Pure layout: no state, nothing run.
@MainActor
enum MenuBuilder {
    /// The menu's items, top to bottom. `target` and `action` receive every click.
    static func items(_ m: MenuBarModel, target: AnyObject?, action: Selector?) -> [NSMenuItem] {
        var out: [NSMenuItem] = []
        func add(_ title: String, key: MenuKey?, subtitle: String? = nil, enabled: Bool = true, image: NSImage? = nil,
                 indent: Int = 0, tip: String? = nil, keyEquivalent: String = "") {
            let i = KeyedMenuItem(title: title, action: key == nil ? nil : action, keyEquivalent: keyEquivalent)
            i.key = key
            i.target = key == nil ? nil : target
            i.subtitle = subtitle
            i.isEnabled = enabled && key != nil
            i.image = image
            i.indentationLevel = indent
            i.toolTip = tip
            out.append(i)
        }
        func separator() { if let last = out.last, !last.isSeparatorItem { out.append(.separator()) } }

        // 1–3. What just happened, and what's going on.
        if let r = m.result { add(r.title, key: nil, subtitle: r.subtitle, enabled: false) }
        if let u = m.undo { add(u.title, key: .undo, subtitle: u.subtitle, enabled: m.isEnabled(.undo)) }
        if let b = m.busyLine { add(b, key: nil, enabled: false) }
        separator()

        // 4. Problems, or the all-clear line.
        for (n, p) in m.problems.enumerated() {
            if n > 0 { separator() }
            add(p.heading, key: .heading(problem: p.id), subtitle: p.subtitle, image: warningSymbol, tip: "Show in Ornetic")
            for b in p.buttons {
                add(b.title, key: .button(problem: p.id, title: b.title), enabled: m.isEnabled(b.action), indent: 1)
            }
        }
        if let more = m.more { separator(); add(more, key: .more) }
        if let clear = m.allClear { add(clear, key: nil, enabled: false) }
        separator()

        // 6. Accounts.
        func rows(_ rows: [MenuRow]) {
            for r in rows {
                add(r.name, key: .row(r.id), subtitle: r.subtitle, image: monogram(r.name, dim: r.loggedOut), tip: r.tooltip)
            }
        }
        if !m.claudeRows.isEmpty || (m.codexRows.isEmpty && m.antigravityRows.isEmpty) {
            out.append(.sectionHeader(title: m.claudeHeading))
            rows(m.claudeRows)
        }
        if !m.codexRows.isEmpty {
            out.append(.sectionHeader(title: m.codexHeading))
            rows(m.codexRows)
        }
        if !m.antigravityRows.isEmpty {
            out.append(.sectionHeader(title: m.antigravityHeading))
            rows(m.antigravityRows)
        }
        separator()

        // 7. The app.
        add(MenuBarModel.openTitle, key: .open)
        add(MenuBarModel.settingsTitle, key: .settings, keyEquivalent: ",")
        out.append(.separator())
        add(MenuBarModel.quitTitle, key: .quit, keyEquivalent: "q")
        return out
    }

    // MARK: Images

    /// The system's warning symbol, in its own colour: the only colour in the menu.
    static var warningSymbol: NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular).applying(.init(paletteColors: [.systemYellow]))
        return NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
    }

    /// The window's grey monogram, fainter when logged out.
    static func monogram(_ name: String, size: CGFloat = 22, dim: Bool = false) -> NSImage {
        let letters = Monogram.letters(name)
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setAlpha(dim ? 0.45 : 1)
            let g = NSGradient(starting: NSColor.systemGray.blended(withFraction: 0.12, of: .white) ?? .systemGray,
                               ending: NSColor.systemGray.blended(withFraction: 0.12, of: .black) ?? .systemGray)
            g?.draw(in: NSBezierPath(ovalIn: r), angle: -90)
            let pointSize = size * (letters.count > 1 ? 0.38 : 0.45)
            let base = NSFont.systemFont(ofSize: pointSize, weight: .semibold)
            let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: pointSize) } ?? base
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: letters, attributes: [.font: font, .foregroundColor: NSColor.white]))
            // Centred on the letters' ink, not the line box, as in the window.
            let ink = CTLineGetImageBounds(line, ctx)
            ctx.textPosition = CGPoint(x: r.midX - ink.midX, y: r.midY - ink.midY)
            CTLineDraw(line, ctx)
            return true
        }
        img.accessibilityDescription = nil
        return img
    }

    /// The menu bar icon: a template symbol, so it matches the menu bar in light and dark, with a dot cut into its
    /// corner when at least one thing needs the user.
    static func statusIcon(dot: Bool) -> NSImage {
        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        guard let base = NSImage(systemSymbolName: "rectangle.stack", accessibilityDescription: "Ornetic")?.withSymbolConfiguration(cfg) else {
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        guard dot else { base.isTemplate = true; return base }
        let d: CGFloat = 5.5, gap: CGFloat = 1.25
        let size = NSSize(width: base.size.width + 2, height: base.size.height + 1)
        let img = NSImage(size: size, flipped: false) { _ in
            base.draw(in: NSRect(origin: .zero, size: base.size))
            guard let ctx = NSGraphicsContext.current else { return false }
            let c = NSRect(x: size.width - d, y: size.height - d, width: d, height: d)
            ctx.compositingOperation = .clear
            NSBezierPath(ovalIn: c.insetBy(dx: -gap, dy: -gap)).fill()
            ctx.compositingOperation = .sourceOver
            NSColor.black.setFill()
            NSBezierPath(ovalIn: c).fill()
            return true
        }
        img.isTemplate = true
        return img
    }
}
