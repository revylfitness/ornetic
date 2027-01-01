import Foundation

/// Codex's login for one home. This is the only file that names `auth.json`, and it only ever checks whether
/// that file exists: it never opens it. The keyring login is checked through `KeychainProbe` (attributes only).
public enum CodexLoginFile {
    /// The file's name, for a check that must refuse any other file carrying it.
    public static let fileName = "auth.json"

    /// Where the file would be in a home. Only its existence is ever asked about.
    public static func url(home: URL) -> URL { home.appendingPathComponent(fileName) }

    /// Whether Codex keeps this home's login in a file (`auth.json`, file mode).
    public static func exists(home: URL) -> Bool {
        FileOps.entryExists(home.appendingPathComponent("auth.json"))
    }

    /// The sentence for the Remove sheet when the login lives in the folder.
    public static let goesToTrash = "Its login is saved in this folder and goes to the Trash with it."
}

/// Whether Codex would ask this home for a login at all.
public enum CodexLoginNeed: Sendable, Equatable {
    /// Codex asks for a ChatGPT or OpenAI login.
    case needed
    /// The chosen model provider doesn't use an OpenAI login, so Codex never asks.
    case notNeeded
    /// `profile` is set, so the provider can change per run: show only Logged in or Not logged in.
    case unknown

    /// Codex's built-in providers other than `openai`; none asks for an OpenAI login.
    static let builtInOthers: Set<String> = ["ollama", "lmstudio", "oss"]

    /// Reads only `model_provider`, that provider's `requires_openai_auth`, and `profile` from the home's
    /// `config.toml`. Nothing read here is ever shown. A missing or unreadable file reads as `.needed`.
    public static func read(home: URL) -> CodexLoginNeed {
        let file = home.appendingPathComponent("config.toml")
        guard !FileOps.isSymlink(file),
              let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              ((attrs[.size] as? NSNumber)?.intValue ?? 0) <= CodexBackend.maxBytes,
              let data = try? Data(contentsOf: file),
              let doc = try? TOMLDocument(data: data)
        else { return .needed }
        return read(root: doc.root)
    }

    static func read(root: [String: TOMLValue]) -> CodexLoginNeed {
        if root["profile"] != nil { return .unknown }
        let id = root["model_provider"]?.stringValue ?? "openai"
        if id == "openai" { return .needed }
        if builtInOthers.contains(id) { return .notNeeded }
        let provider = root["model_providers"]?.tableValue?[id]?.tableValue
        guard let provider else { return .needed }  // Codex refuses an unknown provider; don't claim "Not needed".
        return provider["requires_openai_auth"] == .bool(true) ? .needed : .notNeeded
    }
}

/// Whether Grok Build would ask this home for a saved login file.
public enum GrokLoginNeed {
    /// Reads only `[auth]` and `[grok_com_config]` from `$GROK_HOME/config.toml` (regular file only).
    /// A missing or unreadable file reads as `.needed`.
    public static func read(home: URL) -> CodexLoginNeed {
        let file = home.appendingPathComponent("config.toml")
        guard !FileOps.isSymlink(file),
              let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              ((attrs[.size] as? NSNumber)?.intValue ?? 0) <= CodexBackend.maxBytes,
              let data = try? Data(contentsOf: file),
              let doc = try? TOMLDocument(data: data)
        else { return .needed }
        return read(root: doc.root)
    }

    static func read(root: [String: TOMLValue]) -> CodexLoginNeed {
        if let auth = root["auth"]?.tableValue {
            if let mode = auth["mode"]?.stringValue?.lowercased(), ["api_key", "env", "external", "none"].contains(mode) {
                return .notNeeded
            }
            if auth["api_key"] != nil || auth["env_key"] != nil { return .notNeeded }
        }
        if let cfg = root["grok_com_config"]?.tableValue {
            if cfg["api_key"] != nil || cfg["env_key"] != nil { return .notNeeded }
        }
        return .needed
    }
}
