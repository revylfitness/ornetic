import Foundation
import NIOCore
import GatewayCore
import ProfileKit

public enum ModelCatalogFetcher {
    public static let defaultCodexClientVersion = "0.172.0"

    public struct FetchResult: Sendable {
        public var modelsByProvider: [String: [String]] = [:]
        public var rawCodexPayload: Data?
        public var errors: [String] = []
        public init() {}
    }

    public enum CodexSyncResult: Equatable, Sendable {
        case synced(path: String, added: Int, total: Int)
        case skipped(String)
        case failed(String)
    }

    public static func fetch(
        accounts: [GatewayAccount],
        grants: [String: GatewayGrant],
        transport: ProviderTransport,
        codexClientVersion: String = defaultCodexClientVersion
    ) async -> FetchResult {
        var result = FetchResult()

        let claudeAccounts = accounts.filter { $0.enabled && $0.provider == .claude && grants[$0.id] != nil }
        if !claudeAccounts.isEmpty {
            var fetchedClaude: [String]?
            var lastError = "Could not fetch Claude models."
            for account in claudeAccounts {
                guard let grant = grants[account.id] else { continue }
                var headers: [String: String] = [
                    "anthropic-version": "2023-06-01",
                    "accept": "application/json",
                ]
                if grant.kind == .apiKey {
                    headers["x-api-key"] = grant.token
                } else {
                    headers["authorization"] = "Bearer " + grant.token
                    headers["anthropic-beta"] = "oauth-2025-04-20"
                    headers["user-agent"] = "claude-cli/2.1.332 (external, cli)"
                }
                do {
                    let response = try await transport.send(
                        url: "https://api.anthropic.com/v1/models?limit=100",
                        method: "GET",
                        headers: headers,
                        payload: nil,
                        deadline: 15
                    )
                    if response.status.code == 200 {
                        let buf = try await response.body.collect(upTo: 4 << 20)
                        let ids = parseClaudeModels(from: Data(buf.readableBytesView))
                        if !ids.isEmpty {
                            fetchedClaude = ids
                            break
                        }
                        lastError = "Claude returned an empty model list."
                    } else {
                        lastError = "Claude models HTTP \(response.status.code)."
                    }
                } catch {
                    lastError = "Could not reach Claude models endpoint."
                }
            }
            if let fetchedClaude {
                result.modelsByProvider[GatewayProvider.claude.rawValue] = fetchedClaude
            } else {
                result.errors.append(lastError)
            }
        }

        let codexAccounts = accounts.filter { $0.enabled && $0.provider == .codex && grants[$0.id] != nil }
        if !codexAccounts.isEmpty {
            var fetchedCodex: ([String], Data?)?
            var lastError = "Could not fetch Codex models."
            for account in codexAccounts {
                guard let grant = grants[account.id] else { continue }
                let isOAuth = grant.kind == .oauth
                let url = isOAuth
                    ? "https://chatgpt.com/backend-api/codex/models?client_version=\(codexClientVersion)"
                    : "https://api.openai.com/v1/models"
                var headers: [String: String] = [
                    "authorization": "Bearer " + grant.token,
                    "accept": "application/json",
                ]
                if isOAuth {
                    headers["originator"] = "codex_cli_rs"
                    headers["user-agent"] = "codex_cli_rs/\(codexClientVersion) (Mac OS; arm64)"
                    if let workspace = account.workspace, !workspace.isEmpty {
                        headers["chatgpt-account-id"] = workspace
                    }
                }
                do {
                    let response = try await transport.send(url: url, method: "GET", headers: headers, payload: nil, deadline: 15)
                    if response.status.code == 200 {
                        let buf = try await response.body.collect(upTo: 8 << 20)
                        let data = Data(buf.readableBytesView)
                        let ids = isOAuth ? parseCodexModelIDs(from: data) : parseClaudeModels(from: data)
                        if !ids.isEmpty {
                            fetchedCodex = (ids, isOAuth ? data : nil)
                            break
                        }
                        lastError = "Codex returned an empty model list."
                    } else {
                        lastError = "Codex models HTTP \(response.status.code)."
                    }
                } catch {
                    lastError = "Could not reach Codex models endpoint."
                }
            }
            if let (ids, raw) = fetchedCodex {
                result.modelsByProvider[GatewayProvider.codex.rawValue] = ids
                result.rawCodexPayload = raw
            } else {
                result.errors.append(lastError)
            }
        }

        return result
    }

    public static func parseClaudeModels(from data: Data) -> [String] {
        guard let root = try? JSONValue.parse(data).objectValue,
              let list = root["data"]?.arrayValue else { return [] }
        return deduplicated(list.compactMap { $0["id"]?.stringValue })
    }

    public static func parseCodexModelIDs(from data: Data) -> [String] {
        guard let root = try? JSONValue.parse(data).objectValue,
              let list = root["models"]?.arrayValue else { return [] }
        return deduplicated(list.compactMap { $0["slug"]?.stringValue ?? $0["id"]?.stringValue })
    }

    public static func resolveCodexCatalogURL(codexHome: URL) -> URL? {
        let configURL = codexHome.appendingPathComponent("config.toml")
        if let raw = try? String(contentsOf: configURL, encoding: .utf8) {
            for line in raw.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("[") { break }
                guard trimmed.hasPrefix("model_catalog_json") else { continue }
                guard let eq = trimmed.firstIndex(of: "=") else { continue }
                let rhs = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                guard rhs.count >= 2, rhs.first == "\"", let close = rhs.dropFirst().firstIndex(of: "\"") else { continue }
                let value = String(rhs[rhs.index(after: rhs.startIndex)..<close])
                guard !value.isEmpty, !value.contains("\0") else { continue }
                let resolved: URL
                if value.hasPrefix("/") {
                    resolved = URL(fileURLWithPath: value).standardizedFileURL
                } else {
                    resolved = codexHome.appendingPathComponent(value).standardizedFileURL
                }
                let rootPath = codexHome.standardizedFileURL.path
                let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
                guard resolved.path.hasPrefix(prefix) else { return nil }
                return resolved
            }
        }
        let fallback = codexHome.appendingPathComponent("cpa-gui-model-catalog.json")
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
    }

    public static func syncCodexCatalog(
        rawCodexData: Data,
        codexHome: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
    ) -> CodexSyncResult {
        guard let target = resolveCodexCatalogURL(codexHome: codexHome) else {
            return .skipped("No Codex model_catalog_json configured.")
        }
        guard let freshRoot = (try? JSONSerialization.jsonObject(with: rawCodexData)) as? [String: Any],
              let freshModels = freshRoot["models"] as? [[String: Any]], !freshModels.isEmpty else {
            return .failed("Codex response did not include a model list.")
        }

        func modelKey(_ obj: [String: Any]) -> String? {
            if let s = obj["slug"] as? String, !s.isEmpty { return s }
            if let s = obj["id"] as? String, !s.isEmpty { return s }
            return nil
        }

        var existingRoot: [String: Any] = [:]
        var existingModels: [[String: Any]] = []
        let fm = FileManager.default
        if let existingData = try? Data(contentsOf: target),
           let parsed = (try? JSONSerialization.jsonObject(with: existingData)) as? [String: Any] {
            existingRoot = parsed
            existingModels = (parsed["models"] as? [[String: Any]]) ?? []
        }

        let existingKeys = Set(existingModels.compactMap(modelKey))
        var merged: [[String: Any]] = []
        var seen = Set<String>()
        var added = 0
        for item in freshModels {
            guard let key = modelKey(item), seen.insert(key).inserted else { continue }
            merged.append(item)
            if !existingKeys.contains(key) { added += 1 }
        }
        for item in existingModels {
            guard let key = modelKey(item), seen.insert(key).inserted else { continue }
            merged.append(item)
        }

        existingRoot["models"] = merged
        guard let encoded = try? JSONSerialization.data(withJSONObject: existingRoot, options: [.prettyPrinted, .sortedKeys]) else {
            return .failed("Could not encode merged Codex model catalog.")
        }

        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) {
                let backup = URL(fileURLWithPath: target.path + ".bak")
                let existingBytes = try Data(contentsOf: target)
                try existingBytes.write(to: backup, options: .atomic)
            }
            try encoded.write(to: target, options: .atomic)
            return .synced(path: target.path, added: added, total: merged.count)
        } catch {
            return .failed("Could not write \(target.lastPathComponent).")
        }
    }

    private static func deduplicated(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in items {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                out.append(trimmed)
            }
        }
        return out
    }
}
