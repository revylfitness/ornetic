import Foundation

/// A reviewed list of plugin installs and updates (plan §2.7.1). Written once to `plugin-plans/<id>.json` and never
/// changed: its status always comes from the plugin journal. Old builds never read these files.
public struct PluginPlan: Codable, Sendable, Hashable {
    public enum Origin: String, Codable, Sendable, Hashable { case manual, auto }
    public enum Kind: String, Codable, Sendable, Hashable { case install, update }

    public struct Step: Codable, Sendable, Hashable {
        public var stepId: String
        public var kind: Kind
        public var memberKey: String
        public var folderReal: String
        public var folderID: DirIdentity
        public var pluginsID: DirIdentity?
        public var plugin: PluginID
        /// The reviewed proof (§2.3).
        public var proof: Proof
        /// The settings view at review time (§2.8).
        public var settingsView: SettingsView
        /// `enabledPlugins` entries the review allowed to go from absent to `true`. Always empty for automatic steps.
        public var allowedDelta: [PluginID]
        /// Reader names shown with the consent text, when `allowedDelta` isn't empty.
        public var consentReaders: [String]

        public init(stepId: String, kind: Kind, memberKey: String, folderReal: String, folderID: DirIdentity, pluginsID: DirIdentity?,
                    plugin: PluginID, proof: Proof, settingsView: SettingsView, allowedDelta: [PluginID], consentReaders: [String]) {
            self.stepId = stepId; self.kind = kind; self.memberKey = memberKey; self.folderReal = folderReal; self.folderID = folderID
            self.pluginsID = pluginsID; self.plugin = plugin; self.proof = proof; self.settingsView = settingsView
            self.allowedDelta = allowedDelta; self.consentReaders = consentReaders
        }
    }

    public var v: Int
    public var id: String
    public var createdAt: Date
    public var origin: Origin
    public var groupId: String
    public var settingsPath: String
    public var steps: [Step]

    public init(id: String = PluginPlan.newID(), createdAt: Date, origin: Origin, groupId: String, settingsPath: String, steps: [Step]) {
        v = 1; self.id = id; self.createdAt = createdAt; self.origin = origin; self.groupId = groupId
        self.settingsPath = settingsPath; self.steps = steps
    }

    /// Manual plans expire 24 h after they're made.
    public static let ttl: TimeInterval = 24 * 3600
    public static let idPrefix = "pp-"

    public static func newID() -> String { idPrefix + UUID().uuidString.lowercased() }

    /// A plugin plan ID: `pp-` and then only lowercase letters, digits and dashes. Generic plan IDs never match.
    public static func isID(_ s: String) -> Bool {
        s.hasPrefix(idPrefix) && s.count <= 64 && s.count > idPrefix.count
            && s.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    public func isExpired(now: Date) -> Bool { origin == .manual && now.timeIntervalSince(createdAt) >= Self.ttl }

    public func step(_ id: String) -> Step? { steps.first { $0.stepId == id } }

    // MARK: Storage

    public static func file(_ env: PDEnvironment, _ id: String) -> URL { env.pluginPlansDir.appendingPathComponent(id + ".json") }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    /// Writes the plan once. A plan file that already exists is never replaced.
    public func save(_ env: PDEnvironment) throws {
        guard Self.isID(id) else { throw PDError.invalidDefinition(id) }
        try FileOps.ensureDirectory(env.pluginPlansDir, mode: 0o700)
        let data = try Self.encoder.encode(self)
        guard try FileOps.writeOnce(data, to: Self.file(env, id)) else { throw PDError.io("Plugin plan \(id) already exists") }
    }

    public static func load(_ env: PDEnvironment, _ id: String) throws -> PluginPlan {
        guard isID(id) else { throw PDError.invalidDefinition(id) }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let plan = try dec.decode(PluginPlan.self, from: Data(contentsOf: file(env, id)))
        guard plan.v == 1, plan.id == id else { throw PDError.invalidJSON("Unsupported plugin plan \(id)") }
        return plan
    }

    /// Every readable plugin plan, oldest first.
    public static func all(_ env: PDEnvironment) -> [PluginPlan] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: env.pluginPlansDir.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }
            .compactMap { try? load(env, String($0.dropLast(5))) }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }
}

/// Builds plan steps from what Ornetic can prove right now.
public enum PluginStepBuilder {
    /// One step for `plugin` on `member`. Manual steps may turn on absent dependencies (named in the consent text);
    /// automatic ones may not change the list at all.
    public static func step(_ stepId: String, kind: PluginPlan.Kind, plugin: PluginID, member: PluginMember, group: PluginGroup,
                            key: Data, origin: PluginPlan.Origin, cache: FileDigestCache = .shared) -> Result<PluginPlan.Step, BlockReason> {
        guard !member.hiddenOnly else { return .failure(.hiddenOnly) }
        guard member.isSetUp else { return .failure(.folderNotSetUp) }
        guard member.store.registry.isKnown else { return .failure(.registryUnreadable) }
        let proof: Proof
        switch PluginProof.resolve(plugin, member: member, group: group, cache: cache) {
        case .proven(let p): proof = p
        case .unproven(let r, _): return .failure(r)
        }
        guard let view = try? SettingsView.read(group.settingsPath, key: key) else { return .failure(.settingsUnreadable) }
        let delta = origin == .manual ? proof.absent : []
        return .success(PluginPlan.Step(
            stepId: stepId, kind: kind, memberKey: member.key, folderReal: member.folderReal, folderID: member.folderID,
            pluginsID: member.pluginsID, plugin: plugin, proof: proof, settingsView: view, allowedDelta: delta,
            consentReaders: delta.isEmpty ? [] : group.readers.map(\.label)))
    }

    public static func plan(origin: PluginPlan.Origin, group: PluginGroup, steps: [PluginPlan.Step], now: Date) -> PluginPlan {
        PluginPlan(createdAt: now, origin: origin, groupId: group.id, settingsPath: group.settingsPath, steps: steps)
    }

    /// "Turns on q for Account 1, Account 2, claude-explicit (hidden)".
    public static func consentText(_ step: PluginPlan.Step) -> String? {
        guard !step.allowedDelta.isEmpty else { return nil }
        let ids = step.allowedDelta.map(\.name).joined(separator: ", ")
        return "Turns on \(ids) for \(step.consentReaders.joined(separator: ", "))"
    }
}
