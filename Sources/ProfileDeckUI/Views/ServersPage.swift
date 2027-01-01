import SwiftUI
import ProfileKit
import DeckPresenter

/// MCP Servers: the shared servers, each a row that opens its page, then servers found only in some accounts.
struct ServersPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let input = model.input {
            let list = Presenter.serversList(input)
            Form {
                Section { PageHeader(.servers) }
                if let card = Presenter.serversCard(input) {
                    Section { StatusRow(status: card) }
                }
                if list.isEmpty {
                    Section {
                        Text("No servers yet").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 8)
                            .accessibilityIdentifier("servers.empty")
                    } footer: { add }
                } else {
                    if !list.shared.isEmpty {
                        Section { rows(list.shared) } footer: { add }
                    }
                    if !list.found.isEmpty {
                        Section {
                            rows(list.found)
                        } header: {
                            Text("Found in Your Accounts")
                        } footer: {
                            VStack(alignment: .leading, spacing: 0) {
                                if !input.isFirstRun {
                                    Footer(Presenter.foundFooter(input))
                                }
                                if list.shared.isEmpty { add }
                            }
                        }
                    }
                }
            }
        }
    }

    var add: some View {
        Below {
            Spacer()
            Button("Add Server…") { model.perform(.addServer) }
                .disabled(model.busy)
                .accessibilityIdentifier("server.add")
        }
    }

    func rows(_ items: [ServerItem]) -> some View {
        ForEach(items) { item in
            Button { model.go(.server(item.name)) } label: {
                HStack(spacing: 6) {
                    RowLabel(name: item.name, caption: item.summary) { Tile(server: item.local) }
                    Spacer(minLength: 8)
                    if let note = item.note {
                        if note.warning { Warning() }
                        Text(note.extraCount > 0 ? "\(note.text) +\(note.extraCount)" : note.text)
                            .foregroundStyle(.secondary).lineLimit(1)
                            .accessibilityIdentifier("servers.note.\(item.name)")
                    }
                    Chevron().padding(.leading, 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("servers.row.\(item.name)")
        }
    }
}

/// One server: what it is, and a switch for each account.
struct ServerPage: View {
    @Environment(AppModel.self) private var model
    let name: String

    var body: some View {
        if let input = model.input, let details = Presenter.serverDetails(name: name, id: Presenter.serverId(named: name, input), input) {
            let id = details.serverId
            Form {
                Section {
                    LabeledContent(details.label) {
                        Text(verbatim: details.value).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            .textSelection(.enabled).accessibilityIdentifier("server.value")
                    }
                    if let signIn = details.signIn {
                        LabeledContent("Login") { Text(signIn).foregroundStyle(.secondary) }
                    }
                    ForEach(details.keys) { key in
                        LabeledContent {
                            if key.saved {
                                Text("Saved").foregroundStyle(.secondary)
                            } else {
                                Warning()
                                Button("Add Key…") { model.sheet = .server(id) }
                                    .accessibilityIdentifier("server.addKey.\(key.name)")
                            }
                        } label: {
                            Text(verbatim: key.name).font(.body.monospaced())
                        }
                    }
                }
                let rows = Presenter.serverAccounts(name: name, id: id, input)
                let claude = rows.filter { $0.tool == .claude }
                let codex = rows.filter { $0.tool == .codex }
                let grok = rows.filter { $0.tool == .grok }
                let antigravity = rows.filter { $0.tool == .antigravity }
                if !claude.isEmpty {
                    Section {
                        ForEach(claude) { line($0, id: id) }
                    } header: {
                        Text(verbatim: Presenter.claudeAccountsHeading(input))
                    } footer: {
                        if codex.isEmpty && grok.isEmpty && antigravity.isEmpty { buttons(id, input) }
                    }
                }
                // Codex's accounts under a heading of their own.
                if !codex.isEmpty {
                    Section {
                        ForEach(codex) { line($0, id: id) }
                    } header: {
                        Text(verbatim: Presenter.codexAccountsHeading)
                    } footer: {
                        VStack(alignment: .leading, spacing: 0) {
                            if let note = Presenter.codexKeyNote(name: name, id: id, input) {
                                Footer(note).accessibilityIdentifier("server.codexKeyNote")
                            }
                            if grok.isEmpty && antigravity.isEmpty { buttons(id, input) }
                        }
                    }
                }
                if !grok.isEmpty {
                    Section {
                        ForEach(grok) { line($0, id: id) }
                    } header: {
                        Text(verbatim: Presenter.grokAccountsHeading)
                    } footer: {
                        VStack(alignment: .leading, spacing: 0) {
                            if let note = Presenter.grokKeyNote(name: name, id: id, input) {
                                Footer(note).accessibilityIdentifier("server.grokKeyNote")
                            }
                            if antigravity.isEmpty { buttons(id, input) }
                        }
                    }
                }
                if !antigravity.isEmpty {
                    Section {
                        ForEach(antigravity) { line($0, id: id) }
                    } header: {
                        Text(verbatim: Presenter.antigravityAccountsHeading)
                    } footer: {
                        buttons(id, input)
                    }
                }
            }
        } else {
            Text("This server is gone.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    func line(_ row: SwitchRow, id: String?) -> some View {
        SwitchLine(state: row.state, title: row.name, key: AppModel.switchKey(server: name, slug: row.id), id: "server.switch.\(row.id)",
                   flip: { on in if let id { Task { await model.flipServer(name, id: id, slug: row.id, on: on) } } },
                   replace: { if let id { model.askUseShared(name, id: id, slug: row.id) } },
                   open: { model.perform(.openAccount(slug: row.id)) }, openTitle: row.openTitle) {
            RowLabel(name: row.name, caption: row.state.caption, detail: row.state.detail) { Monogram(name: row.name, size: 24, dim: row.loggedOut) }
                .accessibilityIdentifier("server.account.\(row.id)")
        }
    }

    @ViewBuilder func buttons(_ id: String?, _ input: DeckInput) -> some View {
        if let id { sharedButtons(id, input) } else { foundButtons(input) }
    }

    func sharedButtons(_ id: String, _ input: DeckInput) -> some View {
        Below {
            Button("Remove Server…") { model.askRemoveServer(id) }
                .disabled(model.busy)
                .accessibilityIdentifier("server.remove")
            Spacer()
            if !Presenter.canTurnOnForAll(name: name, id: id, input).isEmpty {
                Button("Turn On for All") { Task { await model.turnOnForAll(name, id: id) } }
                    .disabled(model.busy)
                    .accessibilityIdentifier("server.allOn")
            }
            Button("Edit…") { model.sheet = .server(id) }
                .disabled(model.busy)
                .accessibilityIdentifier("server.edit")
        }
    }

    func foundButtons(_ input: DeckInput) -> some View {
        let found = Presenter.foundDefinition(name, input)
        let everyone = found?.has.count == input.visible.count
        return VStack(alignment: .leading, spacing: 0) {
            Footer(Presenter.foundServerFooter(name: name, input)).accessibilityIdentifier("server.foundFooter")
            // A server no other account could take is never offered everywhere.
            if found != nil {
                Below {
                    Spacer()
                    Button(everyone ? "Keep on Every Account" : "Add to Every Account") { Task { await model.addToEveryAccount(name) } }
                        .disabled(model.busy)
                        .accessibilityIdentifier("server.addToAll")
                }
            }
        }
    }
}
