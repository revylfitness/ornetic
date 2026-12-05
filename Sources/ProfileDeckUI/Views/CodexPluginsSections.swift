import ProfileKit
import SwiftUI

struct CodexPluginsSections: View {
    @Environment(AppModel.self) private var model
    let report: CodexPluginReport
    @State private var review: CodexPluginReview?
    @State private var ack: IncidentDisplay?
    @State private var queue: [CodexPluginReview] = []
    @State private var working = false
    @State private var feedback: String?
    @State private var resetEvidence: String?
    private struct IncidentDisplay: Identifiable { let id: String, name: String, receipts: [CodexPluginReceipt] }
    private var service: CodexPluginService { CodexPluginService(env: model.deps.env) }

    var body: some View {
        Section {
            Toggle("Automatically install missing plugins", isOn: .constant(false)).disabled(true).accessibilityIdentifier(
                "codex.plugins.autoInstall")
            Toggle("Automatically update plugins", isOn: .constant(false)).disabled(true).accessibilityIdentifier(
                "codex.plugins.autoUpdate")
        } header: {
            Text("Automatic")
        } footer: {
            Text(report.reason + " Codex can refresh installed plugins when a session starts.")
        }
        if let feedback { Section { Text(verbatim: feedback).textSelection(.enabled) } }
        if report.members.isEmpty { Section { Text("No Codex accounts found.") } }
        if !report.unavailablePendingMembers.isEmpty || !report.unavailableIncidents.isEmpty {
            Section("Previous account folders") {
                ForEach(report.unavailablePendingMembers, id: \.self) { id in
                    Text(verbatim: id + " · An interrupted operation needs read-only recovery.")
                }
                if !report.unavailablePendingMembers.isEmpty {
                    Button("Check interrupted operation") { recover() }.disabled(working)
                }
                ForEach(report.unavailableIncidents) { r in
                    Text(verbatim: r.member + " · " + r.market + " · " + r.detail).textSelection(.enabled)
                }
            }
        }
        ForEach(report.members) { m in
            Section {
                LabeledContent("Account folder") {
                    Text(verbatim: m.home.tildePath(home: model.deps.env.home.resolvingSymlinksInPath())).textSelection(
                        .enabled)
                }
                Picker(
                    "Follow Claude list",
                    selection: Binding(
                        get: { m.group ?? "" },
                        set: { group in
                            setting { p in p.follows[m.id] = group.isEmpty ? nil : group }
                        })
                ) {
                    Text("Choose a list").tag("")
                    ForEach(m.groups, id: \.self) { Text(verbatim: m.groupLabels[$0] ?? $0).tag($0) }
                }
                Toggle(
                    "Use this list for this account",
                    isOn: Binding(
                        get: { m.blocked != "Sync is off for this account." },
                        set: { value in
                            setting { p in
                                p.disabledMembers.removeAll { $0 == m.id }
                                if !value { p.disabledMembers.append(m.id) }
                            }
                        }))
                if let message = m.blocked {
                    Text(verbatim: message).foregroundStyle(.secondary)
                    if message.contains("preferences are unreadable") {
                        Button("Reset damaged preferences…") {
                            do { resetEvidence = try CodexPluginPrefs.damagedEvidence(model.deps.env) } catch {
                                feedback = CodexPluginService.message(error)
                            }
                        }
                    }
                    if message.contains("recovery") { Button("Check interrupted operation") { recover() } }
                }
                if !m.incidents.isEmpty {
                    Button("Review incidents") {
                        ack = .init(id: m.id, name: m.names.joined(separator: ", "), receipts: m.incidents)
                    }
                }
                let missing = m.rows.filter { $0.actions.contains(.install) }
                if missing.count > 1 && missing.count <= 16 {
                    Button("Review " + String(missing.count) + " missing installs…") { batch(m, missing) }
                }
                ForEach(m.rows) { r in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(verbatim: r.codexID).fontWeight(.medium)
                            Spacer()
                            if let v = r.version { Text(verbatim: v).foregroundStyle(.secondary) }
                        }
                        Text(verbatim: r.detail).foregroundStyle(.secondary).accessibilityIdentifier(
                            "codex.plugins." + r.codexID)
                        if !r.competitors.isEmpty {
                            Text(verbatim: "Other copies: " + r.competitors.joined(separator: ", ")).font(.caption)
                        }
                        HStack {
                            ForEach(r.actions, id: \.rawValue) { a in Button(title(a)) { prepare(m, r, a) } }
                            if m.blocked == nil {
                                Button(r.state == "skipped" ? "Include" : "Skip") {
                                    setting { p in
                                        guard let group = m.group else { return }
                                        let key = m.id + "|" + group
                                        var list = p.skips[key] ?? []
                                        list.removeAll { $0 == r.claudeID }
                                        if r.state != "skipped" { list.append(r.claudeID) }
                                        p.skips[key] = list
                                    }
                                }
                            }
                        }
                    }
                }
                if !m.extra.isEmpty { LabeledContent("Codex only") { Text(verbatim: m.extra.joined(separator: ", ")) } }
                if let last = m.receipts.first {
                    Text(verbatim: last.detail + " " + last.timeLabel + " " + last.at.formatted() + ".").font(.caption)
                }
            } header: {
                Text(verbatim: m.names.joined(separator: ", "))
            } footer: {
                VStack(alignment: .leading) {
                    Text("For settings managed by Codex, open this account in Codex and select Plugins.")
                    if working { ProgressView().controlSize(.small) }
                }
            }
            .disabled(working)
        }
        .confirmationDialog(
            "Reset damaged Codex plugin preferences?",
            isPresented: Binding(get: { resetEvidence != nil }, set: { if !$0 { resetEvidence = nil } }),
            presenting: resetEvidence
        ) { proof in
            Button("Reset preferences", role: .destructive) {
                do {
                    try CodexPluginPrefs.resetDamaged(model.deps.env, evidence: proof)
                    Task { await model.refresh() }
                } catch { feedback = CodexPluginService.message(error) }
            }
        } message: { _ in
            Text(
                "Following selections, skips and account opt-outs return to their defaults. Both automatic switches remain off."
            )
        }
        .sheet(item: $review) { r in CodexReviewSheet(review: r, apply: { apply(r) }, cancel: { cancel(r) }) }
        .sheet(item: $ack) { a in
            VStack(alignment: .leading, spacing: 12) {
                Text("Review incidents").font(.title2)
                Text(verbatim: a.name)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(a.receipts) { r in
                            Text(verbatim: r.id + " · " + r.detail)
                            ForEach(r.observations.keys.sorted(), id: \.self) { id in
                                Text(verbatim: id + ": " + (r.observations[id] ?? "")).font(.caption)
                            }
                        }
                    }
                }
                Text("Acknowledging these incidents does not retry a change.")
                HStack {
                    Spacer()
                    Button("Cancel") { ack = nil }
                    Button("Acknowledge displayed incidents") {
                        do {
                            try service.acknowledge(member: a.id, displayed: a.receipts)
                            ack = nil
                            Task { await model.refresh() }
                        } catch {
                            ack = nil
                            feedback = CodexPluginService.message(error)
                        }
                    }
                }
            }.padding(24).frame(width: 520)
        }
    }
    func title(_ a: CodexPluginAction) -> String {
        switch a {
        case .addMarketplace: "Review marketplace"
        case .install: "Review install"
        case .installAnyway: "Install anyway…"
        case .updateMarketplace: "Update now…"
        }
    }
    func setting(_ change: (inout CodexPluginPrefs) -> Void) {
        do {
            try CodexPluginPrefs.change(model.deps.env, change)
            Task { await model.refresh() }
        } catch { feedback = CodexPluginService.message(error) }
    }
    func prepare(_ m: CodexPluginMember, _ row: CodexPluginRow, _ a: CodexPluginAction) {
        guard !model.deps.isDemo else {
            feedback = "This demo uses example account files. No Codex command runs."
            return
        }
        guard !working else { return }
        working = true
        feedback = nil
        let s = service
        Task {
            defer { working = false }
            do {
                review = try await Task.detached { try s.prepare(member: m.id, desired: row.claudeID, action: a) }.value
            } catch { feedback = CodexPluginService.message(error) }
        }
    }
    func batch(_ m: CodexPluginMember, _ rows: [CodexPluginRow]) {
        guard !model.deps.isDemo else {
            feedback = "This demo uses example account files. No Codex command runs."
            return
        }
        guard !working else { return }
        working = true
        let s = service
        let ids = rows.map(\.claudeID)
        Task {
            defer { working = false }
            do {
                let plans = try await Task.detached { try s.prepareInstalls(member: m.id, desired: ids) }.value
                queue = Array(plans.dropFirst())
                review = plans.first
            } catch { feedback = CodexPluginService.message(error) }
        }
    }
    func cancel(_ r: CodexPluginReview) {
        do { for pending in [r] + queue { try service.discard(pending.id) } } catch {
            feedback = CodexPluginService.message(error)
        }
        queue = []
        review = nil
    }
    func apply(_ r: CodexPluginReview) {
        guard !working else { return }
        review = nil
        working = true
        let s = service
        Task {
            defer { working = false }
            do {
                let receipt = try await Task.detached { try s.apply(r) }.value
                feedback = receipt.detail + " " + receipt.timeLabel + " " + receipt.at.formatted()
                if receipt.outcome.satisfied && !queue.isEmpty { review = queue.removeFirst() } else { queue = [] }
            } catch { feedback = CodexPluginService.message(error) }
            await model.refresh()
        }
    }
    func recover() {
        let s = service
        working = true
        Task {
            defer { working = false }
            do {
                _ = try await Task.detached { try s.recover() }.value
                await model.refresh()
            } catch { feedback = CodexPluginService.message(error) }
        }
    }
}

struct CodexReviewSheet: View {
    let review: CodexPluginReview, apply: () -> Void, cancel: () -> Void
    @State private var confirmed = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: review.plan.title).font(.title2.bold())
            Text(verbatim: review.account + " · " + review.folder).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(review.lines.enumerated()), id: \.offset) { _, s in
                        Text(verbatim: s).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            Divider()
            Text(CodexPluginReview.notice)
            Toggle("I’ve reviewed this account and the effects above.", isOn: $confirmed)
            Text("Ornetic cannot undo this change.").font(.caption)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Apply", action: apply).buttonStyle(.borderedProminent).disabled(!confirmed)
            }
        }.padding(24).frame(width: 560, height: 490).interactiveDismissDisabled()
    }
}
