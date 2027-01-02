import Darwin
import Foundation
import Security

/// The sole process boundary for managed Grok Build plugin operations.
/// Enforces semver >= 1.0.122, per-plan binary SHA-256 sealing, signed `OrneticPluginSupervisor`,
/// APFS `clonefile` runtime isolation when `grok` lives inside a protected home, offline Git mirrors,
/// and empirically verified per-action `sandbox-exec` profiles.
struct GrokPluginCLI: Sendable {
    static let minimumVersion = (major: 1, minor: 0, patch: 122)

    struct Operation: Sendable {
        var action: GrokPluginAction
        var grokMarket: String
        var plugin: String
        var remote: CPRemote
        /// Exact raw URL as written in `$GROK_HOME/config.toml` (or `remote.url` when adding fresh).
        var configuredURL: String
        /// Deterministic 16-hex directory name under `marketplace-cache/` sealed during offline rehearsal.
        var cacheID: String?
    }

    enum Access {
        case inspect, scratch
        case apply(Operation)
        case fetch
    }

    let protectedHomes: [String]
    let helperDigest: String
    let binaryDigest: String
    let originalBinary: URL
    let binary: URL
    let supervisor: URL
    let area: URL
    /// Test injection is in-process only.
    var fixtureOrigins: [String: URL] = [:]

    init(env: PDEnvironment, area: URL, helper: URL? = nil, fixture: [String: URL] = [:], protecting: [URL] = []) throws {
        guard let cmd = env.grokCommand ?? GrokLocator.locate(home: env.home, path: env.childPATH).command,
              let h = helper ?? CodexPluginCLI.findSupervisor()
        else { throw CPError.refused("The Grok Build command or Ornetic helper is unavailable.") }

        protectedHomes = try Array(Set(protecting.map { try CPFiles.canonical($0).path }))
        let original = try CPFiles.canonical(cmd)
        originalBinary = original
        supervisor = try CPFiles.canonical(h)
        self.area = try CPFiles.canonical(area)
        fixtureOrigins = try fixture.mapValues(CPFiles.canonical)

        // Layer 1 binary checks: owned by current user or root, regular executable native Mach-O.
        try Self.verifyNativeBinary(original)
        guard let digest = Hashing.fileSHA256(original) else {
            throw CPError.refused("Could not verify the Grok Build executable.")
        }
        binaryDigest = digest

        if protectedHomes.contains(where: { original.path.hasPrefix($0 + "/") }) {
            let dir = try CPFiles.path(self.area, "runtime")
            try FileOps.ensureDirectory(dir, mode: 0o700)
            let copy = try CPFiles.path(dir, "grok")
            if try CPFiles.info(copy) == nil {
                try cpRequire(
                    try CPFiles.info(self.area.deletingLastPathComponent().appendingPathComponent("plan.json")) == nil,
                    "The sealed Grok Build executable is missing.")
                if clonefile(original.path, copy.path, UInt32(CLONE_NOFOLLOW)) != 0 {
                    try FileManager.default.copyItem(at: original, to: copy)
                }
                chmod(copy.path, 0o500)
            }
            binary = copy
        } else {
            binary = original
        }

        func signer(_ url: URL) throws -> [String: Any] {
            var code: SecStaticCode?
            var info: CFDictionary?
            try cpRequire(
                SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
                "Cannot identify the signed helper.")
            guard let code else { throw CPError.refused("The signed helper is unavailable.") }
            try cpRequire(
                SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess
                    && SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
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
        guard let hDigest = Hashing.fileSHA256(supervisor) else {
            throw CPError.refused("Could not verify the supervisor.")
        }
        helperDigest = hDigest

        try cpRequire(
            binary == original || Hashing.fileSHA256(binary) == binaryDigest,
            "The sealed Grok Build executable changed.")
        for d in ["env", "work", "tmp", "version"] { try FileOps.ensureDirectory(CPFiles.path(self.area, d)) }
        let privateHome = try CPFiles.path(self.area, "env")
        for path in CPFiles.manifests {
            try cpRequire(try CPFiles.info(CPFiles.path(privateHome, path)) == nil, "Private discovery context changed.")
        }
        try cpRequire(
            try CPFiles.children(self.area.appendingPathComponent("work")).isEmpty,
            "The helper working directory is not empty.")
    }

    static func verifyNativeBinary(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        try cpRequire(fd >= 0, "The Grok Build executable cannot be opened.")
        defer { close(fd) }
        var st = stat()
        try cpRequire(
            fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
                && (st.st_uid == getuid() || st.st_uid == 0) && (st.st_mode & 0o111) != 0,
            "The Grok Build executable is not a valid local binary.")
        var magic = [UInt8](repeating: 0, count: 4)
        let got = magic.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 4) }
        try cpRequire(
            got == 4 && AccountLoginProbe.nativeStarts.contains(magic),
            "The Grok Build executable is not a native binary.")
    }

    static func isValidCacheID(_ id: String) -> Bool {
        id.utf8.count == 16 && id.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    static func parseVersion(_ text: String) -> (major: Int, minor: Int, patch: Int)? {
        for token in text.split(whereSeparator: { $0.isWhitespace || $0 == "\n" || $0 == "\r" }) {
            let trimmed = token.hasPrefix("v") ? String(token.dropFirst()) : String(token)
            let base = trimmed.split(separator: "-", maxSplits: 1).first.map(String.init) ?? trimmed
            let nums = base.split(separator: ".").compactMap { Int($0) }
            if nums.count >= 3 { return (nums[0], nums[1], nums[2]) }
        }
        return nil
    }

    static func meetsMinimumVersion(_ text: String) -> Bool {
        guard let v = parseVersion(text) else { return false }
        let min = minimumVersion
        if v.major != min.major { return v.major > min.major }
        if v.minor != min.minor { return v.minor > min.minor }
        return v.patch >= min.patch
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
            "(version 1)\n(allow default)\n(deny file-read* file-write* process-exec* network* appleevent-send)\n(deny mach-lookup (global-name \"com.apple.securityd\") (global-name \"com.apple.security.agent\") (global-name \"com.apple.SecurityServer\") (global-name \"com.apple.securityd.xpc\"))\n"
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
                "/", "/etc", "/tmp", "/var",
                home.appendingPathComponent("installed-plugins").path,
                home.appendingPathComponent("marketplace-cache").path,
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
                    && privateArea != home.path,
                "Staging overlaps the account.")
            p += rule("file-read*", "literal", [home.appendingPathComponent("config.toml").path, home.path])
            p += rule(
                "file-read*", "subpath",
                ["installed-plugins", "marketplace-cache", "plugins"].map { home.appendingPathComponent($0).path })

            if case .apply(let op) = access {
                try cpRequire(
                    home.path.unicodeScalars.allSatisfy {
                        CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._ -")).contains($0)
                    }, "This account path cannot be confined for an atomic change.")
                let escapedHome = home.path.replacingOccurrences(of: ".", with: "[.]")
                let configTmpRegex = "^" + escapedHome + "/([.]tmp|config[.]toml[.])[^/]+$"

                switch op.action {
                case .addMarketplace:
                    p += rule("file-read* file-write*", "literal", [
                        home.path,
                        home.appendingPathComponent("config.toml").path,
                        home.appendingPathComponent(".config-init.lock").path,
                    ])
                    p += rule("file-read* file-write*", "subpath", [home.appendingPathComponent("marketplace-cache").path])
                    p += "(allow file-read* file-write* (regex #\(quote(configTmpRegex))))\n"

                case .install, .installAnyway:
                    guard let cid = op.cacheID, Self.isValidCacheID(cid) else {
                        throw CPError.refused("The marketplace cache directory cannot be verified.")
                    }
                    p += rule("file-read* file-write*", "literal", [
                        home.path,
                        home.appendingPathComponent("config.toml").path,
                        home.appendingPathComponent(".config-init.lock").path,
                        home.appendingPathComponent("marketplace-cache").path,
                        home.appendingPathComponent("marketplace-cache/" + cid + ".lock").path,
                    ])
                    p += rule("file-read* file-write*", "subpath", [
                        home.appendingPathComponent("marketplace-cache/" + cid).path,
                        home.appendingPathComponent("installed-plugins").path,
                    ])
                    p += "(allow file-read* file-write* (regex #\(quote(configTmpRegex))))\n"

                case .updateMarketplace:
                    guard let cid = op.cacheID, Self.isValidCacheID(cid) else {
                        throw CPError.refused("The marketplace cache directory cannot be verified.")
                    }
                    p += rule("file-read* file-write*", "literal", [
                        home.appendingPathComponent(".config-init.lock").path,
                        home.appendingPathComponent("marketplace-cache").path,
                        home.appendingPathComponent("marketplace-cache/" + cid + ".lock").path,
                    ])
                    p += rule("file-read* file-write*", "subpath", [
                        home.appendingPathComponent("marketplace-cache/" + cid).path,
                    ])

                case .updatePlugin:
                    guard let cid = op.cacheID, Self.isValidCacheID(cid) else {
                        throw CPError.refused("The marketplace cache directory cannot be verified.")
                    }
                    p += rule("file-read* file-write*", "literal", [
                        home.appendingPathComponent(".config-init.lock").path,
                        home.appendingPathComponent("marketplace-cache").path,
                        home.appendingPathComponent("marketplace-cache/" + cid + ".lock").path,
                    ])
                    p += rule("file-read* file-write*", "subpath", [
                        home.appendingPathComponent("marketplace-cache/" + cid).path,
                        home.appendingPathComponent("installed-plugins").path,
                    ])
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
        p += "(deny file-write* (subpath " + quote(home.appendingPathComponent("docs").path) + ") (subpath " + quote(home.appendingPathComponent("logs").path) + "))\n"
        // Strictly LAST (SBPL last-match-wins): the account's login file is never readable or writable.
        p += "(deny file-read* file-write* (literal " + quote(CodexLoginFile.url(home: home).path) + "))\n"
        return p
    }

    func run(
        _ exe: URL, _ args: [String], home: URL, access: Access, mapping: [String: URL] = [:], lock: Int32? = nil,
        onSpawn: ((pid_t) -> Void)? = nil
    ) throws -> ProcessResult {
        let work = area.appendingPathComponent("work")
        let ehome = area.appendingPathComponent("env")
        guard let gitPath = CodexPluginCLI.gitPath else { throw CPError.refused("Apple Git is unavailable.") }
        let gitBin = URL(fileURLWithPath: gitPath).deletingLastPathComponent().path
        var e = [
            "PATH": gitBin + ":/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": ehome.path,
            "GROK_HOME": home.path,
            "TMPDIR": area.appendingPathComponent("tmp").path,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_ALLOW_PROTOCOL": "file",
            "LC_ALL": "C",
            "NO_COLOR": "1",
            "DISABLE_AUTOUPDATER": "1",
            "DO_NOT_TRACK": "1",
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
                "Invalid frozen repository.")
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
        guard let path = CodexPluginCLI.gitPath else { throw CPError.refused("Apple Git is unavailable.") }
        let r = try run(
            URL(fileURLWithPath: path), args, home: area.appendingPathComponent("version"),
            access: network ? .fetch : .scratch, mapping: network ? fixtureOrigins : [:])
        try cpRequire(r.ok, "Could not capture the reviewed Git repository.")
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func version() throws {
        let r = try run(binary, ["--version"], home: area.appendingPathComponent("version"), access: .scratch)
        try cpRequire(
            r.ok && Self.meetsMinimumVersion(r.stdout),
            "Unsupported Grok Build version (requires 1.0.122 or newer).")
    }

    func list(_ home: URL, shadow: Bool = false) throws -> (
        markets: [JSONValue], installed: [JSONValue]
    ) {
        func read(_ args: [String]) throws -> [JSONValue] {
            let r = try run(binary, args, home: home, access: shadow ? .scratch : .inspect)
            try cpRequire(r.ok, "Offline discovery unavailable for this account.")
            guard let arr = try JSONValue.parse(r.stdout).arrayValue else {
                throw CPError.refused("Unknown Grok Build discovery response.")
            }
            return arr
        }
        let markets = try read(["plugin", "marketplace", "list", "--json"])
        let installed = try read(["plugin", "list", "--json"])
        return (markets, installed)
    }

    func mutation(
        _ op: Operation, home: URL, mirrors: [String: URL], shadow: Bool, lock: Int32? = nil,
        onSpawn: ((pid_t) -> Void)? = nil
    ) throws -> ProcessResult {
        try cpRequire(PluginID.isSafeName(op.grokMarket) && PluginID.isSafeName(op.plugin), "Invalid selector.")
        var mapping = mirrors
        if let m = mirrors[op.remote.url], op.configuredURL != op.remote.url {
            mapping[op.configuredURL] = m
        }
        let args: [String]
        switch op.action {
        case .addMarketplace:
            args = ["plugin", "marketplace", "add", op.configuredURL] + (op.remote.ref.map { ["--git-ref", $0] } ?? [])
        case .install, .installAnyway:
            args = ["plugin", "install", op.plugin + "@" + op.grokMarket, "--trust"]
        case .updateMarketplace:
            args = ["plugin", "marketplace", "update", op.grokMarket]
        case .updatePlugin:
            args = ["plugin", "update", op.plugin]
        }
        return try run(
            binary, args, home: home, access: shadow ? .scratch : .apply(op), mapping: mapping, lock: lock, onSpawn: onSpawn)
    }

    static func response(_ r: ProcessResult, op: Operation, home: URL, target: GPImage? = nil) -> String {
        let out = r.stdout
        guard r.ok else { return "failed" }
        switch op.action {
        case .addMarketplace:
            if out.contains("Added marketplace \(op.grokMarket)") { return "ok" }
            if out.contains("Added marketplace ") { return "wrong" }
            return "unknown"
        case .install, .installAnyway:
            if out.contains("from \(op.grokMarket):") && out.contains(op.plugin) { return "ok" }
            if out.contains("Installed ") { return "wrong" }
            return "unknown"
        case .updateMarketplace:
            if out.contains("Updated marketplace \(op.grokMarket)") { return "ok" }
            if out.contains("Updated marketplace ") { return "wrong" }
            return "unknown"
        case .updatePlugin:
            let lower = out.lowercased()
            if lower.contains(op.plugin.lowercased())
                && (lower.contains("updated") || lower.contains("up to date") || lower.contains("up-to-date") || lower.contains("already"))
            {
                return "ok"
            }
            if lower.contains("updated") { return "wrong" }
            return "unknown"
        }
    }
}
