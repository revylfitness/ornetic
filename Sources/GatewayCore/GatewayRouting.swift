import Foundation
import CryptoKit
import ProfileKit

public enum GatewayOperation: String, Sendable, Equatable {
    case messages = "/v1/messages", countTokens = "/v1/messages/count_tokens", responses = "/v1/responses", compact = "/v1/responses/compact", completions = "/v1/chat/completions"
    public func accepts(_ provider: GatewayProvider) -> Bool {
        switch self { case .messages, .countTokens: provider == .claude
        case .responses, .compact: provider == .codex || provider == .openai
        case .completions: provider == .openai || provider == .xai }
    }
    public var operationFamily: String {
        switch self {
        case .messages, .countTokens: "claude"
        case .responses, .compact: "responses"
        case .completions: "completions"
        }
    }
    public static func sessionKey(
        headers: [String: String],
        body: [String: JSONValue],
        clientID: String,
        operation: GatewayOperation
    ) -> String? {
        func clean(_ raw: String?) -> String? {
            guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !s.isEmpty, s.utf8.count <= 512, !s.utf8.contains(0) else { return nil }
            return s
        }
        var lower: [String: String] = [:]
        lower.reserveCapacity(headers.count)
        for (k, v) in headers { lower[k.lowercased()] = v }
        let candidate =
            clean(lower["x-claude-code-session-id"]) ??
            clean(lower["anthropic-session-id"]) ??
            clean(lower["x-session-id"]) ??
            clean(lower["session_id"]) ??
            clean(lower["conversation_id"]) ??
            clean(body["prompt_cache_key"]?.stringValue) ??
            metadataSessionID(from: body)
        guard let candidate else { return nil }
        let raw = "\(clientID)\0\(operation.operationFamily)\0\(candidate)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private static func metadataSessionID(from body: [String: JSONValue]) -> String? {
        guard let userID = body["metadata"]?["user_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !userID.isEmpty, userID.utf8.count <= 2048 else { return nil }
        if userID.hasPrefix("{"),
           let parsed = try? JSONValue.parse(Data(userID.utf8)).objectValue,
           let sid = parsed["session_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sid.isEmpty {
            return sid
        }
        if let range = userID.range(of: "_session_") {
            let sid = String(userID[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !sid.isEmpty { return sid }
        }
        return nil
    }
}
public struct HubProxyCall: Codable, Sendable {
    public let auth_index, method, url: String
    public let header: [String:String]?
    public var data: String?
}
public struct HubAccountList: Codable, Sendable {
    public struct Entry: Codable, Sendable {
        public let id, auth_index, provider: String
        public let disabled: Bool
        public let email, project_id: String?
        public let id_token: [String:String]?
        public init(_ a: GatewayAccount) {
            id = a.id; auth_index = a.index; provider = a.provider.rawValue; disabled = !a.enabled
            email = a.email; project_id = a.project
            var info = [String:String](); info["chatgpt_account_id"] = a.workspace; info["chatgpt_plan_type"] = a.plan
            id_token = info.isEmpty ? nil : info
        }
    }
    public let files: [Entry]
    public init(_ accounts: [GatewayAccount]) { files = accounts.map(Entry.init) }
}
public enum HubOperation: Equatable, Sendable {
    case usage, credits, redeem, identity
    public static func validate(_ call: HubProxyCall, for a: GatewayAccount) throws -> Self {
        guard a.index == call.auth_index, a.enabled else { throw GatewayError.unavailable }
        let usage = "https://chatgpt.com/backend-api/wham"
        switch (a.provider, call.method, call.url) {
        case (.codex, "GET", usage + "/usage"), (.claude, "GET", "https://api.anthropic.com/api/oauth/usage"), (.xai, "GET", "https://cli-chat-proxy.grok.com/v1/billing?format=credits"):
            guard call.data == nil else { throw GatewayError.invalid }; return .usage
        case (.codex, "GET", usage + "/rate-limit-reset-credits"): guard call.data == nil else { throw GatewayError.invalid }; return .credits
        case (.codex, "POST", usage + "/rate-limit-reset-credits/consume"):
            guard let data = call.data, let obj = try? JSONValue.parse(Data(data.utf8)).objectValue,
                  Set(obj.keys) == ["credit_id","redeem_request_id"], let id = obj["credit_id"]?.stringValue, !id.isEmpty, id.utf8.count <= 256,
                  let raw = obj["redeem_request_id"]?.stringValue, UUID(uuidString:raw) != nil else { throw GatewayError.invalid }; return .redeem
        case (.antigravity, "POST", "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary"):
            guard let p = a.project, !p.isEmpty, let data = call.data, try JSONValue.parse(Data(data.utf8)) == .object(["project": .string(p)]) else { throw GatewayError.invalid }; return .usage
        case (.antigravity, "GET", "https://www.googleapis.com/oauth2/v2/userinfo"): guard call.data == nil else { throw GatewayError.invalid }; return .identity
        default: throw GatewayError.unsupported
        }
    }
    public static func headers(account: GatewayAccount, token: String, requested: [String:String]) -> [String:String] {
        // The only destinations allowed are the fixed provider operations above. Do not accept
        // caller-supplied credentials, Host, proxy headers, or a different account's workspace.
        let allowed = Set(["anthropic-beta","openai-beta","originator","user-agent","x-xai-token-auth","x-grok-client-version"])
        var h = Dictionary(requested.compactMap { k,v -> (String,String)? in
            let key = k.lowercased()
            guard allowed.contains(key), v.utf8.count <= 512, !v.contains("\n"), !v.contains("\r") else { return nil }; return (key,v)
        }, uniquingKeysWith: { a,_ in a })
        h["authorization"] = "Bearer " + token; h["content-type"] = "application/json"
        if account.provider == .codex, let workspace = account.workspace { h["chatgpt-account-id"] = workspace }
        return h
    }
}
public actor GatewayPool {
    private struct SessionBinding {
        let accountID: String
        var expiresAt: Date
    }
    private var counters: [String:Int] = [:]
    private var sessions: [String:SessionBinding] = [:]
    public init() {}
    /// Pick at dispatch time: a full pass advances the cursor by every account actually tried.
    public func next(_ img: GatewayImage, operation: GatewayOperation, model: String, client: GatewayClient,
                     excluding attempted: Set<String>, sessionKey: String? = nil,
                     utilization: [String: Double] = [:], now: Date = Date()) -> GatewayAccount? {
        if let cap = img.retryAccountLimit, cap > 0 && attempted.count >= cap { return nil }
        let all = img.accounts.filter { a in
            guard a.enabled, operation.accepts(a.provider), let grant = img.grants[a.id], (!grant.pending || img.rotations?[a.id]?.received != nil),
                  (client.pinnedAccount == nil || client.pinnedAccount == a.id),
                  !img.isCoolingDown(a, model: model, now: now) else { return false }
            // Don't spend an attempt on an expired account still waiting for its retry.
            if let retry = img.refreshFailures?[a.id]?.retryAt, retry > now,
               let expiry = grant.expires, expiry <= now { return false }
            return a.models?.contains(model) ?? true
        }
        let ttl = TimeInterval(img.effectiveSessionAffinityTTL)
        let stickyKey = img.isSessionAffinityEnabled ? sessionKey : nil
        if let stickyKey, let binding = sessions[stickyKey] {
            if binding.expiresAt > now, !attempted.contains(binding.accountID),
               let bound = all.first(where: { $0.id == binding.accountID }) {
                sessions[stickyKey] = SessionBinding(accountID: bound.id, expiresAt: now.addingTimeInterval(ttl))
                return bound
            }
            if binding.expiresAt <= now {
                sessions[stickyKey] = nil
            }
        }
        func bind(_ chosen: GatewayAccount) -> GatewayAccount {
            if let stickyKey {
                if sessions.count > 256 {
                    sessions = sessions.filter { $0.value.expiresAt > now }
                }
                sessions[stickyKey] = SessionBinding(accountID: chosen.id, expiresAt: now.addingTimeInterval(ttl))
            }
            return chosen
        }
        func pickRoundRobin(from group: [GatewayAccount], weighted: Bool) -> GatewayAccount? {
            let ring = group.flatMap { a in Array(repeating: a, count: weighted ? a.weight : 1) }
            let key = group.map(\.id).joined(separator: "\0") + operation.rawValue + model
            let start = (counters[key] ?? 0) % ring.count
            for offset in ring.indices {
                let index = (start + offset) % ring.count
                if !attempted.contains(ring[index].id) {
                    counters[key] = (index + 1) % ring.count
                    return ring[index]
                }
            }
            return nil
        }
        for tier in Set(all.map(\.tier)).sorted(by: >) {
            let group = all.filter { $0.tier == tier }.sorted { $0.id < $1.id }
            let available = group.filter { !attempted.contains($0.id) }
            guard let first = available.first else { continue }
            guard group.count > 1 else { return bind(first) }
            switch img.policy {
            case .firstAvailable:
                return bind(first)
            case .roundRobin:
                if let chosen = pickRoundRobin(from: group, weighted: false) { return bind(chosen) }
            case .weighted:
                if let chosen = pickRoundRobin(from: group, weighted: true) { return bind(chosen) }
            case .leastUsed:
                let known = available.compactMap { utilization[$0.id] }
                if let minScore = known.min() {
                    let unknownScore = minScore + 0.5
                    let best = available.filter { (utilization[$0.id] ?? unknownScore) <= minScore + 1.0 }
                    if best.count == 1, let only = best.first { return bind(only) }
                    if let chosen = pickRoundRobin(from: best.isEmpty ? group : best, weighted: false) { return bind(chosen) }
                } else if let chosen = pickRoundRobin(from: group, weighted: false) {
                    return bind(chosen)
                }
            }
        }
        return nil
    }
}

// Parse only event boundaries and types. Never persist text or tool arguments.
public struct EventStreamEvidence: Sendable {
    private var line = [UInt8](), event = "", data = ""
    public private(set) var terminal = false, failed = false, invalid = false, usedTool = false
    public private(set) var meter=GatewayMeter()
    public private(set) var reportedModel:String?
    public private(set) var modelChanged=false
    private let operation:GatewayOperation?
    public init(operation:GatewayOperation? = nil) {self.operation=operation}
    /// A provider can put a tool call only in the final response, with no preceding tool delta.
    public static func includesTool(_ value:JSONValue?) -> Bool {
        guard let value else {return false}
        func tool(_ name:String?) -> Bool {
            guard let name else {return false}
            return name.contains("tool") || name.contains("call") || name.hasPrefix("mcp_")
        }
        if value["stop_reason"]?.stringValue=="tool_use" || tool(value["type"]?.stringValue) {return true}
        return (value["content"]?.arrayValue ?? []).contains{tool($0["type"]?.stringValue)} ||
            (value["output"]?.arrayValue ?? []).contains{ tool($0["type"]?.stringValue) || ($0["content"]?.arrayValue ?? []).contains{tool($0["type"]?.stringValue)} }
    }
    public mutating func feed(_ bytes: some Collection<UInt8>) {
        for b in bytes {
            if b != 10 { if line.count >= 2 << 20 { invalid = true; return }; line.append(b); continue }
            if line.last == 13 { line.removeLast() }
            let s = String(decoding:line,as:UTF8.self); line.removeAll(keepingCapacity:true)
            if s.isEmpty {
                let obj=try? JSONValue.parse(Data(data.utf8)), payloadType=obj?["type"]?.stringValue
                meter.merge(obj?["usage"]);meter.merge(obj?["message"]?["usage"]);meter.merge(obj?["response"]?["usage"])
                if let name=obj?["message"]?["model"]?.stringValue ?? obj?["response"]?["model"]?.stringValue {
                    if let reportedModel,reportedModel != name {modelChanged=true}
                    reportedModel=name
                }
                let type=payloadType ?? event
                if (operation == nil || operation == .messages) && type=="message_stop" {terminal=true}
                if (operation == nil || operation == .responses) && (type=="response.completed" || type=="response.done") {terminal=true}
                if (operation == nil || operation == .completions) && data=="[DONE]" {terminal=true}
                if Self.includesTool(obj) || Self.includesTool(obj?["response"]) || Self.includesTool(obj?["message"]) ||
                    Self.includesTool(obj?["item"]) || Self.includesTool(obj?["content_block"]) || Self.includesTool(obj?["delta"]) ||
                    obj?["delta"]?["type"]?.stringValue=="input_json_delta" {usedTool=true}
                if ["error","response.failed","response.incomplete"].contains(type) {failed=true}
                data = ""; event = ""
            } else if s.hasPrefix("event:") { event = String(s.dropFirst(6)).trimmingCharacters(in:.whitespaces) }
            else if s.hasPrefix("data:") {
                if data.utf8.count + s.utf8.count > 2 << 20 { invalid = true; return }
                if !data.isEmpty { data += "\n" }; data += String(s.dropFirst(5)).trimmingCharacters(in:.whitespaces)
            }
        }
    }
}
