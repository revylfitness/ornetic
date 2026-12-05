import CryptoKit
import Foundation

public enum PDError: Error, LocalizedError, Equatable, Sendable {
    case invalidJSON(String)
    case invalidPointer(String)
    case io(String)
    case claudeNotFound
    case cliFailed(command: String, status: Int32, stderr: String)
    case timeout(String)
    case precondition(String)
    case invalidDefinition(String)
    case verifyMismatch(String)
    case keychain(String)
    case notFound(String)
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .invalidJSON(let s): return "Invalid JSON: \(s)"
        case .invalidPointer(let p): return "Invalid field path: \(p)"
        case .io(let s): return s
        case .claudeNotFound: return "Couldn't find the claude command. Set its path in Settings."
        case .cliFailed(let c, let st, let e): return "`\(c)` failed (exit \(st)): \(Masking.maskText(e.trimmingCharacters(in: .whitespacesAndNewlines)))"
        case .timeout(let c): return "`\(c)` timed out"
        case .precondition(let s): return s
        case .invalidDefinition(let s): return "Invalid server definition: \(s)"
        case .verifyMismatch(let s): return "Check after writing failed: \(s)"
        case .keychain(let s): return "Keychain: \(s)"
        case .notFound(let s): return "Not found: \(s)"
        case .refused(let s): return s
        }
    }
}

public enum Hashing {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ string: String) -> String { sha256Hex(Data(string.utf8)) }

    public static func hmacHex(key: Data, _ value: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: SymmetricKey(data: key))
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    public static func fileSHA256(_ url: URL) -> String? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return sha256Hex(d)
    }
}

public enum FileOps {
    static var fm: FileManager { FileManager.default }

    public static func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }

    public static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// True if the path itself is a symlink (doesn't follow it).
    public static func isSymlink(_ url: URL) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    /// Exists as a path entry, even if it's a dangling symlink.
    public static func entryExists(_ url: URL) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path)) != nil
    }

    public static func readLink(_ url: URL) -> String? { try? fm.destinationOfSymbolicLink(atPath: url.path) }

    /// Fully resolved path (follows every symlink, so `/var` becomes `/private/var` as a child's `pwd -P`
    /// sees it; Foundation's `resolvingSymlinksInPath` keeps `/var`). Falls back to the standardized path.
    public static func realPath(_ url: URL) -> String {
        guard let r = realpath(url.path, nil) else { return url.standardizedFileURL.path }
        defer { free(r) }
        return String(cString: r)
    }

    /// Fully resolved path, or an error when it can't be resolved (a missing entry, a dangling or looping link).
    /// Plugin sync uses only this: it never falls back to the input path.
    public static func strictRealPath(_ url: URL) throws -> String {
        guard let r = realpath(url.path, nil) else {
            throw PDError.io("Can't resolve \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        defer { free(r) }
        return String(cString: r)
    }

    /// The (device, inode) of a directory, following links. Throws when it isn't a readable directory.
    public static func directoryIdentity(_ path: String) throws -> DirIdentity {
        var st = stat()
        guard stat(path, &st) == 0 else { throw PDError.io("Can't read \(URL(fileURLWithPath: path).lastPathComponent)") }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { throw PDError.io("\(URL(fileURLWithPath: path).lastPathComponent) isn't a folder") }
        return DirIdentity(device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino))
    }

    public static func ensureDirectory(_ url: URL, mode: Int = 0o700) throws {
        if !isDirectory(url) {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
        }
    }

    /// Writes atomically (temp file + rename) with the given mode. Never used on Claude Code's files.
    public static func atomicWrite(_ data: Data, to url: URL, mode: Int = 0o600) throws {
        try ensureDirectory(url.deletingLastPathComponent())
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).pd-tmp-\(UUID().uuidString.prefix(8))")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: mode]) else {
            throw PDError.io("Couldn't write \(tmp.path)")
        }
        if rename(tmp.path, url.path) != 0 {
            let err = String(cString: strerror(errno))
            try? fm.removeItem(at: tmp)
            throw PDError.io("Couldn't replace \(url.path): \(err)")
        }
    }

    public static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        try atomicWrite(try enc.encode(value), to: url)
    }

    public static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try dec.decode(type, from: Data(contentsOf: url))
    }

    /// Appends `line` and a newline with `O_APPEND`, then `fsync`s. If the file doesn't end with a newline
    /// (a torn last line), a newline goes first so the new line stands alone, followed by `tornMarker` on its own line
    /// when one is given, so a reader can tell that torn line from damage. `EINTR` is retried; a short write throws.
    public static func appendLine(_ line: Data, to url: URL, tornMarker: Data? = nil, ownedRegular: Bool = false) throws {
        try ensureDirectory(url.deletingLastPathComponent())
        let fd = open(url.path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC | (ownedRegular ? (O_NOFOLLOW | O_NONBLOCK) : 0), 0o600)
        guard fd >= 0 else { throw PDError.io("Can't open \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw PDError.io("Can't read \(url.lastPathComponent)") }
        if ownedRegular {
            guard st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_mode & 0o077 == 0,
                  st.st_size + Int64(line.count) < 16*1024*1024 else {throw PDError.io("Cannot append to private plugin history.")}
        }
        var out = Data()
        if st.st_size > 0 {
            var last: UInt8 = 0
            guard pread(fd, &last, 1, st.st_size - 1) == 1 else { throw PDError.io("Can't read \(url.lastPathComponent)") }
            if last != 0x0A {
                out.append(0x0A)
                if let tornMarker { out.append(tornMarker); out.append(0x0A) }
            }
        }
        out.append(line)
        out.append(0x0A)
        var n = -1
        repeat { n = out.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } } while n < 0 && errno == EINTR
        guard n == out.count else { throw PDError.io("Can't write \(url.lastPathComponent)") }
        var s: Int32 = -1
        repeat { s = fsync(fd) } while s != 0 && errno == EINTR
        guard s == 0 else { throw PDError.io("Can't write \(url.lastPathComponent)") }
    }

    /// Copies a file preserving content, writing the copy with mode 0600.
    public static func copySecure(_ src: URL, to dst: URL) throws {
        let data = try Data(contentsOf: src)
        try atomicWrite(data, to: dst, mode: 0o600)
    }

    /// The entry's own modification time (a link's, not its target's), from one `lstat`. `attributesOfItem`
    /// gave the same date but also read every extended attribute, which made the watcher's checks costly.
    public static func modificationDate(_ url: URL) -> Date? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    /// A stable hash of a file or directory tree (names + contents), not following symlinks inside.
    public static func treeHash(_ url: URL) -> String? {
        if !isDirectory(url) { return Hashing.fileSHA256(url) }
        // Names are taken relative to the folder's real location: the listing reports real paths, so a folder
        // reached through a link (/var → /private/var, a linked home) would otherwise hash differently from its copy.
        let root = URL(fileURLWithPath: realPath(url))
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: []) else { return nil }
        var parts: [String] = []
        for case let f as URL in e {
            let rel = String(f.path.dropFirst(root.path.count))
            if rel.hasSuffix(".DS_Store") { continue }
            if isSymlink(f) { parts.append(rel + " -> " + (readLink(f) ?? "?")); continue }
            if isDirectory(f) { parts.append(rel + "/"); continue }
            parts.append(rel + " " + (Hashing.fileSHA256(f) ?? "?"))
        }
        return Hashing.sha256Hex(parts.sorted().joined(separator: "\n"))
    }
}

/// `FileOps.treeHash` for folders, kept while nothing in the folder changes. Comparing an account's own copy of a
/// shared folder with the shared one reads every file in both, and rescans now run all day. A folder's result is
/// reused while every entry's name, size, modification and change times stay the same (the change time moves on
/// every write, even one that puts the old modification time back). Single files are always read.
public final class TreeHashCache: @unchecked Sendable {
    public static let shared = TreeHashCache()
    private let lock = NSLock()
    private var cache: [String: (stamp: String, hash: String?)] = [:]
    private var hashed = 0
    /// How many folders were hashed in full (tests read it).
    public var fullHashes: Int { lock.withLock { hashed } }

    public init() {}

    public func hash(_ url: URL) -> String? {
        guard FileOps.isDirectory(url) else { return FileOps.treeHash(url) }
        let real = FileOps.realPath(url)
        guard let stamp = Self.stamp(real) else { count(); return FileOps.treeHash(url) }
        if let hit = lock.withLock({ cache[real] }), hit.stamp == stamp { return hit.hash }
        count()
        let h = FileOps.treeHash(url)
        // Stored only if nothing changed while it was read.
        if Self.stamp(real) == stamp {
            lock.withLock {
                if cache.count > 256 { cache.removeAll() }
                cache[real] = (stamp, h)
            }
        }
        return h
    }

    /// Forgets everything, so the next comparison reads every file (⌘R).
    public func removeAll() { lock.withLock { cache.removeAll() } }

    private func count() { lock.withLock { hashed += 1 } }

    /// A digest of every entry's path, type, size, times and inode, without following links. Nil if any of it can't
    /// be read.
    static func stamp(_ path: String) -> String? {
        guard let root = strdup(path) else { return nil }
        defer { free(root) }
        var paths: [UnsafeMutablePointer<CChar>?] = [root, nil]
        guard let fts = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return nil }
        defer { fts_close(fts) }
        var digest = SHA256()
        while let e = fts_read(fts) {
            let info = Int32(e.pointee.fts_info)
            if info == FTS_DP { continue }
            if info == FTS_DNR || info == FTS_ERR || info == FTS_NS { return nil }
            guard let sp = e.pointee.fts_statp else { return nil }
            let st = sp.pointee
            let line = "\(String(cString: e.pointee.fts_path))\u{0}\(st.st_mode) \(st.st_size) \(st.st_ino) "
                + "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec) \(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec)\n"
            digest.update(data: Data(line.utf8))
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public extension String {
    /// Single-quotes a string for POSIX shells.
    var shellQuoted: String { "'" + replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

public extension URL {
    /// Path with the home directory shown as `~`.
    func tildePath(home: URL) -> String {
        let p = standardizedFileURL.path, h = home.standardizedFileURL.path
        if p == h { return "~" }
        if p.hasPrefix(h + "/") { return "~" + p.dropFirst(h.count) }
        return p
    }
}

public enum Clock {
    public static func millis() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    public static func stamp(_ d: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: d)
    }
}

/// Which directory a path is, independent of its name: (device, inode).
public struct DirIdentity: Codable, Hashable, Sendable {
    public var device: UInt64
    public var inode: UInt64
    public init(device: UInt64, inode: UInt64) { self.device = device; self.inode = inode }
}
