import SwiftUI
import ProfileKit
import DeckPresenter

/// A Contacts-style circle with an account's initials ("2_api" → "2A"), grey when it isn't logged in.
struct Monogram: View {
    var name: String
    var size: CGFloat = 30
    var dim = false

    static func letters(_ name: String) -> String {
        let parts = name.split(whereSeparator: { "_- .()".contains($0) })
        let l = parts.prefix(2).compactMap { $0.first.map { String($0).uppercased() } }.joined()
        return l.isEmpty ? "?" : l
    }

    var body: some View {
        let l = Self.letters(name)
        // Contacts' grey monogram: one neutral look for every account, fainter when logged out.
        Circle()
            .fill(Color(nsColor: .systemGray).gradient)
            .overlay {
                Initials(letters: l, pointSize: size * (l.count > 1 ? 0.38 : 0.45)).fill(.white)
            }
            .opacity(dim ? 0.45 : 1)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// The letters' outlines, centred on their actual ink rather than on the text line box.
/// A `Text` centres ascender-to-descender space, which leaves capitals and digits sitting high and a little off to one side.
struct Initials: Shape {
    var letters: String
    var pointSize: CGFloat

    func path(in rect: CGRect) -> Path {
        let base = NSFont.systemFont(ofSize: pointSize, weight: .semibold)
        let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: pointSize) } ?? base
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: letters, attributes: [.font: font]))
        let ink = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let attrs = CTRunGetAttributes(run) as NSDictionary
            let runFont = attrs[kCTFontAttributeName as String] as! CTFont
            let n = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: n)
            var points = [CGPoint](repeating: .zero, count: n)
            CTRunGetGlyphs(run, CFRange(location: 0, length: n), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: n), &points)
            for i in 0..<n {
                guard let g = CTFontCreatePathForGlyph(runFont, glyphs[i], nil) else { continue }
                ink.addPath(g, transform: CGAffineTransform(translationX: points[i].x, y: points[i].y))
            }
        }
        let b = ink.boundingBoxOfPath
        guard !b.isEmpty else { return Path() }
        // Core Text is y-up: flip, then put the middle of the ink on the middle of the circle.
        var t = CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .scaledBy(x: 1, y: -1)
            .translatedBy(x: -b.midX, y: -b.midY)
        return Path(ink.copy(using: &t) ?? ink)
    }
}

/// A row's symbol: plain and secondary, the way Finder and Mail draw their lists.
struct RowSymbol: View {
    var symbol: String
    var size: CGFloat = 22
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.68, weight: .regular))
            .foregroundStyle(.secondary)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

extension SetupPage {
    var symbol: String {
        switch self {
        case .servers: "server.rack"
        case .skills: "wand.and.stars"
        case .plugins: "puzzlepiece.extension.fill"
        case .agents: "person.2.fill"
        case .commands: "terminal.fill"
        case .settings: "gearshape.fill"
        case .instructions: "doc.text.fill"
        }
    }

    /// One colour per sidebar page, the way System Settings marks its pages.
    var color: Color {
        switch self {
        case .servers: .blue
        case .skills: .orange
        case .plugins: .indigo
        case .agents: .purple
        case .commands: .green
        case .settings: .gray
        case .instructions: .teal
        }
    }
}

/// A rounded square with a symbol in it, like the icons in System Settings' sidebar: a coloured tile with a white
/// symbol in light mode, a dark tile with a coloured symbol in dark mode. Grey for things that aren't pages.
struct Tile: View {
    @Environment(\.colorScheme) private var scheme
    var symbol: String
    var color: Color = .gray
    var size: CGFloat = 22

    var body: some View {
        let dark = scheme == .dark
        let shape = RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
        shape
            .fill(dark ? AnyShapeStyle(LinearGradient(colors: [Color(white: 0.16), Color(white: 0.08)], startPoint: .top, endPoint: .bottom))
                       : AnyShapeStyle(color.gradient))
            .overlay(shape.strokeBorder(.white.opacity(dark ? 0.14 : 0), lineWidth: 0.5))
            .frame(width: size, height: size)
            .overlay {
                // In the dark, Settings draws a thin outlined symbol in the page's colour on a near-black tile.
                Image(systemName: dark ? symbol.replacingOccurrences(of: ".fill", with: "") : symbol)
                    .font(.system(size: size * (dark ? 0.5 : 0.56), weight: dark ? .regular : .medium))
                    .foregroundStyle(dark ? AnyShapeStyle(color == .gray ? Color(white: 0.78) : color) : AnyShapeStyle(.white))
            }
            .accessibilityHidden(true)
    }
}

extension Tile {
    init(_ page: SetupPage, size: CGFloat = 22) { self.init(symbol: page.symbol, color: page.color, size: size) }
    /// A server's icon: a box for one that runs on this Mac, a globe for a remote one.
    init(server local: Bool, size: CGFloat = 24) { self.init(symbol: local ? "shippingbox.fill" : "globe", color: .gray, size: size) }
}

/// The card at the top of a page: its icon, its name, and a sentence about it.
struct PageHeader<Icon: View>: View {
    var title: String
    var blurb: String
    @ViewBuilder var icon: Icon

    var body: some View {
        // Spaced to Settings' own header card: tile, name and sentence land where its do.
        VStack(spacing: 0) {
            icon.padding(.bottom, 11)
            Text(title).font(.title.weight(.bold))
            if !blurb.isEmpty {
                Text(blurb).font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 380)
                    .padding(.top, 3)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 16).padding(.bottom, 10)
    }
}

extension PageHeader where Icon == Tile {
    init(_ page: SetupPage) { self.init(title: page.title, blurb: Presenter.blurb(page)) { Tile(page, size: 48) } }
}

/// The mark at the end of a row that opens a page.
struct Chevron: View {
    var body: some View {
        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
    }
}

/// Buttons under a card and outside it, where Settings puts "Add Account…".
struct Below<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View { HStack { content }.padding(.top, 6) }
}

/// The warning mark rows and the sidebar use for something that needs the user.
struct Warning: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).accessibilityLabel("Needs attention")
    }
}

/// A row's leading part: an icon, a name, and a caption under it.
struct RowLabel<Icon: View>: View {
    var name: String
    var caption: String?
    /// A second, smaller line (Codex: "Codex sends ${NAME} as written…").
    var detail: String? = nil
    @ViewBuilder var icon: Icon

    var body: some View {
        HStack(spacing: 12) {
            icon
            VStack(alignment: .leading, spacing: 1) {
                Text(name).lineLimit(1)
                if let caption, !caption.isEmpty {
                    Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                if let detail, !detail.isEmpty {
                    Text(verbatim: detail).font(.caption).foregroundStyle(.tertiary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        // A row with an icon and one line of text is 49pt from one separator to the next in Settings.
        .frame(minHeight: 28)
        .padding(.leading, 2)
        // A switch or button beside a two-line label sits level with its middle, as in Settings.
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] }
    }
}

/// One row with a switch: on or off for an account (or a page). A switch shows where the user put it while its
/// change runs, with a spinner, then whatever is true. When the account has a version of its own the row offers
/// "Use Shared…" instead, and when nothing can be changed here it only says why.
struct SwitchLine<Label: View>: View {
    @Environment(AppModel.self) private var model
    var state: AccountSwitch
    /// What the switch is for, read out with it.
    var title: String
    /// Which switch this is, for `AppModel.flipping`.
    var key: String
    /// The accessibility id; "…switch…" becomes "…useShared…" and "…openClaude…" for the row's buttons.
    var id: String
    var flip: (Bool) -> Void
    var replace: () -> Void = {}
    var open: (() -> Void)? = nil
    /// "Open Claude" or "Open Codex".
    var openTitle = "Open Claude"
    @ViewBuilder var label: Label

    var body: some View {
        let moving = model.flipping[key]
        switch state.control {
        case .toggle:
            LabeledContent {
                if moving != nil, model.busy {
                    ProgressView().controlSize(.small)
                } else if state.openClaude, let open {
                    Button(openTitle, action: open).controlSize(.small)
                        .accessibilityIdentifier(id.replacingOccurrences(of: "switch", with: "openClaude"))
                }
                Toggle(title, isOn: Binding(get: { model.flipping[key] ?? state.isOn },
                                            set: { on in if on != (model.flipping[key] ?? state.isOn) { flip(on) } }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] }
                    .disabled(!state.enabled || (model.busy && moving == nil))
                    .accessibilityIdentifier(id)
            } label: { label }
        case .replace:
            LabeledContent {
                if moving != nil, model.busy { ProgressView().controlSize(.small) }
                Button("Use Shared…", action: replace)
                    .disabled(model.busy)
                    .accessibilityIdentifier(id.replacingOccurrences(of: "switch", with: "useShared"))
            } label: { label }
        case .none:
            label.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The frame every sheet shares: a title, an error banner, the content, and a button row.
struct SheetFrame<Content: View, Buttons: View>: View {
    var title: String
    var error: String?
    var width: CGFloat = 480
    /// True for a sheet that should be exactly as tall as what's in it, rather than a scrolling form.
    var fits = false
    @ViewBuilder var content: Content
    @ViewBuilder var buttons: Buttons

    var body: some View {
        if fits {
            frame.frame(width: width).fixedSize(horizontal: false, vertical: true)
        } else {
            frame.frame(width: width).frame(minHeight: 200, idealHeight: 460, maxHeight: 640)
        }
    }

    var frame: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.title2.weight(.semibold)).padding([.horizontal, .top], 20).padding(.bottom, 10)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.white)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal, 20).padding(.bottom, 10)
                    .accessibilityIdentifier("sheet.error")
            }
            if fits {
                // 2pt above, or the first field's top border is cut off.
                VStack(alignment: .leading, spacing: 14) { content }
                    .padding(.horizontal, 20).padding(.top, 2).padding(.bottom, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) { content }
                        .padding(.horizontal, 20).padding(.top, 2).padding(.bottom, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Divider()
            HStack { buttons }.padding(16)
        }
    }
}

/// A labelled group inside a sheet.
struct Group2<Content: View>: View {
    var title: String
    var note: String?
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold))
            if let note { Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            content
        }
    }
}

/// A path that truncates in the middle and shows the whole thing on hover.
struct PathText: View {
    var path: String
    var body: some View {
        Text(path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(path).textSelection(.enabled)
    }
}

extension URL {
    func tilde(_ home: URL) -> String {
        let p = standardizedFileURL.path, h = home.standardizedFileURL.path
        return p == h ? "~" : (p.hasPrefix(h + "/") ? "~" + p.dropFirst(h.count) : p)
    }
}

/// A grouped-form footer, leading-aligned and secondary like System Settings.
struct Footer: View {
    var text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
    }
}
