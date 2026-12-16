import SwiftUI
import GatewayCore
import GatewayControl

struct QuotaAccountCard<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.primary.opacity(0.038), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct QuotaBarsView: View {
    let quota: AccountQuota

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error = quota.error, quota.isAuthError || quota.windows.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(quota.isAuthError ? .orange : .secondary)
            } else {
                ForEach(quota.windows) { window in
                    QuotaWindowRow(window: window)
                }
            }
        }
    }
}

private struct QuotaWindowRow: View {
    let window: QuotaWindow

    private var fraction: Double {
        min(1, max(0, window.usedPercent / 100))
    }

    private var tint: Color {
        if window.usedPercent >= 90 { return .red }
        if window.usedPercent >= 70 { return .orange }
        return .accentColor
    }

    private var resetLabel: String? {
        guard let resetsAt = window.resetsAt else { return nil }
        let delta = resetsAt.timeIntervalSinceNow
        if delta <= 60 { return "Resets soon" }
        let minutes = Int(delta / 60)
        if minutes < 60 { return "Resets in \(minutes)m" }
        let hours = minutes / 60
        let remMin = minutes % 60
        if hours < 24 {
            return remMin > 0 ? "Resets in \(hours)h \(remMin)m" : "Resets in \(hours)h"
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours > 0 ? "Resets in \(days)d \(remHours)h" : "Resets in \(days)d"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(window.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let resetLabel {
                    Text(resetLabel)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Text("\(Int(window.usedPercent.rounded()))%")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(window.usedPercent >= 90 ? .red : .primary)
                    .frame(minWidth: 30, alignment: .trailing)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.16))
                    Capsule()
                        .fill(tint)
                        .frame(width: max(fraction > 0 ? 4 : 0, geo.size.width * fraction))
                }
            }
            .frame(height: 5)
        }
    }
}

struct CooldownBadge: View {
    let text: String
    let onReset: () -> Void

    init(text: String, onReset: @escaping () -> Void) {
        self.text = text
        self.onReset = onReset
    }

    init(until: Date, onReset: @escaping () -> Void) {
        self.text = "Paused · \(Self.formatRemaining(until))"
        self.onReset = onReset
    }

    static func formatRemaining(_ until: Date, now: Date = Date()) -> String {
        let secs = max(1, Int(until.timeIntervalSince(now).rounded()))
        if secs < 60 { return "\(secs)s" }
        let mins = (secs + 59) / 60
        if mins < 60 { return "\(mins)m" }
        let hours = mins / 60
        let rem = mins % 60
        return rem > 0 ? "\(hours)h \(rem)m" : "\(hours)h"
    }

    static func shortModelName(_ model: String) -> String {
        if model.hasPrefix("claude-") { return String(model.dropFirst(7)) }
        return model
    }

    static func summary(accountUntil: Date?, modelCooldowns: [String: Date]?, now: Date = Date()) -> String? {
        if let accountUntil, accountUntil > now {
            return "Paused · \(formatRemaining(accountUntil, now: now))"
        }
        let active = (modelCooldowns ?? [:]).filter { $0.value > now }
        guard !active.isEmpty else { return nil }
        let latest = active.values.max()!
        if active.count == 1, let only = active.keys.first {
            return "Paused (\(shortModelName(only))) · \(formatRemaining(latest, now: now))"
        }
        return "Paused (\(active.count) models) · \(formatRemaining(latest, now: now))"
    }

    var body: some View {
        HStack(spacing: 6) {
            Label(text, systemImage: "pause.circle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(1)
            Button("Reset", action: onReset)
                .controlSize(.mini)
        }
    }
}

struct GatewayActivityDashboard: View {
    let state: ControlSnapshot
    @Binding var filter: String
    @State private var window: UsageWindow = .week
    @State private var includeHubPolls = false

    private var accountNames: [String: String] {
        GatewayUsageSummary.accountDisplayNames(state.accounts)
    }

    private var summary: GatewayUsageSummary {
        GatewayUsageSummary.build(from: state.activity, accounts: state.accounts, window: window)
    }

    private var filteredRows: [GatewayReceipt] {
        let cutoff = window.cutoff()
        return state.activity.filter { row in
            if let cutoff, row.at < cutoff { return false }
            if !includeHubPolls, row.operation.hasPrefix("hub.") { return false }
            guard !filter.isEmpty else { return true }
            let acct = row.account.flatMap { accountNames[$0] } ?? row.account ?? ""
            return [row.model ?? "", row.outcome, row.operation, acct]
                .joined(separator: " ")
                .localizedCaseInsensitiveContains(filter)
        }
    }

    var body: some View {
        Group {
            Section {
                Picker("Range", selection: $window) {
                    ForEach(UsageWindow.allCases) { w in
                        Text(w.title).tag(w)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                HStack(spacing: 12) {
                    metricTile(
                        title: "Requests",
                        value: "\(summary.total.requests)",
                        subtitle: summary.total.errors == 0 ? "0 errors" : (summary.total.errors == 1 ? "1 error" : "\(summary.total.errors) errors")
                    )
                    Divider()
                    metricTile(
                        title: "Tokens",
                        value: GatewayUsageSummary.formatTokens(summary.total.totalTokens),
                        subtitle: "\(GatewayUsageSummary.formatTokens(summary.total.inputTokens)) in · \(GatewayUsageSummary.formatTokens(summary.total.outputTokens)) out"
                    )
                    Divider()
                    metricTile(
                        title: summary.total.cacheReadTokens > 0 ? "Cache Hit" : "Cache",
                        value: summary.total.cacheHitRate.map { "\(Int(($0 * 100).rounded()))%" }
                            ?? (summary.total.cacheWriteTokens > 0 ? GatewayUsageSummary.formatTokens(summary.total.cacheWriteTokens) : "—"),
                        subtitle: cacheSubtitle(summary.total)
                    )
                }
                .padding(.vertical, 4)
            } header: {
                Text("Usage Summary")
            }

            if !summary.byAccount.isEmpty {
                Section("By Account") {
                    let maxTokens = max(1, summary.byAccount.map(\.totalTokens).max() ?? 1)
                    let maxReqs = max(1, summary.byAccount.map(\.requests).max() ?? 1)
                    ForEach(summary.byAccount) { bucket in
                        bucketRow(
                            bucket,
                            fraction: summary.total.totalTokens > 0
                                ? Double(bucket.totalTokens) / Double(maxTokens)
                                : Double(bucket.requests) / Double(maxReqs)
                        )
                    }
                }
            }

            if !summary.byModel.isEmpty {
                Section("By Model") {
                    let maxTokens = max(1, summary.byModel.map(\.totalTokens).max() ?? 1)
                    let maxReqs = max(1, summary.byModel.map(\.requests).max() ?? 1)
                    ForEach(summary.byModel) { bucket in
                        bucketRow(
                            bucket,
                            fraction: summary.total.totalTokens > 0
                                ? Double(bucket.totalTokens) / Double(maxTokens)
                                : Double(bucket.requests) / Double(maxReqs)
                        )
                    }
                }
            }

            Section {
                HStack {
                    TextField("Filter by model, account, or result", text: $filter)
                    if summary.hubPolls > 0 {
                        Toggle("Hub polls (\(summary.hubPolls))", isOn: $includeHubPolls)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                    }
                }
                if filteredRows.isEmpty {
                    Text(state.usage ? "No matching requests in this window." : "Usage collection is off.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredRows.prefix(200)) { row in
                        receiptRow(row)
                    }
                }
            } header: {
                Text("Recent Requests")
            }
        }
    }

    private func metricTile(title: String, value: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.monospacedDigit().weight(.semibold))
            Text(subtitle)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func bucketRow(_ bucket: UsageBucket, fraction: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(bucket.label)
                    .font(.callout)
                    .lineLimit(1)
                Spacer()
                Text("\(bucket.requests) req")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if bucket.totalTokens > 0 {
                    Text("· \(GatewayUsageSummary.formatTokens(bucket.totalTokens)) tok")
                        .font(.caption.monospacedDigit().weight(.medium))
                }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.14))
                    Capsule().fill(Color.accentColor.opacity(0.85))
                        .frame(width: max(4, geo.size.width * min(1, max(0, fraction))))
                }
            }
            .frame(height: 4)
        }
        .padding(.vertical, 2)
    }

    private func receiptRow(_ row: GatewayReceipt) -> some View {
        let accountLabel = row.account.flatMap { accountNames[$0] } ?? row.account
        let outcomeColor: Color = {
            if row.outcome == "completed" || row.outcome == "received" { return .green }
            if row.outcome == "interrupted" || row.outcome == "terminal received" { return .orange }
            return .red
        }()
        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.model ?? row.operation)
                    .font(.callout)
                if let accountLabel, !accountLabel.isEmpty {
                    Text(accountLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(row.status >= 400 ? "\(row.outcome) · \(row.status)" : row.outcome)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(outcomeColor)
                if let meter = row.meter, meter.reported {
                    Text(meterLine(meter))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(row.at.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 1)
    }

    private func cacheSubtitle(_ total: UsageBucket) -> String {
        if total.cacheReadTokens > 0 && total.cacheWriteTokens > 0 {
            return "\(GatewayUsageSummary.formatTokens(total.cacheReadTokens)) read · \(GatewayUsageSummary.formatTokens(total.cacheWriteTokens)) write"
        }
        if total.cacheReadTokens > 0 {
            return "\(GatewayUsageSummary.formatTokens(total.cacheReadTokens)) cached"
        }
        if total.cacheWriteTokens > 0 {
            return "cache write"
        }
        return "No cache tokens"
    }

    private func meterLine(_ meter: GatewayMeter) -> String {
        var parts: [String] = []
        if let input = meter.input { parts.append("\(GatewayUsageSummary.formatTokens(input)) in") }
        if let output = meter.output { parts.append("\(GatewayUsageSummary.formatTokens(output)) out") }
        if let cached = meter.cacheRead, cached > 0 { parts.append("\(GatewayUsageSummary.formatTokens(cached)) cached") }
        if let written = meter.cacheWrite, written > 0 { parts.append("\(GatewayUsageSummary.formatTokens(written)) write") }
        if let reasoning = meter.reasoning, reasoning > 0 { parts.append("\(GatewayUsageSummary.formatTokens(reasoning)) reasoning") }
        return parts.joined(separator: " · ")
    }
}
