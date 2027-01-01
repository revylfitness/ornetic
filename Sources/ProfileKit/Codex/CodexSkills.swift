import Foundation
import Darwin

/// Codex's shared instructions and skills.
///
/// Instructions: Codex's `AGENTS.md` links to the shared `CLAUDE.md`, like a Claude account's `CLAUDE.md`.
///
/// Skills: Codex keeps its own skills in `$CODEX_HOME/skills`, so the shared skills folder is never linked as a
/// whole. Each shared skill Codex doesn't already have gets its own link in that folder, next to Codex's own.
/// The app remembers which links it made (`codex-skills/<account>.json`), and only those, still pointing where
/// they were made to point, are ever removed. Codex's own skills, `skills/.system` and `~/.agents/skills` are
/// only read, never changed.
public enum CodexSkills {
    public static let instructions = "AGENTS.md"
    public static let sharedInstructions = "CLAUDE.md"
    /// Codex's other instructions file, which it reads instead of `AGENTS.md` when it has text.
    public static let otherInstructions = "AGENTS.override.md"

    /// One skill in the shared skills folder.
    public struct Shared: Sendable, Equatable {
        /// Its folder's name in the shared skills folder; the link in Codex's folder gets the same name.
        public var folder: String
        /// The name Codex knows it by: `name:` in its SKILL.md, or the folder's name.
        public var name: String
        /// What a link to it points at.
        public var path: String
    }

    /// An empty folder sitting where a shared skill's link would go.
    public struct InTheWay: Sendable, Equatable {
        public var skill: Shared
        public var mode: Int
    }

    /// Where each shared skill stands in one Codex account.
    public struct Survey: Sendable, Equatable {
        /// Not in Codex yet, and its spot is free.
        public var free: [Shared] = []
        /// Not in Codex yet, and an empty folder is in its spot (replaced only when the user agrees).
        public var emptyInTheWay: [InTheWay] = []
        /// Not in Codex, and something else is in its spot. Left alone.
        public var blocked: [Shared] = []
        /// Already linked.
        public var linked: [Shared] = []
        /// Codex already has a skill with this name (its own, or in `~/.agents/skills`). Left alone.
        public var alreadyHas: [Shared] = []
        /// Codex's skills folder can't take links (it's a link itself, or not a folder).
        public var folderProblem: String?

        public init() {}
    }

    /// What the app made in one account's skills folder.
    public struct Record: Codable, Sendable, Equatable {
        /// Shared skills are turned on for this account.
        public var on: Bool = false
        public var links: [LinkListItem] = []
        public init(on: Bool = false, links: [LinkListItem] = []) { self.on = on; self.links = links }
    }

    // MARK: Places

    public static func dir(_ env: PDEnvironment, tool: Identity.Tool = .codex) -> URL {
        let folder: String = switch tool {
        case .codex, .claude: "codex-skills"
        case .grok: "grok-skills"
        case .antigravity: "antigravity-skills"
        }
        return env.appSupport.appendingPathComponent(folder)
    }
    public static func recordFile(_ env: PDEnvironment, slug: String, tool: Identity.Tool = .codex) -> URL {
        dir(env, tool: tool).appendingPathComponent("\(slug).json")
    }
    static func stepsFile(_ env: PDEnvironment, slug: String, tool: Identity.Tool = .codex) -> URL {
        dir(env, tool: tool).appendingPathComponent("\(slug).steps.jsonl")
    }

    public static func skillsFolder(codexHome: URL) -> URL { codexHome.appendingPathComponent("skills") }
    public static func sharedFolder(_ env: PDEnvironment) -> URL { LinkConfig.load(env).source.appendingPathComponent("skills") }

    public static func record(_ env: PDEnvironment, slug: String, tool: Identity.Tool = .codex) -> Record {
        (try? FileOps.readJSON(Record.self, from: recordFile(env, slug: slug, tool: tool))) ?? Record()
    }

    static func save(_ r: Record, _ env: PDEnvironment, slug: String, tool: Identity.Tool = .codex) throws {
        try FileOps.ensureDirectory(dir(env, tool: tool))
        try FileOps.writeJSON(r, to: recordFile(env, slug: slug, tool: tool))
    }

    // MARK: Reading

    /// The shared skills: top-level folders with a SKILL.md, sorted by folder name. Hidden entries, links that
    /// lead nowhere, plain files and folders without a top-level SKILL.md are skipped, and so is a second skill
    /// with a name already taken.
    public static func shared(_ env: PDEnvironment) -> [Shared] {
        let folder = sharedFolder(env)
        guard FileOps.isDirectory(folder),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        var seen = Set<String>()
        var out: [Shared] = []
        for n in names.sorted() where validName(n) {
            let p = folder.appendingPathComponent(n)
            guard FileOps.isDirectory(p), let name = skillName(p) else { continue }
            guard seen.insert(name).inserted else { continue }
            out.append(Shared(folder: n, name: name, path: p.path))
        }
        return out
    }

    /// The names of the skills Codex or Antigravity already has (not counting links pointing into the shared skills folder).
    public static func codexNames(_ env: PDEnvironment, codexHome: URL, tool: Identity.Tool = .codex) -> Set<String> {
        let shared = sharedFolder(env).standardizedFileURL.path
        var out = Set<String>()
        func scan(_ folder: URL, skippingShared: Bool) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
            for n in names where !n.hasPrefix(".") {
                let p = folder.appendingPathComponent(n)
                if skippingShared, let t = FileOps.readLink(p),
                   URL(fileURLWithPath: t, relativeTo: folder).deletingLastPathComponent().standardizedFileURL.path == shared { continue }
                if FileOps.isDirectory(p), let name = skillName(p) { out.insert(name) }
            }
        }
        let own = skillsFolder(codexHome: codexHome)
        scan(own, skippingShared: true)
        switch tool {
        case .antigravity:
            out.formUnion(AntigravityPlugins.pluginSkillNames(folder: codexHome))
        case .grok:
            scan(env.home.appendingPathComponent(".agents/skills"), skippingShared: false)
            out.formUnion(GrokPlugins.pluginSkillNames(folder: codexHome))
        case .codex, .claude:
            scan(own.appendingPathComponent(".system"), skippingShared: false)
            scan(env.home.appendingPathComponent(".agents/skills"), skippingShared: false)
        }
        return out
    }

    /// Where each shared skill stands in this Codex or Antigravity home. Reads only.
    public static func survey(_ env: PDEnvironment, codexHome: URL, tool: Identity.Tool = .codex) -> Survey {
        var s = Survey()
        let app = tool.appName
        let folder = skillsFolder(codexHome: codexHome)
        if FileOps.isSymlink(folder) {
            s.folderProblem = "\(app)'s skills folder is a link to another folder, so shared skills aren't added to it."
        } else if FileOps.entryExists(folder) && !FileOps.isDirectory(folder) {
            s.folderProblem = "\(app)'s skills folder isn't a folder, so shared skills can't be added to it."
        }
        let has = codexNames(env, codexHome: codexHome, tool: tool)
        for skill in shared(env) {
            let p = folder.appendingPathComponent(skill.folder)
            if FileOps.isSymlink(p) && FileOps.readLink(p) == skill.path { s.linked.append(skill); continue }
            if has.contains(skill.name) { s.alreadyHas.append(skill); continue }
            if s.folderProblem != nil { s.blocked.append(skill); continue }
            if FileOps.isSymlink(p) { s.blocked.append(skill); continue }
            if !FileOps.entryExists(p) { s.free.append(skill); continue }
            if let mode = emptyFolderMode(p) { s.emptyInTheWay.append(InTheWay(skill: skill, mode: mode)); continue }
            s.blocked.append(skill)
        }
        return s
    }

    /// The mode of `p` if it's a real, empty folder (not even hidden files) owned by this user, else nil.
    static func emptyFolderMode(_ p: URL) -> Int? {
        var st = stat()
        guard lstat(p.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else { return nil }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: p.path), entries.isEmpty else { return nil }
        return Int(st.st_mode & 0o7777)
    }

    /// A skill folder's name for Codex: `name:` from the front matter of its top-level SKILL.md, or the folder's
    /// name. Nil if there's no SKILL.md at the top. Reads only the start of the file.
    static func skillName(_ folder: URL) -> String? {
        let file = folder.appendingPathComponent("SKILL.md")
        guard !FileOps.isDirectory(file), let h = FileHandle(forReadingAtPath: file.path) else { return nil }
        defer { try? h.close() }
        let data = (try? h.read(upToCount: 4096)) ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.first == "---" {
            lines.removeFirst()
            for l in lines {
                if l == "---" { break }
                if l.hasPrefix("name:") {
                    var v = l.dropFirst("name:".count).trimmingCharacters(in: .whitespaces)
                    if v.count >= 2, let f = v.first, let e = v.last, f == e, f == "\"" || f == "'" { v = String(v.dropFirst().dropLast()) }
                    if !v.isEmpty { return v }
                }
            }
        }
        return folder.lastPathComponent
    }

    public static func validName(_ n: String) -> Bool {
        !n.isEmpty && !n.hasPrefix(".") && !n.contains("/") && n != "." && n != ".."
    }

    // MARK: Changes

    public static func linkItems(_ skills: [Shared]) -> [LinkListItem] { skills.map { LinkListItem(name: $0.folder, source: $0.path) } }
    public static func linkItems(_ inTheWay: [InTheWay]) -> [LinkListItem] {
        inTheWay.map { LinkListItem(name: $0.skill.folder, source: $0.skill.path, replacedEmptyFolderMode: $0.mode) }
    }

    /// One step, written to the step file (and synced) before it's taken, so a crash can be sorted out.
    struct Step: Codable, Equatable {
        enum Kind: String, Codable { case rmdir, link, unlink, mkdir }
        var entry: String
        var step: Kind
        var name: String
        var source: String?
        var mode: Int?
    }

    struct StepLog {
        let url: URL
        let entry: String
        func write(_ kind: Step.Kind, _ name: String, source: String? = nil, mode: Int? = nil) throws {
            try FileOps.ensureDirectory(url.deletingLastPathComponent())
            var line = try JSONEncoder().encode(Step(entry: entry, step: kind, name: name, source: source, mode: mode))
            line.append(0x0A)
            let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw PDError.io("Can't write the skills step file") }
            defer { close(fd) }
            let ok = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) == $0.count }
            guard ok, fsync(fd) == 0 else { throw PDError.io("Can't write the skills step file") }
        }
    }

    static func steps(_ env: PDEnvironment, slug: String, entry: String, tool: Identity.Tool = .codex) -> [Step] {
        guard let data = try? Data(contentsOf: stepsFile(env, slug: slug, tool: tool)) else { return [] }
        return data.split(separator: 0x0A).compactMap { try? JSONDecoder().decode(Step.self, from: Data($0)) }.filter { $0.entry == entry }
    }

    /// Drops one finished change's steps (call only after its done line is in the history).
    public static func clearSteps(_ env: PDEnvironment, slug: String, entry: String, tool: Identity.Tool = .codex) {
        let url = stepsFile(env, slug: slug, tool: tool)
        guard let data = try? Data(contentsOf: url) else { return }
        let dec = JSONDecoder()
        let keep = data.split(separator: 0x0A).filter { (try? dec.decode(Step.self, from: Data($0)))?.entry != entry }
        if keep.isEmpty { try? FileManager.default.removeItem(at: url); return }
        var out = Data()
        for l in keep { out.append(contentsOf: l); out.append(0x0A) }
        try? FileOps.atomicWrite(out, to: url)
    }

    public struct Outcome: Sendable, Equatable {
        /// What was made or removed, as the opposite change needs it.
        public var changed: [LinkListItem] = []
        /// Left alone because something else is in the way (adding) or the link isn't the app's any more (removing).
        public var leftAlone: Int = 0
        /// Set when it stopped part way (the step file couldn't be written).
        public var stopped: String?
    }

    /// Adds links for `items` in Codex's skills folder. An empty folder is replaced only when its item says so and
    /// it's still empty and this user's. Anything else in the way is left alone. Never throws part way: whatever
    /// was made is in the outcome.
    static func link(_ items: [LinkListItem], codexHome: URL, log: StepLog) -> Outcome {
        var out = Outcome()
        let folder = skillsFolder(codexHome: codexHome)
        if FileOps.isSymlink(folder) || (FileOps.entryExists(folder) && !FileOps.isDirectory(folder)) {
            out.leftAlone = items.count
            return out
        }
        do { try FileOps.ensureDirectory(folder) } catch {
            out.stopped = error.localizedDescription
            return out
        }
        for item in items {
            guard validName(item.name), URL(fileURLWithPath: item.source).lastPathComponent == item.name else { out.leftAlone += 1; continue }
            let p = folder.appendingPathComponent(item.name)
            var removedMode: Int?
            do {
                if item.replacedEmptyFolderMode != nil, let mode = emptyFolderMode(p) {
                    try log.write(.rmdir, item.name, mode: mode)
                    if Darwin.rmdir(p.path) == 0 { removedMode = mode }
                }
                guard !FileOps.entryExists(p), FileOps.isDirectory(URL(fileURLWithPath: item.source)) else {
                    if let mode = removedMode { try putBack(p, mode: mode, log: log, name: item.name) }
                    out.leftAlone += 1
                    continue
                }
                try log.write(.link, item.name, source: item.source)
                do {
                    try FileManager.default.createSymbolicLink(atPath: p.path, withDestinationPath: item.source)
                } catch {
                    if let mode = removedMode { try putBack(p, mode: mode, log: log, name: item.name) }
                    out.leftAlone += 1
                    continue
                }
                out.changed.append(LinkListItem(name: item.name, source: item.source, replacedEmptyFolderMode: removedMode))
            } catch {
                out.stopped = error.localizedDescription
                break
            }
        }
        return out
    }

    /// Removes the links in `items` that still point where they were made to point, and puts back the empty
    /// folders they replaced (when the spot is free). Anything else is left alone.
    static func unlink(_ items: [LinkListItem], codexHome: URL, log: StepLog) -> Outcome {
        var out = Outcome()
        let folder = skillsFolder(codexHome: codexHome)
        guard !FileOps.isSymlink(folder) else { out.leftAlone = items.count; return out }
        for item in items {
            guard validName(item.name) else { out.leftAlone += 1; continue }
            let p = folder.appendingPathComponent(item.name)
            guard FileOps.isSymlink(p), FileOps.readLink(p) == item.source else { out.leftAlone += 1; continue }
            do {
                try log.write(.unlink, item.name, source: item.source)
                guard Darwin.unlink(p.path) == 0 else { out.leftAlone += 1; continue }
                var kept: Int?
                if let mode = item.replacedEmptyFolderMode, !FileOps.entryExists(p) {
                    try putBack(p, mode: mode, log: log, name: item.name)
                    kept = mode
                }
                out.changed.append(LinkListItem(name: item.name, source: item.source, replacedEmptyFolderMode: kept))
            } catch {
                out.stopped = error.localizedDescription
                break
            }
        }
        return out
    }

    static func putBack(_ p: URL, mode: Int, log: StepLog, name: String) throws {
        try log.write(.mkdir, name, mode: mode)
        guard mkdir(p.path, mode_t(mode & 0o777)) == 0 else { return }
        chmod(p.path, mode_t(mode))
    }

    // MARK: Running a change

    /// Runs a link list change for one account and keeps the record in step. `on` is what the change turns the
    /// switch to. Returns the outcome; `outcome.changed` is what Undo needs.
    static func run(_ kind: OpKind, items: [LinkListItem], on: Bool, env: PDEnvironment, slug: String, codexHome: URL, entry: String, tool: Identity.Tool = .codex) -> Outcome {
        let log = StepLog(url: stepsFile(env, slug: slug, tool: tool), entry: entry)
        let out = kind == .linkList ? link(items, codexHome: codexHome, log: log) : unlink(items, codexHome: codexHome, log: log)
        var r = record(env, slug: slug, tool: tool)
        if kind == .linkList {
            let names = Set(out.changed.map(\.name))
            r.links = r.links.filter { !names.contains($0.name) } + out.changed
        } else {
            r.links = r.links.filter { !gone(items, codexHome: codexHome).contains($0.name) }
        }
        r.on = on
        try? save(r, env, slug: slug, tool: tool)
        return out
    }

    /// The names in `items` that no longer have the link the app made: removed, or changed outside the app.
    /// A link a stopped or interrupted removal didn't reach stays in the record, so the next Off removes it.
    static func gone(_ items: [LinkListItem], codexHome: URL) -> Set<String> {
        let folder = skillsFolder(codexHome: codexHome)
        return Set(items.filter { item in
            let p = folder.appendingPathComponent(item.name)
            return !(validName(item.name) && FileOps.isSymlink(p) && FileOps.readLink(p) == item.source)
        }.map(\.name))
    }

    /// After a crash part way through a link list change: works out from its steps and the folder what it
    /// actually did, finishes putting back any empty folder it took away and didn't link (adding) or that a removed
    /// link had replaced (removing), and fixes the record.
    /// Returns what was made (adding) or removed (removing), as the opposite change needs it.
    static func recover(_ kind: OpKind, items: [LinkListItem], on: Bool, env: PDEnvironment, slug: String, codexHome: URL, entry: String, tool: Identity.Tool = .codex) -> [LinkListItem] {
        let folder = skillsFolder(codexHome: codexHome)
        let log = StepLog(url: stepsFile(env, slug: slug, tool: tool), entry: entry)
        let all = steps(env, slug: slug, entry: entry, tool: tool)
        var names: [String] = []
        for s in all where !names.contains(s.name) { names.append(s.name) }
        var changed: [LinkListItem] = []
        for name in names where validName(name) {
            let mine = all.filter { $0.name == name }
            let p = folder.appendingPathComponent(name)
            let source = mine.compactMap(\.source).last ?? items.first { $0.name == name }?.source ?? ""
            let linkedNow = FileOps.isSymlink(p) && FileOps.readLink(p) == source
            let rmdirMode = mine.first { $0.step == .rmdir }?.mode
            let mkdirMode = mine.first { $0.step == .mkdir }?.mode
            if kind == .linkList {
                if linkedNow && mine.contains(where: { $0.step == .link }) {
                    changed.append(LinkListItem(name: name, source: source, replacedEmptyFolderMode: rmdirMode))
                } else if let mode = rmdirMode ?? mkdirMode, !FileOps.entryExists(p) {
                    try? putBack(p, mode: mode, log: log, name: name)
                }
            } else {
                guard mine.contains(where: { $0.step == .unlink }), !linkedNow else { continue }
                // Stopped between removing the link and putting back the empty folder it replaced: finish that,
                // as an Off that ran to the end would have.
                var kept: Int?
                if let mode = mkdirMode ?? items.first(where: { $0.name == name })?.replacedEmptyFolderMode {
                    if !FileOps.entryExists(p) { try? putBack(p, mode: mode, log: log, name: name) }
                    if emptyFolderMode(p) != nil { kept = mode }
                }
                changed.append(LinkListItem(name: name, source: source, replacedEmptyFolderMode: kept))
            }
        }
        var r = record(env, slug: slug, tool: tool)
        if kind == .linkList {
            let made = Set(changed.map(\.name))
            r.links = r.links.filter { !made.contains($0.name) } + changed
        } else {
            r.links = r.links.filter { !gone(items, codexHome: codexHome).contains($0.name) }
        }
        r.on = on
        try? save(r, env, slug: slug, tool: tool)
        return changed
    }

    // MARK: Words

    /// What to say after shared skills were added.
    public static func addedNote(added: Int, leftAlone: Int, tool: Identity.Tool = .codex) -> String {
        var parts: [String] = []
        if added > 0 {
            parts.append("Added \(added) shared skill\(added == 1 ? "" : "s").")
        }
        if leftAlone > 0 {
            parts.append("\(leftAlone) \(leftAlone == 1 ? "wasn't" : "weren't") added because \(tool.appName)'s skills folder already has something with the same name.")
        }
        if added > 0 {
            switch tool {
            case .antigravity: parts.append("New Antigravity sessions use them.")
            case .grok: parts.append("New Grok Build sessions use them.")
            case .codex, .claude: parts.append(reloadNote)
            }
        }
        return parts.joined(separator: " ")
    }

    /// What to say after shared skills were removed.
    public static func removedNote(removed: Int, leftAlone: Int) -> String {
        var parts: [String] = []
        if removed > 0 { parts.append("Removed \(removed) shared skill\(removed == 1 ? "" : "s").") }
        if leftAlone > 0 {
            parts.append("\(leftAlone) \(leftAlone == 1 ? "was" : "were") left alone because \(leftAlone == 1 ? "it was" : "they were") changed outside the app.")
        }
        return parts.joined(separator: " ")
    }

    public static let reloadNote = "New Codex sessions in Terminal use them. The ChatGPT app may not show them until it reloads its skills."
}
