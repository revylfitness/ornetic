import Foundation

public enum UsageWindow: String, CaseIterable, Identifiable, Sendable {
    case today
    case week
    case month
    case all

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .today: "Today"
        case .week: "7 Days"
        case .month: "30 Days"
        case .all: "All"
        }
    }

    public func cutoff(now: Date = Date(), calendar: Calendar = .current) -> Date? {
        switch self {
        case .today: calendar.startOfDay(for: now)
        case .week: now.addingTimeInterval(-7 * 86_400)
        case .month: now.addingTimeInterval(-30 * 86_400)
        case .all: nil
        }
    }
}

public struct UsageBucket: Equatable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var requests: Int = 0
    public var errors: Int = 0
    public var inputTokens: Int64 = 0
    public var outputTokens: Int64 = 0
    public var cacheReadTokens: Int64 = 0
    public var cacheWriteTokens: Int64 = 0
    public var reasoningTokens: Int64 = 0

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }

    public var totalTokens: Int64 {
        inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens + reasoningTokens
    }

    public var cacheHitRate: Double? {
        let denom = inputTokens + cacheReadTokens
        guard denom > 0, cacheReadTokens > 0 else { return nil }
        return Double(cacheReadTokens) / Double(denom)
    }

    mutating func add(_ receipt: GatewayReceipt) {
        requests += 1
        if receipt.status >= 400 || receipt.outcome == "refused" || receipt.outcome == "error" || receipt.outcome == "interrupted" {
            errors += 1
        }
        if let m = receipt.meter {
            inputTokens += m.input ?? 0
            outputTokens += m.output ?? 0
            cacheReadTokens += m.cacheRead ?? 0
            cacheWriteTokens += m.cacheWrite ?? 0
            reasoningTokens += m.reasoning ?? 0
        }
    }
}

public struct GatewayUsageSummary: Equatable, Sendable {
    public var window: UsageWindow
    public var total: UsageBucket
    public var byAccount: [UsageBucket]
    public var byModel: [UsageBucket]
    public var hubPolls: Int

    public static func build(
        from receipts: [GatewayReceipt],
        accounts: [GatewayAccount],
        window: UsageWindow,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> GatewayUsageSummary {
        let cutoff = window.cutoff(now: now, calendar: calendar)
        let names = accountDisplayNames(accounts)

        var total = UsageBucket(id: "total", label: "Total")
        var accountMap: [String: UsageBucket] = [:]
        var modelMap: [String: UsageBucket] = [:]
        var hubPolls = 0

        for r in receipts {
            if let cutoff, r.at < cutoff { continue }
            if r.operation == "oauth.refresh" { continue }
            if r.operation.hasPrefix("hub.") {
                hubPolls += 1
                continue
            }
            total.add(r)

            let accountID = r.account ?? "unknown"
            let accountLabel = names[accountID] ?? (r.account ?? "Unknown")
            var ab = accountMap[accountID] ?? UsageBucket(id: accountID, label: accountLabel)
            ab.add(r)
            accountMap[accountID] = ab

            let modelKey = r.model ?? r.operation
            var mb = modelMap[modelKey] ?? UsageBucket(id: modelKey, label: modelKey)
            mb.add(r)
            modelMap[modelKey] = mb
        }

        let order: (UsageBucket, UsageBucket) -> Bool = { a, b in
            if a.totalTokens != b.totalTokens { return a.totalTokens > b.totalTokens }
            if a.requests != b.requests { return a.requests > b.requests }
            return a.label < b.label
        }

        return GatewayUsageSummary(
            window: window,
            total: total,
            byAccount: accountMap.values.sorted(by: order),
            byModel: modelMap.values.sorted(by: order),
            hubPolls: hubPolls
        )
    }

    public static func accountDisplayNames(_ accounts: [GatewayAccount]) -> [String: String] {
        var counts: [String: Int] = [:]
        for a in accounts { counts[a.name, default: 0] += 1 }
        return Dictionary(uniqueKeysWithValues: accounts.map { a in
            let label = (counts[a.name] ?? 0) > 1 ? "\(a.name) (\(a.provider.title))" : a.name
            return (a.id, label)
        })
    }

    public static func formatTokens(_ count: Int64) -> String {
        if count >= 1_000_000_000 {
            return String(format: "%.1fB", Double(count) / 1_000_000_000)
        }
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000)
        }
        if count >= 10_000 {
            return String(format: "%.1fK", Double(count) / 1_000)
        }
        if count >= 1_000 {
            return String(format: "%.2fK", Double(count) / 1_000)
        }
        return "\(count)"
    }
}
