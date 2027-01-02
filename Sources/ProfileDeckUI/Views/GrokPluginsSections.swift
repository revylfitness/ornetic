import ProfileKit
import SwiftUI

struct GrokPluginsSections: View {
    @Environment(AppModel.self) private var model
    let report: GrokPluginReport
    @State private var review: GrokPluginReview?
    @State private var ack: IncidentDisplay?
    @State private var queue: [GrokPluginReview] = []
    @State private var working = false
    @State private var feedback: String?
    @State private var resetEvidence: String?

    private struct IncidentDisplay: Identifiable {
        let id: String, name: String, receipts: [GrokPluginReceipt]
    }

    var body: some View {
        Section {
            Toggle("Automatically install missing plugins", isOn: .constant(false))
                .disabled(true)
                .accessibilityIdentifier("grok.plugins.autoInstall")
            Toggle("Automatically update plugins", isOn: .constant(false))
                .disabled(true)
                .accessibilityIdentifier("grok.plugins.autoUpdate")
        } header: {
            Text("Automatic")
        } footer: {
            Text(report.reason + " Grok Build can refresh installed plugins when a session starts.")
        }

        if let feedback {
            Section { Text(verbatim: feedback).textSelection(.enabled) }
        }
        if report.members.isEmpty {
            Section { Text("No Grok Build accounts found.") }
        }
        if !report.unavailablePendingMembers.isEmpty || !report.unavailableIncidents.isEmpty {
            Section("Previous account folders") {
                ForEach(report.unavailablePendingMembers, id: \.self) { id in
                    Text(verbatim: id + " · An interrupted operation needs read-only recovery.")
                }
                if !report.unavailablePendingMembers.isEmpty {
                    Button("Check interrupted operation") { recover() }.disabled(working || model.busy)
                }
                ForEach(report.unavailableIncidents) { r in
                    Text(verbatim: r.member + " · " + r.market + " · " + r.detail).textSelection(.enabled)
                }
            }
        }

        ForEach(report.members) { m in
            Section {
                LabeledContent("Account folder") {
                    Text(verbatim: m.home.tildePath(home: model.deps.env.home.resolvingSymlinksInPath()))
                        .textSelection(.enabled)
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
                            do { resetEvidence = try GrokPluginPrefs.damagedEvidence(model.deps.env) } catch {
                                feedback = GrokPluginService.message(error)
                            }
                        }
                    }
                    if message.contains("recovery") { Button("Check interrupted operation") { recover() } }
                }
                if !m.incidents.isEmpty {
                    Button("Review incidents") {
                        ack = .init(id: m.id, name: m.names.joined(separator: ", "), receipts: m.incidents)
                    }
                    .accessibilityIdentifier("grok.plugins.incidents")
                }
                let missing = m.rows.filter { $0.actions.contains(.install) }
                if missing.count > 1 && missing.count <= 16 {
                    Button("Review " + String(missing.count) + " missing installs…") { batch(m, missing) }
                }
                ForEach(m.rows) { r in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(verbatim: r.grokID).fontWeight(.medium)
                            if r.state == "covered" {
                                Text("Covered")
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.quaternary, in: Capsule())
                                    .accessibilityIdentifier("grok.plugins.covered.\(r.grokID)")
                            }
                            Spacer()
                            if let v = r.version { Text(verbatim: v).foregroundStyle(.secondary) }
                        }
                        Text(verbatim: r.detail)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("grok.plugins." + r.grokID)
                        if !r.competitors.isEmpty {
                            Text(verbatim: "Other copies: " + r.competitors.joined(separator: ", ")).font(.caption)
                        }
                        HStack {
                            ForEach(r.actions, id: \.rawValue) { a in
                                Button(title(a)) { prepare(m, r, a) }
                            }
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
                if !m.extra.isEmpty {
                    LabeledContent("Grok Build only") { Text(verbatim: m.extra.joined(separator: ", ")) }
                }
                if let last = m.receipts.first {
                    Text(verbatim: last.detail + " " + last.timeLabel + " " + last.at.formatted() + ".").font(.caption)
                }
            } header: {
                Text(verbatim: m.names.joined(separator: ", "))
            } footer: {
                VStack(alignment: .leading) {
                    Text("For settings controlled by Grok Build, open this account in Grok Build and run /plugins.")
                    if working { ProgressView().controlSize(.small) }
                }
            }
            .disabled(working || model.busy)
        }
        .confirmationDialog(
            "Reset damaged Grok Build plugin preferences?",
            isPresented: Binding(get: { resetEvidence != nil }, set: { if !$0 { resetEvidence = nil } }),
            presenting: resetEvidence
        ) { proof in
            Button("Reset preferences", role: .destructive) {
                Task {
                    if let err = await model.grokPluginResetPrefs(evidence: proof) { feedback = err }
                }
            }
        } message: { _ in
            Text(
                "Following selections, skips and account opt-outs return to their defaults. Both automatic switches remain off."
            )
        }
        .sheet(item: $review) { r in
            GrokReviewSheet(review: r, apply: { apply(r) }, cancel: { cancel(r) })
        }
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
                        Task {
                            let err = await model.grokPluginAcknowledge(member: a.id, displayed: a.receipts)
                            ack = nil
                            if let err { feedback = err }
                        }
                    }
                }
            }
            .padding(24)
            .frame(width: 520)
        }
    }

    func title(_ a: GrokPluginAction) -> String {
        switch a {
        case .addMarketplace: "Review marketplace"
        case .install: "Review install"
        case .installAnyway: "Install anyway…"
        case .updateMarketplace: "Update marketplace…"
        case .updatePlugin: "Update plugin…"
        }
    }

    func setting(_ change: @escaping (inout GrokPluginPrefs) -> Void) {
        Task {
            if let err = await model.grokPluginChangePrefs(change) { feedback = err }
        }
    }

    func prepare(_ m: GrokPluginMember, _ row: GrokPluginRow, _ a: GrokPluginAction) {
        guard !model.deps.isDemo else {
            feedback = "This demo uses example account files. No Grok Build command runs."
            return
        }
        guard !working, !model.busy else { return }
        working = true
        feedback = nil
        Task {
            defer { working = false }
            let result: Result<[GrokPluginReview], Error>
            if a == .updateMarketplace {
                result = await model.grokPluginPrepareUpdates(member: m.id, market: row.grokMarketName)
            } else {
                result = await model.grokPluginPrepare(member: m.id, desired: row.claudeID, action: a)
            }
            switch result {
            case .success(let plans):
                queue = Array(plans.dropFirst())
                review = plans.first
            case .failure(let error):
                feedback = GrokPluginService.message(error)
            }
        }
    }

    func batch(_ m: GrokPluginMember, _ rows: [GrokPluginRow]) {
        guard !model.deps.isDemo else {
            feedback = "This demo uses example account files. No Grok Build command runs."
            return
        }
        guard !working, !model.busy else { return }
        working = true
        feedback = nil
        let ids = rows.map(\.claudeID)
        Task {
            defer { working = false }
            switch await model.grokPluginPrepareInstalls(member: m.id, desired: ids) {
            case .success(let plans):
                queue = Array(plans.dropFirst())
                review = plans.first
            case .failure(let error):
                feedback = GrokPluginService.message(error)
            }
        }
    }

    func cancel(_ r: GrokPluginReview) {
        if let err = model.grokPluginDiscard([r] + queue) { feedback = err }
        queue = []
        review = nil
    }

    func apply(_ r: GrokPluginReview) {
        guard !working, !model.busy else { return }
        review = nil
        working = true
        Task {
            defer { working = false }
            switch await model.grokPluginApply(r) {
            case .success(let receipt):
                feedback = receipt.detail + " " + receipt.timeLabel + " " + receipt.at.formatted()
                if receipt.outcome.satisfied && !queue.isEmpty {
                    review = queue.removeFirst()
                } else {
                    queue = []
                }
            case .failure(let error):
                feedback = GrokPluginService.message(error)
                queue = []
            }
        }
    }

    func recover() {
        guard !working, !model.busy else { return }
        working = true
        Task {
            defer { working = false }
            if let err = await model.grokPluginRecover() { feedback = err }
        }
    }
}

struct GrokReviewSheet: View {
    let review: GrokPluginReview, apply: () -> Void, cancel: () -> Void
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
            Text(GrokPluginReview.notice)
            Toggle("I’ve reviewed this account and the effects above.", isOn: $confirmed)
            Text("Ornetic cannot undo this change.").font(.caption)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Apply", action: apply).buttonStyle(.borderedProminent).disabled(!confirmed)
            }
        }
        .padding(24)
        .frame(width: 560, height: 490)
        .interactiveDismissDisabled()
    }
}
