import SwiftUI
import ProfileKit
import DeckPresenter

/// Skills, Agents, Commands, Claude Settings or Instructions: which accounts share it, and what's shared.
struct SharedPage: View {
    @Environment(AppModel.self) private var model
    let page: SetupPage

    var item: String { page.items.first ?? "" }

    var body: some View {
        if let input = model.input {
            Form {
                Section { PageHeader(page) }
                Section {
                    ForEach(Presenter.folderAccounts(item, input)) { row in
                        SwitchLine(state: row.state, title: row.name, key: AppModel.switchKey(item: item, slug: row.id), id: "share.switch.\(row.id)",
                                   flip: { on in Task { await model.flipShared(item, slug: row.id, on: on) } }) {
                            RowLabel(name: row.name, caption: row.state.caption) { Monogram(name: row.name, size: 24, dim: row.loggedOut) }
                                .accessibilityIdentifier("share.account.\(row.id)")
                        }
                    }
                } header: {
                    Text(verbatim: Presenter.claudeAccountsHeading(input))
                }
                let codex = Presenter.codexFolderAccounts(item, input)
                if !codex.isEmpty {
                    Section {
                        ForEach(codex) { row in
                            SwitchLine(state: row.state, title: row.name, key: AppModel.switchKey(item: item, slug: row.id), id: "share.switch.\(row.id)",
                                       flip: { on in Task { await model.flipShared(item, slug: row.id, on: on) } }) {
                                RowLabel(name: row.name, caption: row.state.caption, detail: row.state.detail) {
                                    Monogram(name: row.name, size: 24, dim: row.loggedOut)
                                }
                                .accessibilityIdentifier("share.account.\(row.id)")
                            }
                        }
                    } header: {
                        Text(verbatim: Presenter.codexAccountsHeading)
                    } footer: {
                        if page == .skills {
                            Footer("Shared skills are added next to Codex's own. Turning this off removes only those.")
                                .accessibilityIdentifier("share.codexFooter")
                        }
                    }
                }
                let grok = Presenter.grokFolderAccounts(item, input)
                if !grok.isEmpty {
                    Section {
                        ForEach(grok) { row in
                            SwitchLine(state: row.state, title: row.name, key: AppModel.switchKey(item: item, slug: row.id), id: "share.switch.\(row.id)",
                                       flip: { on in Task { await model.flipShared(item, slug: row.id, on: on) } }) {
                                RowLabel(name: row.name, caption: row.state.caption, detail: row.state.detail) {
                                    Monogram(name: row.name, size: 24, dim: row.loggedOut)
                                }
                                .accessibilityIdentifier("share.account.\(row.id)")
                            }
                        }
                    } header: {
                        Text(verbatim: Presenter.grokAccountsHeading)
                    } footer: {
                        if page == .skills {
                            Footer("Shared skills are added next to Grok Build's own. Turning this off removes only those.")
                                .accessibilityIdentifier("share.grokFooter")
                        } else if page == .agents {
                            Footer("Shared agents are added next to Grok Build's own. Turning this off removes only those.")
                                .accessibilityIdentifier("share.grokAgentsFooter")
                        }
                    }
                }
                let antigravity = Presenter.antigravityFolderAccounts(item, input)
                if !antigravity.isEmpty {
                    Section {
                        ForEach(antigravity) { row in
                            SwitchLine(state: row.state, title: row.name, key: AppModel.switchKey(item: item, slug: row.id), id: "share.switch.\(row.id)",
                                       flip: { on in Task { await model.flipShared(item, slug: row.id, on: on) } }) {
                                RowLabel(name: row.name, caption: row.state.caption, detail: row.state.detail) {
                                    Monogram(name: row.name, size: 24, dim: row.loggedOut)
                                }
                                .accessibilityIdentifier("share.account.\(row.id)")
                            }
                        }
                    } header: {
                        Text(verbatim: Presenter.antigravityAccountsHeading)
                    } footer: {
                        if page == .skills {
                            Footer("Shared skills are added next to Antigravity's own. Turning this off removes only those.")
                                .accessibilityIdentifier("share.antigravityFooter")
                        }
                    }
                }
                Section {
                    content(input.shared)
                } header: {
                    Text("Shared \(page == .settings ? "Settings" : page.title)")
                } footer: {
                    Below {
                        if page == .settings {
                            Text("Only the names are shown here.").font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Show in Finder") {
                            let url = input.shared.folder.appendingPathComponent(item)
                            model.reveal(input.shared.available.contains(item) ? url : input.shared.folder)
                        }
                        .accessibilityIdentifier("share.reveal")
                    }
                }
            }
        }
    }

    @ViewBuilder func content(_ shared: SharedFiles) -> some View {
        switch page {
        case .skills, .agents, .commands:
            let names = shared.entries[item] ?? []
            if names.isEmpty { none("No shared \(item) yet") }
            ForEach(names, id: \.self) { name in
                RowLabel(name: name, caption: nil) { Tile(symbol: page.symbol, size: 24) }
                    .accessibilityIdentifier("share.entry.\(name)")
            }
        case .settings:
            if shared.settingsKeys.isEmpty { none("No shared settings yet") }
            ForEach(shared.settingsKeys, id: \.self) { key in
                Text(verbatim: key).font(.body.monospaced()).accessibilityIdentifier("share.entry.\(key)")
            }
        case .instructions:
            if let text = shared.instructions, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(verbatim: text.trimmingCharacters(in: .newlines))
                    .font(.callout.monospaced())
                    .lineLimit(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("share.text")
            } else {
                none("No shared instructions yet")
            }
        case .servers, .plugins:
            EmptyView()
        }
    }

    func none(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 8).accessibilityIdentifier("share.empty")
    }
}
