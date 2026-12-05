import CryptoKit
import Darwin
import Foundation

enum CPError: Error, LocalizedError, Equatable {
    case refused(String)
    var errorDescription: String? {
        switch self {
        case .refused(let message): message
        }
    }
}
func cpRequire(_ ok: Bool, _ message: String) throws { if !ok { throw CPError.refused(message) } }
enum CPFiles {
    static var fm: FileManager { .default }
    static let manifests = [
        ".agents/plugins/marketplace.json", ".claude-plugin/marketplace.json", ".cursor-plugin/marketplace.json",
    ]
    static let pluginManifests = [".codex-plugin/plugin.json", ".claude-plugin/plugin.json", ".cursor-plugin/plugin.json"]
    static func canonical(_ url: URL) throws -> URL { URL(fileURLWithPath: try FileOps.strictRealPath(url)) }
    static func info(_ u: URL) throws -> stat? {
        var st = stat()
        if lstat(u.path, &st) == 0 { return st }
        if errno == ENOENT { return nil }
        throw CPError.refused("A required path cannot be inspected.")
    }
    /// Member paths (including any missing tail) never traverse a symlink.
    static func path(_ root: URL, _ rel: String) throws -> URL {
        var p = root
        for part in rel.split(separator: "/", omittingEmptySubsequences: false) {
            try cpRequire(!part.isEmpty && part != "." && part != ".." && !part.contains("\0"), "Invalid relative path.")
            p.appendPathComponent(String(part))
            if let s = try info(p) {
                try cpRequire(
                    (s.st_mode & S_IFMT) != S_IFLNK && s.st_uid == getuid(), "A path is linked or belongs to another user.")
            }
        }
        return p
    }
    static func data(_ u: URL, limit: Int = 4_194_304) throws -> Data {
        let fd = open(u.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        try cpRequire(fd >= 0, "A required file cannot be read.")
        defer { close(fd) }
        var st = stat()
        var end = stat()
        var name = stat()
        try cpRequire(
            fstat(fd, &st) == 0 && st.st_mode & S_IFMT == S_IFREG && st.st_uid == getuid() && st.st_nlink == 1
                && st.st_size <= limit, "A file is not a bounded, owned regular file.")
        var d = Data()
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            try cpRequire(n >= 0 && d.count + n <= limit, "A file could not be read within the limit.")
            if n == 0 { break }
            d.append(contentsOf: buf.prefix(n))
        }
        try cpRequire(
            fstat(fd, &end) == 0 && lstat(u.path, &name) == 0 && name.st_dev == st.st_dev && name.st_ino == st.st_ino
                && st.st_size == d.count && end.st_mtimespec.tv_sec == st.st_mtimespec.tv_sec
                && end.st_mtimespec.tv_nsec == st.st_mtimespec.tv_nsec, "A file changed while being read.")
        return d
    }
    static func children(_ dir: URL, missingOK: Bool = true) throws -> [String] {
        guard let st = try info(dir) else {
            if missingOK { return [] }
            throw CPError.refused("A directory is missing.")
        }
        try cpRequire(st.st_mode & S_IFMT == S_IFDIR && st.st_uid == getuid(), "Invalid directory.")
        guard let handle = opendir(dir.path) else { throw CPError.refused("A directory cannot be inspected.") }
        defer { closedir(handle) }
        var a = [String]()
        while true {
            errno = 0
            guard let e = readdir(handle) else {
                try cpRequire(errno == 0, "Directory listing failed.")
                break
            }
            var n = e.pointee.d_name
            let name = withUnsafeBytes(of: &n) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard name != "." && name != ".." else { continue }
            try cpRequire(a.count < 20_000, "Directory exceeds the file limit.")
            a.append(name)
        }
        try cpRequire(
            a.count <= 20_000 && Set(a.map { $0.precomposedStringWithCanonicalMapping.lowercased() }).count == a.count,
            "Directory is ambiguous or too large.")
        return a.sorted()
    }
    static func json(_ u: URL) throws -> JSONValue { try JSONValue.parse(data(u)) }
    static func manifest(_ dir: URL, _ paths: [String]) throws -> JSONValue {
        for p in paths {
            let u = try path(dir, p)
            if try info(u) != nil { return try json(u) }
        }
        throw CPError.refused("No supported manifest found.")
    }
    static func safeText(_ t: String, max: Int = 320) -> Bool {
        !t.isEmpty && t.utf8.count <= max
            && t.unicodeScalars.allSatisfy {
                ![.control, .format, .lineSeparator, .paragraphSeparator, .surrogate].contains($0.properties.generalCategory)
            }
    }
    static func safeRelative(_ s: String) -> String? {
        var x = s
        if x.hasPrefix("./") { x = String(x.dropFirst(2)) }
        if x.isEmpty || x == "." { return s == "./" || s == "." ? "." : nil }
        guard x.utf8.count <= 450,
            x.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ PluginID.isSafeName(String($0)) })
        else { return nil }
        return x
    }
    static func pin(_ s: String) -> Bool {
        [40, 64].contains(s.count) && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func head(_ root: URL) throws -> String {
        let g = try path(root, ".git")
        let h = try data(path(g, "HEAD"), limit: 1024)
        var s = String(decoding: h, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("ref: ") {
            let ref = String(s.dropFirst(5))
            try cpRequire(ref.hasPrefix("refs/") && safeRelative(ref) != nil, "Invalid checkout reference.")
            let loose = try path(g, ref)
            if try info(loose) != nil {
                s = String(decoding: try data(loose, limit: 128), as: UTF8.self).trimmingCharacters(
                    in: .whitespacesAndNewlines)
            } else {
                let packed = String(decoding: try data(path(g, "packed-refs")), as: UTF8.self)
                s =
                    packed.split(separator: "\n").compactMap { line -> String? in
                        let p = line.split(separator: " ")
                        return p.count == 2 && p[1] == ref ? String(p[0]) : nil
                    }.first ?? ""
            }
        }
        try cpRequire(pin(s), "The snapshot commit cannot be verified.")
        return s
    }
    /// Hash precisely framed names, types, executable bits, relative link targets and bytes.
    static func tree(_ root: URL, ignoreGit: Bool = false) throws -> String {
        var entries = [String]()
        var total = 0
        func visit(_ u: URL, _ prefix: String, _ depth: Int) throws {
            try cpRequire(depth <= 48, "Package is too deep.")
            for n in try children(u, missingOK: false) {
                if ignoreGit && prefix.isEmpty && n == ".git" { continue }
                let f = u.appendingPathComponent(n)
                let name = prefix + n
                guard let st = try info(f) else { throw CPError.refused("Package changed.") }
                try cpRequire(
                    st.st_uid == getuid() && safeText(name, max: 1024) && entries.count < 20000, "Unsupported package entry."
                )
                var v = ""
                switch st.st_mode & S_IFMT {
                case S_IFDIR: v = "D"
                case S_IFREG:
                    total += Int(st.st_size)
                    try cpRequire(total <= 256 * 1024 * 1024, "Package exceeds the size limit.")
                    v = "F\(st.st_mode & 0o111 != 0 ? 1 : 0):" + Hashing.sha256Hex(try data(f, limit: 64 * 1024 * 1024))
                case S_IFLNK:
                    let target = try fm.destinationOfSymbolicLink(atPath: f.path)
                    let resolved = try canonical(f)
                    try cpRequire(
                        !target.hasPrefix("/") && safeText(target) && resolved.path.hasPrefix(root.path + "/")
                            && resolved.path != root.path + "/.git" && !resolved.path.hasPrefix(root.path + "/.git/"),
                        "A package link is not confined.")
                    v = "L" + target
                default: throw CPError.refused("Unsupported package file type.")
                }
                entries.append("\(name.utf8.count):\(name)\(v.utf8.count):\(v)")
                if st.st_mode & S_IFMT == S_IFDIR { try visit(f, name + "/", depth + 1) }
            }
        }
        try visit(root, "", 0)
        return Hashing.sha256Hex(entries.joined())
    }
}

struct CPRemote: Codable, Hashable, Sendable {
    let url: String
    let ref: String?
    init(_ input: String, ref: String? = nil) throws {
        var raw = input
        if raw.hasPrefix("git@github.com:") { raw = "https://github.com/" + raw.dropFirst(15) }
        guard let c = URLComponents(string: raw), c.scheme?.lowercased() == "https", c.host?.lowercased() == "github.com",
            c.user == nil, c.password == nil, c.fragment == nil, c.query == nil, c.port == nil,
            !c.percentEncodedPath.contains("%")
        else { throw CPError.refused("Only public GitHub HTTPS repositories are supported.") }
        var path = c.path
        if path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        try cpRequire(
            parts.count == 3 && parts[0].isEmpty && parts.dropFirst().allSatisfy { PluginID.isSafeName(String($0)) },
            "Invalid GitHub repository.")
        if let ref {
            try cpRequire(
                CPFiles.safeRelative(ref) == ref && ref != "." && !ref.contains("..") && !ref.hasSuffix(".lock"),
                "Unsupported Git ref.")
        }
        url = "https://github.com/\(parts[1].lowercased())/\(parts[2].lowercased()).git"
        self.ref = ref
    }
    init(_ src: MarketplaceSource) throws {
        let keys = Set(src.raw.objectValue?.keys.map { $0 } ?? [])
        try cpRequire(keys.isSubset(of: ["source", "repo", "url", "ref"]), "Unsupported source options.")
        if let r = src.raw["ref"] { try cpRequire(r.stringValue != nil, "Invalid ref.") }
        let value: String?
        switch src.kind {
        case "github": value = src.raw["repo"]?.stringValue.map { "https://github.com/" + $0 }
        case "git", "url": value = src.raw["url"]?.stringValue
        default: value = nil
        }
        guard let value else { throw CPError.refused("This marketplace has no supported Git source.") }
        try self.init(value, ref: src.raw["ref"]?.stringValue)
    }
}

struct CPSource: Codable, Hashable, Sendable {
    var path: String
    var repo: CPRemote?
    var sha: String?
    var reviewText: String {
        guard let repo, let sha else { return path == "." ? "marketplace root" : "./" + path }
        return repo.url + " · " + (repo.ref ?? "repository default") + " · " + sha + " · " + path
    }
    init(_ value: JSONValue) throws {
        var p = value.stringValue
        if let o = value.objectValue {
            switch o["source"]?.stringValue {
            case "local":
                try cpRequire(Set(o.keys) == ["source", "path"], "Unknown local source options.")
                p = o["path"]?.stringValue
            case "git-subdir":
                try cpRequire(
                    Set(o.keys).isSubset(of: ["source", "url", "path", "ref", "sha"]), "Unknown external source options.")
                guard let url = o["url"]?.stringValue, let h = o["sha"]?.stringValue, CPFiles.pin(h),
                    o["ref"] == nil || o["ref"]?.stringValue != nil
                else { throw CPError.refused("An external plugin requires a full Git commit.") }
                repo = try CPRemote(url, ref: o["ref"]?.stringValue)
                sha = h
                p = o["path"]?.stringValue
            default: throw CPError.refused("Unsupported plugin source.")
            }
        }
        guard let p, let n = CPFiles.safeRelative(p) else { throw CPError.refused("Invalid package path.") }
        path = n
    }
}
struct CPMarket {
    let name: String
    let entries: [String: JSONValue]
    let dependencies: Set<String>
    init(_ root: URL) throws {
        let doc = try CPFiles.manifest(root, CPFiles.manifests)
        guard let name = doc["name"]?.stringValue, PluginID.isSafeName(name), let rows = doc["plugins"]?.arrayValue,
            rows.count <= 5000
        else { throw CPError.refused("Malformed marketplace.") }
        self.name = name
        var parsed = [String: JSONValue]()
        var keys = Set<String>()
        var deps = Set<String>()
        for row in rows {
            guard let n = row["name"]?.stringValue, PluginID.isSafeName(n), let source = row["source"],
                keys.insert(n.lowercased()).inserted
            else { throw CPError.refused("Ambiguous marketplace entries.") }
            parsed[n] = source
            if row["dependencies"] != nil { deps.insert(n) }
        }
        entries = parsed
        dependencies = deps
    }
    func source(_ name: String) throws -> CPSource {
        guard let v = entries[name] else { throw CPError.refused("Plugin not present in this marketplace.") }
        return try CPSource(v)
    }
}
