import CryptoKit
import Foundation

// Proving what `claude plugin install/update` will install in one member, and everything it pulls in (plan §2.3).
// Pure: reads files, never starts a process.

// MARK: - Clone revision

/// A catalog clone's revision: git HEAD (parsed from files, no `git` process) or the `.gcs-sha` marker.
public struct CloneRevision: Hashable, Sendable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable { case git, gcs }
    public var kind: Kind
    public var value: String

    public init(kind: Kind, value: String) { self.kind = kind; self.value = value }

    public static func read(clone: String) -> CloneRevision? {
        let git = clone + "/.git"
        var st = stat()
        if lstat(git, &st) == 0 {
            // A `.git` file (worktree or submodule) points elsewhere; Ornetic doesn't follow it.
            guard (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
            return gitHead(gitDir: git).map { CloneRevision(kind: .git, value: $0) }
        }
        guard let raw = try? String(contentsOfFile: clone + "/.gcs-sha", encoding: .utf8) else { return nil }
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty, v.count <= 128, v.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }) else { return nil }
        return CloneRevision(kind: .gcs, value: v)
    }

    static func gitHead(gitDir: String) -> String? {
        guard let head = try? String(contentsOfFile: gitDir + "/HEAD", encoding: .utf8) else { return nil }
        let h = head.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.hasPrefix("ref:") {
            let ref = h.dropFirst(4).trimmingCharacters(in: .whitespaces)
            guard ref.hasPrefix("refs/"), !ref.contains(".."), !ref.contains("\0") else { return nil }
            if let loose = try? String(contentsOfFile: gitDir + "/" + ref, encoding: .utf8) {
                let s = loose.trimmingCharacters(in: .whitespacesAndNewlines)
                return isObjectID(s) ? s.lowercased() : nil
            }
            guard let packed = try? String(contentsOfFile: gitDir + "/packed-refs", encoding: .utf8) else { return nil }
            for line in packed.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") && !line.hasPrefix("^") {
                let parts = line.split(separator: " ", maxSplits: 1)
                if parts.count == 2, parts[1].trimmingCharacters(in: .whitespaces) == ref, isObjectID(String(parts[0])) {
                    return parts[0].lowercased()
                }
            }
            return nil
        }
        return isObjectID(h) ? h.lowercased() : nil
    }

    static func isObjectID(_ s: String) -> Bool { (s.count == 40 || s.count == 64) && PluginVersions.isHex(s) }
}

// MARK: - Catalog and manifest

/// A clone's `.claude-plugin/marketplace.json`.
struct PluginCatalog {
    var entries: [JSONValue]
    var pluginRoot: String?

    static func read(clone: String) -> PluginCatalog? {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: clone + "/.claude-plugin/marketplace.json")),
              let v = try? JSONValue.parse(d), let plugins = v["plugins"]?.arrayValue else { return nil }
        return PluginCatalog(entries: plugins, pluginRoot: v["metadata"]?["pluginRoot"]?.stringValue)
    }

    /// The single entry with this name; nil when there's none or more than one.
    func entry(_ name: String) -> JSONValue? {
        let m = entries.filter { $0["name"]?.stringValue == name }
        return m.count == 1 ? m[0] : nil
    }

    var relativeSourcesUsable: Bool { pluginRoot == nil || pluginRoot == "." || pluginRoot == "./" }
}

struct PluginManifest {
    var version: String?
    var dependencies: [PluginID]

    enum ReadError: Error { case malformed }

    /// nil when the file doesn't exist.
    static func read(_ path: String, marketplace: String) throws -> PluginManifest? {
        let url = URL(fileURLWithPath: path)
        guard FileOps.entryExists(url) else { return nil }
        guard let d = try? Data(contentsOf: url), let v = try? JSONValue.parse(d), v.objectValue != nil else { throw ReadError.malformed }
        var version: String?
        if let raw = v["version"] {
            guard let s = raw.stringValue else { throw ReadError.malformed }
            version = s.isEmpty ? nil : s
        }
        guard let deps = PluginProof.parseDependencies(v["dependencies"], marketplace: marketplace) else { throw ReadError.malformed }
        return PluginManifest(version: version, dependencies: deps)
    }
}

// MARK: - Artifact fingerprint

/// Per-file SHA-256, cached by (real path, device, inode, size, modification and change times).
public final class FileDigestCache: @unchecked Sendable {
    public static let shared = FileDigestCache()
    private let lock = NSLock()
    private var map: [String: String] = [:]

    public init() {}

    func digest(path: String, st: stat) throws -> String {
        let key = "\(path)|\(st.st_dev)|\(st.st_ino)|\(st.st_size)|\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)|\(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec)"
        if let hit = lock.withLock({ map[key] }) { return hit }
        guard let fh = FileHandle(forReadingAtPath: path) else { throw PluginFingerprint.Failure.unreadable }
        defer { try? fh.close() }
        var h = SHA256()
        while true {
            let chunk = fh.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            h.update(data: chunk)
        }
        let out = h.finalize().map { String(format: "%02x", $0) }.joined()
        lock.withLock {
            if map.count > 60_000 { map.removeAll() }
            map[key] = out
        }
        return out
    }
}

public enum PluginFingerprint {
    public static let maxFiles = 20_000
    public static let maxBytes: Int64 = 200 * 1024 * 1024

    public enum Failure: Error, Equatable { case leavesClone, loop, tooLarge, unreadable }

    /// SHA-256 over the sorted (relative path, mode, size, content hash) of every file in `dir`, leaving out `.git`.
    /// Links are followed while they stay inside `clone`.
    public static func compute(dir: String, clone: String, cache: FileDigestCache = .shared,
                               maxFiles: Int = PluginFingerprint.maxFiles, maxBytes: Int64 = PluginFingerprint.maxBytes) throws -> String {
        var files: [(rel: String, mode: UInt16, size: Int64, digest: String)] = []
        var total: Int64 = 0

        func walk(_ real: String, rel: String, stack: Set<String>) throws {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: real) else { throw Failure.unreadable }
            for name in names.sorted() where name != ".git" {
                let path = real + "/" + name
                let relPath = rel.isEmpty ? name : rel + "/" + name
                var ls = stat()
                guard lstat(path, &ls) == 0 else { throw Failure.unreadable }
                var target = path
                var st = ls
                if (ls.st_mode & S_IFMT) == S_IFLNK {
                    guard let r = realpath(path, nil) else { throw Failure.unreadable }
                    target = String(cString: r)
                    free(r)
                    guard target == clone || target.hasPrefix(clone + "/") else { throw Failure.leavesClone }
                    guard stat(target, &st) == 0 else { throw Failure.unreadable }
                }
                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    guard !stack.contains(target) else { throw Failure.loop }
                    try walk(target, rel: relPath, stack: stack.union([target]))
                case S_IFREG:
                    total += Int64(st.st_size)
                    guard files.count < maxFiles, total <= maxBytes else { throw Failure.tooLarge }
                    files.append((relPath, UInt16(st.st_mode & 0o7777), Int64(st.st_size), try cache.digest(path: target, st: st)))
                default:
                    throw Failure.unreadable
                }
            }
        }

        try walk(dir, rel: "", stack: [dir])
        var h = SHA256()
        for f in files.sorted(by: { $0.rel < $1.rel }) {
            h.update(data: Data("\(f.rel)\u{0}\(String(f.mode, radix: 8))\u{0}\(f.size)\u{0}\(f.digest)\n".utf8))
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Proof

/// One plugin in what an install pulls in.
public struct ProofNode: Hashable, Sendable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable { case relative, pinned }

    public enum Target: Hashable, Sendable, Codable, CustomStringConvertible {
        case version(String), commit(String)

        enum CodingKeys: String, CodingKey { case version, commit }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let v = try c.decodeIfPresent(String.self, forKey: .version) { self = .version(v) }
            else { self = .commit(try c.decode(String.self, forKey: .commit)) }
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .version(let v): try c.encode(v, forKey: .version)
            case .commit(let s): try c.encode(s, forKey: .commit)
            }
        }
        public var description: String {
            switch self { case .version(let v): v; case .commit(let s): String(s.prefix(12)) }
        }
    }

    /// What a member has for this plugin, at user scope.
    public struct Installed: Hashable, Sendable, Codable {
        public var version: String?
        public var commit: String?
        public init(version: String?, commit: String?) { self.version = version; self.commit = commit }
        public init(_ r: PluginRecord) { version = r.version; commit = r.gitCommitSha }
        var record: PluginRecord { PluginRecord(version: version, gitCommitSha: commit) }
    }

    public struct State: Hashable, Sendable, Codable {
        public var listed: PluginSettings.ListState
        public var installed: Installed?
    }

    public var id: PluginID
    public var kind: Kind
    /// Hash of the canonical source (never the source text, which can hold a URL).
    public var sourceDigest: String
    /// For people: `owner/repo`, a URL without credentials, or a path.
    public var sourceDisplay: String
    public var target: Target
    /// Relative sources only.
    public var fingerprint: String?
    public var cloneRevision: CloneRevision?
    public var state: State
    public var deps: [PluginID]

    public func sameIdentity(_ o: ProofNode) -> Bool {
        id == o.id && kind == o.kind && sourceDigest == o.sourceDigest && target == o.target && fingerprint == o.fingerprint
            && cloneRevision == o.cloneRevision && deps == o.deps
    }

    public func isAtTarget(_ r: PluginRecord) -> Bool { PluginVersions.isAtTarget(r, target: target, kind: kind) }
}

public struct Proof: Hashable, Sendable, Codable {
    public var root: PluginID
    /// Sorted by ID; includes the root.
    public var nodes: [ProofNode]

    public var rootNode: ProofNode { nodes.first { $0.id == root }! }
    public func node(_ id: PluginID) -> ProofNode? { nodes.first { $0.id == id } }
    /// Nodes other than the root with no list entry: installing turns them on for every reader (needs consent).
    public var absent: [PluginID] { nodes.filter { $0.id != root && $0.state.listed == .absent }.map(\.id) }
    /// Nodes other than the root this member doesn't have yet.
    public var newDependencies: [PluginID] { nodes.filter { $0.id != root && $0.state.installed == nil }.map(\.id) }
}

/// Effects earlier `done` steps of the same plan recorded, accepted by the recheck.
public struct PriorEffects: Hashable, Sendable, Codable {
    public var listOn: Set<PluginID>
    public var installed: Set<PluginID>
    public init(listOn: Set<PluginID> = [], installed: Set<PluginID> = []) { self.listOn = listOn; self.installed = installed }
}

public enum ProofResult: Hashable, Sendable {
    case proven(Proof)
    /// `hint`: a target Ornetic can see but not prove (a pin no member has installed yet).
    case unproven(BlockReason, hint: ProofNode.Target?)

    public var proof: Proof? { if case .proven(let p) = self { p } else { nil } }
    public var reason: BlockReason? { if case .unproven(let r, _) = self { r } else { nil } }
}

public enum PluginProof {
    static let pinnable: Set<String> = ["github", "url", "git", "git-subdir"]

    /// `name` (same marketplace) or `name@m`; nil when the list has any other form.
    public static func parseDependencies(_ v: JSONValue?, marketplace: String) -> [PluginID]? {
        guard let v else { return [] }
        guard let arr = v.arrayValue else { return nil }
        var out: [PluginID] = []
        for e in arr {
            guard let s = e.stringValue else { return nil }
            let parts = s.split(separator: "@", omittingEmptySubsequences: false)
            switch parts.count {
            case 1:
                guard PluginID.isSafeName(s) else { return nil }
                out.append(PluginID(name: s, marketplace: marketplace))
            case 2:
                let id = PluginID(name: String(parts[0]), marketplace: String(parts[1]))
                guard id.isSafe else { return nil }
                out.append(id)
            default: return nil
            }
        }
        return out
    }

    /// Proves `id` and its closure in `member`.
    public static func resolve(_ id: PluginID, member: PluginMember, group: PluginGroup, cache: FileDigestCache = .shared) -> ProofResult {
        var nodes: [PluginID: ProofNode] = [:]
        var seen = Set<PluginID>()
        var queue = [id]
        var off: [PluginID] = []
        var unproven: [PluginID] = []
        while !queue.isEmpty {
            let cur = queue.removeFirst()
            guard seen.insert(cur).inserted else { continue }
            if group.settings.nonBoolean.contains(cur) { return .unproven(.settingsUnreadable, hint: nil) }
            if member.store.duplicateUser.contains(cur) { return .unproven(.duplicateRecords, hint: nil) }
            if cur != id, group.settings.listState(cur) == .off { off.append(cur) }
            switch node(cur, member: member, group: group, cache: cache) {
            case .success(let n):
                nodes[cur] = n
                queue.append(contentsOf: n.deps)
            case .failure(let f):
                if cur == id { return .unproven(f.reason, hint: f.hint) }
                unproven.append(cur)
            }
        }
        if let o = off.first { return .unproven(.dependencyOff(o), hint: nil) }
        if let u = unproven.first { return .unproven(.dependencyUnproven(u), hint: nil) }
        return .proven(Proof(root: id, nodes: nodes.values.sorted { $0.id < $1.id }))
    }

    struct NodeFailure: Error {
        var reason: BlockReason
        var hint: ProofNode.Target? = nil
    }

    static func node(_ id: PluginID, member: PluginMember, group: PluginGroup, cache: FileDigestCache) -> Result<ProofNode, NodeFailure> {
        let clone: String
        switch group.marketplaceClone(id.marketplace, in: member) {
        case .success(let c): clone = c
        case .failure(let r): return .failure(NodeFailure(reason: r))
        }
        guard let groupSource = group.resolveMarketplace(id.marketplace).source,
              let catalog = PluginCatalog.read(clone: clone), let entry = catalog.entry(id.name),
              let catalogDeps = parseDependencies(entry["dependencies"], marketplace: id.marketplace) else {
            return .failure(NodeFailure(reason: .artifactUnproven))
        }
        let revision = CloneRevision.read(clone: clone)
        let state = ProofNode.State(listed: group.settings.listState(id), installed: member.store.user[id].map(ProofNode.Installed.init))

        if let rel = entry["source"]?.stringValue {
            guard catalog.relativeSourcesUsable, !rel.hasPrefix("/"), !rel.contains("://"), !rel.contains("\0"),
                  let dir = try? FileOps.strictRealPath(URL(fileURLWithPath: clone + "/" + rel)),
                  dir == clone || dir.hasPrefix(clone + "/"), FileOps.isDirectory(URL(fileURLWithPath: dir)) else {
                return .failure(NodeFailure(reason: .artifactUnproven))
            }
            let manifest: PluginManifest?
            do { manifest = try PluginManifest.read(dir + "/.claude-plugin/plugin.json", marketplace: id.marketplace) } catch {
                return .failure(NodeFailure(reason: .artifactUnproven))
            }
            let target: ProofNode.Target
            if let v = manifest?.version { target = .version(v) }
            else if let r = revision, r.kind == .git { target = .commit(r.value) }
            else { return .failure(NodeFailure(reason: .artifactUnproven)) }
            guard let fp = try? PluginFingerprint.compute(dir: dir, clone: clone, cache: cache) else {
                return .failure(NodeFailure(reason: .artifactUnproven))
            }
            let relPath = dir == clone ? "." : String(dir.dropFirst(clone.count + 1))
            return .success(ProofNode(id: id, kind: .relative, sourceDigest: Hashing.sha256Hex(groupSource.canonical + "\n" + relPath),
                                      sourceDisplay: relPath == "." ? groupSource.display : "\(groupSource.display) → \(relPath)",
                                      target: target, fingerprint: fp, cloneRevision: revision, state: state,
                                      deps: union(catalogDeps, manifest?.dependencies ?? [])))
        }

        guard let src = entry["source"], let kind = src["source"]?.stringValue, pinnable.contains(kind),
              let sha = src["sha"]?.stringValue, PluginVersions.isPin(sha) else {
            return .failure(NodeFailure(reason: .artifactUnproven))
        }
        let pin = sha.lowercased()
        let canonical = src.canonicalString
        guard let manifestDeps = witnessDependencies(id, pin: pin, canonical: canonical, member: member, group: group) else {
            return .failure(NodeFailure(reason: .artifactUnproven, hint: .commit(pin)))
        }
        let display = MarketplaceSource(src)?.display ?? kind
        let path = src["path"]?.stringValue
        return .success(ProofNode(id: id, kind: .pinned, sourceDigest: Hashing.sha256Hex(canonical),
                                  sourceDisplay: path.map { "\(display) → \($0)" } ?? display,
                                  target: .commit(pin), fingerprint: nil, cloneRevision: revision, state: state,
                                  deps: union(catalogDeps, manifestDeps)))
    }

    /// A witness for a pin: a member of the group whose user record is at the pin, whose clone has an identical
    /// catalog source, and whose install folder is inside its own `plugins/cache/`. Returns its manifest's dependencies.
    static func witnessDependencies(_ id: PluginID, pin: String, canonical: String, member: PluginMember, group: PluginGroup) -> [PluginID]? {
        let candidates = [member] + group.members.filter { $0.key != member.key }
        for w in candidates {
            guard !w.store.duplicateUser.contains(id), let rec = w.store.user[id], let sha = rec.gitCommitSha?.lowercased(), sha.hasPrefix(pin),
                  case .success(let clone) = group.marketplaceClone(id.marketplace, in: w),
                  let entry = PluginCatalog.read(clone: clone)?.entry(id.name), entry["source"]?.canonicalString == canonical,
                  let installPath = rec.installPath,
                  let real = try? FileOps.strictRealPath(URL(fileURLWithPath: installPath)),
                  let cache = try? FileOps.strictRealPath(URL(fileURLWithPath: w.cacheDir)),
                  real.hasPrefix(cache + "/"), FileOps.isDirectory(URL(fileURLWithPath: real)) else { continue }
            let manifest: PluginManifest?
            do { manifest = try PluginManifest.read(real + "/.claude-plugin/plugin.json", marketplace: id.marketplace) } catch { continue }
            return manifest?.dependencies ?? []
        }
        return nil
    }

    static func union(_ a: [PluginID], _ b: [PluginID]) -> [PluginID] { Array(Set(a).union(b)).sorted() }

    /// Run-time recheck: node identity must match; node state must match except for effects earlier steps recorded.
    public static func recheck(reviewed: Proof, current: Proof, prior: PriorEffects) -> Bool {
        guard reviewed.root == current.root, reviewed.nodes.map(\.id) == current.nodes.map(\.id) else { return false }
        for (r, c) in zip(reviewed.nodes, current.nodes) {
            guard r.sameIdentity(c) else { return false }
            let listOK = r.state.listed == c.state.listed
                || (r.state.listed == .absent && c.state.listed == .on && prior.listOn.contains(r.id))
            let installedOK = r.state.installed == c.state.installed
                || (r.state.installed == nil && c.state.installed.map { r.isAtTarget($0.record) } == true && prior.installed.contains(r.id))
            guard listOK, installedOK else { return false }
        }
        return true
    }
}
