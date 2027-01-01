import Foundation

public enum OpKind: String, Codable, Sendable, CaseIterable {
    case mcpAdd, mcpRemove, mcpReplace, track, untrack
    case link, unlink, restoreLink
    /// Codex's skills: links for several shared skills at once, made next to Codex's own (`linkItems`), and
    /// their removal. `argument` is what the account's shared-skills switch reads afterwards ("on" or "off").
    case linkList, unlinkList
    case pluginInstall, pluginUninstall, pluginEnable, pluginDisable, marketplaceAdd, marketplaceRemove

    public var isMCP: Bool { [.mcpAdd, .mcpRemove, .mcpReplace, .track, .untrack].contains(self) }
    public var isLink: Bool { [.link, .unlink, .restoreLink, .linkList, .unlinkList].contains(self) }
    public var isPlugin: Bool { !isMCP && !isLink }
    /// Removes or overwrites something that exists.
    public var isDestructive: Bool { [.mcpRemove, .mcpReplace, .pluginUninstall, .marketplaceRemove, .link].contains(self) }

    public var verb: String {
        switch self {
        case .mcpAdd: return "Add"
        case .mcpRemove: return "Remove"
        case .mcpReplace: return "Update"
        case .track: return "Track"
        case .untrack: return "Stop tracking"
        case .link: return "Link"
        case .unlink: return "Make own copy of"
        case .restoreLink: return "Restore"
        case .linkList: return "Add shared skills to"
        case .unlinkList: return "Remove shared skills from"
        case .pluginInstall: return "Install plugin"
        case .pluginUninstall: return "Uninstall plugin"
        case .pluginEnable: return "Enable plugin"
        case .pluginDisable: return "Disable plugin"
        case .marketplaceAdd: return "Add marketplace"
        case .marketplaceRemove: return "Remove marketplace"
        }
    }

    /// Item-aware verb so per-agent link lists say "agents" rather than "skills".
    public func verb(for name: String) -> String {
        switch (self, name) {
        case (.linkList, "agents"): return "Add shared agents to"
        case (.unlinkList, "agents"): return "Remove shared agents from"
        default: return verb
        }
    }
}

/// One step of a plan. Everything needed to run it and to undo it.
public struct PlanOp: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: OpKind
    public var identitySlug: String
    /// Server name, link item, plugin id or marketplace name.
    public var name: String
    public var catalogId: String?
    public var newDef: JSONValue?
    public var oldDef: JSONValue?
    /// Link ops: the shared source path. restoreLink: where the original was moved.
    public var sourcePath: String?
    public var backupPath: String?
    /// Marketplace source for marketplaceAdd.
    public var argument: String?
    public var included: Bool
    public var note: String?
    /// For ops in an undo plan: the journal entry being undone.
    public var undoOfEntry: String?
    /// For ops in an undo plan: what the app had last written for this server before the change being undone.
    /// Putting it back keeps a server that was changed in another app known as such, so it's still asked about.
    public var priorWrittenHash: String?
    /// Codex: the section just before the server's text (`["mcp_servers", "<name>"]`, `["mcp_servers"]`, …),
    /// so undoing a remove puts it back in the same place, never at a byte offset.
    public var anchor: [String]?
    /// Codex: sha256 of the server's text as it was, checked against `backupPath` before Undo puts it back.
    public var spanHashBefore: String?
    /// Codex: the add being undone also gave the file its final line ending, so removing it takes that back too.
    public var removesFinalNewline: Bool?
    /// Link ops: the item's name in the shared folder when it differs from `name` (`AGENTS.md` → `CLAUDE.md`).
    public var linkSourceName: String?
    /// The link list op: every link it makes or removes.
    public var linkItems: [LinkListItem]?

    public init(kind: OpKind, identitySlug: String, name: String, catalogId: String? = nil, newDef: JSONValue? = nil, oldDef: JSONValue? = nil,
                sourcePath: String? = nil, backupPath: String? = nil, argument: String? = nil, included: Bool = true, note: String? = nil) {
        self.id = Catalog.newID()
        self.kind = kind; self.identitySlug = identitySlug; self.name = name; self.catalogId = catalogId
        self.newDef = newDef; self.oldDef = oldDef; self.sourcePath = sourcePath; self.backupPath = backupPath
        self.argument = argument; self.included = included; self.note = note
    }

    public var summary: String { "\(kind.verb(for: name)) \(name)" }
}

/// One entry of a link list op: a link `name` → `source`, and what was there before it.
public struct LinkListItem: Codable, Sendable, Equatable {
    public var name: String
    public var source: String
    /// An empty folder the link replaced, put back with this mode on Undo.
    public var replacedEmptyFolderMode: Int?
    public init(name: String, source: String, replacedEmptyFolderMode: Int? = nil) {
        self.name = name; self.source = source; self.replacedEmptyFolderMode = replacedEmptyFolderMode
    }
}

public struct ChangePlan: Codable, Sendable, Equatable, Identifiable {
    public enum Status: String, Codable, Sendable { case pending, applied, partial, failed, discarded, replaced }

    public var id: String
    public var title: String
    public var createdAt: Date
    public var ops: [PlanOp]
    public var warnings: [String]
    public var status: Status
    /// For undo plans: the plan being undone.
    public var undoes: String?
    public var appliedAt: Date?
    /// When it was applied, to the millisecond. Saved dates keep only whole seconds, so this orders changes made
    /// within the same second. Plans saved before it existed don't have it.
    public var appliedMillis: Int64?
    /// Set when this plan also changed the server list; the before/after copies live in the plan's backup folder.
    public var catalogChange: CatalogChange?
    /// For undo plans: put the server list back the way it was before plan `restoresCatalogOf`.
    public var restoresCatalogOf: String?

    public init(title: String, ops: [PlanOp], warnings: [String] = [], undoes: String? = nil) {
        self.id = Clock.stamp() + "-" + Catalog.newID().prefix(4)
        self.title = title; self.createdAt = Date(); self.ops = ops; self.warnings = warnings; self.status = .pending; self.undoes = undoes
    }

    public var includedOps: [PlanOp] { ops.filter(\.included) }
    public var identitySlugs: [String] {
        var seen = Set<String>(); return includedOps.map(\.identitySlug).filter { seen.insert($0).inserted }
    }

    public var summaryLine: String {
        let inc = includedOps
        let adds = inc.filter { $0.kind == .mcpAdd }.count
        let removes = inc.filter { $0.kind == .mcpRemove }.count
        let updates = inc.filter { $0.kind == .mcpReplace }.count
        let tracks = inc.filter { $0.kind == .track }.count
        let other = inc.count - adds - removes - updates - tracks
        var parts = ["\(identitySlugs.count) profile\(identitySlugs.count == 1 ? "" : "s")"]
        if adds > 0 { parts.append("\(adds) add\(adds == 1 ? "" : "s")") }
        if updates > 0 { parts.append("\(updates) update\(updates == 1 ? "" : "s")") }
        parts.append("\(removes) remove\(removes == 1 ? "" : "s")")
        if tracks > 0 { parts.append("\(tracks) to track") }
        if other > 0 { parts.append("\(other) other change\(other == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    // MARK: Storage

    public static func file(_ env: PDEnvironment, id: String) -> URL { env.plansDir.appendingPathComponent("\(id).json") }

    public func save(_ env: PDEnvironment) throws { try FileOps.writeJSON(self, to: Self.file(env, id: id)) }

    public static func load(_ env: PDEnvironment, id: String) throws -> ChangePlan {
        try FileOps.readJSON(ChangePlan.self, from: file(env, id: id))
    }

    public static func all(_ env: PDEnvironment) -> [ChangePlan] {
        let files = (try? FileManager.default.contentsOfDirectory(at: env.plansDir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? FileOps.readJSON(ChangePlan.self, from: $0) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public static func pending(_ env: PDEnvironment) -> [ChangePlan] { all(env).filter { $0.status == .pending } }

    /// Marks every pending plan except `keep` as replaced (a newer change supersedes them). Returns their ids.
    @discardableResult
    public static func replacePending(_ env: PDEnvironment, except keep: String? = nil) -> [String] {
        var out: [String] = []
        for var p in pending(env) where p.id != keep {
            p.status = .replaced
            if (try? p.save(env)) != nil { out.append(p.id) }
        }
        return out
    }
}

/// Before/after fingerprints of `catalog.json` for a plan that changed it.
public struct CatalogChange: Codable, Sendable, Equatable {
    /// sha256 of the server list before the change, or nil if there wasn't one.
    public var beforeHash: String?
    public var afterHash: String
    public init(beforeHash: String?, afterHash: String) { self.beforeHash = beforeHash; self.afterHash = afterHash }

    public static func encode(_ c: Catalog) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(c)
    }
    public static func hash(_ c: Catalog?) -> String? {
        guard let c, let d = try? encode(c) else { return nil }
        return Hashing.sha256Hex(d)
    }
    public static func beforeFile(_ env: PDEnvironment, planId: String) -> URL { env.backupsDir.appendingPathComponent(planId).appendingPathComponent("catalog.before.json") }
    public static func afterFile(_ env: PDEnvironment, planId: String) -> URL { env.backupsDir.appendingPathComponent(planId).appendingPathComponent("catalog.after.json") }
}

/// Masks values that may be secrets, for display and logs.
public enum Masking {
    public static func mask(_ def: JSONValue) -> JSONValue {
        guard var o = def.objectValue else { return def }
        for key in ["env", "headers"] {
            if let m = o[key]?.objectValue {
                o[key] = .object(m.mapValues { v in
                    if let s = v.stringValue, s.hasPrefix("${"), s.hasSuffix("}") { return v }
                    if let s = v.stringValue { return .string(maskString(s)) }
                    return v
                })
            }
        }
        if let a = o["args"]?.arrayValue {
            o["args"] = .array(a.map { v in
                guard let s = v.stringValue else { return v }
                return .string(looksSecret(s) ? maskString(s) : maskUserInfo(s))
            })
        }
        if let u = o["url"]?.stringValue {
            let shown = maskUserInfo(u)
            o["url"] = .string(shown.firstIndex(of: "?").map { String(shown[..<$0]) + "?•••" } ?? shown)
        }
        return .object(o)
    }

    /// `scheme://user:password@host` with the password hidden (a `${NAME}` reference is left alone).
    public static func maskUserInfo(_ s: String) -> String {
        s.replacingOccurrences(of: #"([A-Za-z][A-Za-z0-9+.-]*://[^/?#@\s:]*):(?!\$\{)[^/?#@\s]+@"#, with: "$1:•••@", options: .regularExpression)
    }

    /// Free text (an error from `claude`, say) with anything secret-looking hidden.
    public static func maskText(_ s: String) -> String {
        var t = maskUserInfo(s)
        t = t.replacingOccurrences(of: #"(?i)\b(bearer|basic)\s+(?!\$\{)[^\s"',}]+"#, with: "$1 •••", options: .regularExpression)
        t = t.replacingOccurrences(of: #"([?&][A-Za-z0-9_.-]+)=(?!\$\{)[^&\s"'#]+"#, with: "$1=•••", options: .regularExpression)
        guard let re = try? NSRegularExpression(pattern: #"[^\s"'`,;(){}\[\]]{12,}"#) else { return t }
        for m in re.matches(in: t, range: NSRange(t.startIndex..., in: t)).reversed() {
            guard let r = Range(m.range, in: t) else { continue }
            let word = String(t[r])
            if word.contains("${") || word.contains("•••") { continue }
            if let eq = word.firstIndex(of: "="), looksSecret(word) {
                t.replaceSubrange(r, with: String(word[...eq]) + "•••")
            } else if looksSecret(word) {
                t.replaceSubrange(r, with: "•••")
            }
        }
        return t
    }

    public static func maskString(_ s: String) -> String {
        if s.isEmpty { return "" }
        if s.count <= 6 { return "••••" }
        return String(s.prefix(3)) + "•••" + String(s.suffix(2))
    }

    /// Long random-looking tokens, or --key=value style args.
    public static func looksSecret(_ s: String) -> Bool {
        let lower = s.lowercased()
        if ["key", "token", "secret", "password", "bearer"].contains(where: { lower.contains($0) }) && s.contains("=") { return true }
        let alnum = s.filter { $0.isLetter || $0.isNumber }
        return s.count >= 24 && !s.contains("/") && !s.contains(" ") && Double(alnum.count) / Double(s.count) > 0.85 && s.contains(where: \.isNumber)
    }
}
