import Foundation

/// Which servers in an identity the app wrote (or adopted), and what they looked like right after.
public struct ManagedState: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var catalogId: String
        /// sha256 of the normalized definition read back after the write.
        public var writtenHash: String
        public var journalId: String?
        public init(catalogId: String, writtenHash: String, journalId: String?) {
            self.catalogId = catalogId; self.writtenHash = writtenHash; self.journalId = journalId
        }
    }

    public var version: Int = 1
    public var entries: [String: Entry] = [:]

    public init() {}

    public static func file(_ env: PDEnvironment, slug: String) -> URL {
        env.stateDir.appendingPathComponent("\(slug).json")
    }

    public static func load(_ env: PDEnvironment, slug: String) -> ManagedState {
        (try? FileOps.readJSON(ManagedState.self, from: file(env, slug: slug))) ?? ManagedState()
    }

    public func save(_ env: PDEnvironment, slug: String) throws {
        try FileOps.writeJSON(self, to: Self.file(env, slug: slug))
    }
}

public enum DriftState: String, Codable, Sendable, CaseIterable {
    case inSync, outdated, removedOutside, editedOutside, missing, matchesUnmanaged, unmanaged, toRemove

    public var label: String {
        switch self {
        case .inSync: return "Same"
        case .outdated: return "Needs update"
        case .removedOutside: return "Removed outside the app"
        case .editedOutside: return "Edited outside the app"
        case .missing: return "Needs adding"
        case .matchesUnmanaged: return "Same (not tracked)"
        case .unmanaged: return "Not tracked"
        case .toRemove: return "Will be removed"
        }
    }

    /// Whether this needs attention in the drift grid.
    public var isDrift: Bool {
        switch self {
        case .inSync, .matchesUnmanaged, .unmanaged: return false
        default: return true
        }
    }
}

public enum DriftBadge: Hashable, Sendable, Codable {
    case pluginProvided(String)
    case duplicatesPlugin(String)
    case needsAuth
    case unresolvedSecret([String])
    case invalid(String)
    case differsFromCatalog([String])

    public var label: String {
        switch self {
        case .pluginProvided(let p): return "From plugin \(p)"
        case .duplicatesPlugin(let p): return "Same as plugin \(p)'s server"
        case .needsAuth: return "Needs /mcp auth"
        case .unresolvedSecret(let v): return "Missing variable \(v.joined(separator: ", "))"
        case .invalid(let why): return "Invalid: \(why)"
        case .differsFromCatalog(let d): return "Differs from catalog (\(d.prefix(2).joined(separator: "; ")))"
        }
    }
}

public struct DriftRow: Sendable, Equatable, Identifiable {
    public var name: String
    public var catalogId: String?
    public var state: DriftState
    public var badges: [DriftBadge]
    public var actual: JSONValue?
    public var desired: JSONValue?
    public var id: String { name }
    public init(name: String, catalogId: String?, state: DriftState, badges: [DriftBadge], actual: JSONValue?, desired: JSONValue?) {
        self.name = name; self.catalogId = catalogId; self.state = state; self.badges = badges; self.actual = actual; self.desired = desired
    }
}

/// The desired value for a name after resolution and canonicalization.
public struct DesiredServer: Sendable, Equatable {
    public var catalogId: String
    /// nil if invalid or unsupported.
    public var canonical: JSONValue?
    public var problem: String?
    /// Why this account's app can't have the shared version (a Codex account and an untranslatable server, a
    /// ChatGPT-app server, or a form Ornetic can't change). Never counted as different, written or offered.
    public var unsupported: String?
    public init(catalogId: String, canonical: JSONValue?, problem: String? = nil, unsupported: String? = nil) {
        self.catalogId = catalogId; self.canonical = canonical; self.problem = problem; self.unsupported = unsupported
    }

    public static func unsupported(_ catalogId: String, _ reason: String) -> DesiredServer {
        DesiredServer(catalogId: catalogId, canonical: nil, unsupported: reason)
    }
}

/// Compares an identity's actual servers with what the catalog wants (§6.3).
public enum DriftEngine {
    public static func compute(
        actual: [String: JSONValue],
        desired: [String: DesiredServer],
        managed: ManagedState,
        pluginServers: [PluginServer] = [],
        needsAuth: Set<String> = [],
        unresolved: (String, JSONValue) -> [String] = { _, _ in [] },
        equal: (JSONValue, JSONValue) -> Bool = Normalizer.equal
    ) -> [DriftRow] {
        var rows: [DriftRow] = []
        let names = Set(actual.keys).union(desired.keys).union(managed.entries.keys)
        for name in names {
            let a = actual[name]
            let d = desired[name]
            let m = managed.entries[name]
            if let d, d.unsupported != nil {
                // The app can't have the shared version: shown from the scan, never different.
                rows.append(DriftRow(name: name, catalogId: d.catalogId, state: .inSync, badges: [], actual: a, desired: nil))
                continue
            }
            var badges: [DriftBadge] = []
            if let p = d?.problem { badges.append(.invalid(p)) }
            let state: DriftState?
            switch (a, m) {
            case (let a?, let m?):
                let aHash = Normalizer.hash(a)
                if aHash != m.writtenHash {
                    state = .editedOutside
                } else if let d {
                    if let c = d.canonical { state = equal(a, c) ? .inSync : .outdated } else { state = .inSync }
                } else {
                    state = .toRemove
                }
            case (nil, _?):
                state = d != nil ? .removedOutside : nil // managed + not desired + gone: nothing to show
            case (let a?, nil):
                if let d, let c = d.canonical, equal(a, c) {
                    state = .matchesUnmanaged
                } else {
                    state = .unmanaged
                    if let d, let c = d.canonical { badges.append(.differsFromCatalog(Normalizer.differences(a, c))) }
                }
            case (nil, nil):
                state = d != nil ? .missing : nil
            }
            guard let state else { continue }
            if needsAuth.contains(name) { badges.append(.needsAuth) }
            if let def = d?.canonical ?? a {
                for p in pluginServers where sameEndpoint(def, p.definition) { badges.append(.duplicatesPlugin(p.plugin)) }
                let missing = unresolved(name, def)
                if !missing.isEmpty { badges.append(.unresolvedSecret(missing)) }
            }
            rows.append(DriftRow(name: name, catalogId: d?.catalogId ?? m?.catalogId, state: state, badges: badges, actual: a, desired: d?.canonical))
        }
        for p in pluginServers {
            rows.append(DriftRow(name: p.namespacedName, catalogId: nil, state: .unmanaged,
                                 badges: [.pluginProvided(p.plugin)] + (needsAuth.contains(p.namespacedName) ? [.needsAuth] : []),
                                 actual: p.definition, desired: nil))
        }
        return rows.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Same command+args, or same URL: the two would connect to the same thing.
    public static func sameEndpoint(_ a: JSONValue, _ b: JSONValue) -> Bool {
        let na = Normalizer.normalize(a), nb = Normalizer.normalize(b)
        if let ua = na["url"]?.stringValue, let ub = nb["url"]?.stringValue {
            return ua.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == ub.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        if let ca = na["command"], let cb = nb["command"] {
            return ca == cb && (na["args"] ?? .array([])) == (nb["args"] ?? .array([]))
        }
        return false
    }
}
