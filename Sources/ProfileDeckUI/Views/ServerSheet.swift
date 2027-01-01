import SwiftUI
import AppKit
import ProfileKit
import DeckPresenter

/// A server definition as a form.
struct ServerDraft: Equatable {
    enum Kind: String, CaseIterable, Identifiable { case stdio, http, sse, ws; var id: String { rawValue } }
    var name = ""
    var kind = Kind.stdio
    var command = ""
    var args: [String] = []
    var url = ""
    var pairs: [Pair] = []   // env for stdio, headers for http
    var extra: [String: JSONValue] = [:]   // keys the form doesn't know, kept as-is
    var notes = ""

    struct Pair: Equatable, Identifiable { var id = UUID(); var key: String; var value: String }

    init() {}

    init(name: String, def: JSONValue, notes: String?) {
        self.name = name
        self.notes = notes ?? ""
        var o = def.objectValue ?? [:]
        let t = o.removeValue(forKey: "type")?.stringValue ?? (o["url"] != nil ? "http" : "stdio")
        kind = Kind(rawValue: t) ?? .http
        command = o.removeValue(forKey: "command")?.stringValue ?? ""
        args = o.removeValue(forKey: "args")?.arrayValue?.compactMap(\.stringValue) ?? []
        url = o.removeValue(forKey: "url")?.stringValue ?? ""
        let pairKey = kind == .stdio ? "env" : "headers"
        pairs = (o.removeValue(forKey: pairKey)?.objectValue ?? [:]).sorted { $0.key < $1.key }
            .map { Pair(key: $0.key, value: $0.value.stringValue ?? $0.value.canonicalString) }
        extra = o
    }

    var def: JSONValue {
        var o = extra
        o["type"] = .string(kind.rawValue)
        let kv = Dictionary(pairs.filter { !$0.key.isEmpty }.map { ($0.key, JSONValue.string($0.value)) }, uniquingKeysWith: { a, _ in a })
        if kind == .stdio {
            o["command"] = .string(command)
            if !args.isEmpty { o["args"] = .array(args.map { .string($0) }) }
            if !kv.isEmpty { o["env"] = .object(kv) }
        } else {
            o["url"] = .string(url)
            if !kv.isEmpty { o["headers"] = .object(kv) }
        }
        return .object(o)
    }
}

struct ServerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let serverId: String?

    /// A new server starts as one box to paste into; the form below is for editing and for entering one by hand.
    @State private var quick: QuickAddModel
    @State private var byHand = false

    init(serverId: String?, quick: QuickAddModel? = nil) {
        self.serverId = serverId
        _quick = State(initialValue: quick ?? QuickAddModel())
    }

    @State private var draft = ServerDraft()
    @State private var original = ServerDraft()
    @State private var argsText = ""
    @State private var argsError: String?
    @State private var raw = false
    @State private var rawText = ""
    @State private var rawError: String?
    @State private var keys: [String: String] = [:]
    @State private var perAccount = false
    @State private var onlySome = false
    @State private var chosen: Set<String> = []
    @State private var confirming: Confirm?
    @State private var error: String?
    @State private var loaded = false
    /// Problems are shown once the definition has been edited, not while the form is still empty.
    @State private var touched = false
    @State private var selectedPair: UUID?

    enum Confirm { case delete, rename }

    var server: Catalog.Server? { serverId.flatMap { model.input?.catalog?.servers[$0] } }
    var isNew: Bool { server == nil }
    var kept: [String] { model.input?.keptInStep ?? [] }
    var expressible: Bool { serverId.flatMap { id in model.input?.catalog.map { Deck.isExpressible(id, catalog: $0) } } ?? true }
    var variables: [String] {
        Catalog.referencedVariables(in: draft.def).filter { !Catalog.hasDefault($0, in: draft.def) }.sorted()
    }
    var nameProblem: String? {
        if !draft.name.isEmpty && !Resolver.isValidName(draft.name) { return "Names can use letters, numbers, dots, - and _ only." }
        if let n = model.input?.catalog?.servers.first(where: { $0.key != serverId && $0.value.name == draft.name }), !draft.name.isEmpty {
            return "There's already a server called \(n.value.name)."
        }
        return nil
    }
    var defProblem: String? { argsError ?? rawError ?? Resolver.basicValidation(draft.def).map(Presenter.serverProblem) }
    var keysChanged: Bool { keys.values.contains { !$0.isEmpty } }
    var accountsChanged: Bool {
        guard let id = serverId, !isNew else { return onlySome }
        let now = Set(model.accounts(on: id))
        return expressible && (onlySome ? chosen : Set(kept)) != now
    }
    /// Why Save is off, for its tooltip; nil when it can save.
    var cantSave: String? {
        if draft.name.isEmpty { return "Enter a name." }
        if let p = nameProblem ?? defProblem { return p }
        if onlySome && chosen.isEmpty { return "Choose at least one account." }
        if !isNew && draft == original && !keysChanged && !accountsChanged { return "Nothing has changed." }
        return nil
    }

    var body: some View {
        Group {
            if serverId == nil && !byHand {
                QuickAddView(quick: quick, onEdit: enterByHand)
            } else {
                form
            }
        }
        .onAppear {
            load()
            if serverId == nil { quick.attach(model); model.quickAdd = quick }
        }
    }

    /// Opens the form with whatever the box has read: the server, the accounts, and any keys found or typed.
    func enterByHand() {
        if !quick.listing, quick.items.count == 1, let it = quick.items.first {
            draft = ServerDraft(name: it.name, def: quick.def(it), notes: nil)
            for r in it.keys {
                if let found = r.found { if r.keep { keys[r.variable] = found.value } }
                else if !r.typed.isEmpty { keys[r.variable] = r.typed }
            }
            onlySome = quick.onlySome
            chosen = quick.chosen
            original.kind = draft.kind
            argsText = ShellWords.join(draft.args)
            rawText = draft.def.prettyString
            touched = true
            quick.items = []
        }
        byHand = true
    }

    var form: some View {
        SheetFrame(title: isNew ? "Add Server" : original.name, error: error, width: 580) {
            if let c = confirming { confirmBox(c) } else { editor }
        } buttons: {
            if confirming == nil {
                if !isNew {
                    Button("Delete…", role: .destructive) { confirming = .delete }.accessibilityIdentifier("server.delete")
                }
                Toggle("Edit as JSON", isOn: $raw).toggleStyle(.checkbox).padding(.leading, 6)
                    .accessibilityIdentifier("server.raw")
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("sheet.cancel")
                Button(isNew ? "Add Server" : "Save") {
                    if !isNew && draft.name != original.name { confirming = .rename } else { save() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(cantSave != nil || model.busy)
                .help(cantSave ?? "")
                .accessibilityIdentifier("server.save")
            }
        }
        .onChange(of: raw) { _, isRaw in
            if isRaw { rawText = draft.def.prettyString; rawError = nil }
            else { argsText = ShellWords.join(draft.args); argsError = nil }
        }
    }

    func load() {
        guard !loaded else { return }
        loaded = true
        if let s = server {
            draft = ServerDraft(name: s.name, def: s.def, notes: s.notes)
            let on = Set(model.accounts(on: serverId!))
            chosen = on
            onlySome = on.count < kept.count
        } else {
            chosen = Set(kept)
        }
        original = draft
        argsText = ShellWords.join(draft.args)
        rawText = draft.def.prettyString
    }

    // MARK: Editor

    var isRemote: Binding<Bool> {
        Binding(get: { draft.kind != .stdio },
                set: { remote in draft.kind = remote ? (original.kind == .stdio ? .http : original.kind) : .stdio; touched = true })
    }

    @ViewBuilder var editor: some View {
        Form {
            TextField("Name:", text: $draft.name, prompt: Text("linear"))
                .accessibilityIdentifier("server.name")
            if let nameProblem { problemText(nameProblem) }
            if raw {
                LabeledContent("Definition:") { rawEditor }
            } else {
                Picker("Type:", selection: isRemote) {
                    Text("Command").tag(false)
                    Text("URL").tag(true)
                }
                .fixedSize()
                .accessibilityIdentifier("server.type")
                if draft.kind == .stdio {
                    TextField(text: $draft.command, prompt: Text("npx")) { Text("Command:").font(.body) }
                        .font(.body.monospaced())
                        .onChange(of: draft.command) { touched = true }
                        .accessibilityIdentifier("server.command")
                    TextField(text: $argsText, prompt: Text("-y @scope/package")) { Text("Arguments:").font(.body) }
                        .font(.body.monospaced())
                        .onChange(of: argsText) { _, t in
                            touched = true
                            do { draft.args = try ShellWords.split(t); argsError = nil } catch { argsError = "An argument has a quote that isn't closed." }
                        }
                        .accessibilityIdentifier("server.args")
                } else {
                    if [.sse, .ws].contains(original.kind) || [.sse, .ws].contains(draft.kind) {
                        Picker("Transport:", selection: $draft.kind) {
                            Text("HTTP").tag(ServerDraft.Kind.http)
                            Text("SSE").tag(ServerDraft.Kind.sse)
                            if original.kind == .ws || draft.kind == .ws { Text("WebSocket").tag(ServerDraft.Kind.ws) }
                        }
                        .fixedSize()
                    }
                    TextField(text: $draft.url, prompt: Text("https://mcp.example.com/mcp")) { Text("URL:").font(.body) }
                        .font(.body.monospaced())
                        .onChange(of: draft.url) { touched = true }
                        .accessibilityIdentifier("server.url")
                }
                LabeledContent(draft.kind == .stdio ? "Environment:" : "Headers:") { pairsEditor }
            }
            if touched, let defProblem { problemText(defProblem) }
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
                .accessibilityIdentifier("server.problem")
        }
    }

    /// Name/value rows with a +/− bar under them, like the environment list in Xcode's scheme editor.
    var pairsEditor: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if draft.pairs.isEmpty {
                    Text(draft.kind == .stdio ? "No variables" : "No headers")
                        .foregroundStyle(.tertiary).frame(maxWidth: .infinity, minHeight: 26)
                }
                ForEach($draft.pairs) { $p in
                    HStack(spacing: 6) {
                        TextField("", text: $p.key, prompt: Text("NAME")).frame(width: 150)
                        TextField("", text: $p.value, prompt: Text("value, or ${KEY} for a saved key"))
                        if Masking.looksSecret(p.value) && Catalog.variables(in: p.value).isEmpty {
                            Button("Make Key") { makeKey(&p) }
                                .controlSize(.small)
                                .help("This looks like a key. Keep it in the Keychain instead of in each account's file.")
                        }
                    }
                    .textFieldStyle(.plain)
                    .font(.body.monospaced())
                    .labelsHidden()
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(selectedPair == p.id ? Color.accentColor.opacity(0.15) : .clear)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { selectedPair = p.id })
                    .onChange(of: p) { touched = true; selectedPair = p.id }
                }
            }
            Divider()
            HStack(spacing: 0) {
                Button { let n = ServerDraft.Pair(key: "", value: ""); draft.pairs.append(n); selectedPair = n.id } label: {
                    Image(systemName: "plus").frame(width: 24, height: 20)
                }
                .help(draft.kind == .stdio ? "Add a variable" : "Add a header")
                .accessibilityLabel(draft.kind == .stdio ? "Add Variable" : "Add Header")
                Divider().frame(height: 16)
                Button {
                    draft.pairs.removeAll { $0.id == selectedPair }; selectedPair = nil; touched = true
                } label: { Image(systemName: "minus").frame(width: 24, height: 20) }
                .disabled(selectedPair == nil)
                .help("Remove the selected row")
                .accessibilityLabel("Remove")
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(2)
        }
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.separator))
    }

    func makeKey(_ p: inout ServerDraft.Pair) {
        let k = p.key.isEmpty ? "\(draft.name.uppercased().replacingOccurrences(of: "-", with: "_"))_KEY" : p.key.uppercased()
        keys[k] = p.value
        p.value = draft.kind == .stdio ? "${\(k)}" : (p.value.lowercased().hasPrefix("bearer ") ? "Bearer ${\(k)}" : "${\(k)}")
    }

    var rawEditor: some View {
        VStack(alignment: .leading) {
            TextEditor(text: $rawText)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 200)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.separator))
                .onChange(of: rawText) { _, t in
                    touched = true
                    if let v = try? JSONValue.parse(t), v.objectValue != nil {
                        rawError = nil; draft = ServerDraft(name: draft.name, def: v, notes: draft.notes)
                    } else { rawError = "That isn't valid JSON." }
                }
                .accessibilityIdentifier("server.json")
        }
    }

    // MARK: Keys

    @ViewBuilder var keysBox: some View {
        if !variables.isEmpty {
            LabeledContent("API Keys:") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(variables, id: \.self) { v in
                        HStack {
                            Text(v).font(.body.monospaced()).frame(width: 150, alignment: .leading)
                            SecureField("", text: binding(v), prompt: Text(saved(v) ? "Saved" : "Not saved yet"))
                                .labelsHidden()
                                .accessibilityIdentifier("server.key.\(v)")
                        }
                    }
                    if kept.count > 1 {
                        DisclosureGroup("Different value per account", isExpanded: $perAccount) {
                            ForEach(kept, id: \.self) { slug in
                                ForEach(variables, id: \.self) { v in
                                    HStack {
                                        Text("\(model.input?.name(slug) ?? slug)  \(v)").font(.callout).frame(width: 200, alignment: .leading)
                                        SecureField("", text: binding("\(slug)/\(v)"), prompt: Text(saved("\(slug)/\(v)") ? "Saved" : "Same as above"))
                                            .labelsHidden()
                                    }
                                }
                            }
                        }
                    }
                    Text("Kept in the Keychain and given to your accounts when you open them from Ornetic or with a terminal command.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    func saved(_ k: String) -> Bool { model.input?.secrets.contains(k) ?? false }
    func binding(_ k: String) -> Binding<String> { Binding(get: { keys[k] ?? "" }, set: { keys[k] = $0 }) }

    // MARK: Accounts

    @ViewBuilder var accountsBox: some View {
        if kept.count > 1 {
            if !expressible {
                LabeledContent("Accounts:") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("It's different on some accounts.").foregroundStyle(.secondary)
                        Button("Make It the Same Everywhere") {
                            Task { if await model.makeSameEverywhere(serverId!) { dismiss() } else { error = model.lastError } }
                        }
                        .accessibilityIdentifier("server.sameEverywhere")
                    }
                }
            } else {
                Picker("Accounts:", selection: $onlySome) {
                    Text("All Accounts").tag(false)
                    Text("Choose…").tag(true)
                }
                .fixedSize()
                .accessibilityIdentifier("server.onlySome")
                if let note = model.input.flatMap(Presenter.allAccountsNote) {
                    LabeledContent("") { Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                        .accessibilityIdentifier("server.allAccountsNote")
                }
                if onlySome {
                    LabeledContent("") {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(kept, id: \.self) { slug in
                                Toggle(model.input?.name(slug) ?? slug, isOn: Binding(
                                    get: { chosen.contains(slug) },
                                    set: { if $0 { chosen.insert(slug) } else { chosen.remove(slug) } }))
                                .toggleStyle(.checkbox)
                                .accessibilityIdentifier("server.on.\(slug)")
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Delete / rename

    @ViewBuilder func confirmBox(_ c: Confirm) -> some View {
        let on = serverId.map(model.accounts(on:)) ?? []
        let who = on.isEmpty ? "No account has it yet." : "\(on.count == 1 ? "It's" : "It's on") \(on.count == 1 ? "on \(model.input?.called(on[0]) ?? on[0])" : Copy.count(on.count, "account") + " (\(model.input?.names(on) ?? ""))")."
        let hasClaude = on.contains { model.identity($0)?.isClaude == true }
        VStack(alignment: .leading, spacing: 10) {
            Text(c == .delete ? "Delete \(original.name)?" : "Rename \(original.name) to \(draft.name)?").font(.headline)
            Text(c == .delete ? "It's removed from every account. \(who)" : "Every account gets the new name. \(who)")
            if hasClaude {
                Text("Connector logins for \(original.name) and permission rules like mcp__\(original.name)__* stop working there.")
                    .foregroundStyle(.secondary)
            }
            Text("You can undo this afterwards.").foregroundStyle(.secondary)
            HStack {
                Button("Cancel") { confirming = nil }.accessibilityIdentifier("server.confirm.cancel")
                Button(c == .delete ? "Delete" : "Rename", role: .destructive) {
                    if c == .delete {
                        Task { if await model.deleteServer(serverId!) { dismiss() } else { error = model.lastError; confirming = nil } }
                    } else { save() }
                }
                .buttonStyle(.borderedProminent).tint(.red)
                .accessibilityIdentifier("server.confirm")
            }
        }
        .padding(12)
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    func save() {
        let values = keys.compactMap { k, v -> (name: String, slug: String?, value: String)? in
            guard !v.isEmpty else { return nil }
            let parts = k.split(separator: "/", maxSplits: 1).map(String.init)
            return parts.count == 2 ? (parts[1], parts[0], v) : (k, nil, v)
        }
        do { try model.saveSecrets(values) } catch { self.error = "Couldn't save the key: \(error.localizedDescription)"; return }
        let onlyKeys = !values.isEmpty && !isNew && draft == original && !accountsChanged
        keys = [:]
        if onlyKeys {
            model.announce(values.count == 1 ? "Saved the key." : "Saved \(values.count) keys.")
            Task { await model.refresh() }
            dismiss(); return
        }
        let accounts: Set<String>? = expressible && kept.count > 1 ? (onlySome ? chosen : Set(kept)) : nil
        let notes = draft.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let ok = await model.saveServer(id: isNew ? nil : serverId, name: draft.name, def: draft.def,
                                            notes: notes.isEmpty ? nil : notes, accounts: accounts)
            if ok { dismiss() } else { error = model.lastError; confirming = nil }
        }
    }
}
