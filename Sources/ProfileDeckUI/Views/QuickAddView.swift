import SwiftUI
import AppKit
import ProfileKit
import DeckPresenter

/// What the Add Server sheet has read and is about to add. Held outside the view so tests and
/// snapshots can give it text directly, without a keyboard or the clipboard.
@MainActor @Observable
public final class QuickAddModel {
    /// A key that needs a tick or a value before the server can use it.
    public struct KeyRow: Identifiable {
        public var variable: String
        /// Where it goes, in plain words ("Authorization header"); empty when the pasted text named the key itself.
        public var place: String
        /// Set when the value was in the pasted text.
        var found: ServerIntake.Hidden?
        public var keep = true
        public var typed = ""
        public var optional = false
        public var id: String { variable }
        public var wasFound: Bool { found != nil }
    }

    public struct Item: Identifiable {
        public let id: Int
        var proposal: ServerIntake.Proposal
        public var name: String
        public var include = true
        public var keys: [KeyRow]
        /// Keys it refers to that are already saved; nothing to enter.
        public var saved: [String]
    }

    /// One row in the list under the field, shown while a name is being typed.
    public enum Choice: Identifiable, Equatable {
        case builtIn(ServerDirectory.Entry, added: Bool)
        /// "Search the MCP registry for …": the only row that sends anything anywhere.
        case search(String)
        case result(ServerDirectory.Row, added: Bool)

        public var id: String {
            switch self {
            case .builtIn(let e, _): "match.\(e.name)"
            case .search: "registry"
            case .result(let r, _): "result.\(r.registryName)"
            }
        }

        public var pressable: Bool {
            switch self {
            case .builtIn(_, let added), .result(_, let added): !added
            case .search: true
            }
        }
    }

    /// What the registry said, and about which word. It only counts while that word is still in the box.
    enum Lookup: Equatable {
        case idle
        case searching(String)
        case results(String, [ServerDirectory.Row])
        case failed(String)
    }

    public var text = ""
    /// One line under the field: why the text couldn't be read.
    public var message: String?
    public var error: String?
    public var items: [Item] = []
    public var onlySome = false
    public var chosen: Set<String> = []
    public private(set) var adding = false
    private var lookup = Lookup.idle
    /// The row the arrow keys or the pointer chose, and the text it was chosen for.
    private var picked: (text: String, id: String)?
    /// A name that arrived by paste. It can be matched here but is never sent to the registry.
    private var pastedText: String?
    @ObservationIgnored private var searching: Task<Void, Never>?
    @ObservationIgnored private weak var app: AppModel?

    public init() {}

    public func attach(_ app: AppModel) {
        guard self.app == nil else { return }
        self.app = app
        chosen = Set(kept)
    }

    var kept: [String] { app?.input?.keptInStep ?? [] }
    var existing: Set<String> { Set(app?.input?.catalog?.servers.values.map(\.name) ?? []) }

    /// The addresses of the servers already here, so the same server under another name still reads "Already added".
    var addresses: Set<String> {
        Set((app?.input?.catalog?.servers.values ?? [:].values).compactMap { $0.def.objectValue?["url"]?.stringValue }.map(Self.plain))
    }

    static func plain(_ address: String) -> String {
        var a = address.lowercased()
        while a.hasSuffix("/") { a.removeLast() }
        return a
    }

    func isSaved(_ v: String) -> Bool {
        guard let s = app?.input?.secrets else { return false }
        return s.contains(v) || s.contains { $0.hasSuffix("/" + v) }
    }

    // MARK: Reading

    /// Reads `raw` into servers to add. A pasted text that can't be read is cleared (it may hold a key);
    /// typed text stays so it can be corrected.
    public func read(_ raw: String, pasted: Bool) {
        error = nil
        switch ServerIntake.read(raw) {
        case .unreadable(let why):
            items = []
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if pasted, !ServerDirectory.matches(name).isEmpty {
                // A pasted name that's in the list stays, to choose from. It still never goes to the registry.
                text = name
                pastedText = name
                message = nil
            } else {
                message = why
                text = pasted ? "" : raw
            }
        case .servers(let found):
            var batch: [String: String] = [:]
            var names = Set<String>()
            items = found.enumerated().map { i, p in
                var it = item(i, p, &batch)
                // Two servers in one snippet can't share a name.
                if !it.name.isEmpty, !names.insert(it.name).inserted {
                    var n = 2
                    while !names.insert("\(it.name)-\(n)").inserted { n += 1 }
                    it.name += "-\(n)"
                }
                return it
            }
            if items.count > 1 { for i in items.indices where problem(items[i]) != nil { items[i].include = false } }
            message = nil
            text = ""
        }
    }

    /// Works out each key's row. A found key never replaces a saved one: the same value reuses it, a different one gets a new name.
    private func item(_ id: Int, _ proposal: ServerIntake.Proposal, _ batch: inout [String: String]) -> Item {
        var p = proposal
        var rows: [KeyRow] = []
        var saved: [String] = []
        for k in proposal.keys {
            guard let found = k.value else {
                if isSaved(k.variable) { saved.append(k.variable) }
                else { rows.append(KeyRow(variable: k.variable, place: k.place, optional: k.optional)) }
                continue
            }
            var v = k.variable
            if isSaved(v), batch[v] == nil, app?.savedKey(v, matches: found.value) == true { saved.append(v); continue }
            var n = 2
            while isSaved(v) || (batch[v] != nil && batch[v] != found.value) { v = "\(k.variable)_\(n)"; n += 1 }
            p = p.renaming(k.variable, to: v)
            batch[v] = found.value
            rows.append(KeyRow(variable: v, place: k.place, found: found, optional: k.optional))
        }
        // `${NAME}` written in the pasted text itself: a saved key is said outright, anything else is asked for.
        let known = Set(p.keys.map(\.variable))
        for v in Catalog.referencedVariables(in: p.def).subtracting(known).sorted() where !Catalog.hasDefault(v, in: p.def) {
            if isSaved(v) { saved.append(v) } else { rows.append(KeyRow(variable: v, place: "")) }
        }
        return Item(id: id, proposal: p, name: p.name, keys: rows, saved: saved)
    }

    // MARK: Finding by name

    /// The typed text as a name to look up; nil for anything else (an address, a command, JSON).
    public var term: String? { ServerDirectory.term(text) }

    private var lookupNow: Lookup {
        switch lookup {
        case .searching(let t), .failed(let t), .results(let t, _): t == term ? lookup : .idle
        case .idle: .idle
        }
    }

    /// Typed text may go to the registry only if it's a plain name, doesn't look like a key, and wasn't pasted.
    var canSearch: Bool {
        ServerDirectory.canAsk(text) && text.trimmingCharacters(in: .whitespacesAndNewlines) != pastedText
    }

    private func isAdded(name: String?, address: String?) -> Bool {
        if let name, existing.contains(name) { return true }
        if let address, addresses.contains(Self.plain(address)) { return true }
        return false
    }

    /// Registry rows worth showing: not the ones that are a built-in match already listed above them.
    private func fresh(_ rows: [ServerDirectory.Row]) -> [ServerDirectory.Row] {
        let shown = Set(ServerDirectory.matches(text).compactMap(\.address).map(Self.plain))
        return rows.filter { !shown.contains(Self.plain($0.address)) }
    }

    /// Built-in matches for what's typed, then the registry's rows or the row that asks for them.
    public var choices: [Choice] {
        guard let t = term else { return [] }
        var out = ServerDirectory.matches(text).map { Choice.builtIn($0, added: isAdded(name: $0.name, address: $0.address)) }
        switch lookupNow {
        case .results(_, let rows): out += fresh(rows).map { .result($0, added: isAdded(name: nil, address: $0.address)) }
        case .searching: break
        case .idle, .failed: if canSearch { out.append(.search(t)) }
        }
        return out
    }

    /// The line at the foot of the list.
    public var note: String? {
        switch lookupNow {
        case .idle: nil
        case .searching: "Searching…"
        case .failed: "Couldn't search right now."
        case .results(let t, let rows):
            if !fresh(rows).isEmpty { nil }
            else if ServerDirectory.matches(text).isEmpty { "Nothing to add from the MCP registry for “\(t)”." }
            else { "Nothing more to add from the MCP registry." }
        }
    }

    /// A name is being typed and there's something to show for it: the list takes the place of the preview.
    public var listing: Bool { term != nil && (!choices.isEmpty || note != nil) }

    /// What's on show under the list's place: nothing while the list is up.
    public var shown: [Item] { listing ? [] : items }

    /// The row Return would press. Without the arrow keys that's the first built-in match; never the registry row.
    public var highlighted: Choice? {
        let can = choices.filter(\.pressable)
        if let p = picked, p.text == text, let c = can.first(where: { $0.id == p.id }) { return c }
        return can.first { if case .builtIn = $0 { true } else { false } }
    }

    public func pick(_ c: Choice) {
        guard c.pressable else { return }
        picked = (text, c.id)
    }

    /// The arrow keys. False when there's no list to move in.
    public func move(_ by: Int) -> Bool {
        let can = choices.filter(\.pressable)
        guard listing, !can.isEmpty else { return false }
        let at = highlighted.flatMap { h in can.firstIndex { $0.id == h.id } }
        let next = at.map { min(max($0 + by, 0), can.count - 1) } ?? (by > 0 ? 0 : can.count - 1)
        picked = (text, can[next].id)
        return true
    }

    public func activate(_ c: Choice) {
        switch c {
        case .builtIn(let e, let added): if !added { choose(ServerDirectory.proposal(e)) }
        case .result(let r, let added): if !added { choose(ServerDirectory.proposal(r)) }
        case .search:
            searching?.cancel()
            searching = Task { await searchRegistry() }
        }
    }

    /// Return in the field: the highlighted row, or else read the text as a server.
    public func enter() {
        if listing, let c = highlighted { activate(c); return }
        read(text, pasted: false)
        // A name nothing here knows: point at the registry row instead of complaining. Return again presses it.
        if items.isEmpty, term != nil, let row = choices.first(where: { $0.id == "registry" }) {
            message = nil
            pick(row)
        }
    }

    /// Asks the registry about the typed name. The one place anything is sent.
    public func searchRegistry() async {
        guard let app, let t = term, canSearch else { return }
        lookup = .searching(t)
        let bodies = try? await app.deps.registry.search(t)
        guard lookup == .searching(t) else { return }
        guard let bodies, let rows = ServerDirectory.rows(from: bodies, term: t) else { lookup = .failed(t); return }
        show(rows, for: t)
    }

    /// Shows registry rows for `word` (also how the pictures are made, without asking anyone).
    public func show(_ rows: [ServerDirectory.Row], for word: String) {
        lookup = .results(word, rows)
        if highlighted == nil, let first = choices.first(where: { $0.pressable }) { pick(first) }
    }

    /// A row was chosen: it becomes the one server on show, like a paste would.
    func choose(_ proposal: ServerIntake.Proposal) {
        var batch: [String: String] = [:]
        items = [item(0, proposal, &batch)]
        text = ""
        message = nil
        error = nil
        lookup = .idle
        picked = nil
        pastedText = nil
    }

    // MARK: What would be added

    /// The definition as it would be written: found keys that aren't kept in the Keychain go back where they were pasted,
    /// and an optional key left empty takes its header with it (the server signs in through the browser instead).
    public func def(_ it: Item) -> JSONValue {
        let d = it.proposal.def(inlining: Set(it.keys.filter { $0.wasFound && !$0.keep }.map(\.variable)))
        return ServerDirectory.dropping(Set(it.keys.filter { $0.optional && !$0.wasFound && $0.typed.isEmpty }.map(\.variable)), from: d)
    }

    public func preview(_ it: Item) -> ServerPreview? { Presenter.serverPreview(def(it)) }

    /// "Sends your saved key GITHUB_TOKEN to api.githubcopilot.com."
    public func savedLine(_ variable: String, _ it: Item) -> String {
        if let host = preview(it)?.host, !host.isEmpty { return "Sends your saved key \(variable) to \(host)." }
        let command = it.proposal.def.objectValue?["command"]?.stringValue ?? ""
        let program = (command as NSString).lastPathComponent
        return program.isEmpty ? "Uses your saved key \(variable)." : "Gives your saved key \(variable) to \(program)."
    }

    public func nameProblem(_ it: Item) -> String? {
        if it.name.isEmpty { return nil }
        if !Resolver.isValidName(it.name) { return "Names can use letters, numbers, dots, - and _ only." }
        if existing.contains(it.name) { return "There's already a server called \(it.name)." }
        return nil
    }

    /// Why this server can't be added as it stands (besides its name).
    public func blocked(_ it: Item) -> String? {
        if let b = it.proposal.blocked { return b }
        guard let pv = preview(it) else { return "This can't be added as it is. Choose Edit… to finish it." }
        if !pv.complete { return "This is too long to show in full here. Choose Edit… to check it." }
        return Resolver.basicValidation(def(it)).map(Presenter.serverProblem)
    }

    /// In a list of several: why this one is greyed out.
    public func problem(_ it: Item) -> String? {
        if existing.contains(it.name) { return "Already added" }
        if it.name.isEmpty || nameProblem(it) != nil || blocked(it) != nil { return "Paste this one by itself" }
        return nil
    }

    var adding_: [Item] { items.count == 1 ? items : items.filter { $0.include && problem($0) == nil } }

    /// Why Add is off, for its tooltip; nil when it can add.
    public var whyNot: String? {
        if listing { return "Choose a server from the list." }
        guard let first = items.first else { return "Paste a server first." }
        if items.count == 1 {
            if first.name.isEmpty { return "Enter a name." }
            if let p = nameProblem(first) ?? blocked(first) { return p }
        } else if adding_.isEmpty { return "Tick at least one server." }
        if kept.count > 1 && onlySome && chosen.isEmpty { return "Choose at least one account." }
        return nil
    }

    public var canAdd: Bool { whyNot == nil && !adding }
    public var addTitle: String { items.count > 1 ? "Add \(Copy.count(adding_.count, "Server"))" : "Add" }

    /// Every key row that still matters: those of the servers about to be added.
    public var keyRows: [(item: Item, row: KeyRow)] { adding_.flatMap { it in it.keys.map { (it, $0) } } }
    public var savedLines: [String] {
        var seen = Set<String>()
        return adding_.flatMap { it in it.saved.map { savedLine($0, it) } }.filter { seen.insert($0).inserted }
    }

    func update(_ item: Int, _ variable: String, _ change: (inout KeyRow) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == item }), let k = items[i].keys.firstIndex(where: { $0.variable == variable }) else { return }
        change(&items[i].keys[k])
    }

    // MARK: Adding

    /// Adds the servers as one change, then saves their keys. Keys are saved only once the servers are in,
    /// so a failed add never leaves a key behind.
    public func add() async -> Bool {
        guard let app, canAdd else { return false }
        adding = true
        defer { adding = false }
        let going = adding_
        let accounts: Set<String>? = kept.count > 1 ? (onlySome ? chosen : Set(kept)) : nil
        guard await app.addServers(going.map { (name: $0.name, def: def($0)) }, accounts: accounts) else {
            error = app.lastError
            return false
        }
        var values: [(name: String, slug: String?, value: String)] = []
        var seen = Set<String>()
        for it in going {
            for r in it.keys {
                let v = r.found.map { r.keep ? $0.value : "" } ?? r.typed
                if !v.isEmpty, seen.insert(r.variable).inserted { values.append((r.variable, nil, v)) }
            }
        }
        items = []
        guard !values.isEmpty else { return true }
        do {
            try app.saveSecrets(values)
            await app.refresh()
            return true
        } catch {
            let what = going.count == 1 ? "\(going[0].name) was added" : "The servers were added"
            self.error = "\(what), but a key couldn't be saved. Open the server to enter it."
            return false
        }
    }
}

// MARK: - The field

/// A text view that says when text arrives by paste or drop. It never asks for the clipboard itself:
/// ⌘V goes through the standard paste path, which is the one way macOS allows without a prompt.
final class PasteTextView: NSTextView {
    var onPaste: ((String) -> Void)?
    var onFocus: ((Bool) -> Void)?
    var wantsFocus = true

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let ok = super.readSelection(from: pboard, type: type)
        if ok { onPaste?(string) }
        return ok
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocus?(false) }
        return ok
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, wantsFocus else { return }
        wantsFocus = false
        DispatchQueue.main.async { [weak self] in
            guard let self, let w = self.window else { return }
            w.makeFirstResponder(self)
        }
    }
}

/// One line of text that scrolls sideways, like a text field.
final class PasteFieldView: NSView {
    let scroll = NSScrollView()
    let text = PasteTextView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        text.isRichText = false
        text.allowsUndo = false
        text.font = .systemFont(ofSize: NSFont.systemFontSize)
        text.textColor = .textColor
        text.drawsBackground = false
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isAutomaticDataDetectionEnabled = false
        text.isAutomaticTextCompletionEnabled = false
        text.isContinuousSpellCheckingEnabled = false
        text.isGrammarCheckingEnabled = false
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isHorizontallyResizable = true
        text.isVerticallyResizable = true
        text.textContainerInset = NSSize(width: 2, height: 4)
        text.setAccessibilityIdentifier("quick.field")
        scroll.documentView = text
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        let c = scroll.contentSize
        text.minSize = c
        if text.frame.width < c.width || text.frame.height < c.height {
            text.setFrameSize(NSSize(width: max(text.frame.width, c.width), height: max(text.frame.height, c.height)))
        }
    }
}

struct PasteField: NSViewRepresentable {
    @Binding var text: String
    var label: String
    var onPaste: (String) -> Void
    var onSubmit: () -> Void
    /// Down (1) or up (-1) in the list under the field; false when there's no list.
    var onMove: (Int) -> Bool
    var onCancel: () -> Void
    var onFocus: (Bool) -> Void

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PasteField
        init(_ parent: PasteField) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView, parent.text != tv.string else { return }
            parent.text = tv.string
        }

        func textView(_ tv: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.onSubmit(); return true
            case #selector(NSResponder.insertTab(_:)): tv.window?.selectNextKeyView(nil); return true
            case #selector(NSResponder.insertBacktab(_:)): tv.window?.selectPreviousKeyView(nil); return true
            case #selector(NSResponder.moveDown(_:)): return parent.onMove(1)
            case #selector(NSResponder.moveUp(_:)): return parent.onMove(-1)
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel(); return true
            default: return false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> PasteFieldView {
        let v = PasteFieldView(frame: .zero)
        v.text.delegate = context.coordinator
        v.text.setAccessibilityLabel(label)
        return v
    }

    func updateNSView(_ v: PasteFieldView, context: Context) {
        context.coordinator.parent = self
        // Reading a paste empties the model's text without it ever having changed, so nothing would redraw the box.
        v.text.onPaste = { [weak box = v.text, weak c = context.coordinator] pasted in
            guard let c else { return }
            c.parent.onPaste(pasted)
            if let box, box.string != c.parent.text { box.string = c.parent.text }
        }
        v.text.onFocus = onFocus
        if v.text.string != text { v.text.string = text }
    }
}

// MARK: - The sheet

/// Add Server: paste what the server's docs give you (or type its name), check the one line, press Add.
struct QuickAddView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Bindable var quick: QuickAddModel
    /// Opens the full form, carrying over whatever has been read.
    var onEdit: () -> Void
    @State private var focused = false

    static let prompt = "Paste a link, command or JSON, or type a name"

    var kept: [String] { model.input?.keptInStep ?? [] }
    /// With nothing to add, Return goes to the form instead.
    var editIsDefault: Bool { !quick.listing && quick.items.count == 1 && !quick.canAdd && quick.items[0].proposal.blocked != nil }

    var body: some View {
        SheetFrame(title: "Add Server", error: quick.error, width: 540, fits: true) {
            field
            if quick.listing {
                list
            } else {
                if let m = quick.message {
                    Text(m).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("quick.message")
                }
                if quick.items.count == 1 { single(quick.items[0]) } else if quick.items.count > 1 { several }
            }
        } buttons: {
            if quick.shown.count <= 1 {
                Button(quick.shown.isEmpty ? "Enter by Hand…" : "Edit…", action: onEdit)
                    .keyboardShortcut(editIsDefault ? .defaultAction : nil)
                    .accessibilityIdentifier("quick.edit")
            }
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("sheet.cancel")
            Button(quick.addTitle, action: add)
                .keyboardShortcut(editIsDefault ? nil : .defaultAction)
                .disabled(!quick.canAdd || model.busy)
                .help(quick.whyNot ?? "")
                .accessibilityIdentifier("quick.add")
        }
    }

    func add() {
        guard quick.canAdd, !model.busy else { return }
        Task { if await quick.add() { dismiss() } }
    }

    /// Return in the field: choose the highlighted match or read what was typed; with nothing typed do what the default button does.
    func submit() {
        if !quick.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { quick.enter() }
        else if editIsDefault { onEdit() }
        else { add() }
    }

    var field: some View {
        PasteField(text: $quick.text, label: Self.prompt,
                   onPaste: { quick.read($0, pasted: true) }, onSubmit: submit, onMove: { quick.move($0) },
                   onCancel: { dismiss() }, onFocus: { focused = $0 })
            .frame(height: 24)
            .overlay(alignment: .leading) {
                if quick.text.isEmpty {
                    Text(Self.prompt).foregroundStyle(.tertiary).padding(.leading, 7).allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
            .overlay {
                if focused {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3).padding(-3)
                }
            }
    }

    // MARK: Matches for a typed name

    var list: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(quick.choices) { choiceRow($0) }
            if let n = quick.note {
                Text(n).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .accessibilityIdentifier("quick.note")
            }
        }
    }

    func choiceRow(_ c: QuickAddModel.Choice) -> some View {
        let on = quick.highlighted?.id == c.id
        return Button { quick.activate(c) } label: {
            HStack(spacing: 10) {
                switch c {
                case .builtIn(let e, let added):
                    Text(e.title)
                    Spacer(minLength: 12)
                    Text(added ? "Already added" : e.line).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                case .search(let t):
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    Text("Search the MCP registry for “\(t)”")
                    Spacer(minLength: 0)
                case .result(let r, let added):
                    Text(r.registryName).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 12)
                    Text(added ? "Already added" : r.host).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(on ? Color.primary.opacity(0.09) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!c.pressable)
        .onHover { if $0 { quick.pick(c) } }
        .accessibilityIdentifier("quick.\(c.id)")
    }

    // MARK: One server

    func single(_ it: QuickAddModel.Item) -> some View {
        Form {
            TextField("Name:", text: Binding(get: { quick.items.first?.name ?? "" },
                                             set: { if !quick.items.isEmpty { quick.items[0].name = $0 } }))
                .accessibilityIdentifier("quick.name")
            if let p = quick.nameProblem(it) { problemText(p) }
            if let pv = quick.preview(it) {
                LabeledContent(pv.label) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(pv.line).font(.callout.monospaced()).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("quick.line")
                        if let n = pv.names { Text(n).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                        if let a = pv.also { Text(a).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    }
                }
            }
            if let b = quick.blocked(it) { problemText(b) }
            keysBox
            accountsBox
        }
        .formStyle(.columns)
    }

    func problemText(_ text: String) -> some View {
        LabeledContent("") {
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("quick.problem")
        }
    }

    // MARK: Several servers

    var several: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(quick.items) { it in
                        let problem = quick.problem(it)
                        HStack(alignment: .firstTextBaseline) {
                            Toggle(isOn: Binding(get: { it.include && problem == nil },
                                                 set: { on in if let i = quick.items.firstIndex(where: { $0.id == it.id }) { quick.items[i].include = on } })) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(it.name.isEmpty ? "No name" : it.name)
                                    if let pv = quick.preview(it) {
                                        Text(pv.line).font(.callout.monospaced()).foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .toggleStyle(.checkbox)
                            .disabled(problem != nil)
                            .accessibilityIdentifier("quick.include.\(it.name)")
                            Spacer(minLength: 12)
                            if let problem { Text(problem).foregroundStyle(.secondary).fixedSize() }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 230)
            if !quick.keyRows.isEmpty || !quick.savedLines.isEmpty || kept.count > 1 {
                Form { keysBox; accountsBox }.formStyle(.columns)
            }
        }
    }

    // MARK: Keys

    @ViewBuilder var keysBox: some View {
        let rows = quick.keyRows
        let saved = quick.savedLines
        if !rows.isEmpty || !saved.isEmpty {
            LabeledContent("API Keys:") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(rows, id: \.row.variable) { pair in
                        let r = pair.row
                        HStack {
                            Text(r.variable).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                                .frame(width: 190, alignment: .leading)
                                .help(r.place.isEmpty ? r.variable : "\(r.variable): the \(r.place)")
                            if r.wasFound {
                                Toggle("Keep in Keychain", isOn: Binding(get: { r.keep },
                                                                         set: { on in quick.update(pair.item.id, r.variable) { $0.keep = on } }))
                                    .toggleStyle(.checkbox)
                                    .accessibilityIdentifier("quick.keep.\(r.variable)")
                            } else {
                                SecureField("", text: Binding(get: { r.typed },
                                                              set: { t in quick.update(pair.item.id, r.variable) { $0.typed = t } }),
                                            prompt: Text(r.optional ? "Optional" : "Not saved yet"))
                                    .labelsHidden()
                                    .accessibilityIdentifier("quick.key.\(r.variable)")
                            }
                        }
                    }
                    ForEach(saved, id: \.self) { line in
                        Text(line).fixedSize(horizontal: false, vertical: true)
                    }
                    if !rows.isEmpty {
                        Text("Kept in the Keychain and given to your accounts when you open them from Ornetic or with a terminal command.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    // MARK: Accounts

    @ViewBuilder var accountsBox: some View {
        if kept.count > 1 {
            Picker("Accounts:", selection: $quick.onlySome) {
                Text("All Accounts").tag(false)
                Text("Choose…").tag(true)
            }
            .fixedSize()
            .accessibilityIdentifier("server.onlySome")
            if let note = model.input.flatMap(Presenter.allAccountsNote) {
                LabeledContent("") { Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    .accessibilityIdentifier("server.allAccountsNote")
            }
            if quick.onlySome {
                LabeledContent("") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(kept, id: \.self) { slug in
                            Toggle(model.input?.name(slug) ?? slug, isOn: Binding(
                                get: { quick.chosen.contains(slug) },
                                set: { if $0 { quick.chosen.insert(slug) } else { quick.chosen.remove(slug) } }))
                            .toggleStyle(.checkbox)
                            .accessibilityIdentifier("server.on.\(slug)")
                        }
                    }
                }
            }
        }
    }
}
