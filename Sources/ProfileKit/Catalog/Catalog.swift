import Foundation

/// The app's source of truth for MCP servers. See docs/schema.md.
public struct Catalog: Codable, Sendable, Equatable {
    public struct Server: Codable, Sendable, Equatable {
        public var name: String
        /// Raw definition as the user wrote it (unknown fields kept here even if the CLI drops them).
        public var def: JSONValue
        public var notes: String?
        public init(name: String, def: JSONValue, notes: String? = nil) { self.name = name; self.def = def; self.notes = notes }
    }

    public struct ServerSet: Codable, Sendable, Equatable {
        public var name: String
        public var serverIds: [String]
        public init(name: String, serverIds: [String]) { self.name = name; self.serverIds = serverIds }
    }

    public struct Override: Codable, Sendable, Equatable, Identifiable {
        public enum Op: String, Codable, Sendable { case set, unset }
        public var id: String
        public var serverId: String
        /// RFC 6901 pointer into the definition, e.g. /env/API_KEY.
        public var pointer: String
        public var op: Op
        public var value: JSONValue?
        public init(id: String = Catalog.newID(), serverId: String, pointer: String, op: Op, value: JSONValue?) {
            self.id = id; self.serverId = serverId; self.pointer = pointer; self.op = op; self.value = value
        }
    }

    public struct ProfileSpec: Codable, Sendable, Equatable {
        public var setIds: [String]
        public var add: [String]
        public var remove: [String]
        public var overrides: [Override]
        public init(setIds: [String] = [], add: [String] = [], remove: [String] = [], overrides: [Override] = []) {
            self.setIds = setIds; self.add = add; self.remove = remove; self.overrides = overrides
        }
    }

    public var version: Int = 1
    public var servers: [String: Server] = [:]
    public var sets: [String: ServerSet] = [:]
    /// Keyed by identity slug. An identity without an entry isn't managed by the catalog.
    public var profiles: [String: ProfileSpec] = [:]
    public var newProfileDefaults: ProfileSpec = ProfileSpec()

    public init() {}

    public static func newID() -> String { String(UUID().uuidString.lowercased().prefix(8)) }

    public static func load(_ env: PDEnvironment) -> Catalog? {
        try? FileOps.readJSON(Catalog.self, from: env.catalogFile)
    }

    public func save(_ env: PDEnvironment) throws { try FileOps.writeJSON(self, to: env.catalogFile) }

    // MARK: Lookups

    public func serverID(named name: String) -> String? {
        servers.first { $0.value.name == name }?.key
    }

    public var sortedServerIDs: [String] {
        servers.keys.sorted { servers[$0]!.name.localizedStandardCompare(servers[$1]!.name) == .orderedAscending }
    }

    public var sortedSetIDs: [String] {
        sets.keys.sorted { sets[$0]!.name.localizedStandardCompare(sets[$1]!.name) == .orderedAscending }
    }

    // MARK: Editing helpers

    @discardableResult
    public mutating func addServer(name: String, def: JSONValue) -> String {
        let id = Self.newID()
        servers[id] = Server(name: name, def: def)
        return id
    }

    @discardableResult
    public mutating func addSet(name: String, serverIds: [String]) -> String {
        let id = Self.newID()
        sets[id] = ServerSet(name: name, serverIds: serverIds)
        return id
    }

    /// Deleting a server removes it from sets, adds/removes and overrides.
    public mutating func deleteServer(_ id: String) {
        servers[id] = nil
        for k in sets.keys { sets[k]!.serverIds.removeAll { $0 == id } }
        for k in profiles.keys {
            profiles[k]!.add.removeAll { $0 == id }
            profiles[k]!.remove.removeAll { $0 == id }
            profiles[k]!.overrides.removeAll { $0.serverId == id }
        }
    }

    public mutating func deleteSet(_ id: String) {
        sets[id] = nil
        for k in profiles.keys { profiles[k]!.setIds.removeAll { $0 == id } }
        newProfileDefaults.setIds.removeAll { $0 == id }
    }

    /// Variables (`${NAME}` / `${NAME:-default}`) referenced anywhere in a definition.
    public static func referencedVariables(in def: JSONValue) -> Set<String> {
        var out = Set<String>()
        func walk(_ v: JSONValue) {
            switch v {
            case .string(let s): out.formUnion(variables(in: s))
            case .array(let a): a.forEach(walk)
            case .object(let o): o.values.forEach(walk)
            default: break
            }
        }
        walk(def)
        return out
    }

    public static func variables(in s: String) -> Set<String> {
        var out = Set<String>()
        var rest = Substring(s)
        while let r = rest.range(of: "${") {
            let after = rest[r.upperBound...]
            guard let close = after.firstIndex(of: "}") else { break }
            let inner = after[..<close]
            let name = inner.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
            if !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) { out.insert(name) }
            rest = after[after.index(after: close)...]
        }
        return out
    }

    /// True if every use of a variable has a `:-default`.
    public static func hasDefault(_ name: String, in def: JSONValue) -> Bool {
        def.canonicalString.contains("${\(name):-")
    }
}
