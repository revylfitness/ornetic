import Darwin
import Foundation
import Security

/// The only process boundary for Codex plugins. All commands take typed, previously validated selectors.
struct CodexPluginCLI: Sendable {
    static let qualifiedSHA = "f30a99714dc984876864239ef60563949b1e21421a7c9180422f51fd39186bc6"
    struct Operation: Sendable {
        var action: CodexPluginAction
        var market: String
        var plugin: String
        var remote: CPRemote
    }
    enum Access {
        case inspect, scratch
        case apply(Operation)
        case fetch
    }
    static let gitPath = [
        "/Applications/Xcode.app/Contents/Developer/usr/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git",
    ].first { FileManager.default.isExecutableFile(atPath: $0) }
    let protectedHomes: [String]
    let helperDigest: String
    let originalBinary: URL
    let binary: URL
    let supervisor: URL
    let area: URL
    /// Test injection is in-process only; no environment variable or CLI argument can redirect a production source.
    var fixtureOrigins: [String: URL] = [:]
    static func findSupervisor() -> URL? {
        guard let exe = Bundle.main.executableURL else { return nil }
        let bin = exe.resolvingSymlinksInPath().deletingLastPathComponent()
        return [
            bin.deletingLastPathComponent().appendingPathComponent("Library/Helpers/OrneticPluginSupervisor"),
            bin.appendingPathComponent("OrneticPluginSupervisor"),
        ].first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
    init(env: PDEnvironment, area: URL, helper: URL? = nil, fixture: [String: URL] = [:], protecting: [URL] = []) throws {
        guard let cmd = env.codexCommand ?? CodexLocator.locate(home: env.home, path: env.childPATH).command,
            let h = helper ?? Self.findSupervisor()
        else { throw CPError.refused("The qualified Codex command or Ornetic helper is unavailable.") }
        protectedHomes = try Array(Set(protecting.map { try CPFiles.canonical($0).path }))
        let original = try CPFiles.canonical(cmd)
        originalBinary = original
        supervisor = try CPFiles.canonical(h)
        self.area = try CPFiles.canonical(area)
        fixtureOrigins = try fixture.mapValues(CPFiles.canonical)
        try cpRequire(
            Hashing.fileSHA256(original) == Self.qualifiedSHA, "This Codex build has not been qualified for plugin changes.")
        if protectedHomes.contains(where: { original.path.hasPrefix($0 + "/") }) {
            // Some standalone distributions live inside a member. Only copy the known executable, so
            // discovery and rehearsal can run with all member trees denied.
            let dir = try CPFiles.path(self.area, "runtime")
            try FileOps.ensureDirectory(dir)
            let copy = try CPFiles.path(dir, "codex")
            if try CPFiles.info(copy) == nil {
                try cpRequire(
                    try CPFiles.info(self.area.deletingLastPathComponent().appendingPathComponent("plan.json")) == nil,
                    "The sealed Codex executable is missing.")
                try FileManager.default.copyItem(at: original, to: copy)
            }
            binary = copy
        } else {
            binary = original
        }
        func signer(_ url: URL) throws -> [String: Any] {
            var code: SecStaticCode?
            var info: CFDictionary?
            try cpRequire(
                SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, "Cannot identify the signed helper.")
            guard let code else { throw CPError.refused("The signed helper is unavailable.") }
            try cpRequire(
                SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess
                    && SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                        == errSecSuccess,
                "The helper signature is invalid.")
            return info as? [String: Any] ?? [:]
        }
        let helperInfo = try signer(supervisor)
        if Bundle.main.bundleURL.pathExtension == "app", let exe = Bundle.main.executableURL,
            let id = Bundle.main.bundleIdentifier
        {
            let appInfo = try signer(exe)
            try cpRequire(
                helperInfo[kSecCodeInfoIdentifier as String] as? String == id + ".plugin-supervisor"
                    && (helperInfo[kSecCodeInfoTeamIdentifier as String] as? String)
                        == (appInfo[kSecCodeInfoTeamIdentifier as String] as? String),
                "The helper does not belong to this Ornetic build.")
        }
        guard let digest = Hashing.fileSHA256(supervisor) else { throw CPError.refused("Could not verify the supervisor.") }
        helperDigest = digest
        try cpRequire(
            binary == original || Hashing.fileSHA256(binary) == Self.qualifiedSHA,
            "This Codex build has not been qualified for plugin changes.")
        for d in ["env", "work", "tmp", "version"] { try FileOps.ensureDirectory(CPFiles.path(self.area, d)) }
        let privateHome = try CPFiles.path(self.area, "env")
        for path in CPFiles.manifests {
            try cpRequire(try CPFiles.info(CPFiles.path(privateHome, path)) == nil, "Private discovery context changed.")
        }
        try cpRequire(
            try CPFiles.children(self.area.appendingPathComponent("work")).isEmpty,
            "The helper working directory is not empty.")
    }
    private func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    func profile(home: URL, access: Access, reads: [URL]) throws -> String {
        let system = [
            "/usr/bin", "/usr/lib", "/usr/libexec", "/usr/share", "/usr/sbin", "/bin", "/sbin", "/System/Library",
            "/System/Cryptexes", "/System/Volumes/Preboot", "/Library/Apple", "/Library/Developer",
            "/Applications/Xcode.app/Contents/Developer", "/private/var/db/dyld", "/private/var/db/timezone", "/dev",
        ]
        func rule(_ op: String, _ kind: String, _ urls: [String]) -> String {
            urls.isEmpty ? "" : "(allow \(op) " + urls.map { "(\(kind) \(quote($0)))" }.joined(separator: " ") + ")\n"
        }
        let privateArea = area.path
        var p =
            "(version 1)\n(allow default)\n(deny file-read* file-write* process-exec* network* appleevent-send)\n(deny mach-lookup (global-name \"com.apple.securityd\") (global-name \"com.apple.security.agent\"))\n"
        p += rule("file-read*", "subpath", system + [privateArea])
        p += rule(
            "file-read*", "literal",
            [
                "/", binary.path, "/private/etc/hosts", "/private/etc/resolv.conf", "/private/etc/services",
                "/private/etc/ssl/cert.pem", "/dev/null",
            ])
        p += rule(
            "file-write*", "subpath", [area.appendingPathComponent("tmp").path, area.appendingPathComponent("env").path])
        p += rule("file-write*", "literal", ["/dev/null"])
        p += rule(
            "process-exec*", "literal",
            [binary.path, "/usr/bin/git", "/usr/bin/xcrun", "/bin/sh", "/bin/bash", "/usr/bin/uname", "/usr/bin/sw_vers"])
        p +=
            "(allow process-exec* (regex #\"^/(Applications/Xcode[.]app/Contents/Developer|Library/Developer/CommandLineTools)/usr/(bin/(git|xcrun)|libexec/git-core/git([-a-z0-9]+)?)$\"))\n"
        var ancestors = Set<String>()
        for u in [area, home, binary] + reads {
            var x = u
            while x.path != "/" && !x.path.isEmpty {
                ancestors.insert(x.path)
                x.deleteLastPathComponent()
            }
        }
        p += rule(
            "file-read-metadata", "literal",
            Array(ancestors) + [
                "/", "/etc", "/tmp", "/var", home.appendingPathComponent(".tmp").path,
                home.appendingPathComponent("plugins").path,
            ])
        p += rule("file-read*", "subpath", reads.map(\.path))
        switch access {
        case .fetch:
            p += rule("file-write*", "subpath", [privateArea])
            if fixtureOrigins.isEmpty {
                p +=
                    "(allow network-outbound (remote tcp \"*:443\") (remote udp \"*:53\") (remote tcp \"*:53\"))\n(allow system-socket)\n"
            } else {
                p += rule("file-read*", "subpath", fixtureOrigins.values.map(\.path))
            }
        case .scratch:
            try cpRequire(home.path.hasPrefix(privateArea + "/"), "Rehearsal must be private.")
            p += rule("file-write*", "subpath", [privateArea])
        case .inspect, .apply:
            try cpRequire(
                !privateArea.hasPrefix(home.path + "/") && !home.path.hasPrefix(privateArea + "/")
                    && privateArea != home.path, "Staging overlaps the account.")
            p += rule("file-read*", "literal", [home.appendingPathComponent("config.toml").path, home.path])
            p += rule(
                "file-read*", "subpath", [".tmp/marketplaces", "plugins/cache"].map { home.appendingPathComponent($0).path })
            if case .apply(let op) = access {
                var names = ["tmp/arg0-macos"]
                var dirnames = ["tmp", ".tmp", ".tmp/marketplaces"]
                if op.action != .install && op.action != .installAnyway {
                    names += [".tmp/.staging", ".tmp/marketplaces/.staging", ".tmp/marketplaces/" + op.market]
                }
                if op.action != .addMarketplace {
                    dirnames += ["plugins", "plugins/cache", "plugins/cache/" + op.market]
                    names += [
                        "plugins/.marketplace-plugin-source-staging",
                        op.action == .updateMarketplace
                            ? "plugins/cache/" + op.market : "plugins/cache/" + op.market + "/" + op.plugin,
                    ]
                }
                p += rule("file-read* file-write*", "subpath", names.map { home.appendingPathComponent($0).path })
                p += rule(
                    "file-read* file-write*", "literal",
                    (dirnames + [
                        ".tmp/.staging.lock", ".tmp/.staging-cleanup.lock", ".tmp/marketplaces/.staging.lock",
                        ".tmp/marketplaces/.staging-cleanup.lock",
                    ]).map { home.appendingPathComponent($0).path })
                try cpRequire(
                    home.path.unicodeScalars.allSatisfy {
                        CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._ -")).contains($0)
                    }, "This account path cannot be confined for an atomic change.")
                if op.action == .install || op.action == .installAnyway {
                    let cache =
                        home.path.replacingOccurrences(of: ".", with: "[.]") + "/plugins/cache/"
                        + op.market.replacingOccurrences(of: ".", with: "[.]")
                    let rx = "^" + cache + "/plugin-install-" + String(repeating: "[A-Za-z0-9]", count: 6) + "(/.*)?$"
                    p += "(allow file-read* file-write* (regex #\(quote(rx))))\n"
                }
                if op.action == .updateMarketplace {
                    let rx =
                        "^" + home.path.replacingOccurrences(of: ".", with: "[.]")
                        + "/[.]tmp/marketplaces/marketplace-backup-" + String(repeating: "[A-Za-z0-9]", count: 6) + "(/.*)?$"
                    p += "(allow file-read* file-write* (regex #\(quote(rx))))\n"
                } else {
                    p += rule("file-write*", "literal", [home.appendingPathComponent("config.toml").path])
                    let rx =
                        "^" + home.path.replacingOccurrences(of: ".", with: "[.]") + "/[.]tmp"
                        + String(repeating: "[A-Za-z0-9]", count: 6) + "$"
                    p += "(allow file-read* file-write* (regex #\(quote(rx))))\n"
                }
            }
        }
        let excluded: [String]
        switch access {
        case .fetch, .scratch: excluded = protectedHomes
        case .inspect, .apply:
            try cpRequire(
                !system.contains(where: { home.path == $0 || home.path.hasPrefix($0 + "/") }),
                "An account under a system tool directory cannot be confined.")
            excluded = protectedHomes.filter { $0 != home.path }
        }
        if !excluded.isEmpty {
            p +=
                "(deny file-read* file-write* " + excluded.map { "(subpath " + quote($0) + ")" }.joined(separator: " ")
                + ")\n"
        }
        p += "(deny file-write* (subpath " + quote(area.appendingPathComponent("runtime").path) + "))\n"
        return p
    }
    func run(
        _ exe: URL, _ args: [String], home: URL, access: Access, mapping: [String: URL] = [:], lock: Int32? = nil,
        onSpawn: ((pid_t) -> Void)? = nil
    ) throws -> ProcessResult {
        let work = area.appendingPathComponent("work")
        let ehome = area.appendingPathComponent("env")
        guard let gitPath = Self.gitPath else { throw CPError.refused("Apple Git is unavailable.") }
        let gitBin = URL(fileURLWithPath: gitPath).deletingLastPathComponent().path
        var e = [
            "PATH": gitBin + ":/usr/bin:/bin:/usr/sbin:/sbin", "HOME": ehome.path, "CODEX_HOME": home.path,
            "TMPDIR": area.appendingPathComponent("tmp").path,
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
            "GIT_ALLOW_PROTOCOL": "file", "LC_ALL": "C", "DO_NOT_TRACK": "1",
            "XDG_CONFIG_HOME": ehome.appendingPathComponent("config").path,
            "XDG_CACHE_HOME": ehome.appendingPathComponent("cache").path,
            "XDG_STATE_HOME": ehome.appendingPathComponent("state").path,
            "XDG_DATA_HOME": ehome.appendingPathComponent("data").path,
        ]
        var opts = [
            ("core.hooksPath", "/dev/null"), ("credential.helper", ""), ("http.followRedirects", "false"),
            ("protocol.ext.allow", "never"), ("fetch.recurseSubmodules", "false"), ("submodule.recurse", "false"),
            ("init.templateDir", ""), ("core.fsmonitor", "false"), ("gc.auto", "0"),
        ]
        if case .fetch = access, fixtureOrigins.isEmpty { e["GIT_ALLOW_PROTOCOL"] = "https" }
        for (url, mirror) in mapping.sorted(by: { $0.key < $1.key }) {
            let real = try CPFiles.canonical(mirror)
            try cpRequire(
                real.path.hasPrefix(area.path + "/") || fixtureOrigins.values.contains(where: { $0.path == real.path }),
                "Invalid frozen source.")
            opts.append(
                ("url." + real.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + ".insteadOf", url))
        }
        e["GIT_CONFIG_COUNT"] = String(opts.count)
        for (i, o) in opts.enumerated() {
            e["GIT_CONFIG_KEY_\(i)"] = o.0
            e["GIT_CONFIG_VALUE_\(i)"] = o.1
        }
        let prof = try profile(home: home, access: access, reads: [])
        let seconds: Int
        switch access {
        case .inspect: seconds = 5
        case .scratch: seconds = 30
        case .apply: seconds = 150
        case .fetch: seconds = 60
        }
        let result = try Subprocess.run(
            supervisor.path, [String(seconds), "/usr/bin/sandbox-exec", "-p", prof, exe.path] + args, environment: e,
            cwd: work.path, timeout: Double(seconds + 10), inheritFD: lock, onSpawn: onSpawn, groupGrace: 2,
            outputLimit: 4_194_304)
        try cpRequire(
            result.stdout.utf8.count <= 4_194_304 && result.stderr.utf8.count <= 4_194_304,
            "The command exceeded its output limit.")
        return result
    }
    func git(_ args: [String], network: Bool = false) throws -> String {
        guard let path = Self.gitPath else { throw CPError.refused("Apple Git is unavailable.") }
        let r = try run(
            URL(fileURLWithPath: path), args, home: area.appendingPathComponent("version"),
            access: network ? .fetch : .scratch, mapping: network ? fixtureOrigins : [:])
        try cpRequire(r.ok, "Could not capture the reviewed Git source.")
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func version() throws {
        let r = try run(binary, ["--version"], home: area.appendingPathComponent("version"), access: .scratch)
        try cpRequire(
            r.ok && r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "codex-cli 0.172.0",
            "Unsupported Codex command.")
    }
    func list(_ home: URL, shadow: Bool = false) throws -> (
        markets: [JSONValue], plugins: [JSONValue], installed: [JSONValue]
    ) {
        func read(_ args: [String]) throws -> JSONValue {
            let r = try run(binary, args, home: home, access: shadow ? .scratch : .inspect)
            try cpRequire(r.ok, "Offline discovery unavailable for this account.")
            return try JSONValue.parse(r.stdout)
        }
        let ms = try read(["plugin", "marketplace", "list", "--json"])
        let ps = try read(["plugin", "list", "--available", "--json"])
        let isOnly = try read(["plugin", "list", "--json"])
        guard let markets = ms["marketplaces"]?.arrayValue, let installed = ps["installed"]?.arrayValue,
            let available = ps["available"]?.arrayValue,
            let ii = isOnly["installed"]?.arrayValue,
            Set(ii.compactMap { $0["pluginId"]?.stringValue }) == Set(installed.compactMap { $0["pluginId"]?.stringValue })
        else { throw CPError.refused("Unknown Codex discovery response.") }
        return (markets, installed + available, installed)
    }
    func mutation(
        _ op: Operation, home: URL, mirrors: [String: URL], shadow: Bool, lock: Int32? = nil,
        onSpawn: ((pid_t) -> Void)? = nil
    ) throws -> ProcessResult {
        try cpRequire(PluginID.isSafeName(op.market) && PluginID.isSafeName(op.plugin), "Invalid selector.")
        let args: [String]
        switch op.action {
        case .addMarketplace:
            args =
                ["plugin", "marketplace", "add", op.remote.url] + (op.remote.ref.map { ["--ref", $0] } ?? []) + ["--json"]
        case .install, .installAnyway: args = ["plugin", "add", op.plugin + "@" + op.market, "--json"]
        case .updateMarketplace: args = ["plugin", "marketplace", "upgrade", op.market, "--json"]
        }
        return try run(
            binary, args, home: home, access: shadow ? .scratch : .apply(op), mapping: mirrors, lock: lock, onSpawn: onSpawn)
    }
}
