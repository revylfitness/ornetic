import Foundation

/// Notices when Claude Code (or anything else) changes the files Ornetic reads, so the
/// app can rescan by itself.
///
/// It polls modification times of a small, known set of files every few seconds instead of
/// using FSEvents: the default profile's `~/.claude.json` sits directly in the home folder,
/// and FSEvents can only watch it by watching all of `$HOME` recursively, which is far
/// noisier and costlier than a few hundred `lstat` calls.
public final class ChangeWatcher: @unchecked Sendable {
    public typealias Fingerprint = [String: Date]

    private let queue = DispatchQueue(label: "dev.local.profiledeck.watch", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var interval: TimeInterval = 2
    private var last: Fingerprint = [:]
    /// When the first change not yet reported was seen, and the newest one.
    private var firstChange: Date?
    private var lastChange: Date?
    private let files: @Sendable () -> [URL]
    private let onChange: @Sendable () -> Void
    private let settle: TimeInterval
    private let clock: @Sendable () -> Date

    /// - Parameters:
    ///   - files: the files to watch, re-evaluated each tick (profiles come and go).
    ///   - settle: wait this long after the last change before reporting, so a burst of writes
    ///     (Claude Code rewrites `.claude.json` often) causes one rescan.
    ///   - clock: the time now (tests move it by hand).
    public init(files: @escaping @Sendable () -> [URL], settle: TimeInterval = 1.5, clock: @escaping @Sendable () -> Date = { Date() },
                onChange: @escaping @Sendable () -> Void) {
        self.files = files
        self.settle = settle
        self.clock = clock
        self.onChange = onChange
    }

    public func start(interval: TimeInterval = 2) {
        queue.async { [self] in
            self.interval = interval
            last = Self.fingerprint(files())
            schedule()
        }
    }

    public func stop() { queue.async { [self] in timer?.cancel(); timer = nil } }

    /// Checks every `seconds` from now on: 2 while a window is open, 15 while the app is only in the menu bar.
    public func setInterval(_ seconds: TimeInterval) {
        queue.async { [self] in
            guard seconds != interval else { return }
            interval = seconds
            if timer != nil { schedule() }
        }
    }

    /// Checks at once (the menu opening) and reports a change without waiting for it to settle.
    public func checkNow() { queue.async { [self] in tick(urgent: true) } }

    /// Takes what's on disk now as seen. Call it just before a rescan reads the files, and wait for it: a change
    /// made while the rescan runs then still shows up at the next check. (Taken after the rescan, it was lost.)
    public func rebase() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                last = Self.fingerprint(files())
                firstChange = nil
                lastChange = nil
                done.resume()
            }
        }
    }

    private func schedule() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        // About 10% leeway lets macOS group the wake-ups with others.
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(interval * 100)))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    /// One check. A change is reported at a later check that finds the files quiet for `settle`, or at the latest two
    /// intervals after it was first seen: Claude Code can rewrite `.claude.json` so often that a quiet spell never comes.
    func tick(urgent: Bool = false) {
        let now = clock()
        let seen = Self.fingerprint(files())
        let changed = seen != last
        if changed {
            last = seen
            if firstChange == nil { firstChange = now }
            lastChange = now
        }
        guard let first = firstChange, let latest = lastChange else { return }
        let quiet = !changed && now.timeIntervalSince(latest) >= settle
        guard urgent || quiet || now.timeIntervalSince(first) >= 2 * interval else { return }
        firstChange = nil
        lastChange = nil
        onChange()
    }

    /// What to watch right now. Reading only: the account list isn't saved from here, so a check can never race a
    /// rename or a removal.
    public static func currentFiles(_ env: PDEnvironment) -> [URL] {
        var reg = Registry.load(env)
        return watchedFiles(env: env, identities: ProfileScanner.scan(env, registry: &reg, save: false))
    }

    /// Modification dates (or absence, as `.distantPast`) for each file. The home folder's
    /// Claude profile folder list is folded in so new or deleted profiles count as changes.
    public static func fingerprint(_ urls: [URL]) -> Fingerprint {
        var f: Fingerprint = [:]
        for u in urls { f[u.path] = FileOps.modificationDate(u) ?? .distantPast }
        return f
    }

    /// Everything worth watching for the scanned identities.
    public static func watchedFiles(env: PDEnvironment, identities: [Identity]) -> [URL] {
        // Plugin sync's own files: what the coordinator ran, the switches, and plans another copy saved.
        let codexStore = CPStore(env: env)
        let grokStore = GPStore(env: env)
        var urls: [URL] = [env.catalogFile, env.registryFile, env.linksFile,
                           env.pluginJournalFile, env.pluginPrefsFile, env.pluginPlansDir,
                           codexStore.plans, codexStore.journal, codexStore.journalHead,
                           env.appSupport.appendingPathComponent("codex-plugin-prefs.json"),
                           grokStore.plans, grokStore.journal, grokStore.journalHead,
                           env.appSupport.appendingPathComponent("grok-plugin-prefs.json")]
        for i in identities {
            urls.append(i.configFile(home: env.home))
            if i.isCodex {
                // Codex: its config.toml, its instructions files and the skill links the app made. Never a walk of
                // its skills folder.
                urls.append(i.dir)
                if let home = try? CPFiles.canonical(i.dir), let config = try? CPConfig(home) {
                    func watch(_ relative: String) {
                        if let path = try? CPFiles.path(home, relative) { urls.append(path) }
                    }
                    watch(".tmp/marketplaces")
                    watch("plugins/cache")
                    for market in config.markets.keys {
                        let base = ".tmp/marketplaces/" + market
                        for rel in [base, base + "/.git/HEAD", base + "/.git/packed-refs", base + "/.git/refs/heads", "plugins/cache/" + market] {
                            watch(rel)
                        }
                        if let head = try? CPFiles.path(home, base + "/.git/HEAD"), let data = try? CPFiles.data(head, limit: 1024) {
                            let ref = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                            if ref.hasPrefix("ref: "), let rel = CPFiles.safeRelative(String(ref.dropFirst(5))) { watch(base + "/.git/" + rel) }
                        }
                    }
                    for id in config.plugins.keys.compactMap(PluginID.init) {
                        watch("plugins/cache/" + id.marketplace + "/" + id.name)
                    }
                }
                urls.append(i.dir.appendingPathComponent(CodexSkills.instructions))
                urls.append(i.dir.appendingPathComponent(CodexSkills.otherInstructions))
                urls.append(CodexSkills.recordFile(env, slug: i.slug))
                let skills = CodexSkills.skillsFolder(codexHome: i.dir)
                for l in CodexSkills.record(env, slug: i.slug).links where CodexSkills.validName(l.name) {
                    urls.append(skills.appendingPathComponent(l.name))
                }
                continue
            }
            if i.isGrok {
                urls.append(i.dir)
                urls.append(i.dir.appendingPathComponent(CodexSkills.instructions))
                urls.append(i.dir.appendingPathComponent(CodexSkills.sharedInstructions))
                urls.append(i.dir.appendingPathComponent("installed-plugins/registry.json"))
                urls.append(i.dir.appendingPathComponent("plugins"))
                urls.append(i.dir.appendingPathComponent("marketplace-cache"))
                urls.append(i.dir.appendingPathComponent("agents"))
                urls.append(CodexSkills.recordFile(env, slug: i.slug, tool: .grok))
                let skills = CodexSkills.skillsFolder(codexHome: i.dir)
                for l in CodexSkills.record(env, slug: i.slug, tool: .grok).links where CodexSkills.validName(l.name) {
                    urls.append(skills.appendingPathComponent(l.name))
                }
                urls.append(GrokAgents.recordFile(env, slug: i.slug))
                let agents = GrokAgents.agentsFolder(grokHome: i.dir)
                for l in GrokAgents.record(env, slug: i.slug).links where GrokAgents.validFileName(l.name) {
                    urls.append(agents.appendingPathComponent(l.name))
                }
                continue
            }
            if i.isAntigravity {
                urls.append(i.dir)
                urls.append(i.dir.appendingPathComponent("config.json"))
                urls.append(i.dir.appendingPathComponent("plugins"))
                urls.append(CodexSkills.recordFile(env, slug: i.slug, tool: .antigravity))
                let skills = CodexSkills.skillsFolder(codexHome: i.dir)
                for l in CodexSkills.record(env, slug: i.slug, tool: .antigravity).links where CodexSkills.validName(l.name) {
                    urls.append(skills.appendingPathComponent(l.name))
                }
                continue
            }
            let settings = i.dir.appendingPathComponent("settings.json")
            urls.append(settings)
            // A linked settings file changes at its real path, which may be outside every account.
            let real = FileOps.realPath(settings)
            if real != FileOps.realPath(i.dir) + "/settings.json" { urls.append(URL(fileURLWithPath: real)) }
            urls.append(i.dir.appendingPathComponent("plugins/installed_plugins.json"))
            urls.append(i.dir.appendingPathComponent("plugins/known_marketplaces.json"))
        }
        // Shared files and the entries of the shared folders drive the shared pages. Two levels deep (a skill's
        // folder and its SKILL.md), never a full walk: one skill's own node_modules once made every check take
        // seconds. Deeper edits show up on the next refresh. Each real folder is listed once, however many
        // accounts link to it.
        var listed = Set<String>()
        for folder in [LinkConfig.load(env).source] + identities.filter(\.isClaude).map(\.dir) {
            for item in LinkItem.all where item.standard {
                let url = folder.appendingPathComponent(item.name)
                urls.append(url)
                guard item.isDirectory else { continue }
                let real = FileOps.realPath(url)
                guard listed.insert(real).inserted else { continue }
                urls.append(URL(fileURLWithPath: real))
                urls.append(contentsOf: entries(real))
            }
        }
        // New profile folders: represent the candidate list as fake paths so adds/removes change the fingerprint.
        for c in ProfileScanner.candidateFolders(home: env.home) { urls.append(c) }
        for c in ProfileScanner.grokCandidateFolders(home: env.home) { urls.append(c) }
        urls.append(env.defaultGrokHome)
        var seen = Set<String>()
        return urls.filter { seen.insert($0.path).inserted }
    }

    /// The most entries watched in one shared folder, both levels together. Past it the second level is dropped,
    /// and past it at the top level the folder is watched by its own time alone (which still changes when an
    /// entry is added, removed or renamed). Reading stops at the ceiling, so a huge folder is never listed in full.
    static let entryCeiling = 2000

    /// A shared folder's visible entries, plus what's directly inside each entry that is a real folder (links
    /// inside aren't followed).
    static func entries(_ path: String) -> [URL] {
        guard let top = visibleEntries(path, limit: entryCeiling) else { return [] }
        var all = top
        for entry in top where isRealFolder(entry.path) {
            guard let inner = visibleEntries(entry.path, limit: entryCeiling - all.count) else { return top }
            all.append(contentsOf: inner)
        }
        return all
    }

    /// Up to `limit` visible entries, or nil if there are more. An unreadable folder has none.
    private static func visibleEntries(_ path: String, limit: Int) -> [URL]? {
        guard let dir = opendir(path) else { return [] }
        defer { closedir(dir) }
        let base = URL(fileURLWithPath: path, isDirectory: true)
        var found: [URL] = []
        while let entry = readdir(dir) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name.hasPrefix(".") { continue }
            if found.count == limit { return nil }
            found.append(base.appendingPathComponent(name))
        }
        return found
    }

    private static func isRealFolder(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }
}
