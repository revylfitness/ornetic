import Foundation
import ProfileKit

/// Classify the pinned v8 settings at the leaf, not just by the top-level section.
/// Report only names from this schema: an unknown map key can itself be a secret.
enum EasySettings {
    private indirect enum Rule {
        case object([String: Rule])
        case accepts((JSONValue) -> Bool)
        static func exactly(_ value: JSONValue) -> Self { .accepts { $0 == value } }
    }

    static func review(_ document: [String: Any], hasPinnedPanel: Bool) throws -> [String] {
        let off = Rule.exactly(false), zero = Rule.exactly(0), blank = Rule.exactly("")
        let empty = Rule.accepts { $0 == .array([]) || $0 == .object([:]) }
        let flag = Rule.accepts { $0.boolValue != nil }
        let string = Rule.accepts { $0.stringValue != nil }
        let number = Rule.accepts { if case .int(let n) = $0 { return n >= 0 }; return false }
        let later = Rule.accepts { _ in false }
        let rules = Rule.object([
            "config-version": .exactly(8),
            "server": .object(["host": .accepts { ["localhost", "127.0.0.1"].contains($0.stringValue ?? "") },
                "port": .accepts { if case .int(let n) = $0 { return (1024...65535).contains(n) }; return false },
                "server-id": .accepts { $0 == "" || UUID(uuidString: $0.stringValue ?? "") != nil },
                "max-request-body-bytes": number, "response-compression": .object(["enabled": flag, "min-bytes": number]),
                "github-token": blank, "trusted-proxies": .exactly([]), "commercial-mode": off,
                "discovery": .object(["enabled": off]), "tls": .object(["enable": off, "cert": blank, "key": blank])]),
            "management": .object(["secret-key": string, "allow-remote": off, "disable-control-panel": hasPinnedPanel ? flag : .exactly(true),
                "panel-github-repository": string]),
            "access": .object(["api-keys": .accepts { $0.arrayValue?.allSatisfy { $0.stringValue != nil } == true }]),
            "oauth": .object(["auth-dir": string, "providers": .object([
                "aistudio": .object(["ws-auth": later]),
                "codex": .object(["signin-with-chatgpt-identifier": later,
                    "live-media-relay": .object(["enabled": off, "max-sessions": number, "disable-private-remote-ips": flag,
                         "public-ip": string, "udp-port-min": number, "udp-port-max": number])]),
                "antigravity": .object(["antigravity-credits": off])])]),
            "routing": .object(["strategy": .accepts { ["round-robin","fill-first"].contains($0.stringValue ?? "") },
                "force-model-prefix": off, "session-affinity": off, "session-affinity-ttl": string,
                "session-affinity-subagents": flag, "session-affinity-rebind-on": string,
                "retry": .object(["request-retry": .accepts { if case .int(let n) = $0 { return GatewayImage.supportedRetryRounds.contains(Int(n)) }; return false },
                                  "max-retry-credentials": number, "max-retry-interval": number]),
                "cooldown": .object(["disable-cooling": flag, "save-cooldown-status": off, "transient-error-cooldown-seconds": zero])]),
            "observability": .object(["usage": .object(["usage-statistics-enabled": flag, "redis-usage-queue-retention-seconds": .accepts { if case .int(let n) = $0 { return (0...3600).contains(n) }; return false }]),
                "logs": .object(["debug": off, "logging-to-file": off, "logs-max-total-size-mb": number,
                    "error-logs-max-files": number, "request-log": off]), "pprof": .object(["enable": off, "addr": string])]),
            "plugins": .object(["enabled": off, "dir": string]),
            "models": .object(["catalog": blank, "codex-catalog": blank, "devin-catalog": blank]),
            "requests": .object(["proxy-url": blank, "tls-handshake-timeout-seconds": zero, "passthrough-headers": off,
                "nonstream-keepalive-interval": zero, "streaming": .object(["bootstrap-retries": zero,
                    "keepalive-seconds": zero, "send-keepalive-before-ft": off])]),
            "client": .object(["codex": .object(["enable-apply-patch": off, "optimize-multi-agent-v2": off,
                "web-search-result-cache": .object(["enabled": off, "ttl": string, "limit": number])])]),
            "upstream": .object(["codex": .object(["response-steering": off, "upstream-request-compression": off,
                "upstream-request-compression-min-bytes": number, "websocket-compression": flag,
                "disable-codex-cloaking": later, "stream-bootstrap-buffering": off, "stream-bootstrap-timeout": string,
                "orphan-delegation-compatibility": off, "model-level-cooling": off]),
                "claude": .object(["model-level-cooling": off, "tool-search": off, "session-date-pin-days": later,
                    "disable-claude-cloak-mode": later, "disable-cloaking-model-list": later]),
                "xai": .object(["inject-x-search": off])]),
            "multimedia": .object(["disable-image-generation": later, "video-result-auth-cache-ttl": later]),
            "api-keys": empty, "credentials": empty, "home": empty
        ])
        var pending = Set<String>()
        func inspect(_ value: JSONValue, _ rule: Rule, _ path: String) {
            switch rule {
            case .accepts(let accepts):
                if !accepts(value) { pending.insert(path) }
            case .object(let fields):
                guard let values = value.objectValue else { pending.insert(path); return }
                for (key, item) in values {
                    guard let child = fields[key] else {
                        pending.insert(path.isEmpty ? "Unrecognized top-level setting" : path + " (unrecognized setting)")
                        continue
                    }
                    inspect(item, child, path.isEmpty ? key : path + "." + key)
                }
            }
        }
        try inspect(JSONValue(foundation: document), rules, "")
        return pending.sorted()
    }
}
