import Foundation
import Security

/// Notices when a saved variable's value changes, so sessions started before the change can be
/// flagged "restart to pick up the new value" (§6.6).
///
/// Each value is fingerprinted with HMAC-SHA256 under a random key kept in the app's own Keychain
/// item, so the fingerprint file on disk can't be used to guess a value. Values themselves are
/// never written anywhere.
public struct SecretFingerprints: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var hmac: String
        /// When the value last changed. `.distantPast` = unknown (first seen by a scan).
        public var changedAt: Date
        public init(hmac: String, changedAt: Date) { self.hmac = hmac; self.changedAt = changedAt }
    }

    public var version: Int = 1
    /// Keyed by Keychain account: `NAME` (all profiles) or `slug/NAME`.
    public var entries: [String: Entry] = [:]

    public init() {}

    public static func load(_ env: PDEnvironment) -> SecretFingerprints {
        (try? FileOps.readJSON(SecretFingerprints.self, from: env.secretFingerprintsFile)) ?? SecretFingerprints()
    }

    public func save(_ env: PDEnvironment) throws { try FileOps.writeJSON(self, to: env.secretFingerprintsFile) }

    /// The entry a launch of `slug` would use for `name`: its own value first, then the shared one.
    public func entry(_ name: String, slug: String) -> Entry? {
        entries[AppKeychain.account(name, slug)] ?? entries[name]
    }
}

public enum SecretChanges {
    /// Keychain account holding the HMAC key. Hidden from `SecretStore.list()`.
    static let keyAccount = "_profiledeck_hmac_key"

    public static func isInternal(_ account: String) -> Bool { account.hasPrefix("_profiledeck_") }

    static func key(_ store: SecretStore) throws -> Data {
        if let k = store.get(keyAccount, identitySlug: nil), let d = Data(base64Encoded: k), d.count == 32 { return d }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw PDError.keychain("Couldn't generate a random key")
        }
        let d = Data(bytes)
        try store.set(keyAccount, value: d.base64EncodedString(), identitySlug: nil)
        return d
    }

    /// Call right after Ornetic (app or `pdctl`) saves a value.
    public static func recordSet(_ env: PDEnvironment, store: SecretStore, name: String, slug: String?, value: String, at now: Date = Date()) throws {
        var f = SecretFingerprints.load(env)
        let mac = Hashing.hmacHex(key: try key(store), value)
        let acct = AppKeychain.account(name, slug)
        if f.entries[acct]?.hmac == mac { return } // same value saved again: nothing changed
        f.entries[acct] = .init(hmac: mac, changedAt: now)
        try f.save(env)
    }

    /// Whether `value` is what every account already has saved under `name`, judged by fingerprint
    /// alone: the saved value is never read. False when there's no fingerprint to compare with.
    public static func matchesSaved(_ env: PDEnvironment, store: SecretStore, name: String, value: String) -> Bool {
        let f = SecretFingerprints.load(env)
        guard let saved = f.entries[name], !f.entries.keys.contains(where: { $0.hasSuffix("/" + name) }),
              let k = try? key(store) else { return false }
        return saved.hmac == Hashing.hmacHex(key: k, value)
    }

    public static func recordDelete(_ env: PDEnvironment, name: String, slug: String?) throws {
        var f = SecretFingerprints.load(env)
        guard f.entries.removeValue(forKey: AppKeychain.account(name, slug)) != nil else { return }
        try f.save(env)
    }

    /// Re-fingerprints every saved value. A value that differs from its fingerprint was changed
    /// outside Ornetic (e.g. with `security`), so it's stamped `now`. A value seen for the
    /// first time gets an unknown change time. Writes the file only when something changed.
    @discardableResult
    public static func refresh(_ env: PDEnvironment, store: SecretStore, now: Date = Date()) -> SecretFingerprints {
        var f = SecretFingerprints.load(env)
        let saved = store.list()
        guard !saved.isEmpty || !f.entries.isEmpty, let k = try? key(store) else { return f }
        var next: [String: SecretFingerprints.Entry] = [:]
        for item in saved {
            let acct = AppKeychain.account(item.name, item.identitySlug)
            guard let v = store.get(item.name, identitySlug: item.identitySlug) else { continue }
            let mac = Hashing.hmacHex(key: k, v)
            if let old = f.entries[acct] {
                next[acct] = old.hmac == mac ? old : .init(hmac: mac, changedAt: now)
            } else {
                next[acct] = .init(hmac: mac, changedAt: .distantPast)
            }
        }
        if next != f.entries {
            f.entries = next
            try? f.save(env)
        }
        return f
    }

    /// A running session that started before a variable its profile uses changed.
    public struct StaleSession: Sendable, Equatable, Identifiable {
        public var session: ClaudeSession
        public var identitySlug: String
        public var variables: [String]
        public var id: Int32 { session.pid }
    }

    public static func staleSessions(identities: [(identity: Identity, sessions: [ClaudeSession])], catalog: Catalog,
                                     fingerprints: SecretFingerprints) -> [StaleSession] {
        var out: [StaleSession] = []
        for (identity, sessions) in identities {
            let needed = EnvHelper.neededVariables(catalog: catalog, identitySlug: identity.slug, tool: identity.tool)
            guard !needed.isEmpty else { continue }
            for s in sessions {
                guard let started = s.startedAt else { continue }
                let changed = needed.filter { (fingerprints.entry($0, slug: identity.slug)?.changedAt ?? .distantPast) > started }
                if !changed.isEmpty { out.append(StaleSession(session: s, identitySlug: identity.slug, variables: changed)) }
            }
        }
        return out.sorted { $0.session.pid < $1.session.pid }
    }
}
