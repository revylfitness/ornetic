import Foundation
import ProfileKit

/// The files every account can share (settings.json, CLAUDE.md, skills, agents, commands), read in one pass.
public struct SharedFiles: Sendable, Equatable {
    /// The folder the shared files live in (normally ~/.claude).
    public var folder: URL
    /// account → file → how that account uses it.
    public var status: [String: [String: LinkStatus]] = [:]
    /// skills / agents / commands → the names inside the shared folder.
    public var entries: [String: [String]] = [:]
    /// Top-level names in the shared settings.json ("model", "permissions"…). Values are never read into the app.
    public var settingsKeys: [String] = []
    /// The shared CLAUDE.md, if there is one (cut off after a few thousand characters).
    public var instructions: String?
    /// Which of the standard items exist in the shared folder.
    public var available: Set<String> = []
    /// account → skills / agents / commands → how many it keeps in a folder of its own.
    public var ownCount: [String: [String: Int]] = [:]
    /// account → settings.json / CLAUDE.md → how its different file compares with the shared one, in a sentence.
    /// A Codex account's AGENTS.md is under "CLAUDE.md".
    public var difference: [String: [String: String]] = [:]
    /// Codex account → its shared instructions and skills.
    public var codex: [String: CodexShared] = [:]
    /// Grok Build account → its shared instructions, skills and agents.
    public var grok: [String: GrokShared] = [:]
    /// Antigravity account → its shared skills.
    public var antigravity: [String: CodexShared] = [:]

    public init(folder: URL) { self.folder = folder }

    public static let items = LinkItem.all.filter(\.standard).map(\.name)
    static let entryLimit = 4000

    public static func read(env: PDEnvironment, identities: [Identity]) -> SharedFiles {
        let source = LinkConfig.load(env).source
        var out = SharedFiles(folder: source)
        for i in identities where i.isCodex {
            out.codex[i.slug] = CodexShared.read(env: env, identity: i, source: source)
            if out.codex[i.slug]?.instructions == .ownDifferent,
               let d = difference(i.dir.appendingPathComponent(CodexSkills.instructions), source.appendingPathComponent(CodexSkills.sharedInstructions)) {
                out.difference[i.slug, default: [:]]["CLAUDE.md"] = d
            }
        }
        for i in identities where i.isGrok {
            out.grok[i.slug] = GrokShared.read(env: env, identity: i, source: source)
            if out.grok[i.slug]?.instructions == .ownDifferent,
               let d = difference(i.dir.appendingPathComponent(CodexSkills.instructions), source.appendingPathComponent(CodexSkills.sharedInstructions)) {
                out.difference[i.slug, default: [:]]["CLAUDE.md"] = d
            }
        }
        for i in identities where i.isAntigravity {
            out.antigravity[i.slug] = CodexShared.readAntigravity(env: env, identity: i)
        }
        // Codex's instructions and skills have their own rules (above).
        let identities = identities.filter(\.isClaude)
        for i in identities {
            var m: [String: LinkStatus] = [:]
            for item in LinkItem.all where item.standard { m[item.name] = LinkInspector.status(item: item, folder: i.dir, source: source) }
            out.status[i.slug] = m
        }
        let fm = FileManager.default
        out.available = Set(items.filter { fm.fileExists(atPath: source.appendingPathComponent($0).path) })
        for name in ["skills", "agents", "commands"] {
            let urls = (try? fm.contentsOfDirectory(at: source.appendingPathComponent(name), includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            out.entries[name] = urls.map { $0.pathExtension == "md" ? $0.deletingPathExtension().lastPathComponent : $0.lastPathComponent }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        if let d = try? Data(contentsOf: source.appendingPathComponent("settings.json")),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            out.settingsKeys = o.keys.sorted()
        }
        if let t = try? String(contentsOf: source.appendingPathComponent("CLAUDE.md"), encoding: .utf8) {
            out.instructions = t.count > entryLimit ? String(t.prefix(entryLimit)) + "\n…" : t
        }
        for i in identities {
            for (name, status) in out.status[i.slug] ?? [:] where status == .ownDifferent || status == .ownIdentical {
                let local = i.dir.appendingPathComponent(name)
                if ["skills", "agents", "commands"].contains(name) {
                    let n = ((try? fm.contentsOfDirectory(at: local, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []).count
                    out.ownCount[i.slug, default: [:]][name] = n
                } else if status == .ownDifferent, let d = difference(local, source.appendingPathComponent(name)) {
                    out.difference[i.slug, default: [:]][name] = d
                }
            }
        }
        return out
    }
}

/// A Codex account's shared instructions (its AGENTS.md, linked to the shared CLAUDE.md) and shared skills
/// (links next to its own, in its skills folder).
public struct CodexShared: Sendable, Equatable {
    /// Its AGENTS.md against the shared CLAUDE.md.
    public var instructions: LinkStatus = .notInSource
    /// Codex reads another instructions file in this folder instead (it has text). Its name is never shown.
    public var otherInstructions = false
    /// The switch: shared skills are turned on for this account.
    public var skillsOn = false
    /// How many shared skills there are.
    public var sharedCount = 0
    /// How many are linked in its skills folder.
    public var linked = 0
    /// Shared skills not in Codex yet whose spot is free.
    public var missing: [String] = []
    /// Shared skills whose spot has an empty folder in it.
    public var emptyInTheWay = 0
    /// Shared skills left out because Codex has a skill with the same name, or something else is in the way.
    public var leftOut = 0
    /// Why its skills folder can't take links, if it can't.
    public var folderProblem: String?

    public init() {}

    public static func read(env: PDEnvironment, identity: Identity, source: URL) -> CodexShared {
        var c = CodexShared()
        c.instructions = LinkInspector.status(name: CodexSkills.instructions, folder: identity.dir, source: source,
                                              sourceName: CodexSkills.sharedInstructions)
        let other = identity.dir.appendingPathComponent(CodexSkills.otherInstructions)
        if !FileOps.isDirectory(other), let h = FileHandle(forReadingAtPath: other.path) {
            let d = (try? h.read(upToCount: 65536)) ?? Data()
            try? h.close()
            c.otherInstructions = !String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let s = CodexSkills.survey(env, codexHome: identity.dir)
        c.skillsOn = CodexSkills.record(env, slug: identity.slug).on
        c.sharedCount = s.free.count + s.emptyInTheWay.count + s.blocked.count + s.linked.count + s.alreadyHas.count
        c.linked = s.linked.count
        c.missing = s.free.map(\.name)
        c.emptyInTheWay = s.emptyInTheWay.count
        c.leftOut = s.blocked.count + s.alreadyHas.count
        c.folderProblem = s.folderProblem
        return c
    }

    public static func readAntigravity(env: PDEnvironment, identity: Identity) -> CodexShared {
        var c = CodexShared()
        let s = CodexSkills.survey(env, codexHome: identity.dir, tool: .antigravity)
        c.skillsOn = CodexSkills.record(env, slug: identity.slug, tool: .antigravity).on
        c.sharedCount = s.free.count + s.emptyInTheWay.count + s.blocked.count + s.linked.count + s.alreadyHas.count
        c.linked = s.linked.count
        c.missing = s.free.map(\.name)
        c.emptyInTheWay = s.emptyInTheWay.count
        c.leftOut = s.blocked.count + s.alreadyHas.count
        c.folderProblem = s.folderProblem
        return c
    }

    public static func readGrokSkills(env: PDEnvironment, identity: Identity) -> CodexShared {
        var c = CodexShared()
        let s = CodexSkills.survey(env, codexHome: identity.dir, tool: .grok)
        c.skillsOn = CodexSkills.record(env, slug: identity.slug, tool: .grok).on
        c.sharedCount = s.free.count + s.emptyInTheWay.count + s.blocked.count + s.linked.count + s.alreadyHas.count
        c.linked = s.linked.count
        c.missing = s.free.map(\.name)
        c.emptyInTheWay = s.emptyInTheWay.count
        c.leftOut = s.blocked.count + s.alreadyHas.count
        c.folderProblem = s.folderProblem
        return c
    }
}

/// Shared agent links for one Grok Build account (`$GROK_HOME/agents/*.md`).
public struct GrokAgentsShared: Sendable, Equatable {
    public var agentsOn = false
    public var sharedCount = 0
    public var linked = 0
    public var missing: [String] = []
    public var leftOut = 0
    public var folderProblem: String?

    public init() {}

    public static func read(env: PDEnvironment, identity: Identity) -> GrokAgentsShared {
        var a = GrokAgentsShared()
        let s = GrokAgents.survey(env, grokHome: identity.dir)
        a.agentsOn = GrokAgents.record(env, slug: identity.slug).on
        a.sharedCount = s.free.count + s.blocked.count + s.linked.count + s.alreadyHas.count
        a.linked = s.linked.count
        a.missing = s.free.map(\.name)
        a.leftOut = s.blocked.count + s.alreadyHas.count
        a.folderProblem = s.folderProblem
        return a
    }
}

/// A Grok Build account's shared instructions (`AGENTS.md` → `CLAUDE.md`), shared skills, shared agents,
/// and read-only `[compat.*]` flags.
public struct GrokShared: Sendable, Equatable {
    public var instructions: LinkStatus = .notInSource
    /// `$GROK_HOME/CLAUDE.md` also exists with text alongside `AGENTS.md`.
    public var otherInstructions = false
    public var skills: CodexShared = .init()
    public var agents: GrokAgentsShared = .init()
    public var compat: GrokCompat = .init()

    public init() {}

    public static func read(env: PDEnvironment, identity: Identity, source: URL) -> GrokShared {
        var g = GrokShared()
        g.instructions = LinkInspector.status(name: CodexSkills.instructions, folder: identity.dir, source: source,
                                              sourceName: CodexSkills.sharedInstructions)
        let claudeFile = identity.dir.appendingPathComponent(CodexSkills.sharedInstructions)
        if !FileOps.isDirectory(claudeFile), let h = FileHandle(forReadingAtPath: claudeFile.path) {
            let d = (try? h.read(upToCount: 65536)) ?? Data()
            try? h.close()
            g.otherInstructions = !String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        g.skills = CodexShared.readGrokSkills(env: env, identity: identity)
        g.agents = GrokAgentsShared.read(env: env, identity: identity)
        let cfg = identity.configFile(home: env.home)
        if !FileOps.isSymlink(cfg), let data = try? Data(contentsOf: cfg), let doc = try? TOMLDocument(data: data) {
            g.compat = GrokCompat.read(from: doc)
        }
        return g
    }
}

extension SharedFiles {
    /// "This account's file has 3 lines the shared one doesn't, and is missing 5." Counts only; nothing from the files is kept.
    static func difference(_ local: URL, _ shared: URL) -> String? {
        guard let a = try? String(contentsOf: local, encoding: .utf8), let b = try? String(contentsOf: shared, encoding: .utf8) else { return nil }
        let la = Set(a.split(separator: "\n")), lb = Set(b.split(separator: "\n"))
        let extra = la.subtracting(lb).count, missing = lb.subtracting(la).count
        func lines(_ n: Int) -> String { n == 1 ? "1 line" : "\(n) lines" }
        switch (extra, missing) {
        case (0, 0): return nil
        case (_, 0): return "This account's file has \(lines(extra)) the shared one doesn't."
        case (0, _): return "The shared file has \(lines(missing)) this account's doesn't."
        default: return "This account's file has \(lines(extra)) the shared one doesn't, and is missing \(missing)."
        }
    }
}

/// The parts of the shared setup, each with its own page.
public enum SetupPage: String, Hashable, Sendable, CaseIterable, Identifiable {
    case servers, skills, plugins, agents, commands, settings, instructions
    public var id: String { rawValue }
    /// The pages in the sidebar, in order.
    public static let sidebar: [SetupPage] = [.servers, .skills, .plugins, .agents, .commands, .settings, .instructions]
    /// The pages about a shared file or folder.
    public static let sharing: [SetupPage] = sidebar.filter { !$0.items.isEmpty }

    public var title: String {
        switch self {
        case .servers: "MCP Servers"
        case .skills: "Skills"
        case .plugins: "Plugins"
        case .agents: "Agents"
        case .commands: "Commands"
        case .settings: "Claude Settings"
        case .instructions: "Instructions"
        }
    }

    /// The shared files this page is about.
    public var items: [String] {
        switch self {
        case .servers, .plugins: []
        case .skills: ["skills"]
        case .agents: ["agents"]
        case .commands: ["commands"]
        case .settings: ["settings.json"]
        case .instructions: ["CLAUDE.md"]
        }
    }
}

extension Presenter {
    /// What isn't shared with an account, if anything: "Separate settings", "Separate settings and instructions".
    public static func separateNote(_ i: DeckInput, slug: String) -> String? {
        guard let st = i.shared.status[slug], !st.values.contains(.source) else { return nil }
        let off = SharedFiles.items.filter { name in
            switch st[name] ?? .notInSource {
            case .shared, .source, .notInSource: false
            default: true
            }
        }
        return off.isEmpty ? nil : "Separate \(Copy.list(off.map(itemName)))"
    }

    /// How a shared file is named in sentences.
    public static func itemName(_ item: String) -> String {
        switch item {
        case "settings.json": "settings"
        case "CLAUDE.md": "instructions"
        default: item
        }
    }

    /// "Share settings with work" / "Give work separate skills, agents and commands".
    public static func sharingTitle(_ items: [String], account: String, shared: Bool) -> String {
        let what = Copy.list(items.map(itemName))
        return shared ? "Share \(what) with \(account)" : "Give \(account) separate \(what)"
    }

    /// Where Open starts a session: "Home" or the last folder's name.
    public static func openFolderName(_ i: DeckInput) -> String {
        let path = lastFolder(i.settings, home: i.env.home)
        return path == i.env.home.path ? "Home" : URL(fileURLWithPath: path).lastPathComponent
    }
}
