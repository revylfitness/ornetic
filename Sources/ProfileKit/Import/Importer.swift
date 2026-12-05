import Foundation

/// Builds a first catalog from what's already on the machine (§6.1).
public struct ImportProposal: Sendable {
    public var catalog: Catalog
    public var included: [String]
    public var excluded: [String: String]
    /// Human-readable notes: overrides, variants, servers going into Core though some profiles lack them.
    public var notes: [String]
    public var coreSetId: String
}

public enum Importer {
    /// - Parameters:
    ///   - exclude: identities to leave unmanaged (default: `scan.importExclusions()`).
    ///   - coreThreshold: a server goes into the Core set if more than this fraction of included profiles have it.
    public static func propose(scan: MachineScan, exclude: [String: String]? = nil, coreThreshold: Double = 0.5) -> ImportProposal {
        let excluded = exclude ?? scan.importExclusions()
        let included = scan.identities.map(\.slug).filter { excluded[$0] == nil }
        var catalog = Catalog()
        var notes: [String] = []

        // name -> slug -> def
        var byName: [String: [String: JSONValue]] = [:]
        for slug in included {
            for (name, def) in scan.status(slug)?.config.mcpServers ?? [:] { byName[name, default: [:]][slug] = def }
        }

        var coreIds: [String] = []
        var adds: [String: [String]] = [:]
        var removes: [String: [String]] = [:]
        var overrides: [String: [Catalog.Override]] = [:]

        for name in byName.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            let defs = byName[name]!
            // Most common normalized definition wins; ties go to the first profile in scan order.
            var counts: [String: (count: Int, def: JSONValue, first: Int)] = [:]
            for (idx, slug) in included.enumerated() {
                guard let d = defs[slug] else { continue }
                let h = Normalizer.hash(d)
                if let c = counts[h] { counts[h] = (c.count + 1, c.def, c.first) } else { counts[h] = (1, d, idx) }
            }
            let winner = counts.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.first < $1.first }[0]
            let mainId = catalog.addServer(name: name, def: winner.def)
            let inCore = Double(defs.count) / Double(max(included.count, 1)) > coreThreshold
            if inCore {
                coreIds.append(mainId)
                let lacking = included.filter { defs[$0] == nil }
                if !lacking.isEmpty { notes.append("\(name) is in most profiles, so it goes in Core; it will be added to \(lacking.joined(separator: ", ")).") }
            }
            var variants: [String: String] = [:] // hash -> variant id
            for slug in included {
                guard let d = defs[slug] else { continue }
                if !inCore { adds[slug, default: []].append(mainId) }
                guard !Normalizer.equal(d, winner.def) else { continue }
                if let ovs = overridesFor(base: winner.def, target: d, serverId: mainId) {
                    overrides[slug, default: []] += ovs
                    notes.append("\(name) in \(slug) differs; kept as \(ovs.count) override\(ovs.count == 1 ? "" : "s").")
                } else {
                    let h = Normalizer.hash(d)
                    let vid = variants[h] ?? { let v = catalog.addServer(name: name, def: d); catalog.servers[v]?.notes = "Variant imported from \(slug)"; return v }()
                    variants[h] = vid
                    if inCore { removes[slug, default: []].append(mainId) } else { adds[slug]?.removeAll { $0 == mainId } }
                    adds[slug, default: []].append(vid)
                    notes.append("\(name) in \(slug) points somewhere else; kept as a separate catalog entry.")
                }
            }
        }

        let coreId = catalog.addSet(name: "Core", serverIds: coreIds)
        for slug in included {
            catalog.profiles[slug] = Catalog.ProfileSpec(setIds: [coreId], add: adds[slug] ?? [], remove: removes[slug] ?? [], overrides: overrides[slug] ?? [])
        }
        catalog.newProfileDefaults = Catalog.ProfileSpec(setIds: [coreId])
        return ImportProposal(catalog: catalog, included: included, excluded: excluded, notes: notes, coreSetId: coreId)
    }

    /// Express `target` as overrides on `base`, or nil if type/command/url differ (can't be overridden).
    static func overridesFor(base: JSONValue, target: JSONValue, serverId: String) -> [Catalog.Override]? {
        let b = Normalizer.normalize(base).objectValue ?? [:]
        let t = Normalizer.normalize(target).objectValue ?? [:]
        for k in ["type", "command", "url"] where b[k] != t[k] { return nil }
        var out: [Catalog.Override] = []
        for key in Set(b.keys).union(t.keys).sorted() where b[key] != t[key] {
            let bv = b[key], tv = t[key]
            if (key == "env" || key == "headers"), let bo = bv?.objectValue ?? (bv == nil ? [:] : nil),
               let to = tv?.objectValue ?? (tv == nil ? [:] : nil) {
                if bv == nil {
                    out.append(.init(serverId: serverId, pointer: "/\(key)", op: .set, value: tv)); continue
                }
                if tv == nil {
                    out.append(.init(serverId: serverId, pointer: "/\(key)", op: .unset, value: nil)); continue
                }
                for sub in Set(bo.keys).union(to.keys).sorted() where bo[sub] != to[sub] {
                    let p = "/\(key)/\(JSONPointer.escape(sub))"
                    if let v = to[sub] { out.append(.init(serverId: serverId, pointer: p, op: .set, value: v)) }
                    else { out.append(.init(serverId: serverId, pointer: p, op: .unset, value: nil)) }
                }
            } else if let tv {
                out.append(.init(serverId: serverId, pointer: "/\(JSONPointer.escape(key))", op: .set, value: tv))
            } else {
                out.append(.init(serverId: serverId, pointer: "/\(JSONPointer.escape(key))", op: .unset, value: nil))
            }
        }
        return out
    }
}
