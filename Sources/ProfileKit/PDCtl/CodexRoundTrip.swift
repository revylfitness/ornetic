import Foundation

/// `pdctl codex-roundtrip <codex-home> [--support <folder>]`, left out of the usage list: the live check of a Codex
/// settings file. It adds a turned-off server named `pd-check` (`/usr/bin/true`), removes it, undoes the remove,
/// then undoes the add, each as a saved change through the same executor, backups and Codex check the app uses,
/// and compares the file with how it started. It prints only sha256 fingerprints and modes, never the file's text.
/// With `--support`, the changes, backups and History go in that folder instead of Ornetic's own.
public struct CodexRoundTrip {
    public static let serverName = "pd-check"
    static let definition: JSONValue = .object(["command": .string("/usr/bin/true")])

    var env: PDEnvironment
    var runner: ClaudeRunning
    var check: CodexChecking
    var out: (String) -> Void
    /// Tests: runs on each backend the executor makes, with the step number (stand-ins for another app).
    var configure: (CodexBackend, Int) -> Void = { _, _ in }
    /// Tests: runs just before each step's start check (another app writing between steps).
    var beforeStep: (Int) -> Void = { _ in }

    public init(env: PDEnvironment, runner: ClaudeRunning, check: CodexChecking? = nil, out: @escaping (String) -> Void) {
        self.env = env
        self.runner = runner
        self.check = check ?? CodexCheck(env: env)
        self.out = out
    }

    struct Fingerprint: Equatable {
        var sha: String
        var mode: Int
        init(_ file: URL) {
            sha = Hashing.fileSHA256(file) ?? "none"
            mode = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1
        }
        var text: String { "sha256 \(sha)  mode \(String(format: "%04o", mode))" }
    }

    /// The Codex account for `home` as the app knows it, so the steps show under its name in History; a folder
    /// the app doesn't list (a throwaway copy) gets a stand-in.
    static func identity(for home: URL, env: PDEnvironment) -> Identity {
        var reg = Registry.load(env)
        let path = home.standardizedFileURL.resolvingSymlinksInPath().path
        if let i = ProfileScanner.scan(env, registry: &reg).first(where: { $0.isCodex && $0.dir.standardizedFileURL.resolvingSymlinksInPath().path == path }) {
            return i
        }
        return Identity(slug: "codex-check", dir: home, isDefault: false, displayName: "Codex (check)", tool: .codex)
    }

    public func run(home given: URL) -> Int32 {
        let home = given.standardizedFileURL
        let file = home.appendingPathComponent("config.toml")
        let name = Self.serverName
        guard FileOps.isDirectory(home), FileOps.exists(file) else { out("There's no config.toml in \(home.path). Nothing changed."); return 2 }
        let identity = Self.identity(for: home, env: env)
        let check = self.check, env = self.env, configure = self.configure, beforeStep = self.beforeStep
        var step = 0
        var made: [CodexBackend] = []
        let ex = PlanExecutor(env: env, runner: runner, identities: [identity])
        ex.codexCheck = check
        ex.makeBackend = { i in
            let b = CodexBackend(env: env, check: check, identity: i)
            b.addsTurnedOff = true
            configure(b, step)
            made.append(b)
            return b
        }

        let first = ex.backend(for: identity).read()
        if case .unreadable(let why) = first.status { out("Couldn't read config.toml: \(why). Nothing changed."); return 1 }
        guard first.codex[name] == nil, first.mcpServers[name] == nil else {
            out("\(name) is already in config.toml. Nothing changed."); return 1
        }
        let before = Fingerprint(file)
        out("Before   \(before.text)")
        do {
            try env.ensureAppDirs()
            try BackupStore.ensureInitialSnapshot(env, identities: [identity])
        } catch {
            out("Couldn't make Ornetic's folders: \(error.localizedDescription). Nothing changed."); return 1
        }

        /// Applies one step; false (and why) when it didn't finish cleanly or another app wrote the file before or during it.
        var last = before
        func run(_ n: Int, _ what: String, _ plan: inout ChangePlan) -> Bool {
            step = n
            beforeStep(n)
            guard Fingerprint(file) == last else {
                out("\(n). Another app changed config.toml before this step. Stopped.")
                return false
            }
            made = []
            let r = ex.apply(&plan)
            let now = Fingerprint(file)
            last = now
            if r.results.isEmpty || r.results.contains(where: { $0.status != .done }) {
                let why = r.error ?? r.results.first { $0.status != .done }?.message ?? "nothing was done"
                out("\(n). \(what): stopped. \(why)")
                out("         \(now.text)")
                return false
            }
            if made.contains(where: { $0.races > 0 }) || r.results.contains(where: { $0.message == CodexWords.alsoChanged }) {
                out("\(n). \(what), but another app wrote config.toml during this step. Stopped.")
                out("         \(now.text)")
                return false
            }
            out("\(n). \(what)")
            out("         \(now.text)")
            return true
        }
        func undo(_ p: ChangePlan) -> ChangePlan? {
            if let why = ex.undoBlocker(for: p) { out("Can't undo “\(p.title)”: \(why)"); return nil }
            guard var u = ex.undoPlan(for: p) else { out("There's nothing to undo in “\(p.title)”."); return nil }
            u.title = "Undo “\(p.title)”"
            return u
        }
        func leftOver() -> Int32 {
            if ex.backend(for: identity).read().mcpServers[name] != nil {
                out("\(name) is still in config.toml, turned off. Each step that finished is in History and can be undone there.")
            }
            return 1
        }

        var add = ChangePlan(title: "Add \(name) (check)", ops: [PlanOp(kind: .mcpAdd, identitySlug: identity.slug, name: name, newDef: Self.definition)])
        guard run(1, "Added \(name), turned off", &add) else { return leftOver() }
        let added = ex.backend(for: identity).read().mcpServers[name]
        var remove = ChangePlan(title: "Remove \(name) (check)",
                                ops: [PlanOp(kind: .mcpRemove, identitySlug: identity.slug, name: name, oldDef: added)])
        guard run(2, "Removed \(name)", &remove) else { return leftOver() }
        guard var undoRemove = undo(remove), run(3, "Undid the remove", &undoRemove) else { return leftOver() }
        guard var undoAdd = undo(add), run(4, "Undid the add", &undoAdd) else { return leftOver() }

        let after = Fingerprint(file)
        guard after == before else { out("config.toml isn't the same as before."); return 1 }
        out("Same bytes and mode as before.")
        return 0
    }
}
