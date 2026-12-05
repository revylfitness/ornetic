import Foundation

/// The desired value for one server name in one identity, before canonicalization.
public struct ResolvedServer: Sendable, Equatable {
    public enum Problem: Sendable, Equatable {
        case duplicateName([String])
        case badOverride(String)
        case invalid(String)
    }
    public var name: String
    public var catalogId: String
    public var def: JSONValue
    public var problem: Problem?
}

public struct Resolution: Sendable, Equatable {
    /// Desired servers keyed by written name.
    public var servers: [String: ResolvedServer]
    /// Overrides that point at servers not in this identity's set.
    public var orphanOverrides: [Catalog.Override]
    /// True if the catalog has an entry for this identity (otherwise nothing is managed).
    public var managed: Bool
}

/// Turns sets + per-profile adds/removes + overrides into desired definitions (§6.2).
public enum Resolver {
    static let protectedPointers: Set<String> = ["/type", "/command", "/url"]

    public static func memberIDs(_ spec: Catalog.ProfileSpec, catalog: Catalog) -> [String] {
        var ids: [String] = []
        var seen = Set<String>()
        func push(_ id: String) { if catalog.servers[id] != nil, seen.insert(id).inserted { ids.append(id) } }
        for sid in spec.setIds { for id in catalog.sets[sid]?.serverIds ?? [] { push(id) } }
        for id in spec.add { push(id) }
        let removed = Set(spec.remove)
        return ids.filter { !removed.contains($0) }
    }

    public static func resolve(catalog: Catalog, identitySlug: String) -> Resolution {
        guard let spec = catalog.profiles[identitySlug] else {
            return Resolution(servers: [:], orphanOverrides: [], managed: false)
        }
        let ids = memberIDs(spec, catalog: catalog)
        let idSet = Set(ids)

        // Group by written name to detect clashes.
        var byName: [String: [String]] = [:]
        for id in ids { byName[catalog.servers[id]!.name, default: []].append(id) }

        var out: [String: ResolvedServer] = [:]
        for (name, group) in byName {
            if group.count > 1 {
                out[name] = ResolvedServer(name: name, catalogId: group[0], def: catalog.servers[group[0]]!.def, problem: .duplicateName(group))
                continue
            }
            let id = group[0]
            var def = catalog.servers[id]!.def
            var problem: ResolvedServer.Problem?
            for ov in spec.overrides where ov.serverId == id {
                if protectedPointers.contains(ov.pointer) || ov.pointer.isEmpty {
                    problem = .badOverride("\(ov.pointer) can't be overridden")
                    continue
                }
                do {
                    switch ov.op {
                    case .set: def = try JSONPointer.set(def, ov.pointer, to: ov.value ?? .null)
                    case .unset: def = try JSONPointer.set(def, ov.pointer, to: nil)
                    }
                } catch {
                    problem = .badOverride("\(ov.pointer): \(error.localizedDescription)")
                }
            }
            if problem == nil, let why = basicValidation(def) { problem = .invalid(why) }
            out[name] = ResolvedServer(name: name, catalogId: id, def: def, problem: problem)
        }
        let orphans = spec.overrides.filter { !idSet.contains($0.serverId) }
        return Resolution(servers: out, orphanOverrides: orphans, managed: true)
    }

    /// Cheap checks before asking the CLI (which is the real validator).
    public static func basicValidation(_ def: JSONValue) -> String? {
        guard let o = def.objectValue else { return "definition must be a JSON object" }
        let type = o["type"]?.stringValue
        switch type {
        case nil, "stdio":
            guard let c = o["command"]?.stringValue, !c.isEmpty else { return "stdio servers need a command" }
            if o["url"] != nil && type == "stdio" { return nil } // CLI drops it; preview warns
        case "http", "sse", "streamable-http", "ws":
            guard let u = o["url"]?.stringValue, !u.isEmpty else { return "\(type!) servers need a url" }
            if o["command"] != nil { return "\(type!) servers can't have a command" }
        default:
            return "unknown type \"\(type!)\""
        }
        if let a = o["args"], a.arrayValue == nil { return "args must be a list" }
        if let e = o["env"], e.objectValue == nil { return "env must be an object" }
        if let h = o["headers"], h.objectValue == nil { return "headers must be an object" }
        if let h = o["headers"]?.objectValue {
            let lowered = h.keys.map { $0.lowercased() }
            if Set(lowered).count != lowered.count { return "two headers differ only in letter case" }
        }
        return nil
    }

    /// Server names valid for `claude mcp add-json`.
    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && !name.hasPrefix("plugin:") &&
            name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == "." }
    }
}
