import Darwin
import Foundation

/// Grok Build's shared per-agent links (`$GROK_HOME/agents/<file>.md`).
///
/// Grok Build loads only top-level lowercase `*.md` files under `$GROK_HOME/agents/`. Because a user may keep
/// Grok-specific agents there, Ornetic never replaces the whole folder with a link; instead it creates one
/// symlink per shared `.md` agent file, records only the links it created (`grok-agents/<slug>.json`), and
/// never overwrites an existing file or removes user-created symlinks.
public enum GrokAgents {
    /// Built-in Grok Build agent names that shared agents must not shadow.
    public static let builtInNames: Set<String> = ["general-purpose", "explore", "plan"]

    /// One shared agent file in `<shared>/agents/`.
    public struct Shared: Sendable, Equatable {
        /// Top-level lowercase `*.md` filename.
        public var file: String
        /// Effective agent name (`name:` from YAML frontmatter, else filename stem).
        public var name: String
        /// Absolute path in the shared agents folder.
        public var path: String
    }

    public struct Survey: Sendable, Equatable {
        /// Not in Grok Build yet, and its spot is free.
        public var free: [Shared] = []
        /// Something else sits at that filename in `$GROK_HOME/agents/`. Left alone.
        public var blocked: [Shared] = []
        /// Already linked to this shared agent file.
        public var linked: [Shared] = []
        /// Grok Build already has an agent with the same normalized name (built-in, own, or plugin). Left alone.
        public var alreadyHas: [Shared] = []
        /// `$GROK_HOME/agents` is a symlink or non-directory, so per-agent links aren't written there.
        public var folderProblem: String?

        public init() {}
    }

    // MARK: Places

    public static func dir(_ env: PDEnvironment) -> URL { env.appSupport.appendingPathComponent("grok-agents") }
    public static func recordFile(_ env: PDEnvironment, slug: String) -> URL { dir(env).appendingPathComponent("\(slug).json") }
    public static func stepsFile(_ env: PDEnvironment, slug: String) -> URL { dir(env).appendingPathComponent("\(slug).steps.jsonl") }
    public static func agentsFolder(grokHome: URL) -> URL { grokHome.appendingPathComponent("agents") }
    public static func sharedFolder(_ env: PDEnvironment) -> URL { LinkConfig.load(env).source.appendingPathComponent("agents") }

    public static func record(_ env: PDEnvironment, slug: String) -> CodexSkills.Record {
        (try? FileOps.readJSON(CodexSkills.Record.self, from: recordFile(env, slug: slug))) ?? CodexSkills.Record()
    }

    static func save(_ r: CodexSkills.Record, _ env: PDEnvironment, slug: String) throws {
        try FileOps.ensureDirectory(dir(env))
        try FileOps.writeJSON(r, to: recordFile(env, slug: slug))
    }

    // MARK: Normalization & Reading

    public static func normalizeName(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Valid top-level lowercase `*.md` filename without hidden prefix, slash, or control characters.
    public static func validFileName(_ n: String) -> Bool {
        guard !n.isEmpty, !n.hasPrefix("."), !n.contains("/"), n != ".", n != "..", n.hasSuffix(".md") else { return false }
        return n.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
    }

    /// Top-level lowercase `*.md` regular files (following symlinks via `stat`) in `<shared>/agents/`.
    public static func shared(_ env: PDEnvironment) -> [Shared] {
        let folder = sharedFolder(env)
        guard FileOps.isDirectory(folder),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        var seen = Set<String>()
        var out: [Shared] = []
        for n in names.sorted() where validFileName(n) {
            let p = folder.appendingPathComponent(n)
            guard isRegularFollowingLinks(p) else { continue }
            let name = agentName(p)
            guard seen.insert(normalizeName(name)).inserted else { continue }
            out.append(Shared(file: n, name: name, path: p.path))
        }
        return out
    }

    /// Normalized agent names already present in Grok Build (built-ins + own top-level `*.md` + plugin agents),
    /// excluding symlinks whose direct target parent is the shared agents folder.
    public static func existingNames(_ env: PDEnvironment, grokHome: URL, pluginNames: Set<String> = []) -> Set<String> {
        let sharedPath = sharedFolder(env).standardizedFileURL.path
        let own = agentsFolder(grokHome: grokHome)
        var out = Set(builtInNames.map(normalizeName))
        for p in pluginNames { out.insert(normalizeName(p)) }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: own.path) else { return out }
        for n in names where validFileName(n) {
            let p = own.appendingPathComponent(n)
            // Compare direct symlink target parent (not leaf realPath) to avoid chained-symlink self-collision.
            if let t = FileOps.readLink(p) {
                let directParent = URL(fileURLWithPath: t, relativeTo: own).deletingLastPathComponent().standardizedFileURL.path
                if directParent == sharedPath { continue }
            }
            if isRegularFollowingLinks(p) { out.insert(normalizeName(agentName(p))) }
        }
        return out
    }

    public static func survey(_ env: PDEnvironment, grokHome: URL, pluginNames: Set<String>? = nil) -> Survey {
        var s = Survey()
        let folder = agentsFolder(grokHome: grokHome)
        if FileOps.isSymlink(folder) {
            s.folderProblem = "Grok Build's agents folder is a link to another folder, so shared agents aren't added to it."
        } else if FileOps.entryExists(folder) && !FileOps.isDirectory(folder) {
            s.folderProblem = "Grok Build's agents folder isn't a folder, so shared agents can't be added to it."
        }
        let has = existingNames(env, grokHome: grokHome, pluginNames: pluginNames ?? GrokPlugins.pluginAgentNames(folder: grokHome))
        for agent in shared(env) {
            let p = folder.appendingPathComponent(agent.file)
            if FileOps.isSymlink(p) && FileOps.readLink(p) == agent.path { s.linked.append(agent); continue }
            if has.contains(normalizeName(agent.name)) { s.alreadyHas.append(agent); continue }
            if s.folderProblem != nil { s.blocked.append(agent); continue }
            if FileOps.entryExists(p) { s.blocked.append(agent); continue }
            s.free.append(agent)
        }
        return s
    }

    /// Parses column-0 `name:` inside a top `--- ... ---` YAML frontmatter block, handling UTF-8 BOM,
    /// CRLF line endings, quoted values, and whitespace-preceded inline `#` comments. Falls back to stem.
    public static func agentName(_ file: URL) -> String {
        let stem = file.deletingPathExtension().lastPathComponent
        guard let h = FileHandle(forReadingAtPath: file.path) else { return stem }
        defer { try? h.close() }
        let data = (try? h.read(upToCount: 4096)) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = lines.first, first.trimmingCharacters(in: .whitespaces) == "---" else { return stem }
        for line in lines.dropFirst() {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            // Column-0 `name:` only (indented keys belong to nested blocks).
            guard line.hasPrefix("name:") else { continue }
            let raw = line.dropFirst("name:".count).trimmingCharacters(in: .whitespaces)
            let parsed = parseYAMLValue(raw)
            if !parsed.isEmpty { return parsed }
        }
        return stem
    }

    static func parseYAMLValue(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        if raw.hasPrefix("\"") || raw.hasPrefix("'") {
            let quote = raw.first!
            var out = ""
            var escaped = false
            for ch in raw.dropFirst() {
                if quote == "\"", escaped { out.append(ch); escaped = false; continue }
                if quote == "\"", ch == "\\" { escaped = true; continue }
                if ch == quote { return out.trimmingCharacters(in: .whitespaces) }
                out.append(ch)
            }
            return out.trimmingCharacters(in: .whitespaces)
        }
        // Unquoted: strip `#` comment only when preceded by whitespace.
        var out = ""
        var prevSpace = false
        for ch in raw {
            if ch == "#", prevSpace { break }
            prevSpace = (ch == " " || ch == "\t")
            out.append(ch)
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    static func isRegularFollowingLinks(_ url: URL) -> Bool {
        var st = stat()
        return stat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    // MARK: Changes

    public static func linkItems(_ agents: [Shared]) -> [LinkListItem] {
        agents.map { LinkListItem(name: $0.file, source: $0.path) }
    }

    struct Step: Codable, Equatable {
        enum Kind: String, Codable { case link, unlink }
        var entry: String
        var step: Kind
        var name: String
        var source: String?
    }

    struct StepLog {
        let url: URL
        let entry: String
        func write(_ kind: Step.Kind, _ name: String, source: String? = nil) throws {
            try FileOps.ensureDirectory(url.deletingLastPathComponent())
            var line = try JSONEncoder().encode(Step(entry: entry, step: kind, name: name, source: source))
            line.append(0x0A)
            let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw PDError.io("Can't write the agents step file") }
            defer { close(fd) }
            let ok = line.withUnsafeBytes { buf -> Bool in
                guard let base = buf.baseAddress else { return true }
                var off = 0
                while off < buf.count {
                    let n = Darwin.write(fd, base.advanced(by: off), buf.count - off)
                    if n < 0 { if errno == EINTR { continue }; return false }
                    if n == 0 { return false }
                    off += n
                }
                return true
            }
            guard ok, fsync(fd) == 0 else { throw PDError.io("Can't write the agents step file") }
        }
    }

    static func steps(_ env: PDEnvironment, slug: String, entry: String) -> [Step] {
        guard let data = try? Data(contentsOf: stepsFile(env, slug: slug)) else { return [] }
        return data.split(separator: 0x0A).compactMap { try? JSONDecoder().decode(Step.self, from: Data($0)) }.filter { $0.entry == entry }
    }

    public static func clearSteps(_ env: PDEnvironment, slug: String, entry: String) {
        let url = stepsFile(env, slug: slug)
        guard let data = try? Data(contentsOf: url) else { return }
        let dec = JSONDecoder()
        let keep = data.split(separator: 0x0A).filter { (try? dec.decode(Step.self, from: Data($0)))?.entry != entry }
        if keep.isEmpty { try? FileManager.default.removeItem(at: url); return }
        var out = Data()
        for l in keep { out.append(contentsOf: l); out.append(0x0A) }
        try? FileOps.atomicWrite(out, to: url)
    }

    static func link(_ items: [LinkListItem], grokHome: URL, log: StepLog) -> CodexSkills.Outcome {
        var out = CodexSkills.Outcome()
        let folder = agentsFolder(grokHome: grokHome)
        if FileOps.isSymlink(folder) || (FileOps.entryExists(folder) && !FileOps.isDirectory(folder)) {
            out.leftAlone = items.count
            return out
        }
        do { try FileOps.ensureDirectory(folder) } catch {
            out.stopped = error.localizedDescription
            return out
        }
        for item in items {
            guard validFileName(item.name), URL(fileURLWithPath: item.source).lastPathComponent == item.name else {
                out.leftAlone += 1; continue
            }
            let p = folder.appendingPathComponent(item.name)
            guard !FileOps.entryExists(p), isRegularFollowingLinks(URL(fileURLWithPath: item.source)) else {
                out.leftAlone += 1; continue
            }
            do {
                try log.write(.link, item.name, source: item.source)
                do {
                    try FileManager.default.createSymbolicLink(atPath: p.path, withDestinationPath: item.source)
                } catch {
                    out.leftAlone += 1
                    continue
                }
                out.changed.append(LinkListItem(name: item.name, source: item.source))
            } catch {
                out.stopped = error.localizedDescription
                break
            }
        }
        return out
    }

    static func unlink(_ items: [LinkListItem], grokHome: URL, log: StepLog) -> CodexSkills.Outcome {
        var out = CodexSkills.Outcome()
        let folder = agentsFolder(grokHome: grokHome)
        guard !FileOps.isSymlink(folder) else { out.leftAlone = items.count; return out }
        for item in items {
            guard validFileName(item.name) else { out.leftAlone += 1; continue }
            let p = folder.appendingPathComponent(item.name)
            guard FileOps.isSymlink(p), FileOps.readLink(p) == item.source else { out.leftAlone += 1; continue }
            do {
                try log.write(.unlink, item.name, source: item.source)
                guard Darwin.unlink(p.path) == 0 else { out.leftAlone += 1; continue }
                out.changed.append(LinkListItem(name: item.name, source: item.source))
            } catch {
                out.stopped = error.localizedDescription
                break
            }
        }
        return out
    }

    static func run(_ kind: OpKind, items: [LinkListItem], on: Bool, env: PDEnvironment, slug: String, grokHome: URL, entry: String) -> CodexSkills.Outcome {
        let log = StepLog(url: stepsFile(env, slug: slug), entry: entry)
        let out = kind == .linkList ? link(items, grokHome: grokHome, log: log) : unlink(items, grokHome: grokHome, log: log)
        var r = record(env, slug: slug)
        if kind == .linkList {
            let names = Set(out.changed.map(\.name))
            r.links = r.links.filter { !names.contains($0.name) } + out.changed
        } else {
            let removed = gone(items, grokHome: grokHome).union(out.changed.map(\.name))
            r.links = r.links.filter { !removed.contains($0.name) }
        }
        r.on = on
        try? save(r, env, slug: slug)
        return out
    }

    static func gone(_ items: [LinkListItem], grokHome: URL) -> Set<String> {
        let folder = agentsFolder(grokHome: grokHome)
        return Set(items.filter { item in
            let p = folder.appendingPathComponent(item.name)
            return !(validFileName(item.name) && FileOps.isSymlink(p) && FileOps.readLink(p) == item.source)
        }.map(\.name))
    }

    static func recover(_ kind: OpKind, items: [LinkListItem], on: Bool, env: PDEnvironment, slug: String, grokHome: URL, entry: String) -> [LinkListItem] {
        let folder = agentsFolder(grokHome: grokHome)
        let all = steps(env, slug: slug, entry: entry)
        var names: [String] = []
        for s in all where !names.contains(s.name) { names.append(s.name) }
        var changed: [LinkListItem] = []
        for name in names where validFileName(name) {
            let mine = all.filter { $0.name == name }
            let p = folder.appendingPathComponent(name)
            let source = mine.compactMap(\.source).last ?? items.first { $0.name == name }?.source ?? ""
            let linkedNow = FileOps.isSymlink(p) && FileOps.readLink(p) == source
            if kind == .linkList {
                if linkedNow && mine.contains(where: { $0.step == .link }) {
                    changed.append(LinkListItem(name: name, source: source))
                }
            } else if mine.contains(where: { $0.step == .unlink }), !linkedNow {
                changed.append(LinkListItem(name: name, source: source))
            }
        }
        var r = record(env, slug: slug)
        if kind == .linkList {
            let made = Set(changed.map(\.name))
            r.links = r.links.filter { !made.contains($0.name) } + changed
        } else {
            let removed = gone(items, grokHome: grokHome).union(changed.map(\.name))
            r.links = r.links.filter { !removed.contains($0.name) }
        }
        r.on = on
        try? save(r, env, slug: slug)
        return changed
    }

    // MARK: Words (Copy.banned-clean)

    public static func addedNote(added: Int, leftAlone: Int) -> String {
        var parts: [String] = []
        if added > 0 {
            parts.append("Added \(added) shared agent\(added == 1 ? "" : "s").")
        }
        if leftAlone > 0 {
            parts.append("\(leftAlone) \(leftAlone == 1 ? "wasn't" : "weren't") added because Grok Build already has an agent with the same name.")
        }
        if added > 0 {
            parts.append("New Grok Build sessions use them.")
        }
        return parts.joined(separator: " ")
    }

    public static func removedNote(removed: Int, leftAlone: Int) -> String {
        var parts: [String] = []
        if removed > 0 { parts.append("Removed \(removed) shared agent\(removed == 1 ? "" : "s").") }
        if leftAlone > 0 {
            parts.append("\(leftAlone) \(leftAlone == 1 ? "was" : "were") left alone because \(leftAlone == 1 ? "it was" : "they were") changed outside the app.")
        }
        return parts.joined(separator: " ")
    }
}
