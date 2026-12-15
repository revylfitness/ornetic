import SwiftUI
import GatewayCore
import GatewayControl

struct GatewayCard<Content: View>: View {
    var padding: CGFloat = 12
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.085), lineWidth: 1)
            )
    }
}

struct GatewayActionCard: View {
    let title: String
    let subtitle: String?
    let icon: String
    var count: Int? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if let count, count > 0 {
                    Text("\(count)")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color.primary.opacity(hovering ? 0.08 : 0.045),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.primary.opacity(hovering ? 0.14 : 0.085), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

struct QuotaBarsView: View {
    let quota: AccountQuota

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let error = quota.error, quota.windows.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(window.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let resetLabel {
                    Text(resetLabel)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Text("\(Int(window.usedPercent.rounded()))%")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(window.usedPercent >= 90 ? .red : .primary)
                    .frame(minWidth: 28, alignment: .trailing)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.18))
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
    let until: Date
    let onReset: () -> Void

    private var remainingText: String {
        let secs = max(1, Int(until.timeIntervalSinceNow.rounded()))
        if secs < 60 { return "Paused · \(secs)s" }
        let mins = (secs + 59) / 60
        return "Paused · \(mins)m"
    }

    var body: some View {
        HStack(spacing: 6) {
            Label(remainingText, systemImage: "pause.circle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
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

    private let twoColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Usage Summary")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("Range", selection: $window) {
                            ForEach(UsageWindow.allCases) { w in
                                Text(w.title).tag(w)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 260)
                    }

                    HStack(spacing: 10) {
                        metricCard(
                            title: "Requests",
                            value: "\(summary.total.requests)",
                            subtitle: summary.total.errors == 0 ? "0 errors" : (summary.total.errors == 1 ? "1 error" : "\(summary.total.errors) errors")
                        )
                        metricCard(
                            title: "Tokens",
                            value: GatewayUsageSummary.formatTokens(summary.total.totalTokens),
                            subtitle: "\(GatewayUsageSummary.formatTokens(summary.total.inputTokens)) in · \(GatewayUsageSummary.formatTokens(summary.total.outputTokens)) out"
                        )
                        metricCard(
                            title: summary.total.cacheReadTokens > 0 ? "Cache Hit" : "Cache",
                            value: summary.total.cacheHitRate.map { "\(Int(($0 * 100).rounded()))%" }
                                ?? (summary.total.cacheWriteTokens > 0 ? GatewayUsageSummary.formatTokens(summary.total.cacheWriteTokens) : "—"),
                            subtitle: cacheSubtitle(summary.total)
                        )
                    }
                }

                if !summary.byAccount.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("By Account")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        let maxTokens = max(1, summary.byAccount.map(\.totalTokens).max() ?? 1)
                        let maxReqs = max(1, summary.byAccount.map(\.requests).max() ?? 1)
                        LazyVGrid(columns: twoColumns, spacing: 10) {
                            ForEach(summary.byAccount) { bucket in
                                bucketCard(
                                    bucket,
                                    fraction: summary.total.totalTokens > 0
                                        ? Double(bucket.totalTokens) / Double(maxTokens)
                                        : Double(bucket.requests) / Double(maxReqs)
                                )
                            }
                        }
                    }
                }

                if !summary.byModel.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("By Model")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        let maxTokens = max(1, summary.byModel.map(\.totalTokens).max() ?? 1)
                        let maxReqs = max(1, summary.byModel.map(\.requests).max() ?? 1)
                        LazyVGrid(columns: twoColumns, spacing: 10) {
                            ForEach(summary.byModel) { bucket in
                                bucketCard(
                                    bucket,
                                    fraction: summary.total.totalTokens > 0
                                        ? Double(bucket.totalTokens) / Double(maxTokens)
                                        : Double(bucket.requests) / Double(maxReqs)
                                )
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Text("Recent Requests")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if summary.hubPolls > 0 {
                            Toggle("Hub polls (\(summary.hubPolls))", isOn: $includeHubPolls)
                                .toggleStyle(.checkbox)
                                .font(.caption)
                        }
                    }

                    TextField("Filter by model, account, or result", text: $filter)
                        .textFieldStyle(.roundedBorder)

                    if filteredRows.isEmpty {
                        GatewayCard {
                            Text(state.usage ? "No matching requests in this window." : "Usage collection is off.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        VStack(spacing: 8) {
                            ForEach(filteredRows.prefix(200)) { row in
                                receiptCard(row)
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    private func metricCard(title: String, value: String, subtitle: String) -> some View {
        GatewayCard(padding: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.title2.monospacedDigit().weight(.semibold))
                Text(subtitle)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    private func bucketCard(_ bucket: UsageBucket, fraction: Double) -> some View {
        GatewayCard(padding: 11) {
            VStack(alignment: .leading, spacing: 6) {
                Text(bucket.label)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(bucket.requests) req")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    if bucket.totalTokens > 0 {
                        Text("\(GatewayUsageSummary.formatTokens(bucket.totalTokens)) tok")
                            .font(.caption.monospacedDigit().weight(.semibold))
                    }
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.16))
                        Capsule().fill(Color.accentColor.opacity(0.9))
                            .frame(width: max(4, geo.size.width * min(1, max(0, fraction))))
                    }
                }
                .frame(height: 5)
            }
        }
    }

    private func receiptCard(_ row: GatewayReceipt) -> some View {
        let accountLabel = row.account.flatMap { accountNames[$0] } ?? row.account
        let outcomeColor: Color = {
            if row.outcome == "completed" || row.outcome == "received" { return .green }
            if row.outcome == "interrupted" || row.outcome == "terminal received" { return .orange }
            return .red
        }()
        return GatewayCard(padding: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.model ?? row.operation)
                        .font(.callout.weight(.medium))
                    if let accountLabel, !accountLabel.isEmpty {
                        Text(accountLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(row.outcome)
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
        }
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
