import Foundation
@testable import ProfileKit

/// A `PluginFixture` in a throwaway home whose path is already resolved (no `/var` → `/private/var` link), removed on deinit.
final class PluginScene {
    let root: URL
    let fx: PluginFixture

    static let m = "m"
    static let mSource = PluginFixture.github("o/m")

    init() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pd-plug-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try FileOps.strictRealPath(tmp))
        fx = try PluginFixture(home: root)
    }

    deinit {
        // Tests that take permissions away put them back, but don't let a failed one leave files behind.
        if let e = FileManager.default.enumerator(atPath: root.path) {
            for case let rel as String in e { chmod(root.path + "/" + rel, 0o755) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    /// Accounts sharing the default's settings, each with its own plugins folder and clone of `m` (declared, GitHub `o/m`).
    /// `enabled` is written to the shared settings.
    @discardableResult
    func standard(names: [String?] = [nil], plugins: [PluginFixture.CatalogPlugin] = [.init("a")],
                  enabled: [String: JSONValue] = ["a@m": true], declare: Bool = true) throws -> PluginScene {
        for n in names { try fx.addAccount(n) }
        try fx.setSettings(enabled: enabled, declared: declare ? [Self.m: PluginFixture.declaration(Self.mSource)] : [:])
        try fx.addMarketplace(Self.m, source: Self.mSource, plugins: plugins, to: names)
        return self
    }

    var world: PluginWorld { fx.world() }
    var group: PluginGroup { world.groups[0] }

    /// The member holding the account `name`.
    func member(_ name: String?, in g: PluginGroup? = nil) -> PluginMember {
        let g = g ?? group
        let dir = fx.folder(name).standardizedFileURL.path
        return g.members.first { $0.accounts.contains { $0.dir.path == dir } }!
    }

    func resolve(_ id: String, in name: String? = nil, cache: FileDigestCache = FileDigestCache()) -> ProofResult {
        let g = group
        return PluginProof.resolve(PluginID(id)!, member: member(name, in: g), group: g, cache: cache)
    }

    func drift(_ context: DriftContext = DriftContext()) -> PluginDriftReport {
        PluginDrift.compute(world, context: context, cache: FileDigestCache())
    }

    func pair(_ id: String, in name: String? = nil, _ context: DriftContext = DriftContext()) -> PairState {
        let report = drift(context)
        let key = member(name).key
        return report.groups[0].members.first { $0.member.key == key }!.pair(PluginID(id)!)!
    }

    func real(_ url: URL) -> String { (try? FileOps.strictRealPath(url)) ?? url.path }

    func pluginDir(_ plugin: String, in name: String? = nil, marketplace: String = PluginScene.m) -> URL {
        fx.clonePath(marketplace, in: name).appendingPathComponent("plugins/\(plugin)")
    }
}

extension PluginID {
    static func of(_ s: String) -> PluginID { PluginID(s)! }
}
