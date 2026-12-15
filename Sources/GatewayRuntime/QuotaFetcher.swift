import Foundation
import NIOCore
import GatewayCore

public enum QuotaFetcher {
    public static func fetch(
        account: GatewayAccount,
        grant: GatewayGrant,
        transport: ProviderTransport
    ) async -> AccountQuota {
        let now = Date()
        guard grant.kind == .oauth else {
            return AccountQuota(id: account.id, provider: account.provider, plan: account.plan, fetchedAt: now, error: "API key account")
        }
        let url: String
        var extra: [String: String] = [:]
        switch account.provider {
        case .claude:
            url = "https://api.anthropic.com/api/oauth/usage"
            extra["anthropic-beta"] = "oauth-2025-04-20"
        case .codex:
            url = "https://chatgpt.com/backend-api/wham/usage"
        default:
            return AccountQuota(id: account.id, provider: account.provider, plan: account.plan, fetchedAt: now, error: "Quota not supported")
        }

        let headers = HubOperation.headers(account: account, token: grant.token, requested: extra)
        do {
            let response = try await transport.send(url: url, method: "GET", headers: headers, payload: nil, deadline: 12)
            let code = response.status.code
            guard code == 200 else {
                let message: String
                switch code {
                case 401, 403: message = "Sign-in expired (HTTP \(code))"
                case 429: message = "Rate limited (HTTP 429)"
                default: message = "Unavailable (HTTP \(code))"
                }
                return AccountQuota(id: account.id, provider: account.provider, plan: account.plan, fetchedAt: now, error: message)
            }
            let buf = try await response.body.collect(upTo: 512 << 10)
            var parsed = AccountQuota.parse(
                accountID: account.id,
                provider: account.provider,
                data: Data(buf.readableBytesView),
                fetchedAt: now
            )
            if parsed.plan == nil { parsed.plan = account.plan }
            return parsed
        } catch {
            return AccountQuota(id: account.id, provider: account.provider, plan: account.plan, fetchedAt: now, error: "Could not reach \(account.provider.title)")
        }
    }
}
