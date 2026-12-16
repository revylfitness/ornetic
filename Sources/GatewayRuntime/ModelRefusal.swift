import Foundation
import AsyncHTTPClient
import GatewayCore
import ProfileKit

/// Only an explicit HTTP refusal before client output may re-enter credential selection.
/// Failed transports, incomplete successes, and interrupted streams never throw this type.
struct ModelRefusal: Error {
    let reply: WireReply
    let retryable: Bool
    let statusCode: Int
    let retryAfterSeconds: Int64?
    let errorCode: String?
    let shouldAttemptRefresh: Bool
    let isPermanentAuthFailure: Bool

    private static let publicTypes: Set<String> = [
        "rate_limit_error", "rate_limit_exceeded", "usage_limit_reached", "insufficient_quota",
        "invalid_request_error", "authentication_error", "permission_error",
        "api_error", "overloaded_error",
    ]

    private static let publicAuthMessages: [String: String] = [
        "token_expired": "OAuth token expired — renew or re-sign in to this account in Ornetic.",
        "invalid_token": "OAuth token was rejected — renew or re-sign in to this account in Ornetic.",
        "token_invalidated": "OAuth token was invalidated — re-sign in to this account in Ornetic.",
        "token_revoked": "OAuth token was revoked — re-sign in to this account in Ornetic.",
        "refresh_token_reused": "OAuth session expired (refresh token already used) — re-sign in in Ornetic.",
        "refresh_token_invalidated": "OAuth session was invalidated — re-sign in in Ornetic.",
        "invalid_api_key": "Provider rejected the account credential — check or re-sign in in Ornetic.",
        "account_deactivated": "This provider account is deactivated.",
        "account_suspended": "This provider account is suspended.",
        "account_deleted": "This provider account has been deleted.",
        "deactivated_workspace": "This provider workspace is deactivated — re-sign in or switch workspace.",
        "workspace_deactivated": "This provider workspace is deactivated — re-sign in or switch workspace.",
        "missing_scope": "OAuth token is missing a required scope — re-sign in to this account in Ornetic.",
        "insufficient_permissions": "This account lacks permission for this request.",
        "mfa_required": "Multi-factor authentication is required — re-sign in to this account.",
        "session_expired": "Session expired — re-sign in to this account in Ornetic.",
        "signed_out": "Account was signed out — re-sign in to this account in Ornetic.",
    ]

    private static let permanentAuthCodes: Set<String> = [
        "account_deactivated", "account_suspended", "account_deleted",
        "deactivated_workspace", "workspace_deactivated",
        "missing_scope", "insufficient_permissions",
        "token_revoked", "refresh_token_reused", "refresh_token_invalidated",
    ]

    private static func safeCode(_ raw: String?) -> String? {
        guard let lowered = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              lowered.range(of: #"^[a-z][a-z0-9_]{1,48}$"#, options: .regularExpression) != nil else { return nil }
        return lowered
    }

    init(response: HTTPClientResponse, provider: GatewayProvider, immediateFailover: Bool = false) async {
        let status = Int(response.status.code)
        self.statusCode = status
        let body = try? await response.body.collect(upTo: 64 << 10)
        let root = body.flatMap { try? JSONValue.parse(Data($0.readableBytesView)) }
        let error = root?["error"]
        let detail = root?["detail"]
        let type = error?["type"]?.stringValue ?? detail?["type"]?.stringValue
        let rawCode = Self.safeCode(error?["code"]?.stringValue ?? detail?["code"]?.stringValue)
        // Claude reports a fast-mode entitlement failure as a 429. No credential retry can fix the request.
        let message = (error?["message"]?.stringValue ?? detail?["message"]?.stringValue ?? detail?.stringValue ?? "").lowercased()
        let entitlement = status == 429 && provider == .claude && (message.contains("fast request rejected") ||
            (message.contains("fast") && (message.contains("usage credits") || message.contains("credits are required"))))
        let transientServer = [408, 500, 502, 503, 504, 529].contains(status)
        let isPermanentAuth = (status == 401 || status == 403) && rawCode.map(Self.permanentAuthCodes.contains) == true
        self.isPermanentAuthFailure = isPermanentAuth
        self.shouldAttemptRefresh = status == 401 && body != nil && !isPermanentAuth
        retryable = body != nil && ((status == 429 && !entitlement) || transientServer || status == 401)

        // A shared model key does not authorize inspecting a provider's credential or raw prose.
        // Only fixed type names and short lowercase snake_case codes on auth/known errors are surfaced.
        let fallbackType: String = switch status {
        case 401: "authentication_error"
        case 403: "permission_error"
        case 429: "rate_limit_error"
        case 529: "overloaded_error"
        default: "upstream_error"
        }
        let publicType = type.flatMap { Self.publicTypes.contains($0) ? $0 : nil } ?? fallbackType
        let exposedCode: String? = rawCode.flatMap { code in
            (Self.publicTypes.contains(code) || Self.publicAuthMessages[code] != nil || status == 401 || status == 403) ? code : nil
        }
        self.errorCode = exposedCode
        let reason: String
        if entitlement {
            reason = "Usage credits are required for fast mode."
        } else if let exposedCode, let hint = Self.publicAuthMessages[exposedCode], status == 401 || status == 403 {
            reason = "The provider refused the request (HTTP \(status), \(exposedCode)): \(hint)"
        } else if let exposedCode, status == 401 || status == 403 {
            reason = "The provider refused the request (HTTP \(status), \(exposedCode))."
        } else {
            reason = "The provider refused the request (HTTP \(status))."
        }
        var details: [String:JSONValue] = ["type":.string(publicType),"message":.string(reason)]
        if let exposedCode { details["code"] = .string(exposedCode) }
        var retryAfter: Int64?
        if response.headers["retry-after"].count == 1, let header = response.headers.first(name:"retry-after"),
           let seconds = Int64(header), seconds >= 0 {
            retryAfter = seconds
        }
        if status == 429, provider == .codex, type == "usage_limit_reached" {
            // Codex's quota reset in the body takes precedence over a generic HTTP hint.
            let now = Int64(Date().timeIntervalSince1970)
            if case .int(let relative) = error?["resets_in_seconds"], relative > 0 {
                details["resets_in_seconds"] = .int(relative); retryAfter = relative
            }
            if case .int(let absolute) = error?["resets_at"], absolute > now {
                details["resets_at"] = .int(absolute); retryAfter = absolute - now
            }
        } else if status == 429, provider == .claude, let seconds = retryAfter {
            // v8 adds 1–30 seconds of grace to an ordinary, positive numeric Claude reset.
            let maxWindow: Int64 = (7 * 24 + 1) * 3600
            retryAfter = (1...maxWindow).contains(seconds) ? seconds + Int64.random(in:1...30) : nil
        }
        var json: [String: JSONValue] = ["error":.object(details)]
        if provider == .claude { json["type"] = "error" }
        var result = WireReply(response.status, .object(json))
        if let retryAfter { result.headers.add(name:"Retry-After", value:String(retryAfter)) }
        self.retryAfterSeconds = retryAfter
        reply = result
    }
}
