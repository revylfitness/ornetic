import SwiftUI
import GatewayControl

/// Settings for the two local clients. Catalog refreshes alone never change either client's defaults.
struct GatewayModelDefaults: View {
    let port: Int
    let models: [String]
    let showClaude: Bool
    let send: (ControlRequest) async -> ControlReply

    @State private var pins: [String: String]?
    @State private var t3Model: String?
    @State private var updating = false
    @State private var includeNewFamilies = false
    @State private var claudeNote = ""
    @State private var t3Note = ""

    var body: some View {
        Group {
            if showClaude {
                Section {
                    if let pins {
                        ForEach(ModelDefaults.families, id: \.self) { family in
                            let versions = ModelDefaults.versions(models, family: family)
                            let pin = pins[family]
                            let custom = pin.map { ModelDefaults.versions([$0], family: family).isEmpty } ?? false
                            Picker(family.capitalized, selection: Binding(
                                get: { pin ?? "" },
                                set: { value in choose(family, value.isEmpty ? nil : value, expected: pin) }
                            )) {
                                Text("Use latest available model").tag("")
                                if let pin, !versions.contains(pin) {
                                    Text(custom ? "Custom selection" : pin).tag(pin)
                                }
                                ForEach(versions, id: \.self) { Text($0).tag($0) }
                            }
                            .disabled(versions.isEmpty || custom || updating)
                            .accessibilityIdentifier("gateway.models." + family)
                        }
                        if models.isEmpty { Text("Refresh Models to choose a version.").foregroundStyle(.secondary) }
                    }
                    if !claudeNote.isEmpty { Text(claudeNote).foregroundStyle(.secondary) }
                } header: {
                    Text("Claude Code defaults")
                } footer: {
                    Text("Latest follows Claude Code’s built-in shortcut for that family. Choose a version to keep it fixed. Applies to new sessions using the default profile on this Mac.")
                }
            }
            Section {
                if let t3Model { LabeledContent("New threads", value: t3Model) }
                HStack {
                    Button("Update T3 Code Defaults") { updateT3(.defaults) }
                        .accessibilityIdentifier("gateway.models.updateT3")
                        .disabled(updating || t3Model == nil)
                    Button("Update T3 Code Favorites") { updateT3(.favorites) }
                        .accessibilityIdentifier("gateway.models.updateFavorites")
                        .disabled(updating)
                    if updating { ProgressView().controlSize(.small) }
                }
                Toggle("Include model families I haven’t favorited yet", isOn: $includeNewFamilies)
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("gateway.models.includeNewFamilies")
                    .disabled(updating)
                if !t3Note.isEmpty { Text(t3Note).foregroundStyle(.secondary).textSelection(.enabled) }
            } header: {
                Text("T3 Code")
            } footer: {
                Text("Update the default for new threads or replace older Claude and Codex favorites in each family. Hidden models won’t be added.")
            }
        }
        .task(id: port) { loadDefaults() }
    }

    private func loadDefaults() {
        let defaults = ModelDefaults()
        if showClaude {
            do { pins = try defaults.claudePins(port: port) }
            catch { pins = nil; claudeNote = error.localizedDescription }
        }
        do { t3Model = try defaults.t3Default() }
        catch {
            t3Model = nil
            if t3Note.isEmpty { t3Note = error.localizedDescription }
        }
    }

    private func choose(_ family: String, _ version: String?, expected: String?) {
        do {
            try ModelDefaults().selectClaude(family: family, version: version, expected: expected, port: port, models: models)
            claudeNote = "\(family.capitalized) will use \(version ?? "the latest available model") in new sessions."
        } catch { claudeNote = error.localizedDescription }
        loadDefaults()
    }

    private enum T3Action { case defaults, favorites }

    private func updateT3(_ action: T3Action) {
        guard !updating else { return }
        let expected = t3Model, includeNew = includeNewFamilies
        updating = true
        t3Note = ""
        Task {
            defer { updating = false; loadDefaults() }
            let result = await send(.init(.refreshModels, fields: ["syncCodex": "false"]))
            guard result.error == nil, let fresh = result.refreshedModels, !fresh.isEmpty else {
                t3Note = result.error ?? result.message ?? "Couldn’t verify the latest models."
                return
            }
            do {
                switch action {
                case .defaults:
                    guard let expected else { throw ModelDefaults.Failure.noDefault }
                    t3Note = try ModelDefaults().updateT3(expected: expected, fresh: fresh)
                case .favorites:
                    t3Note = try ModelDefaults().updateT3Favorites(fresh: fresh, includeNewFamilies: includeNew)
                }
            } catch { t3Note = error.localizedDescription }
        }
    }
}
