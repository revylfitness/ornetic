import SwiftUI
import ProfileKit
import DeckPresenter

/// What Install will do, folder by folder, with the consent text (plan §2.12). Install runs exactly these steps.
struct PluginReviewSheet: View {
    @Environment(AppModel.self) private var model
    let planId: String

    var body: some View {
        let p = model.pluginSnapshot
        let run = model.pluginRun
        if let row = p.plan(planId) {
            let runnable = row.steps.filter { $0.state.isRunnable }
            let stale = row.steps.contains { $0.state == .stale } || row.status == .expired
            let ran = run.ran && run.planId == planId
            SheetFrame(title: Self.title(row), error: model.lastError, width: 540) {
                ForEach(Self.byFolder(row.steps), id: \.name) { folder in
                    Group2(title: folder.name, note: folder.path.map { URL(fileURLWithPath: $0).tilde(p.home) }) {
                        ForEach(folder.steps) { s in step(s, run: run) }
                    }
                }
                if row.status == .expired {
                    Text("This review is more than a day old. Review again to see what's there now.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("plugins.sheet.expired")
                }
                if run.planId == planId, !run.notes.isEmpty {
                    Group2(title: "Not Included") {
                        ForEach(run.notes, id: \.self) { n in
                            Text(n).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityIdentifier("plugins.sheet.notes")
                }
                if run.waiting {
                    Label("Waiting for another plugin change to finish…", systemImage: "hourglass")
                        .foregroundStyle(.secondary).accessibilityIdentifier("plugins.sheet.waiting")
                }
                Label(PluginSyncSnapshot.noUndoText, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("plugins.sheet.consent")
            } buttons: {
                if run.running { ProgressView().controlSize(.small) }
                Spacer()
                if ran || row.status == .expired {
                    Button("Close") { Task { await model.cancelPlugins(planId) } }
                        .keyboardShortcut(.cancelAction)
                        .disabled(model.busy)
                        .accessibilityIdentifier("plugins.sheet.close")
                } else {
                    Button("Cancel") { Task { await model.cancelPlugins(planId) } }
                        .keyboardShortcut(.cancelAction)
                        .disabled(model.busy)
                        .accessibilityIdentifier("plugins.sheet.cancel")
                }
                if stale {
                    Button("Review Again") { Task { await model.reviewPluginsAgain(planId) } }
                        .disabled(model.busy)
                        .accessibilityIdentifier("plugins.sheet.again")
                }
                if row.status != .expired, !runnable.isEmpty {
                    Button(ran ? "Try Again" : Self.action(row)) { Task { await model.installPlugins(planId) } }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.busy)
                        .accessibilityIdentifier("plugins.sheet.install")
                }
            }
        } else {
            SheetFrame(title: "Plugins", error: nil, fits: true) {
                Text("This review is gone.").foregroundStyle(.secondary).accessibilityIdentifier("plugins.sheet.gone")
            } buttons: {
                Spacer()
                Button("Close") { model.sheet = nil; model.clearError() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("plugins.sheet.close")
            }
        }
    }

    @ViewBuilder func step(_ s: PluginSyncSnapshot.StepRow, run: PluginRunState) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            mark(s.state)
            VStack(alignment: .leading, spacing: 2) {
                Text(s.lines.first ?? s.step.plugin.description).fixedSize(horizontal: false, vertical: true)
                ForEach(Array(s.lines.dropFirst()), id: \.self) { line in
                    Text(line).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let said = run.planId == planId ? run.progress[s.id] ?? s.result : s.result, s.state != .pending {
                    Text(said).font(.caption).foregroundStyle(s.state == .finished ? Color.secondary : Color.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("plugins.sheet.step.\(s.id)")
    }

    @ViewBuilder func mark(_ state: PluginHistory.StepState) -> some View {
        switch state {
        case .pending: Image(systemName: "circle").foregroundStyle(.secondary).accessibilityLabel("Not run yet")
        case .running: ProgressView().controlSize(.mini).accessibilityLabel("Running")
        case .finished, .acknowledged: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Done")
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red).accessibilityLabel("Didn't finish")
        case .stale: Image(systemName: "clock.arrow.circlepath").foregroundStyle(.orange).accessibilityLabel("Out of date")
        case .halted: Warning()
        }
    }

    struct Folder { var name: String; var path: String?; var steps: [PluginSyncSnapshot.StepRow] }

    /// Steps grouped by folder, in plan order.
    static func byFolder(_ steps: [PluginSyncSnapshot.StepRow]) -> [Folder] {
        var out: [Folder] = []
        for s in steps {
            if let i = out.firstIndex(where: { $0.name == s.memberName }) { out[i].steps.append(s) }
            else { out.append(Folder(name: s.memberName, path: s.step.folderReal, steps: [s])) }
        }
        return out
    }

    static func title(_ row: PluginSyncSnapshot.PlanRow) -> String {
        let kinds = Set(row.plan.steps.map(\.kind))
        if kinds == [.update] { return "Update Plugins" }
        if kinds == [.install] { return "Install Plugins" }
        return "Install and Update Plugins"
    }

    static func action(_ row: PluginSyncSnapshot.PlanRow) -> String {
        row.plan.steps.allSatisfy { $0.kind == .update } ? "Update" : "Install"
    }
}
