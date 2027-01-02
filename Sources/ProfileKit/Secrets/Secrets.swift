import Foundation
import Security

/// Where variable values for `${NAME}` placeholders live. Values never go in the catalog,
/// plans, journal or backups the app writes.
public protocol SecretStore: Sendable {
    func get(_ name: String, identitySlug: String?) -> String?
    func set(_ name: String, value: String, identitySlug: String?) throws
    func delete(_ name: String, identitySlug: String?) throws
    /// Stored (name, identitySlug) pairs; values are not read.
    func list() -> [(name: String, identitySlug: String?)]
}

extension SecretStore {
    /// Profile-specific value first, then the shared one.
    public func resolve(_ name: String, identitySlug: String) -> String? {
        get(name, identitySlug: identitySlug) ?? get(name, identitySlug: nil)
    }
}

/// Ornetic's own Keychain items (service `dev.local.profiledeck.secret`).
/// It never touches Claude Code's credential items.
public struct AppKeychain: SecretStore {
    public static let service = "dev.local.profiledeck.secret"
    public init() {}

    static func account(_ name: String, _ slug: String?) -> String { slug.map { "\($0)/\(name)" } ?? name }

    func base(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: account]
    }

    public func get(_ name: String, identitySlug: String?) -> String? {
        var q = base(Self.account(name, identitySlug))
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    public func set(_ name: String, value: String, identitySlug: String?) throws {
        let acct = Self.account(name, identitySlug)
        let data = Data(value.utf8)
        let status = SecItemUpdate(base(acct) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = base(acct)
            q[kSecValueData as String] = data
            q[kSecAttrLabel as String] = "Ornetic: \(name)"
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let s = SecItemAdd(q as CFDictionary, nil)
            guard s == errSecSuccess else { throw PDError.keychain(SecCopyErrorMessageString(s, nil) as String? ?? "error \(s)") }
        } else if status != errSecSuccess {
            throw PDError.keychain(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")
        }
    }

    public func delete(_ name: String, identitySlug: String?) throws {
        let s = SecItemDelete(base(Self.account(name, identitySlug)) as CFDictionary)
        guard s == errSecSuccess || s == errSecItemNotFound else { throw PDError.keychain(SecCopyErrorMessageString(s, nil) as String? ?? "error \(s)") }
    }

    public func list() -> [(name: String, identitySlug: String?)] {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: Self.service,
                                kSecReturnAttributes as String: true,
                                kSecMatchLimit as String: kSecMatchLimitAll]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.filter { !SecretChanges.isInternal($0) }.sorted().map { acct in
            if let slash = acct.firstIndex(of: "/") { return (String(acct[acct.index(after: slash)...]), String(acct[..<slash])) }
            return (acct, nil)
        }
    }
}

/// In-memory store for tests and previews.
public final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private var values: [String: String] = [:]
    private let lock = NSLock()
    public init(_ initial: [String: String] = [:]) { values = initial }
    public func get(_ name: String, identitySlug: String?) -> String? {
        lock.lock(); defer { lock.unlock() }; return values[AppKeychain.account(name, identitySlug)]
    }
    public func set(_ name: String, value: String, identitySlug: String?) throws {
        lock.lock(); defer { lock.unlock() }; values[AppKeychain.account(name, identitySlug)] = value
    }
    public func delete(_ name: String, identitySlug: String?) throws {
        lock.lock(); defer { lock.unlock() }; values[AppKeychain.account(name, identitySlug)] = nil
    }
    public func list() -> [(name: String, identitySlug: String?)] {
        lock.lock(); defer { lock.unlock() }
        return values.keys.filter { !SecretChanges.isInternal($0) }.sorted().map { k in
            if let s = k.firstIndex(of: "/") { return (String(k[k.index(after: s)...]), String(k[..<s])) }
            return (k, nil)
        }
    }
}

/// Environment for launching an account: CLAUDE_CONFIG_DIR or CODEX_HOME, plus the variables its servers use (§6.6).
public enum EnvHelper {
    public struct Result: Sendable {
        public var exports: [(String, String)]
        public var missing: [String]
    }

    /// The variables a server needs from the environment, as the account's app reads them. Claude fills in every
    /// `${NAME}` without a `:-default`; Codex reads only `env_vars`, `bearer_token_env_var` and `env_http_headers`
    /// (anything else it sends as written). A server Codex can't have needs nothing there.
    public static func neededKeys(_ def: JSONValue, tool: Identity.Tool) -> [String] {
        switch tool {
        case .claude, .antigravity:
            return Catalog.referencedVariables(in: def).filter { !Catalog.hasDefault($0, in: def) }.sorted()
        case .grok:
            guard case .success = GrokServer.fromClaude(name: "server", def) else { return [] }
            return Catalog.referencedVariables(in: def).filter { !Catalog.hasDefault($0, in: def) }.sorted()
        case .codex:
            guard case .success(let keys) = CodexServer.fromClaude(def) else { return [] }
            return CodexServer.neededKeys(Dictionary(keys, uniquingKeysWith: { a, _ in a }))
        }
    }

    /// Variables this identity's desired servers need, as its app reads them.
    public static func neededVariables(catalog: Catalog, identitySlug: String, tool: Identity.Tool = .claude) -> [String] {
        let r = Resolver.resolve(catalog: catalog, identitySlug: identitySlug)
        var names = Set<String>()
        for s in r.servers.values { names.formUnion(neededKeys(s.def, tool: tool)) }
        return names.sorted()
    }

    public static func environment(for identity: Identity, catalog: Catalog?, store: SecretStore) -> Result {
        var exports: [(String, String)] = []
        if let dir = identity.configDirEnv { exports.append(("CLAUDE_CONFIG_DIR", dir)) }
        if let home = identity.codexHomeEnv { exports.append(("CODEX_HOME", home)) }
        if let home = identity.grokHomeEnv { exports.append(("GROK_HOME", home)) }
        var missing: [String] = []
        if let catalog {
            for v in neededVariables(catalog: catalog, identitySlug: identity.slug, tool: identity.tool) {
                if let value = store.resolve(v, identitySlug: identity.slug) { exports.append((v, value)) } else { missing.append(v) }
            }
        }
        return Result(exports: exports, missing: missing)
    }

    /// zsh/bash text: `export K='v'` lines. A default account also unsets its app's folder variable.
    public static func shellText(_ r: Result, identity: Identity) -> String {
        var lines: [String] = []
        if identity.isDefault {
            switch identity.tool {
            case .claude: lines.append("unset CLAUDE_CONFIG_DIR")
            case .codex: lines.append("unset CODEX_HOME")
            case .grok: lines.append("unset GROK_HOME")
            case .antigravity: break
            }
        }
        for (k, v) in r.exports { lines.append("export \(k)=\(v.shellQuoted)") }
        // A variable already in the shell's environment (e.g. from ~/.zshrc) is fine; warn only when it's absent.
        for m in r.missing {
            lines.append("[ -n \"${\(m)+x}\" ] || echo \("Ornetic: \(m) has no value saved; servers using it may fail".shellQuoted) >&2")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Variables referenced by the identity's *actual* servers that the current process environment lacks.
    public static func unresolved(name: String, def: JSONValue, identitySlug: String, store: SecretStore, tool: Identity.Tool = .claude) -> [String] {
        neededKeys(def, tool: tool).filter { store.resolve($0, identitySlug: identitySlug) == nil }
    }
}
