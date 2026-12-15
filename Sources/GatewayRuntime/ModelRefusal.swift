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

    init(response: HTTPClientResponse, provider: GatewayProvider, immediateFailover: Bool = false) async {
        let status = Int(response.status.code)
        self.statusCode = status
        let body = try? await response.body.collect(upTo: 64 << 10)
        let error = body.flatMap { try? JSONValue.parse(Data($0.readableBytesView)) }?["error"]
        let type = error?["type"]?.stringValue
        // Claude reports a fast-mode entitlement failure as a 429. No credential retry can fix the request.
        let message = error?["message"]?.stringValue?.lowercased() ?? ""
        let entitlement = status == 429 && provider == .claude && (message.contains("fast request rejected") ||
            (message.contains("fast") && (message.contains("usage credits") || message.contains("credits are required"))))
        let transientServer = [408, 500, 502, 503, 504, 529].contains(status)
        retryable = body != nil && ((status == 429 && !entitlement) || transientServer)

        // A shared model key does not authorize inspecting a provider's credential or raw diagnostics.
        let publicTypes = ["rate_limit_error","rate_limit_exceeded","usage_limit_reached","insufficient_quota",
                           "invalid_request_error","api_error","overloaded_error"]
        let fallbackType = status == 429 ? "rate_limit_error" : (status == 529 ? "overloaded_error" : "upstream_error")
        let publicType = type.flatMap { publicTypes.contains($0) ? $0 : nil } ?? fallbackType
        let reason = entitlement ? "Usage credits are required for fast mode." : "The provider refused the request (HTTP \(status))."
        var details: [String:JSONValue] = ["type":.string(publicType),"message":.string(reason)]
        if let code = error?["code"]?.stringValue, publicTypes.contains(code) { details["code"] = .string(code) }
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
