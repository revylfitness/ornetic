import SwiftUI
import ProfileKit
import DeckPresenter

/// Plugins: what's on each shared list, what each folder has, and what Ornetic can install or update (plan §2.12).
struct PluginsPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let input = model.input {
            let p = input.plugins
            Form {
                Section {
                    switch model.pluginProviderTab {
                    case .claude:
                        PageHeader(.plugins)
                    case .codex:
                        PageHeader(title: "Plugins", blurb: "Review the plugins each Codex account is missing from its Claude list.") {
                            Tile(.plugins, size: 48)
                        }
                    case .grok:
                        PageHeader(title: "Plugins", blurb: "Review the plugins each Grok Build account is missing from its Claude list.") {
                            Tile(.plugins, size: 48)
                        }
                    }
                    Picker("Plugin accounts", selection: Binding(get: { model.pluginProviderTab }, set: { model.pluginProviderTab = $0 })) {
                        Text("Claude").tag(PluginProviderTab.claude)
                        Text("Codex").tag(PluginProviderTab.codex)
                        Text("Grok Build").tag(PluginProviderTab.grok)
                    }.pickerStyle(.segmented).accessibilityIdentifier("plugins.provider")
                }
                switch model.pluginProviderTab {
                case .claude: claude(p)
                case .codex: CodexPluginsSections(report: input.codexPlugins)
                case .grok: GrokPluginsSections(report: input.grokPlugins)
                }
            }
            .accessibilityIdentifier("plugins.page")
        }
    }

    @ViewBuilder private func claude(_ p: PluginSyncSnapshot) -> some View {
        ForEach(p.reviewCards, id: \.listId) { card in
            Section { ReviewCardRow(card: card, path: p.report.groups.count > 1 ? settingsPath(card.groupId, p) : nil) }
        }
        ForEach(p.banners, id: \.listId) { banner in
            Section { BannerRow(banner: banner, snapshot: p) }
        }
        if !p.setupRows.isEmpty {
            Section {
                ForEach(p.setupRows) { row in
                    LabeledContent {
                        Button("Check Again") { Task { await model.checkPluginSetup(row.pair) } }
                            .disabled(model.busy || !p.canChange)
                            .accessibilityIdentifier("plugins.setup.check.\(row.id)")
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: "info.circle").foregroundStyle(.secondary).frame(width: 24)
                            Text(row.text).fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityIdentifier("plugins.setup.\(row.id)")
                    }
                }
            } header: {
                Text("Needs Setup")
            }
        }
        automatic(p)
        if p.report.groups.allSatisfy({ $0.plugins.isEmpty }) {
            Section {
                Text("No plugins on the list yet").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 8)
                    .accessibilityIdentifier("plugins.empty")
            } footer: {
                Footer("Turn plugins on in Claude (/plugin). Ornetic shows them here and keeps every account that shares the same settings file in step.")
            }
        }
        ForEach(p.report.groups.filter { !$0.plugins.isEmpty }, id: \.listId) { g in
            Section {
                ForEach(g.plugins, id: \.self) { id in PluginRow(id: id, group: g) }
            } header: {
                Text(p.report.groups.count > 1 ? "Listed in \(settingsPath(g.group.id, p))" : "Plugins")
            }
        }
        folders(p)
        others(p)
        Section {} footer: { Footer(PluginSyncSnapshot.footer).accessibilityIdentifier("plugins.footer") }
    }

    func settingsPath(_ groupId: String, _ p: PluginSyncSnapshot) -> String {
        guard let g = p.report.group(groupId) else { return "" }
        return URL(fileURLWithPath: g.group.settingsPath).tilde(p.home)
    }

    // MARK: Automatic

    @ViewBuilder func automatic(_ p: PluginSyncSnapshot) -> some View {
        let prefs = p.prefs.prefs
        Section {
            autoSwitch(PluginSyncSnapshot.autoInstallTitle, line: PluginSyncSnapshot.autoInstallLine, on: prefs?.autoInstall ?? false,
                       p: p, id: "plugins.auto.install") { model.setPluginAuto(install: $0) }
            autoSwitch(PluginSyncSnapshot.autoUpdateTitle, line: p.autoUpdateLine, on: prefs?.autoUpdate ?? false,
                       p: p, id: "plugins.auto.update") { model.setPluginAuto(update: $0) }
            LabeledContent {
                if model.busy, model.flipping.isEmpty, model.sheet == nil { ProgressView().controlSize(.small) }
                Button("Check for Updates") { Task { await model.checkPluginUpdates() } }
                    .disabled(model.busy || !p.canChange || p.listedCount == 0)
                    .accessibilityIdentifier("plugins.check")
            } label: {
                Text(p.lastCheckText()).foregroundStyle(.secondary).accessibilityIdentifier("plugins.lastCheck")
            }
        } header: {
            Text("Automatic")
        } footer: {
            if p.managed { Footer(PluginPolicy.managedMessage).accessibilityIdentifier("plugins.auto.note") }
        }
    }

    func autoSwitch(_ title: String, line: String, on: Bool, p: PluginSyncSnapshot, id: String, set: @escaping (Bool) -> Void) -> some View {
        LabeledContent {
            Toggle(title, isOn: Binding(get: { on }, set: { if $0 != on { set($0) } }))
                .labelsHidden()
                .toggleStyle(.switch)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] }
                // Turning a switch off always works; turning it on needs everything in order.
                .disabled(model.busy || p.prefs.prefs == nil || (!on && !p.canAuto))
                .accessibilityIdentifier(id)
        } label: {
            RowLabel(name: title, caption: line) { EmptyView() }
        }
    }

    // MARK: Folders

    @ViewBuilder func folders(_ p: PluginSyncSnapshot) -> some View {
        let members = p.report.groups.flatMap(\.members)
        if !members.isEmpty, p.listedCount > 0 {
            Section {
                ForEach(members, id: \.folderListId) { m in
                    let on = p.prefs.prefs?.isSyncOn(m.member.key) ?? !m.syncOff
                    if m.member.hiddenOnly {
                        RowLabel(name: m.member.name, caption: BlockReason.hiddenOnly.message(for: PluginID(name: "", marketplace: ""))) {
                            Monogram(name: m.member.name, size: 24, dim: true)
                        }
                        .accessibilityIdentifier("plugins.folder.\(m.member.id)")
                    } else {
                        LabeledContent {
                            Toggle("Keep plugins in sync", isOn: Binding(get: { on }, set: { if $0 != on { model.setPluginSync(m.member.key, on: $0) } }))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] }
                                .disabled(model.busy || p.prefs.prefs == nil)
                                .accessibilityIdentifier("plugins.folder.switch.\(m.member.id)")
                        } label: {
                            RowLabel(name: m.member.name, caption: URL(fileURLWithPath: m.member.folderReal).tilde(p.home)) {
                                Monogram(name: m.member.name, size: 24)
                            }
                            .accessibilityIdentifier("plugins.folder.\(m.member.id)")
                        }
                    }
                }
            } header: {
                Text("Keep Plugins in Sync")
            } footer: {
                Footer("Accounts that share one folder share its plugins. Turning sync off leaves what's installed there alone.")
            }
        }
    }

    // MARK: Not on the list

    @ViewBuilder func others(_ p: PluginSyncSnapshot) -> some View {
        let extras = p.report.groups.flatMap(\.members).filter { !$0.extra.isEmpty }
        let notes = p.report.groups.flatMap(\.marketplaceNotes)
        if !extras.isEmpty || !notes.isEmpty {
            Section {
                ForEach(extras, id: \.extraListId) { m in
                    LabeledContent(m.member.name) {
                        Text(m.extra.map(\.description).joined(separator: ", ")).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    }
                    .accessibilityIdentifier("plugins.extra.\(m.member.id)")
                }
                ForEach(notes, id: \.self) { n in
                    Text(n.text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("plugins.marketplaceNote")
                }
            } header: {
                Text("Not on the List")
            } footer: {
                if !extras.isEmpty {
                    Footer("Installed in that folder but not turned on in its settings file. Ornetic leaves them alone.")
                }
            }
        }
    }
}

// One form holds every section, and a form tells its rows apart by these: a card and a plugin list for the same
// settings file, or a folder's switch and its extras, must not share one, or the form shows one row's content in
// the other's place.
private extension PluginSyncSnapshot.ReviewCard { var listId: String { "card.\(groupId)" } }
private extension PluginSyncSnapshot.Banner { var listId: String { "banner.\(id)" } }
private extension GroupDrift { var listId: String { "group.\(group.id)" } }
private extension MemberDrift {
    var folderListId: String { "folder.\(member.key)" }
    var extraListId: String { "extra.\(member.key)" }
}

/// "Install 3 plugins on Account 3", with the button that opens the review sheet.
private struct ReviewCardRow: View {
    @Environment(AppModel.self) private var model
    var card: PluginSyncSnapshot.ReviewCard
    var path: String?

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).font(.title3).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text("Some plugins on the list are missing or out of date.").fixedSize(horizontal: false, vertical: true)
                if let path { Text(path).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            if model.busy, model.flipping.isEmpty, model.sheet == nil { ProgressView().controlSize(.small) }
            Button(card.title + "…") { Task { await model.reviewPlugins(groupId: card.groupId) } }
                .buttonStyle(.borderedProminent)
                // The whole title, which names the account; the sentence beside it wraps instead.
                .fixedSize()
                .disabled(model.busy)
                .accessibilityIdentifier("plugins.card.\(card.groupId)")
        }
        .padding(.vertical, 4)
    }
}

/// Something that stops plugin changes, and its one action.
private struct BannerRow: View {
    @Environment(AppModel.self) private var model
    var banner: PluginSyncSnapshot.Banner
    var snapshot: PluginSyncSnapshot

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).font(.title3).frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(banner.text).fixedSize(horizontal: false, vertical: true)
                if banner == .halted {
                    ForEach(snapshot.halts) { h in
                        Text(snapshot.haltText(h)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityIdentifier("plugins.banner.\(banner.id)")
            Spacer(minLength: 8)
            if let title = banner.button {
                Button(title) { act() }
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .disabled(model.busy)
                    .accessibilityIdentifier("plugins.banner.action.\(banner.id)")
            }
        }
        .padding(.vertical, 4)
    }

    func act() {
        switch banner {
        case .halted: model.askResumePluginSync()
        case .historyDamaged: model.askStartNewPluginHistory()
        case .prefsUnreadable: model.askResetPluginPrefs()
        case .cwdNotEmpty: model.revealPluginCwd()
        case .cliTooOld: break
        }
    }
}

/// One listed plugin: its marketplace, then what each folder has.
private struct PluginRow: View {
    var id: PluginID
    var group: GroupDrift

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RowLabel(name: id.name, caption: id.marketplace) { Tile(.plugins, size: 24) }
                .accessibilityIdentifier("plugins.row.\(id.description)")
            ForEach(group.members, id: \.member.key) { m in
                if let s = m.pair(id) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        mark(s).frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(m.member.name): \(PluginCtl.headline(s))").font(.callout).fixedSize(horizontal: false, vertical: true)
                            ForEach(PluginCtl.details(s), id: \.self) { line in
                                Text(line).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.leading, 38)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("plugins.pair.\(m.member.id).\(id.description)")
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder func mark(_ s: PairState) -> some View {
        switch s.headline {
        case .ok:
            if case .updateAvailable? = s.update {
                Image(systemName: "arrow.up.circle.fill").foregroundStyle(.blue).accessibilityLabel("Update available")
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Installed")
            }
        case .missing, .unresolved: Warning()
        case .needsSetup: Image(systemName: "info.circle").foregroundStyle(.secondary).accessibilityLabel("Needs setup")
        case .blocked: Image(systemName: "nosign").foregroundStyle(.secondary).accessibilityLabel("Ornetic can't change this")
        case .syncOff: Image(systemName: "pause.circle").foregroundStyle(.secondary).accessibilityLabel("Sync off")
        }
    }
}
