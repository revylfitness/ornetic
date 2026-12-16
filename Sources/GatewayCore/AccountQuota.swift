import Foundation
import ProfileKit

public struct QuotaWindow: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var usedPercent: Double
    public var resetsAt: Date?

    public init(id: String, label: String, usedPercent: Double, resetsAt: Date? = nil) {
        self.id = id
        self.label = label
        self.usedPercent = min(100, max(0, usedPercent))
        self.resetsAt = resetsAt
    }
}

public struct AccountQuota: Codable, Equatable, Sendable, Identifiable {
    public static let localAntigravityID = "local:antigravity"

    public var id: String
    public var provider: GatewayProvider
    public var accountName: String?
    public var plan: String?
    public var windows: [QuotaWindow]
    public var fetchedAt: Date
    public var error: String?
    public var statusCode: Int?

    public var isAuthError: Bool {
        if statusCode == 401 || statusCode == 403 { return true }
        guard let error else { return false }
        let low = error.lowercased()
        return low.contains("sign-in expired") || low.contains("http 401") || low.contains("http 403")
    }

    public init(
        id: String,
        provider: GatewayProvider,
        accountName: String? = nil,
        plan: String? = nil,
        windows: [QuotaWindow] = [],
        fetchedAt: Date = Date(),
        error: String? = nil,
        statusCode: Int? = nil
    ) {
        self.id = id
        self.provider = provider
        self.accountName = accountName
        self.plan = plan
        self.windows = windows
        self.fetchedAt = fetchedAt
        self.error = error
        self.statusCode = statusCode
    }

    public static func parseAntigravityLoginEmail(from output: String) -> String? {
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let range = line.range(of: "Signed in as ", options: [.caseInsensitive]) else { continue }
            let rest = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            let token = rest.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
            let cleaned = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:()[]<>"))
            if cleaned.contains("@") && !cleaned.isEmpty { return cleaned }
        }
        return nil
    }

    public static func parse(
        accountID: String,
        provider: GatewayProvider,
        data: Data,
        fetchedAt: Date = Date()
    ) -> AccountQuota {
        guard let root = try? JSONValue.parse(data), root.objectValue != nil else {
            return AccountQuota(id: accountID, provider: provider, fetchedAt: fetchedAt, error: "Unreadable quota response.")
        }
        switch provider {
        case .claude:
            return parseClaude(accountID: accountID, root: root, fetchedAt: fetchedAt)
        case .codex:
            return parseCodex(accountID: accountID, root: root, fetchedAt: fetchedAt)
        case .antigravity:
            return parseAntigravity(accountID: accountID, root: root, fetchedAt: fetchedAt)
        default:
            return AccountQuota(id: accountID, provider: provider, fetchedAt: fetchedAt, error: "Quota display is unavailable for this provider.")
        }
    }

    private static func number(_ value: JSONValue?) -> Double? {
        switch value {
        case .int(let n): Double(n)
        case .double(let d): d.isFinite ? d : nil
        default: nil
        }
    }

    private static func isoDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private static func parseClaude(accountID: String, root: JSONValue, fetchedAt: Date) -> AccountQuota {
        var windows: [QuotaWindow] = []
        let primaryKeys: [(key: String, id: String, label: String, includeWhenZero: Bool)] = [
            ("five_hour", "5h", "5-hour", true),
            ("seven_day", "7d", "7-day", true),
            ("seven_day_sonnet", "7d_sonnet", "7-day Sonnet", false),
            ("seven_day_opus", "7d_opus", "7-day Opus", false),
        ]
        for spec in primaryKeys {
            guard let block = root[spec.key], block.objectValue != nil,
                  let pct = number(block["utilization"]) else { continue }
            if !spec.includeWhenZero && pct <= 0 { continue }
            windows.append(QuotaWindow(
                id: spec.id,
                label: spec.label,
                usedPercent: pct,
                resetsAt: isoDate(block["resets_at"]?.stringValue)
            ))
        }
        if windows.isEmpty, let limits = root["limits"]?.arrayValue {
            for (idx, item) in limits.enumerated() {
                guard let pct = number(item["percent"]) ?? number(item["utilization"]) else { continue }
                let label = item["label"]?.stringValue ?? item["name"]?.stringValue ?? "Limit \(idx + 1)"
                let reset = isoDate(item["resets_at"]?.stringValue)
                    ?? number(item["reset_at"]).map { Date(timeIntervalSince1970: $0) }
                windows.append(QuotaWindow(id: "limit_\(idx)", label: label, usedPercent: pct, resetsAt: reset))
            }
        }
        if windows.isEmpty {
            return AccountQuota(id: accountID, provider: .claude, fetchedAt: fetchedAt, error: "No quota windows reported.")
        }
        return AccountQuota(id: accountID, provider: .claude, windows: windows, fetchedAt: fetchedAt)
    }

    private static func parseCodex(accountID: String, root: JSONValue, fetchedAt: Date) -> AccountQuota {
        let plan = root["plan_type"]?.stringValue
        var windows: [QuotaWindow] = []
        if let rl = root["rate_limit"], rl.objectValue != nil {
            let specs: [(key: String, id: String, fallbackLabel: String)] = [
                ("primary_window", "primary", "5-hour"),
                ("secondary_window", "secondary", "7-day"),
            ]
            for spec in specs {
                guard let block = rl[spec.key], block.objectValue != nil,
                      let pct = number(block["used_percent"]) else { continue }
                let label = windowLabel(seconds: number(block["limit_window_seconds"]), fallback: spec.fallbackLabel)
                let reset: Date?
                if let epoch = number(block["reset_at"]), epoch > 0 {
                    reset = Date(timeIntervalSince1970: epoch)
                } else if let after = number(block["reset_after_seconds"]), after > 0 {
                    reset = fetchedAt.addingTimeInterval(after)
                } else {
                    reset = nil
                }
                windows.append(QuotaWindow(id: spec.id, label: label, usedPercent: pct, resetsAt: reset))
            }
        }
        if windows.isEmpty {
            return AccountQuota(id: accountID, provider: .codex, plan: plan, fetchedAt: fetchedAt, error: "No quota windows reported.")
        }
        return AccountQuota(id: accountID, provider: .codex, plan: plan, windows: windows, fetchedAt: fetchedAt)
    }

    private static func parseAntigravity(accountID: String, root: JSONValue, fetchedAt: Date) -> AccountQuota {
        let payload = root["command"]?["data"] ?? root
        var windows: [QuotaWindow] = []

        func shortGroupPrefix(groupName: String?, bucketID: String) -> String {
            let lowerName = (groupName ?? "").lowercased()
            let lowerID = bucketID.lowercased()
            if lowerName.contains("gemini") || lowerID.hasPrefix("gemini") { return "Gemini" }
            if lowerName.contains("claude") || lowerName.contains("gpt") || lowerID.hasPrefix("3p") { return "Claude/GPT" }
            if let groupName, !groupName.isEmpty { return groupName }
            return ""
        }

        func windowSuffix(_ rawWindow: String?, displayName: String?) -> (suffix: String, sortRank: Int) {
            let w = (rawWindow ?? "").lowercased()
            if w == "5h" || w.contains("five") || (displayName ?? "").lowercased().contains("five hour") {
                return ("5h", 0)
            }
            if w == "weekly" || w == "7d" || (displayName ?? "").lowercased().contains("weekly") {
                return ("7d", 1)
            }
            if let displayName, !displayName.isEmpty { return (displayName, 2) }
            return (w.isEmpty ? "Limit" : w, 2)
        }

        func appendBuckets(_ buckets: [JSONValue], groupName: String?) {
            struct Candidate {
                let window: QuotaWindow
                let rank: Int
                let isOptionalThirdPartyShort: Bool
            }
            var items: [Candidate] = []
            for (idx, bucket) in buckets.enumerated() {
                guard let remaining = number(bucket["remaining_fraction"]) ?? number(bucket["remainingFraction"]) else { continue }
                let clamped = min(1.0, max(0.0, remaining))
                let usedPct = (1.0 - clamped) * 100.0
                let bid = bucket["id"]?.stringValue ?? bucket["bucketId"]?.stringValue ?? "bucket_\(idx)"
                let display = bucket["name"]?.stringValue ?? bucket["displayName"]?.stringValue
                let (suffix, rank) = windowSuffix(bucket["window"]?.stringValue, displayName: display)
                let prefix = shortGroupPrefix(groupName: groupName, bucketID: bid)
                let label = prefix.isEmpty ? suffix : "\(prefix) \(suffix)"
                let reset = isoDate(bucket["reset_time"]?.stringValue ?? bucket["resetTime"]?.stringValue)
                let is3P5h = (prefix == "Claude/GPT" && rank == 0)
                items.append(Candidate(
                    window: QuotaWindow(id: bid, label: label, usedPercent: usedPct, resetsAt: reset),
                    rank: rank,
                    isOptionalThirdPartyShort: is3P5h
                ))
            }
            items.sort { $0.rank < $1.rank }
            for item in items {
                if item.isOptionalThirdPartyShort && item.window.usedPercent <= 0.01 { continue }
                windows.append(item.window)
            }
        }

        if let groups = payload["groups"]?.arrayValue {
            for group in groups {
                let gname = group["name"]?.stringValue ?? group["displayName"]?.stringValue
                if let buckets = group["buckets"]?.arrayValue {
                    appendBuckets(buckets, groupName: gname)
                }
            }
        } else if let buckets = payload["buckets"]?.arrayValue {
            appendBuckets(buckets, groupName: nil)
        }

        if windows.isEmpty {
            return AccountQuota(id: accountID, provider: .antigravity, fetchedAt: fetchedAt, error: "No quota windows reported.")
        }
        return AccountQuota(id: accountID, provider: .antigravity, windows: windows, fetchedAt: fetchedAt)
    }

    public static func utilizationMap(from quotas: [AccountQuota], maxAge: TimeInterval = 1800, now: Date = Date()) -> [String: Double] {
        var out: [String: Double] = [:]
        for quota in quotas {
            guard now.timeIntervalSince(quota.fetchedAt) <= maxAge,
                  let peak = quota.windows.map(\.usedPercent).max() else { continue }
            out[quota.id] = peak
        }
        return out
    }

    private static func windowLabel(seconds: Double?, fallback: String) -> String {
        guard let seconds, seconds > 0 else { return fallback }
        let hours = Int((seconds / 3600).rounded())
        if hours <= 0 { return fallback }
        if hours % 24 == 0 {
            let days = hours / 24
            return "\(days)-day"
        }
        return "\(hours)-hour"
    }
}
