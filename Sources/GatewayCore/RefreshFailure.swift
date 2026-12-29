import Foundation

/// Only bounded, non-secret diagnostics travel from the vault to the app.
public struct RefreshFailure: Codable, Equatable, Sendable {
    public enum Reason: String, Codable, Sendable {
        case connection, rateLimited, rejected, uncertain
    }

    public let reason: Reason
    public let status: Int?
    public let at: Date
    public let attempts: Int
    public let retryAt: Date?

    public init(reason: Reason, status: Int? = nil, at: Date = Date(), attempts: Int = 1,
                retryAfter: TimeInterval? = nil) {
        self.reason = reason
        self.status = status
        self.at = at
        self.attempts = attempts
        switch reason {
        case .connection, .rateLimited:
            let delay = min(900, 30 << min(5, max(0, attempts - 1)))
            retryAt = at.addingTimeInterval(max(Double(delay), retryAfter ?? 0))
        case .rejected, .uncertain:
            retryAt = nil
        }
    }

    public var activityLabel: String {
        switch reason {
        case .connection: return "Connection failed"
        case .rateLimited: return "Rate limited"
        case .rejected: return "Refresh rejected"
        case .uncertain: return "Refresh unconfirmed"
        }
    }

    public var description: String {
        let code = status.map { " (HTTP \($0))" } ?? ""
        switch reason {
        case .connection: return "Couldn’t connect to refresh this account."
        case .rateLimited: return "Refresh rate limited\(code)."
        case .rejected: return "Provider rejected the refresh\(code). Sign in again."
        case .uncertain: return "Couldn’t confirm the refresh\(code). Sign in again to reconnect."
        }
    }
}

extension GatewayImage {
    /// Gate all callers, including the separate supervisor and T3's concurrent usage polls.
    /// A provider outage should cost at most one uncertain exchange during the pause.
    public func canRefresh(_ account: GatewayAccount, now: Date = Date()) -> Bool {
        if let failure = refreshFailures?[account.id],
           failure.retryAt.map({ $0 > now }) ?? true { return false }
        for peer in accounts where peer.provider == account.provider && peer.id != account.id {
            if let rotation = rotations?[peer.id], rotation.received == nil,
               let start = rotation.startedAt, now.timeIntervalSince(start) < 30 { return false }
            if let failure = refreshFailures?[peer.id], failure.reason != .rejected,
               now.timeIntervalSince(failure.at) < 30 { return false }
        }
        return true
    }

    public func isRefreshing(_ id: String, now: Date = Date()) -> Bool {
        guard let rotation = rotations?[id], let start = rotation.startedAt,
              rotation.received == nil, refreshFailures?[id] == nil else { return false }
        return now.timeIntervalSince(start) < 30
    }
}
