import Foundation
import Testing
@testable import ProfileKit

/// A throwaway home for running the real `claude` (plan §2.13). `HOME`, every `CLAUDE_CONFIG_DIR`, the app data folder
/// and every working folder are inside `root`, which is checked before every call and removed on deinit. Marketplaces
/// are local bare repos reached through a `url.insteadOf` rule in `root/.gitconfig`, so nothing goes to the network.
///
/// Accounts: the default (`root/.claude`, `root/.claude.json`), `b` (shares the default's `settings.json` through a
/// link) and `c` (its own settings, which list nothing). The default and `b` have added marketplace `m`.
final class RealPluginHome {
    struct Refused: Error, CustomStringConvertible { let description: String }

    static let m = "m"
    static let url = "https://fixture.invalid/market.git"
    static let basePATH = "/usr/bin:/bin:/usr/sbin:/sbin"
    /// Every account's `.claude.json` holds this server, which must survive every plugin command.
    static let keepServers: JSONValue = ["mcpServers": ["keep": ["type": "stdio", "command": "/usr/bin/true", "args": []]]]

    struct Plugin {
        var name: String
        /// The manifest's version; nil writes none.
        var version: String? = "1.0.0"
        var catalogVersion: String?
        var deps: [String]?
        var catalogDeps: [String]?
        var userConfig: [String: Any]?
        /// A source object (a pinned plugin in its own repo) instead of `./plugins/<name>`.
        var source: [String: Any]?
        var skill: String?
    }

    let root: URL
    let fx: PluginFixture
    let claudeBin: URL
    private(set) var pin = ""
    private(set) var plugins: [Plugin] = []
    /// Puts `root/shim` (a `git` that logs whether it got fd 3) first on the child's PATH.
    var shimOn = false

    var market: URL { root.appendingPathComponent("market") }
    var pinRepo: URL { root.appendingPathComponent("pinrepo") }
    var srv: URL { root.appendingPathComponent("srv") }
    var shimDir: URL { root.appendingPathComponent("shim") }
    var shimLog: URL { root.appendingPathComponent("shim.log") }
    var setupCwd: URL { root.appendingPathComponent("setup-cwd") }

    var env: PDEnvironment {
        var e = fx.env
        e.claudePath = claudeBin
        e.childPATH = (shimOn ? shimDir.path + ":" : "") + Self.basePATH
        return e
    }

    var cli: ClaudeCLI { ClaudeCLI(env: env) }

    init(enabled: [String: JSONValue], extra: [String: JSONValue] = [:]) throws {
        guard let bin = Self.findClaude() else { throw Refused(description: "No claude found. Set PD_CLAUDE to its path.") }
        claudeBin = bin
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pd-pinteg-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try FileOps.strictRealPath(tmp))
        fx = try PluginFixture(home: root)
        try checkRoot()
        for d in [setupCwd, srv, shimDir] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try fx.addAccount(nil)
        try fx.addAccount("b")
        try fx.addAccount("c", settings: .own)
        for n in Self.all { try fx.write(Self.keepServers, to: fx.configFile(n)) }
        try fx.writeText("[url \"file://\(srv.path)/\"]\n\tinsteadOf = https://fixture.invalid/\n", to: root.appendingPathComponent(".gitconfig"))
        try writeShim()

        try makePinRepo()
        plugins = [
            Plugin(name: "base"),
            Plugin(name: "depp", deps: ["depq"], catalogDeps: ["base"]),
            Plugin(name: "depq", deps: ["leaf"]),
            Plugin(name: "leaf"),
            Plugin(name: "opt", userConfig: [
                "region": ["type": "string", "title": "Region", "description": "Region", "required": true],
                "note": ["type": "string", "title": "Note", "description": "Note", "required": false],
            ]),
            Plugin(name: "ver", version: "1.5.0", catalogVersion: "2.0.0"),
            Plugin(name: "pin", source: ["source": "url", "url": "https://fixture.invalid/pin.git", "sha": pin]),
        ]
        try writeMarket()
        try git(["init", "-q", "-b", "main"], in: market)
        try commit("one", in: market)
        try git(["clone", "-q", "--bare", market.path, srv.appendingPathComponent("market.git").path], in: root)

        for n in [nil, "b"] as [String?] {
            let r = try claude(["plugin", "marketplace", "add", Self.url], in: n)
            guard r.ok else { throw Refused(description: "marketplace add in \(n ?? "default"): \(r.stdout) \(r.stderr)") }
        }
        try fx.setSettings(enabled: enabled, declared: [Self.m: PluginFixture.declaration(PluginFixture.git(Self.url))], extra: extra)
        guard FileOps.isSymlink(fx.settingsFile("b")) else { throw Refused(description: "b's settings.json stopped being a link") }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    static let all: [String?] = [nil, "b", "c"]
    static let sharing: [String?] = [nil, "b"]

    /// `PD_CLAUDE`, then this process's PATH, then `~/.local/bin/claude`.
    static func findClaude() -> URL? {
        let pi = ProcessInfo.processInfo.environment
        var candidates: [String] = []
        if let p = pi["PD_CLAUDE"], !p.isEmpty { candidates.append(p) }
        for dir in (pi["PATH"] ?? "").split(separator: ":") { candidates.append(String(dir) + "/claude") }
        candidates.append(NSHomeDirectory() + "/.local/bin/claude")
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    // MARK: Containment

    /// `root` is in the temporary folder, and it neither is nor holds the real home.
    func checkRoot() throws {
        let tmp = try FileOps.strictRealPath(FileManager.default.temporaryDirectory)
        let home = try FileOps.strictRealPath(URL(fileURLWithPath: NSHomeDirectory()))
        let r = root.path
        guard r.hasPrefix(tmp + "/") else { throw Refused(description: "\(r) isn't in the temporary folder \(tmp)") }
        guard r != home, !home.hasPrefix(r + "/") else { throw Refused(description: "\(r) is or holds the real home") }
    }

    /// The real path of the longest existing ancestor, plus the rest. `PDEnvironment` keeps the home in the `/var`
    /// form and `root` is in the `/private/var` form; this maps both to one, and follows any link on the way.
    static func canon(_ p: String) -> String {
        var url = URL(fileURLWithPath: p).standardizedFileURL
        var tail: [String] = []
        while true {
            if let r = realpath(url.path, nil) {
                defer { free(r) }
                return ([String(cString: r)] + tail.reversed()).joined(separator: "/")
            }
            if url.path == "/" { return p }
            tail.append(url.lastPathComponent)
            url.deleteLastPathComponent()
        }
    }

    func isInside(_ p: String) -> Bool { Self.canon(p).hasPrefix(Self.canon(root.path) + "/") }

    /// Everything a child could write to is inside `root`. Called before every `claude` and `pdctl` call.
    func checkContained() throws {
        try checkRoot()
        let e = env
        guard Self.canon(e.home.path) == Self.canon(root.path) else { throw Refused(description: "HOME is \(e.home.path)") }
        var paths = [e.appSupport.path, e.pluginCwd.path, e.pluginJournalFile.path, e.pluginPlansDir.path, setupCwd.path]
        for n in fx.accountNames {
            paths += [fx.folder(n).path, fx.configFile(n).path, fx.settingsFile(n).path]
            if let real = try? FileOps.strictRealPath(fx.settingsFile(n)) { paths.append(real) }
            let c = cli.childEnvironment(for: target(n))
            guard Self.canon(c["HOME"] ?? "/") == Self.canon(root.path) else { throw Refused(description: "a child's HOME is \(c["HOME"] ?? "unset")") }
            if let d = c["CLAUDE_CONFIG_DIR"] { paths.append(d) }
        }
        for p in paths where !isInside(p) { throw Refused(description: "\(p) is outside \(root.path)") }
    }

    func target(_ n: String?) -> ConfigTarget { n == nil ? .defaultProfile : .dir(fx.folder(n)) }

    // MARK: Running

    /// `claude` with Ornetic's child environment, for setup and for checking what Claude itself does.
    @discardableResult
    func claude(_ args: [String], in n: String?) throws -> ProcessResult {
        try checkContained()
        return try Subprocess.run(claudeBin.path, args, environment: cli.childEnvironment(for: target(n)), cwd: setupCwd.path, timeout: 180)
    }

    /// A plugin command the way Ornetic runs it (`ClaudeCLI.runPlugin`).
    @discardableResult
    func plugin(_ args: [String], in n: String?, lockFD: Int32? = nil) throws -> ProcessResult {
        try checkContained()
        return try cli.runPlugin(args, target: target(n), timeout: 180, lockFD: lockFD, onSpawn: nil)
    }

    struct Ctl {
        var status: Int32
        var out: [String]
        var err: [String]
        var text: String { (out + err).joined(separator: "\n") }
        var savedPlan: String? {
            out.first { $0.hasPrefix("Saved plan ") }.map { String($0.split(separator: " ")[2]) }
        }
    }

    final class Lines { var out: [String] = []; var err: [String] = [] }

    func pdctl(_ args: [String]) throws -> Ctl {
        try checkContained()
        let l = Lines()
        let ctl = PluginCtl(env: env, claude: cli, cache: FileDigestCache(), out: { l.out.append($0) }, err: { l.err.append($0) },
                            stdinReader: { nil })
        let status = ctl.run(args)
        return Ctl(status: status, out: l.out, err: l.err)
    }

    /// `pdctl plan plugins [--update] --save`, then `pdctl apply <id> --yes`.
    func planAndApply(update: Bool = false) throws -> (plan: Ctl, apply: Ctl, id: String) {
        let plan = try pdctl(["plan", "plugins", "--save"] + (update ? ["--update"] : []))
        guard plan.status == 0, let id = plan.savedPlan else { throw Refused(description: "no plan saved:\n\(plan.text)") }
        let apply = try pdctl(["apply", id, "--yes"])
        return (plan, apply, id)
    }

    // MARK: Git

    @discardableResult
    func git(_ args: [String], in dir: URL) throws -> String {
        let r = try Subprocess.run("/usr/bin/git", ["-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false"] + args,
                                   environment: ["HOME": root.path, "PATH": Self.basePATH, "GIT_CONFIG_NOSYSTEM": "1", "GIT_OPTIONAL_LOCKS": "0"],
                                   cwd: dir.path, timeout: 60)
        guard r.ok else { throw Refused(description: "git \(args.joined(separator: " ")): \(r.stderr)") }
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func commit(_ message: String, in dir: URL) throws {
        try git(["add", "-A"], in: dir)
        try git(["commit", "-q", "-m", message], in: dir)
    }

    var marketHead: String { (try? git(["rev-parse", "HEAD"], in: market)) ?? "" }

    /// Changes one catalog plugin and pushes it to the marketplace's repo.
    func change(_ name: String, _ edit: (inout Plugin) -> Void) throws {
        guard let i = plugins.firstIndex(where: { $0.name == name }) else { throw Refused(description: "no \(name)") }
        edit(&plugins[i])
        try writeMarket()
        try commit("change \(name)", in: market)
        try git(["push", "-q", srv.appendingPathComponent("market.git").path, "main"], in: market)
    }

    func writeMarket() throws {
        var entries: [[String: Any]] = []
        for p in plugins {
            var e: [String: Any] = ["name": p.name]
            if let s = p.source {
                e["source"] = s
            } else {
                e["source"] = "./plugins/\(p.name)"
                var manifest: [String: Any] = ["name": p.name]
                if let v = p.version { manifest["version"] = v }
                if let d = p.deps { manifest["dependencies"] = d }
                if let u = p.userConfig { manifest["userConfig"] = u }
                let dir = market.appendingPathComponent("plugins/\(p.name)")
                try writeJSON(manifest, to: dir.appendingPathComponent(".claude-plugin/plugin.json"))
                try fx.writeText(p.skill ?? "# \(p.name)\n", to: dir.appendingPathComponent("skills/\(p.name)/SKILL.md"))
            }
            if let v = p.catalogVersion { e["version"] = v }
            if let d = p.catalogDeps { e["dependencies"] = d }
            entries.append(e)
        }
        try writeJSON(["name": Self.m, "owner": ["name": "Fixture"], "plugins": entries],
                      to: market.appendingPathComponent(".claude-plugin/marketplace.json"))
    }

    /// `pin` lives in its own repo: 3.0.0 at the pinned commit, 3.1.0 after it.
    func makePinRepo() throws {
        let manifest = pinRepo.appendingPathComponent(".claude-plugin/plugin.json")
        try fx.writeText("# pin\n", to: pinRepo.appendingPathComponent("skills/pin/SKILL.md"))
        try writeJSON(["name": "pin", "version": "3.0.0"], to: manifest)
        try git(["init", "-q", "-b", "main"], in: pinRepo)
        try commit("pin 3.0.0", in: pinRepo)
        pin = try git(["rev-parse", "HEAD"], in: pinRepo)
        try writeJSON(["name": "pin", "version": "3.1.0"], to: manifest)
        try commit("pin 3.1.0", in: pinRepo)
        try git(["clone", "-q", "--bare", pinRepo.path, srv.appendingPathComponent("pin.git").path], in: root)
    }

    func writeJSON(_ o: Any, to url: URL) throws {
        let d = try JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try d.write(to: url)
    }

    // MARK: The fd 3 shim

    func writeShim() throws {
        let log = shimLog.path
        let script = """
            #!/bin/sh
            if [ -e /dev/fd/3 ]; then echo fd3 >> '\(log)'; else echo nofd3 >> '\(log)'; fi
            exec /usr/bin/git "$@"

            """
        let u = shimDir.appendingPathComponent("git")
        try fx.writeText(script, to: u)
        chmod(u.path, 0o755)
    }

    var shimLines: [String] { ((try? String(contentsOf: shimLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    func clearShimLog() { try? FileManager.default.removeItem(at: shimLog) }

    /// The shim logs `fd3` when it does get fd 3, so a log of only `nofd3` means something.
    func shimSeesFD3() throws -> Bool {
        clearShimLog()
        defer { clearShimLog() }
        guard let lock = AppLock.acquire(env, deadline: 5).lock else { return false }
        defer { lock.release() }
        _ = try Subprocess.run(shimDir.appendingPathComponent("git").path, ["--version"], environment: ["PATH": Self.basePATH],
                               cwd: setupCwd.path, timeout: 30, inheritFD: lock.fd)
        return shimLines == ["fd3"]
    }

    // MARK: Reading what Claude wrote (independently of Ornetic's readers)

    func data(_ path: String) -> Data? { FileManager.default.contents(atPath: path) }
    func data(_ url: URL) -> Data? { data(url.path) }

    func json(_ url: URL) -> [String: Any] {
        guard let d = data(url), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }

    func installedFile(_ n: String?) -> URL { fx.pluginsDir(n).appendingPathComponent("installed_plugins.json") }
    func knownFile(_ n: String?) -> URL { fx.pluginsDir(n).appendingPathComponent("known_marketplaces.json") }

    func records(_ n: String?) -> [String: [[String: Any]]] {
        (json(installedFile(n))["plugins"] as? [String: [[String: Any]]]) ?? [:]
    }

    func userRecord(_ id: String, in n: String?) -> [String: Any]? {
        records(n)[id]?.first { $0["scope"] as? String == "user" }
    }

    /// One plugin's records, re-encoded with sorted keys.
    func recordData(_ id: String, in n: String?) -> Data? {
        records(n)[id].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
    }

    func editInstalled(_ n: String?, _ edit: (inout [String: Any]) -> Void) throws {
        var o = json(installedFile(n))
        var plugins = (o["plugins"] as? [String: Any]) ?? [:]
        edit(&plugins)
        o["plugins"] = plugins
        try writeJSON(o, to: installedFile(n))
    }

    var settings: [String: Any] { json(fx.sharedSettings) }
    var enabled: [String: Any] { (settings["enabledPlugins"] as? [String: Any]) ?? [:] }

    /// One settings key, re-encoded with sorted keys, for before/after comparisons.
    func settingsValue(_ key: String) -> Data? {
        settings[key].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .fragmentsAllowed]) }
    }

    /// Top-level keys of an account's `.claude.json`.
    func configKeys(_ n: String?) -> [String: JSONValue] {
        data(fx.configFile(n)).flatMap { try? JSONValue.parse($0) }?.objectValue ?? [:]
    }

    static func changedKeys(_ a: [String: JSONValue], _ b: [String: JSONValue]) -> Set<String> {
        Set(a.keys).union(b.keys).filter { a[$0] != b[$0] }
    }

    /// Every file and link under `dir`, by relative path: contents, or the link's target.
    func tree(_ dir: URL) -> [String: Data] {
        var out: [String: Data] = [:]
        guard let e = FileManager.default.enumerator(atPath: dir.path) else { return out }
        for case let rel as String in e {
            let p = dir.path + "/" + rel
            if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: p) {
                out[rel] = Data(("link:" + dest).utf8)
            } else if !FileOps.isDirectory(URL(fileURLWithPath: p)) {
                out[rel] = data(p) ?? Data()
            }
        }
        return out
    }

    /// Files under `dir` whose bytes contain `needle`.
    func files(under dir: URL, containing needle: String) -> [String] {
        let n = Data(needle.utf8)
        return tree(dir).filter { $0.value.range(of: n) != nil }.map(\.key).sorted()
    }

    func inode(_ url: URL) -> UInt64? {
        var st = stat()
        return lstat(url.path, &st) == 0 ? UInt64(st.st_ino) : nil
    }

    // MARK: What Ornetic reads

    func drift() -> PluginDriftReport {
        let e = env
        return PluginDrift.compute(PluginWorld.read(e),
                                   context: .current(prefs: PluginPrefs.load(e), history: PluginHistory.load(e), cliVersion: cli.version()),
                                   cache: FileDigestCache())
    }

    func pair(_ id: String, in n: String?) -> PairState? {
        let dir = Self.canon(fx.folder(n).path)
        return drift().groups.flatMap(\.members)
            .first { $0.member.accounts.contains { Self.canon($0.dir.path) == dir } }?
            .pair(PluginID.of(id))
    }

    static func result(_ r: ProcessResult, _ id: String, update: Bool) -> PluginWire.InstallResult? {
        guard case .result(let x) = PluginWire.parseInstallResult(stdout: Data(r.stdout.utf8), expected: PluginID.of(id), update: update) else { return nil }
        return x
    }

    // MARK: Invariants after every run

    /// Ornetic's working folder is empty, `b` still links to the shared settings, no options appeared, and every
    /// account kept its MCP server.
    func checkInvariants(optionsExpected: Bool = false, sourceLocation: SourceLocation = #_sourceLocation) {
        let cwd = (try? FileManager.default.contentsOfDirectory(atPath: env.pluginCwd.path)) ?? []
        #expect(cwd.isEmpty, "plugin-cwd holds \(cwd)", sourceLocation: sourceLocation)
        #expect(FileOps.isSymlink(fx.settingsFile("b")), "b's settings.json is no longer a link", sourceLocation: sourceLocation)
        #expect((try? FileOps.strictRealPath(fx.settingsFile("b"))) == fx.sharedSettings.path, sourceLocation: sourceLocation)
        if !optionsExpected {
            #expect(settings["pluginConfigs"] == nil, "options appeared in settings", sourceLocation: sourceLocation)
        }
        for n in Self.all {
            #expect(configKeys(n)["mcpServers"] == Self.keepServers["mcpServers"], "\(n ?? "default") lost its MCP server", sourceLocation: sourceLocation)
        }
    }
}
