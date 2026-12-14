import SwiftUI
import AppKit
import ProfileKit
import DeckPresenter

/// Settings: General and History, nothing else.
public struct SettingsView: View {
    @Environment(AppModel.self) private var model
    public init() {}

    public var body: some View {
        @Bindable var model = model
        TabView(selection: $model.settingsTab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag(SettingsTab.general)
            HistorySettings().tabItem { Label("History", systemImage: "clock.arrow.circlepath") }.tag(SettingsTab.history)
        }
        .frame(width: 560, height: model.menuBarAvailable ? 520 : 460)
    }
}

struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @State private var s = AppSettings()
    @State private var loaded = false
    @State private var message: String?

    var identities: [Identity] { model.input?.visible ?? [] }
    func commandsOn(_ tool: Identity.Tool) -> Bool {
        identities.contains { $0.tool == tool && Launcher.shimState($0, env: model.env) == .installed }
    }
    var hasCodex: Bool { identities.contains(where: \.isCodex) }

    var body: some View {
        Form {
            if model.menuBarAvailable { MenuBarSettings(s: $s) }
            Picker("Terminal app", selection: $s.terminalApp) {
                ForEach(["Terminal", "iTerm", "Ghostty", "Warp"], id: \.self) { Text($0).tag($0) }
            }
            if model.env.claudePath == nil || s.claudePathOverride != nil {
                TextField("Claude Code path", text: Binding(get: { s.claudePathOverride ?? "" },
                                                             set: { s.claudePathOverride = $0.isEmpty ? nil : $0 }),
                          prompt: Text("/usr/local/bin/claude"))
                    .font(.body.monospaced())
                if model.env.claudePath == nil {
                    Text("Claude Code wasn't found. Enter where it's installed.").font(.caption).foregroundStyle(.orange)
                }
            }
            Section {
                Toggle("claude-<name> commands", isOn: Binding(get: { commandsOn(.claude) }, set: { setCommands($0, tool: .claude) }))
                    .accessibilityIdentifier("settings.commands")
                if hasCodex {
                    Toggle("codex-<name> commands", isOn: Binding(get: { commandsOn(.codex) }, set: { setCommands($0, tool: .codex) }))
                        .accessibilityIdentifier("settings.codexCommands")
                }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            } footer: {
                Footer(hasCodex
                       ? "Type claude-work or codex-work (or any account's name) in a terminal to start that account with its keys. Needs ~/.local/bin on your PATH."
                       : "Type claude-work (or any account's name) in a terminal to start that account with its keys. Needs ~/.local/bin on your PATH.")
            }
            let hidden = model.input?.scan.identities.filter { s.hiddenAccounts.contains($0.slug) }.count ?? 0
            if hidden > 0 || s.showHidden {
                Toggle("Show hidden accounts (\(hidden))", isOn: $s.showHidden).accessibilityIdentifier("settings.showHidden")
            }
        }
        .formStyle(.grouped)
        .onAppear { if !loaded { s = model.input?.settings ?? AppSettings.load(model.env); loaded = true } }
        // macOS's own answers can change in System Settings while this is open.
        .task { await model.readSystemStates() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.readSystemStates() }
        }
        .onChange(of: s) { _, new in if loaded { model.saveSettings(new) } }
    }

    func setCommands(_ on: Bool, tool: Identity.Tool) {
        do {
            if on {
                let done = try Launcher.installShims(identities, env: model.env, tool: tool)
                if tool == .claude { s.shimsInstalled = true } else if tool == .codex { s.codexCommands = true }
                message = "Added \(Copy.count(done.count, "command")) to \(model.env.localBin.tilde(model.env.home))."
            } else {
                let gone = Launcher.removeShims(env: model.env, tool: tool)
                if tool == .claude { s.shimsInstalled = false } else if tool == .codex { s.codexCommands = false }
                message = "Removed \(Copy.count(gone.count, "command"))."
            }
        } catch { message = Copy.scrub(error.localizedDescription) }
    }
}

/// "Show in menu bar", "Open at login" and "Notify me", shown only where the menu bar can be on.
struct MenuBarSettings: View {
    @Environment(AppModel.self) private var model
    @Binding var s: AppSettings

    var body: some View {
        Section {
            Toggle(SettingsCopy.showInMenuBar, isOn: $s.showInMenuBar).accessibilityIdentifier("settings.menuBar")
            if let item = model.loginItem {
                Toggle(SettingsCopy.openAtLogin, isOn: Binding(get: { model.loginState != .off }, set: { model.setOpenAtLogin($0) }))
                    .disabled(!s.showInMenuBar)
                    .accessibilityIdentifier("settings.openAtLogin")
                if model.loginState == .needsOK {
                    note(SettingsCopy.loginNeedsOK, button: SettingsCopy.openLoginItems) { item.openSystemSettings() }
                }
                if let m = model.loginMessage { Text(m).font(.caption).foregroundStyle(.orange) }
            }
            Toggle(SettingsCopy.notify, isOn: $s.notifyOutside)
                .disabled(!s.showInMenuBar)
                .accessibilityIdentifier("settings.notify")
            if let n = model.notifier, s.showInMenuBar, s.notifyOutside, model.noticePermission == .denied {
                note(SettingsCopy.noticesOff, button: SettingsCopy.openNoticeSettings) { n.openSettings() }
            }
        } footer: {
            Footer(SettingsCopy.caption)
        }
    }

    func note(_ text: String, button: String, action: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button(button, action: action).controlSize(.small)
        }
    }
}

struct HistorySettings: View {
    @Environment(AppModel.self) private var model

    var changes: [ChangePlan] {
        (model.input?.plans ?? []).filter { [.applied, .partial, .failed, .replaced].contains($0.status) }
    }

    var plugins: PluginSyncSnapshot { model.pluginSnapshot }

    var body: some View {
        let p = plugins
        if changes.isEmpty && p.history.isEmpty && p.orphans.isEmpty {
            Text("Changes you make show up here, with Undo.").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // A card of rows, like the General tab and the main window.
            Form {
                if !changes.isEmpty {
                    Section { ForEach(changes, id: \.id) { p in HistoryRow(plan: p) } }
                }
                if !p.history.isEmpty || !p.orphans.isEmpty {
                    Section {
                        ForEach(p.history) { row in PluginHistoryRow(row: row) }
                        ForEach(p.orphans) { o in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(o.memberName): \(Copy.scrub(o.text))").fixedSize(horizontal: false, vertical: true)
                                Text(o.at.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                            .accessibilityIdentifier("history.plugins.orphan.\(o.id)")
                        }
                    } header: {
                        Text("Plugin Installs and Updates")
                    } footer: {
                        Footer("Plugin installs and updates can't be undone in Ornetic.")
                    }
                    .accessibilityIdentifier("history.plugins")
                }
            }
            .formStyle(.grouped)
        }
    }
}

/// One plugin run: what it did, when, and what each step said. No Undo.
struct PluginHistoryRow: View {
    var row: PluginSyncSnapshot.PlanRow

    static func title(_ plan: PluginPlan) -> String {
        let kinds = Set(plan.steps.map(\.kind))
        let verb = kinds == [.update] ? "Update" : kinds == [.install] ? "Install" : "Install and update"
        var names: [String] = []
        for s in plan.steps where !names.contains(s.plugin.name) { names.append(s.plugin.name) }
        let shown = names.count > 3 ? names.prefix(3).joined(separator: ", ") + " and \(names.count - 3) more" : names.joined(separator: ", ")
        return "\(verb) \(shown)" + (plan.origin == .auto ? " (automatic)" : "")
    }

    static func statusText(_ s: PluginHistory.PlanStatus) -> String {
        switch s {
        case .running: "Running"
        case .applied: "Done"
        case .cancelled: "Cancelled"
        case .expired: "Expired"
        case .pending: "Not run"
        case .failed: "Didn't finish"
        case .partial: "Partly done"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(Self.title(row.plan)).fontWeight(.medium)
            Text("\(row.lastAt.formatted(date: .abbreviated, time: .shortened)) · \(Self.statusText(row.status))")
                .font(.caption)
                .foregroundStyle([.applied, .cancelled].contains(row.status) ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
            ForEach(row.steps.filter { $0.result != nil }) { s in
                Text("\(s.memberName): \(Copy.scrub(s.result ?? ""))").font(.caption)
                    .foregroundStyle(s.state == .finished ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("history.plugins.\(row.id)")
    }
}

struct HistoryRow: View {
    @Environment(AppModel.self) private var model
    var plan: ChangePlan

    var statusText: String {
        switch plan.status {
        case .applied: "Done"
        case .partial: "Partly done"
        case .failed: "Didn't finish"
        case .replaced: "Replaced by a newer change"
        default: ""
        }
    }

    var failures: [String] {
        (model.input?.journal ?? []).filter { $0.planId == plan.id && $0.status == .failed }
            .map { e in
                var why = Copy.scrub(e.error ?? "It didn't finish.")
                // "`claude mcp add-json x` failed (exit 1): Couldn't write…" → "Couldn't write…"
                if why.hasPrefix("`"), let r = why.range(of: "): ") { why = String(why[r.upperBound...]) }
                return "\(model.input?.name(e.identitySlug) ?? e.identitySlug): \(why)"
            }
    }

    var body: some View {
        let blocker = plan.status == .replaced || plan.undoes != nil ? nil : model.undoBlocker(plan)
        let backup = model.env.backupsDir.appendingPathComponent(plan.id)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Copy.scrub(plan.title)).fontWeight(.medium)
                    Text("\((plan.appliedAt ?? plan.createdAt).formatted(date: .abbreviated, time: .shortened)) · \(statusText)")
                        .font(.caption).foregroundStyle(plan.status == .applied ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                }
                Spacer()
                if FileManager.default.fileExists(atPath: backup.path) {
                    Button("Show Backup in Finder") { model.reveal(backup) }.buttonStyle(.borderless)
                        .accessibilityIdentifier("history.\(plan.id).backup")
                }
                if plan.undoes == nil && [.applied, .partial].contains(plan.status) {
                    Button("Undo") { model.perform(.undo(planId: plan.id)) }
                        .disabled(blocker != nil || model.busy)
                        .help(blocker.map(Copy.scrub) ?? "Put things back the way they were before this change.")
                        .accessibilityIdentifier("history.\(plan.id).undo")
                }
            }
            if let blocker, plan.undoes == nil, [.applied, .partial].contains(plan.status) {
                Text("Can't undo: \(Copy.scrub(blocker))").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(failures, id: \.self) { Text($0).font(.caption).foregroundStyle(.red) }
        }
        .padding(.vertical, 3)
    }
}
