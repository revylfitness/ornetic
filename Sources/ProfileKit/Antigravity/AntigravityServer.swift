import Foundation

/// Translates MCP server definitions between Antigravity's `mcp_config.json` and Claude's canonical JSON form.
public enum AntigravityServer {
    public struct Unsupported: Error, Equatable, Sendable {
        public var reason: String
        public init(_ reason: String) { self.reason = reason }
    }

    /// Reads one entry from Antigravity's `mcp_config.json` into Claude's canonical shape for comparison.
    public static func toClaude(_ entry: JSONValue) -> JSONValue {
        guard var o = entry.objectValue else { return entry }
        if o["url"] == nil, let legacy = o.removeValue(forKey: "serverUrl") {
            o["url"] = legacy
        }
        if o["disabled"] == .bool(false) {
            o["disabled"] = nil
        }
        let type = o["type"]?.stringValue
        if type == nil {
            if o["url"] != nil { o["type"] = .string("http") }
            else if o["command"] != nil { o["type"] = .string("stdio") }
        } else if type == "streamable-http" {
            o["type"] = .string("http")
        }
        if let a = o["args"]?.arrayValue, a.isEmpty { o["args"] = nil }
        if let e = o["env"]?.objectValue, e.isEmpty { o["env"] = nil }
        if let h = o["headers"]?.objectValue, h.isEmpty { o["headers"] = nil }
        return .object(o)
    }

    /// Converts a Claude-shaped definition into Antigravity's `mcp_config.json` entry schema.
    public static func fromClaude(_ def: JSONValue) -> Result<JSONValue, Unsupported> {
        guard let o = def.objectValue else { return .failure(Unsupported("Definition must be a JSON object")) }
        let type = o["type"]?.stringValue ?? (o["url"] != nil ? "http" : "stdio")
        switch type {
        case "sse":
            return .failure(Unsupported("Antigravity doesn't support legacy SSE servers"))
        case "ws":
            return .failure(Unsupported("Antigravity doesn't support WebSocket servers"))
        case "http", "streamable-http":
            guard let url = o["url"]?.stringValue, !url.isEmpty else {
                return .failure(Unsupported("Remote servers need a URL"))
            }
            var out: [String: JSONValue] = ["url": .string(url)]
            if let headers = o["headers"]?.objectValue, !headers.isEmpty {
                out["headers"] = .object(headers)
            }
            return .success(.object(out))
        case "stdio":
            guard let command = o["command"]?.stringValue, !command.isEmpty else {
                return .failure(Unsupported("Local servers need a command"))
            }
            var out: [String: JSONValue] = ["command": .string(command)]
            if let args = o["args"]?.arrayValue, !args.isEmpty {
                out["args"] = .array(args)
            }
            if let env = o["env"]?.objectValue, !env.isEmpty {
                out["env"] = .object(env)
            }
            if let cwd = o["cwd"]?.stringValue, !cwd.isEmpty {
                out["cwd"] = .string(cwd)
            }
            return .success(.object(out))
        default:
            return .failure(Unsupported("Antigravity doesn't support \(type) servers"))
        }
    }

    /// What a Claude definition looks like after converting to Antigravity and back (the compared form).
    public static func compared(_ def: JSONValue) -> Result<JSONValue, Unsupported> {
        fromClaude(def).map(toClaude)
    }
}
