import SwiftUI
import ProfileKit
import DeckPresenter

/// One account in the detail column: who it is, how to open it, and what it shares.
struct AccountPage: View {
    @Environment(AppModel.self) private var model
    let slug: String

    @State private var name = ""
    @FocusState private var nameFocused: Bool

    var identity: Identity? { model.identity(slug) }
    var status: ProfileStatus? { model.input?.scan.status(slug) }
    var row: AccountRow? { model.accounts.first { $0.id == slug } }

    var body: some View {
        if let i = identity, let input = model.input {
            Form {
                Section { header(i) }
                if model.shownPluginNoticeSlug == slug { pluginNotice }
                if i.isCodex, let member = input.codexPlugins.members.first(where: { $0.slugs.contains(slug) }) {
                    Section("Plugins") {
                        ForEach(member.rows) { row in LabeledContent(row.codexID) { Text(verbatim: row.detail) } }
                        Button("Review Codex plugins") {
                            model.pluginProviderTab = .codex
                            model.go(.item(.page(.plugins)))
                        }
                    }
                }
                if i.isGrok {
                    let installed = input.grokAccountPlugins[slug] ?? []
                    let member = input.grokPlugins.members.first(where: { $0.slugs.contains(slug) })
                    if !installed.isEmpty || member != nil {
                        Section("Plugins") {
                            ForEach(installed) { p in
                                LabeledContent(p.displayName) { Text(verbatim: p.detail).foregroundStyle(.secondary) }
                                    .accessibilityIdentifier("account.grokPlugins.\(p.id)")
                            }
                            if let member {
                                ForEach(member.rows.filter { r in !installed.contains(where: { $0.id == r.grokID }) }) { row in
                                    LabeledContent(row.grokID) { Text(verbatim: row.detail).foregroundStyle(.secondary) }
                                }
                                Button("Review Grok Build plugins") {
                                    model.pluginProviderTab = .grok
                                    model.go(.item(.page(.plugins)))
                                }
                                .accessibilityIdentifier("account.grokPlugins.review")
                            }
                        }
                    }
                }
                if i.isAntigravity, let plugins = input.antigravityPlugins[slug], !plugins.isEmpty {
                    Section("Plugins") {
                        ForEach(plugins) { p in
                            LabeledContent(p.displayName) { Text(verbatim: p.detail).foregroundStyle(.secondary) }
                                .accessibilityIdentifier("account.antigravityPlugins.\(p.id)")
                        }
                    }
                }
                if let s = Presenter.accountStatus(input, slug: slug) {
                    Section { StatusRow(status: s) }
                }
                Section {
                    LabeledContent("Name") {
                        TextField("Name", text: $name, prompt: Text(i.displayName))
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 240)
                            .focused($nameFocused)
                            .onSubmit(commitName)
                            .disabled(i.slug == "claude-explicit")
                            .help(i.slug == "claude-explicit" ? "This account's name comes from its folder." : "")
                            .accessibilityIdentifier("account.name")
                        Button("Save", action: commitName)
                            .disabled(model.busy || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name == i.displayName || i.slug == "claude-explicit")
                            .accessibilityIdentifier("account.saveName")
                    }
                    LabeledContent("Login") {
                        HStack {
                            Text(Copy.login(status)).foregroundStyle(.secondary).accessibilityIdentifier("account.login.text")
                            // The button takes along the login reference the account has while it is drawn.
                            Button(status?.kind == .notLoggedIn ? "Log In" : "Log In Again") { [reference = model.loginReference(slug)] in
                                model.logIn(slug, reference: reference)
                            }
                                .accessibilityIdentifier("account.sheet.login")
                        }
                    }
                    LabeledContent("Folder") {
                        HStack {
                            PathText(path: i.dir.tilde(model.env.home))
                            Button("Show in Finder") { model.reveal(i.dir) }.accessibilityIdentifier("account.reveal")
                        }
                    }
                }
                switch i.tool {
                case .claude: sharing(input)
                case .codex: codexSharing(input)
                case .grok: grokSharing(input)
                case .antigravity: antigravitySharing(input)
                }
                if i.isClaude { plugins(input.plugins) }
                details
                if !i.isDefault && !LinkInspector.isSource(folder: i.dir, source: input.shared.folder) {
                    Section {
                        HStack {
                            Spacer()
                            Button("Remove Account…") { model.sheet = .removeAccount(slug) }
                                .accessibilityIdentifier("account.remove")
                        }
                    }
                }
            }
            .onAppear { name = i.displayName }
        } else {
            Text("This account is gone.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Header

    func header(_ i: Identity) -> some View {
        HStack(spacing: 14) {
            Monogram(name: row?.name ?? Copy.name(i), size: 48, dim: row?.primary == .logIn)
            VStack(alignment: .leading, spacing: 2) {
                Text(row?.name ?? Copy.name(i)).font(.title2.weight(.semibold))
                Text(status?.kind == .notLoggedIn ? "Not logged in" : (row?.detail ?? "")).foregroundStyle(.secondary)
                if let n = row?.openSessions, n > 0 {
                    Text("\(Copy.count(n, "session")) open").font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("account.sessions")
                }
            }
            Spacer()
            if row?.primary == .logIn {
                Button("Log In") { [reference = model.loginReference(slug)] in model.logIn(slug, reference: reference) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("account.\(slug).login")
            } else {
                Menu("Open") {
                    ForEach(model.openMenu(slug)) { item in
                        Button(item.title) {
                            if let p = item.path { model.open(slug, folder: URL(fileURLWithPath: p)) } else { model.chooseAndOpen(slug) }
                        }
                    }
                } primaryAction: { model.perform(.openAccount(slug: slug)) }
                .menuStyle(.button)
                .buttonStyle(.borderedProminent)
                .fixedSize()
                .help("Opens \(Presenter.appName(identity?.tool ?? .claude)) in \(Presenter.lastFolder(model.input?.settings ?? AppSettings(), home: model.env.home)) (⌘O)")
                .accessibilityIdentifier("account.\(slug).open")
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: Sharing

    /// One switch for each part of the shared setup, the same switches the pages have.
    @ViewBuilder func sharing(_ input: DeckInput) -> some View {
        Section {
            ForEach(SetupPage.sidebar.filter { !$0.items.isEmpty }) { page in
                let item = page.items[0]
                SwitchLine(state: Presenter.folderSwitch(item, slug: slug, input), title: page.title, key: AppModel.switchKey(item: item, slug: slug),
                           id: "account.share.\(page.rawValue)",
                           flip: { on in Task { await model.flipShared(item, slug: slug, on: on) } }) {
                    RowLabel(name: page.title, caption: Presenter.folderSwitch(item, slug: slug, input).caption) { Tile(page, size: 24) }
                }
            }
        } header: {
            Text("Shared Setup")
        } footer: {
            Footer("When off, this account keeps a separate copy you can change on its own. Servers are turned on and off from each server's page.")
        }
    }

    /// A Codex account's Shared Setup: its servers keep in step with the shared list, or it keeps only its own.
    @ViewBuilder func codexSharing(_ input: DeckInput) -> some View {
        let state = Presenter.keepInStepSwitch(slug: slug, input)
        Section {
            SwitchLine(state: state, title: SetupPage.servers.title, key: AppModel.switchKey(item: "servers", slug: slug),
                       id: "account.share.servers",
                       flip: { on in Task { await model.keepServersInStep(slug, on: on) } }) {
                RowLabel(name: SetupPage.servers.title, caption: state.caption) { Tile(SetupPage.servers, size: 24) }
            }
            // The shared instructions (Codex reads them as its AGENTS.md) and skills, where Codex has a switch.
            ForEach([SetupPage.instructions, .skills]) { page in
                let item = page.items[0]
                if let row = Presenter.codexFolderAccounts(item, input).first(where: { $0.id == slug }) {
                    SwitchLine(state: row.state, title: page.title, key: AppModel.switchKey(item: item, slug: slug),
                               id: "account.share.\(page.rawValue)",
                               flip: { on in Task { await model.flipShared(item, slug: slug, on: on) } }) {
                        RowLabel(name: page.title, caption: row.state.caption, detail: row.state.detail) { Tile(page, size: 24) }
                    }
                }
            }
        } header: {
            Text("Shared Setup")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Presenter.codexAccountNotes(slug: slug, input), id: \.self) { Footer($0) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("account.codexNotes")
        }
    }

    /// A Grok Build account's Shared Setup: servers, instructions (AGENTS.md), skills, and agents.
    @ViewBuilder func grokSharing(_ input: DeckInput) -> some View {
        let state = Presenter.keepInStepSwitch(slug: slug, input)
        Section {
            SwitchLine(state: state, title: SetupPage.servers.title, key: AppModel.switchKey(item: "servers", slug: slug),
                       id: "account.share.servers",
                       flip: { on in Task { await model.keepServersInStep(slug, on: on) } }) {
                RowLabel(name: SetupPage.servers.title, caption: state.caption) { Tile(SetupPage.servers, size: 24) }
            }
            ForEach([SetupPage.instructions, .skills, .agents]) { page in
                let item = page.items[0]
                if let row = Presenter.grokFolderAccounts(item, input).first(where: { $0.id == slug }) {
                    SwitchLine(state: row.state, title: page.title, key: AppModel.switchKey(item: item, slug: slug),
                               id: "account.share.\(page.rawValue)",
                               flip: { on in Task { await model.flipShared(item, slug: slug, on: on) } }) {
                        RowLabel(name: page.title, caption: row.state.caption, detail: row.state.detail) { Tile(page, size: 24) }
                    }
                }
            }
        } header: {
            Text("Shared Setup")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Presenter.grokAccountNotes(slug: slug, input), id: \.self) { Footer($0) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("account.grokNotes")
        }
    }

    /// An Antigravity account's Shared Setup: its mcp_config.json and shared skills.
    @ViewBuilder func antigravitySharing(_ input: DeckInput) -> some View {
        let state = Presenter.keepInStepSwitch(slug: slug, input)
        Section {
            SwitchLine(state: state, title: SetupPage.servers.title, key: AppModel.switchKey(item: "servers", slug: slug),
                       id: "account.share.servers",
                       flip: { on in Task { await model.keepServersInStep(slug, on: on) } }) {
                RowLabel(name: SetupPage.servers.title, caption: state.caption) { Tile(SetupPage.servers, size: 24) }
            }
            if let row = Presenter.antigravityFolderAccounts("skills", input).first(where: { $0.id == slug }) {
                SwitchLine(state: row.state, title: SetupPage.skills.title, key: AppModel.switchKey(item: "skills", slug: slug),
                           id: "account.share.skills",
                           flip: { on in Task { await model.flipShared("skills", slug: slug, on: on) } }) {
                    RowLabel(name: SetupPage.skills.title, caption: row.state.caption, detail: row.state.detail) { Tile(SetupPage.skills, size: 24) }
                }
            }
        } header: {
            Text("Shared Setup")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Presenter.antigravityAccountNotes(slug: slug, input), id: \.self) { Footer($0) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("account.antigravityNotes")
        }
    }

    // MARK: Plugins

    /// Shown once after Add Account when this account's settings list plugins.
    var pluginNotice: some View {
        Section {
            HStack(alignment: .center, spacing: 10) {
                Tile(.plugins, size: 24)
                Text(PluginSyncSnapshot.addAccountNotice).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("OK") { model.dismissPluginNotice() }.accessibilityIdentifier("account.pluginNotice.ok")
                Button("Show Plugins") { model.openPluginsFromNotice() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("account.pluginNotice.show")
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("account.pluginNotice")
        }
    }

    /// What this folder has of each listed plugin.
    @ViewBuilder func plugins(_ p: PluginSyncSnapshot) -> some View {
        if let lines = p.accountLines(slug) {
            Section {
                ForEach(lines, id: \.plugin) { line in
                    LabeledContent(line.plugin.name) {
                        Text(line.text).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    }
                    .accessibilityIdentifier("account.plugins.\(line.plugin.description)")
                }
            } header: {
                Text("Plugins")
            } footer: {
                Below {
                    Spacer()
                    Button("Show Plugins") { model.go(.item(.page(.plugins))) }
                        .accessibilityIdentifier("account.plugins.show")
                }
            }
        }
    }

    // MARK: Details

    @ViewBuilder var details: some View {
        let used = status?.config.connectorsEverConnected ?? []
        let ps = model.input?.pluginServers[slug] ?? []
        if !used.isEmpty || !ps.isEmpty {
            Section {
                DisclosureGroup("Details") {
                    if !used.isEmpty {
                        LabeledContent("Connectors it has used") {
                            VStack(alignment: .trailing, spacing: 2) {
                                ForEach(used, id: \.self) { c in
                                    HStack(spacing: 4) {
                                        if status?.config.needsAuth.contains(c) == true {
                                            Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                                                .help(identity?.isClaude == true ? "Needs login in Claude (/mcp)" : "Needs a login in \(identity?.tool.appName ?? "Codex")")
                                        }
                                        Text(c)
                                    }
                                }
                            }
                        }
                    }
                    if !ps.isEmpty {
                        LabeledContent("Servers from plugins") {
                            VStack(alignment: .trailing, spacing: 2) {
                                ForEach(ps, id: \.self) { p in
                                    HStack(spacing: 6) { Text(p.server).font(.body.monospaced()); Text(p.plugin).foregroundStyle(.secondary) }
                                }
                            }
                        }
                    }
                }
                .accessibilityIdentifier("account.details")
            }
        }
    }

    func commitName() {
        guard let i = identity, i.slug != "claude-explicit" else { return }
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { name = i.displayName; return }
        if n != i.displayName { Task { await model.rename(slug, to: n, color: nil) } }
    }
}

/// "Move work to the Trash?"
struct RemoveAccountSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let slug: String
    @State private var deleteLogin = false
    @State private var error: String?
    @State private var working = false

    var body: some View {
        let i = model.identity(slug)
        let plan = i.flatMap { id in model.input.map { ProfileManager.removalPlan(id, scan: $0.scan) } }
        let name = i.map(Copy.name) ?? slug
        let sessions = plan?.runningSessions ?? 0
        SheetFrame(title: plan?.folder != nil ? "Move \(name) to the Trash?" : "Stop showing \(name)?", error: error, width: 440, fits: true) {
            if let f = plan?.folder {
                Text("Its folder \(f.tilde(model.env.home)) goes to the Trash. You can put it back from there.")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Its folder stays where it is. Ornetic just stops showing it.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let plan, plan.loginGoesToTrash {
                Text(CodexLoginFile.goesToTrash)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("account.remove.loginInFolder")
            }
            if plan?.tool == .codex {
                Text("Logins to servers are shared by every Codex folder, so they stay.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let plan, sessions > 0 {
                Label(ProfileManager.quitFirst(plan), systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("account.remove.sessions")
            }
            if plan?.keychainItemExists == true {
                Toggle("Also delete its saved login", isOn: $deleteLogin)
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("account.remove.login")
            }
        } buttons: {
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("sheet.cancel")
            Button(plan?.folder != nil ? "Move to Trash" : "Stop Showing", role: .destructive) {
                working = true
                Task {
                    defer { working = false }
                    if let e = await model.removeAccount(slug, deleteLogin: deleteLogin) { error = e } else { dismiss() }
                }
            }
            .disabled(i == nil || sessions > 0 || working)
            .accessibilityIdentifier("account.remove.confirm")
        }
    }
}

/// A new account: just a name.
struct NewAccountSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var error: String?
    @State private var working = false
    @State private var useShared = true
    @State private var tool: Identity.Tool = .claude
    /// "Log In Now" is on until the person turns it off. It counts only while its checkbox is drawn.
    @State private var logInNow = true

    var body: some View {
        SheetFrame(title: "New Account", error: error, width: 420, fits: true) {
            let showCodex = model.input.map(Presenter.codexAvailable) == true
            let showGrok = model.input.map(Presenter.grokAvailable) == true
            if showCodex || showGrok {
                Picker("App", selection: $tool) {
                    Text("Claude Code").tag(Identity.Tool.claude)
                    if showCodex { Text("Codex").tag(Identity.Tool.codex) }
                    if showGrok { Text("Grok Build").tag(Identity.Tool.grok) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("newAccount.tool")
            }
            VStack(alignment: .leading, spacing: 6) {
                TextField("Name", text: $name).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("newAccount.name")
                    .onSubmit(create)
                Text(model.newFolder(for: name, tool: tool)).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("newAccount.folder")
            }
            Toggle("Use Shared Setup", isOn: $useShared).toggleStyle(.checkbox)
                .accessibilityIdentifier("newAccount.shared")
            // Drawn only while the chosen app's login can run inside Ornetic. Until that is known, it is not.
            if model.login.available(tool) {
                Toggle(AccountLoginText.logInNow, isOn: $logInNow).toggleStyle(.checkbox)
                    .accessibilityIdentifier("newAccount.logInNow")
            }
            Text(Presenter.newAccountText(tool: tool, useShared: useShared))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("newAccount.text")
            Button("Use an existing folder…") {
                Task {
                    do { if try await model.addExistingFolder(preferredTool: tool) { dismiss() } } catch { self.error = Copy.scrub(error.localizedDescription) }
                }
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("newAccount.existing")
        } buttons: {
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("sheet.cancel")
            Button("Create", action: create)
                .keyboardShortcut(.defaultAction)
                .disabled(!AppModel.isNamed(name) || working)
                .accessibilityIdentifier("newAccount.create")
        }
        // What works inside Ornetic is asked again each time the sheet is put up.
        .onAppear { model.login.refreshAvailability() }
    }

    /// Makes the account and closes the sheet. "Log In Now" goes by the checkbox as it was when Create was
    /// pressed, and the model runs it once the sheet has gone. Cancel and "Use an existing folder…" never ask for it.
    func create() {
        guard AppModel.isNamed(name), !working else { return }
        working = true
        let chosen = tool
        let shown = model.login.available(chosen)
        let on = logInNow
        let mark = model.mainSheetMark
        Task {
            defer { working = false }
            do {
                let made = try await model.createAccount(name: name, useShared: useShared, tool: chosen)
                model.logInNowWhenSheetHasGone(shown: shown, on: on, made: made, mark: mark)
                dismiss()
            } catch { self.error = Copy.scrub(error.localizedDescription) }
        }
    }
}
