import Darwin
import Foundation

/// What Ornetic says about Grok Build writes. Never includes text from the file.
public enum GrokWords {
    public static let busy = "Grok Build's settings file is being changed. Try again in a moment."
    public static let stale = "This changed while you were looking at it. Try again."
    public static let checkFailed = "Grok Build couldn't read this server, so nothing was changed."
    public static let unsafeForm = "Grok Build's settings file has this server in a form Ornetic can't change safely. Change it in that file, or remove it there and add it again here."
    public static let undoChanged = "Can't undo: Grok Build changed this server since."
    public static let alsoChanged = "Grok Build also changed the file."
    public static let brokenLink = "Grok Build's settings file is a link to a file that isn't there, so nothing was changed."
    public static let manyNames = "Grok Build's settings file has more than one name on disk, so Ornetic won't change it."
    public static let otherOwner = "Grok Build's settings file belongs to another user, so Ornetic won't change it."
    public static let notAFile = "Grok Build's settings file isn't a plain file, so Ornetic won't change it."
    public static let tooBig = "Grok Build's settings file is too large to change safely."
    public static func unreadable(_ why: String) -> String {
        "Grok Build's settings file couldn't be read (\(why)), so nothing was changed."
    }
}

/// Grok Build: servers live in `$GROK_HOME/config.toml`. Each change edits one server's byte span and leaves
/// every other byte of the file untouched.
public final class GrokBackend: ConfigBackend, @unchecked Sendable {
    public let identity: Identity
    let env: PDEnvironment
    let check: GrokChecking
    /// Test hooks standing in for another app: after the bytes are read, before the swap, after the swap.
    var afterRead: (() -> Void)?
    var beforeSwap: (() -> Void)?
    var afterSwap: (() -> Void)?
    var ownerUID: uid_t = getuid()
    private(set) var races = 0
    static let maxBytes = 16 << 20

    private var planId: String?
    /// Each server's canonical value fingerprint as last seen.
    private var lastScan: [String: String]?
    private var note: String?

    public init(env: PDEnvironment, check: GrokChecking, identity: Identity) {
        self.env = env
        self.check = check
        self.identity = identity
    }

    public var home: URL { identity.dir }
    public var file: URL { home.appendingPathComponent("config.toml") }

    // MARK: The file as read

    struct Loaded {
        var real: URL
        var exists: Bool
        var data: Data
        var inode: UInt64
        var mode: mode_t
        var doc: TOMLDocument
        var servers: CodexServers
        var sha: String { Hashing.sha256Hex(data) }

        func text(_ span: CodexServerSpan) -> Data { data.subdata(in: span.range) }

        /// Canonical TOMLValue fingerprints so formatting-only re-serialization by `grok plugin`
        /// (stripping comments or expanding inline tables) never breaks Undo for untouched MCP servers.
        func hashes() -> [String: String] {
            var out: [String: String] = [:]
            for (n, e) in servers.entries {
                switch e {
                case .standard(let s): out[n] = Hashing.sha256Hex(TOMLCanonical.encode(.table(s.value)))
                case .unsafe: out[n] = "unsafe"
                }
            }
            return out
        }
    }

    func resolve() throws -> URL {
        var st = stat()
        if lstat(file.path, &st) != 0 {
            if errno == ENOENT { return file }
            throw PDError.io("Grok Build's settings file can't be opened.")
        }
        guard (st.st_mode & S_IFMT) == S_IFLNK else { return file }
        var target = stat()
        guard stat(file.path, &target) == 0 else { throw PDError.refused(GrokWords.brokenLink) }
        return URL(fileURLWithPath: FileOps.realPath(file))
    }

    func load() throws -> Loaded {
        let real = try resolve()
        let fd = open(real.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            guard errno == ENOENT else { throw PDError.io("Grok Build's settings file can't be opened.") }
            let doc = try parse(Data())
            return Loaded(real: real, exists: false, data: Data(), inode: 0, mode: 0o600, doc: doc, servers: CodexServers(doc))
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw PDError.io("Grok Build's settings file can't be opened.") }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw PDError.refused(GrokWords.notAFile) }
        guard st.st_nlink <= 1 else { throw PDError.refused(GrokWords.manyNames) }
        guard st.st_uid == ownerUID else { throw PDError.refused(GrokWords.otherOwner) }
        guard st.st_size <= Int64(Self.maxBytes) else { throw PDError.refused(GrokWords.tooBig) }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR { continue }; throw PDError.io("Grok Build's settings file can't be read.") }
            if n == 0 { break }
            data.append(contentsOf: buf[0..<n])
            if data.count > Self.maxBytes { throw PDError.refused(GrokWords.tooBig) }
        }
        afterRead?()
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_size == Int64(data.count) else { throw PDError.refused(GrokWords.busy) }
        let doc = try parse(data)
        return Loaded(real: real, exists: true, data: data, inode: UInt64(st.st_ino), mode: st.st_mode & 0o7777,
                      doc: doc, servers: CodexServers(doc))
    }

    func loadSettled() throws -> Loaded {
        for _ in 0..<3 {
            do { return try load() } catch PDError.refused(let why) where why == GrokWords.busy { usleep(100_000) }
        }
        return try load()
    }

    func parse(_ data: Data) throws -> TOMLDocument {
        do { return try TOMLDocument(data: data) } catch let e as TOMLError {
            throw PDError.refused(GrokWords.unreadable(e.errorDescription ?? "line \(e.line)"))
        }
    }

    static func facts(_ e: CodexServerEntry, name: String) -> GrokServerFacts {
        switch e {
        case .unsafe: return GrokServerFacts(unsupported: GrokWords.unsafeForm)
        case .standard(let span):
            var f = GrokServerFacts(enabled: GrokServer.isEnabled(span.value))
            if case .failure(let u) = GrokServer.toClaude(name: name, span.value) {
                f.unsupported = u.reason
            }
            return f
        }
    }

    func describe(_ f: Loaded, _ name: String) -> JSONValue? {
        switch f.servers.entries[name] {
        case nil: return nil
        case .unsafe?: return GrokPlaceholder.make(reason: GrokWords.unsafeForm, textHash: "unsafe")
        case .standard(let span)?:
            switch GrokServer.toClaude(name: name, span.value) {
            case .success(let def): return def
            case .failure(let u): return GrokPlaceholder.make(reason: u.reason, textHash: Hashing.sha256Hex(f.text(span)))
            }
        }
    }

    // MARK: ConfigBackend

    public func prepare(planId: String) throws -> URL? {
        self.planId = planId
        guard FileOps.isDirectory(home) else { throw PDError.precondition("Grok Build's folder for \(identity.displayName) isn't there.") }
        lastScan = try loadSettled().hashes()
        return nil
    }

    public func read() -> ClaudeConfig {
        guard FileOps.isDirectory(home) else { return .missing }
        do {
            let f = try loadSettled()
            var servers: [String: JSONValue] = [:]
            var facts: [String: GrokServerFacts] = [:]
            for n in f.servers.entries.keys {
                servers[n] = describe(f, n)
                facts[n] = Self.facts(f.servers.entries[n]!, name: n)
            }
            var c = ClaudeConfig(status: .ok, mcpServers: servers, account: nil, connectorsEverConnected: [], needsAuth: [],
                                 projectServerCount: 0, fileHash: f.exists ? f.sha : nil)
            c.grok = facts
            c.grokCompat = GrokCompat.read(from: f.doc)
            return c
        } catch {
            return ClaudeConfig(status: .unreadable(error.localizedDescription), mcpServers: [:], account: nil,
                                connectorsEverConnected: [], needsAuth: [], projectServerCount: 0, fileHash: nil)
        }
    }

    public func entryHashes() -> [String: String] { (try? loadSettled().hashes()) ?? [:] }

    public func definition(for op: PlanOp) throws -> JSONValue? {
        if let saved = try savedText(for: op) { return saved.def }
        return op.newDef
    }

    public func undoReference(name: String, old: JSONValue, planId: String, accountBackup: URL?) throws -> UndoReference {
        self.planId = planId
        let f = try loadSettled()
        guard let entry = f.servers.entries[name] else { throw PDError.refused(GrokWords.stale) }
        guard case .standard(let span) = entry else { throw PDError.refused(GrokWords.unsafeForm) }
        let copy = try backUp(f)
        return UndoReference(masked: Masking.mask(old), backupPath: copy?.path, anchor: span.anchor,
                             spanHashBefore: Hashing.sha256Hex(f.text(span)))
    }

    public func add(_ name: String, _ def: JSONValue, op: PlanOp) throws {
        if let saved = try savedText(for: op) {
            try change(name, grokCheck: true) { f in
                guard f.servers.entries[name] == nil else { throw PDError.refused(GrokWords.stale) }
                let edit = CodexServerEditor.insert(f.doc, servers: f.servers, text: saved.text, anchor: op.anchor)
                return Planned(edit: edit, target: .exactly(saved.value))
            }
            return
        }
        let keys = try grokKeys(name: name, def)
        try change(name, grokCheck: true) { f in
            guard f.servers.entries[name] == nil else { throw PDError.precondition("\(name) is already in Grok Build's settings file") }
            var text = CodexServerEditor.serverText(name: name, keys: keys, crlf: f.doc.usesCRLF)
            if f.data.isEmpty { text = String(text.drop(while: \.isNewline)) }
            let edit = CodexServerEditor.insert(f.doc, servers: f.servers, text: Data(text.utf8), anchor: nil)
            return Planned(edit: edit, target: .asked(def))
        }
    }

    public func remove(_ name: String, op: PlanOp) throws {
        try change(name, grokCheck: false) { f in
            guard let entry = f.servers.entries[name] else { return nil }
            guard case .standard(let span) = entry else { throw PDError.refused(GrokWords.unsafeForm) }
            try self.unchanged(f, name, since: op)
            var edit = CodexServerEditor.remove(f.doc, span: span)
            if op.removesFinalNewline == true { edit = CodexBackend.withoutAddedFinalNewline(edit, original: f.data, span: span) }
            return Planned(edit: edit, target: .absent)
        }
    }

    public func replace(_ name: String, _ def: JSONValue, old: JSONValue, op: PlanOp) throws {
        if let saved = try savedText(for: op) {
            try change(name, grokCheck: true) { f in
                guard case .standard(let span)? = f.servers.entries[name] else { throw PDError.refused(GrokWords.stale) }
                var restored = saved.text
                // If original was at EOF without trailing newline and a later section now follows, keep a newline.
                if restored.last != UInt8(ascii: "\n"), span.range.upperBound < f.data.count {
                    restored.append(CodexServerEditor.lineEnding(f.doc))
                }
                let edit = CodexBackend.splice(f.data, span.range, restored)
                return Planned(edit: edit, target: .exactly(saved.value))
            }
            return
        }
        let keys = try grokKeys(name: name, def)
        try change(name, grokCheck: true) { f in
            guard let entry = f.servers.entries[name] else { throw PDError.refused(GrokWords.stale) }
            guard case .standard(let span) = entry else { throw PDError.refused(GrokWords.unsafeForm) }
            try self.unchanged(f, name, since: op)
            let body = CodexServerEditor.bodyText(keys: GrokServer.withKeptKeys(keys, from: span.value), crlf: f.doc.usesCRLF)
            let edit = CodexServerEditor.replaceBody(f.doc, span: span, body: Data(body.utf8))
            return Planned(edit: edit, target: .asked(def))
        }
    }

    public func same(_ a: JSONValue, _ b: JSONValue) -> Bool { Self.equal(a, b) }

    public static func equal(_ a: JSONValue, _ b: JSONValue) -> Bool {
        if GrokPlaceholder.isPlaceholder(a) || GrokPlaceholder.isPlaceholder(b) { return a == b }
        guard case .success(let ca) = GrokServer.compared(a), case .success(let cb) = GrokServer.compared(b) else { return false }
        return Normalizer.equal(ca, cb)
    }

    public func addInverse(_ name: String, _ def: JSONValue, op: PlanOp) -> PlanOp {
        var inv = PlanOp(kind: .mcpRemove, identitySlug: identity.slug, name: name)
        if let f = try? loadSettled(), f.exists, !f.data.isEmpty, !f.doc.hasFinalNewline {
            let text = CodexServerEditor.serverText(name: name, keys: [], crlf: f.doc.usesCRLF)
            let anchor = op.backupPath != nil ? op.anchor : nil
            if CodexServerEditor.insert(f.doc, servers: f.servers, text: Data(text.utf8), anchor: anchor).addedFinalNewline {
                inv.removesFinalNewline = true
            }
        }
        return inv
    }

    public func takeNote() -> String? {
        defer { note = nil }
        return note
    }

    // MARK: Writing one server

    enum Target {
        case absent
        case asked(JSONValue)
        case exactly([String: TOMLValue])
    }

    struct Planned {
        var edit: TOMLEdit
        var target: Target
    }

    func change(_ name: String, grokCheck: Bool, _ build: (Loaded) throws -> Planned?) throws {
        note = nil
        var checked = false
        for attempt in 0..<2 {
            let f = try loadSettled()
            let before = f.hashes()
            if let seen = lastScan, seen != before { throw PDError.refused(GrokWords.stale) }
            guard let planned = try build(f) else { lastScan = before; return }
            let after = try verify(f, planned, name)
            try backUp(f)
            try firstBackUp(f)
            if grokCheck && !checked {
                try askGrok(name, after)
                checked = true
            }
            switch try swapIn(f, planned.edit.data) {
            case .raced:
                races += 1
                if attempt == 0 { continue }
                throw PDError.refused(GrokWords.busy)
            case .done:
                afterSwap?()
            }
            guard let now = try? loadSettled() else { lastScan = nil; return }
            lastScan = now.hashes()
            if now.data != planned.edit.data, matches(now, planned.target, name) { note = GrokWords.alsoChanged }
            return
        }
    }

    func unchanged(_ f: Loaded, _ name: String, since op: PlanOp) throws {
        guard let want = op.oldDef else { return }
        guard let now = describe(f, name), now == want || same(now, want) else { throw PDError.refused(GrokWords.stale) }
    }

    func verify(_ f: Loaded, _ p: Planned, _ name: String) throws -> Loaded {
        let e = p.edit, old = f.data, new = e.data, r = e.replacedRange
        func fail(_ why: String) -> PDError { .verifyMismatch("\(name): \(why)") }
        guard r.lowerBound >= 0, r.upperBound <= old.count,
              new.count == old.count - r.count + e.inserted.count,
              new.prefix(r.lowerBound) == old.prefix(r.lowerBound),
              new.suffix(old.count - r.upperBound) == old.suffix(old.count - r.upperBound),
              new.subdata(in: r.lowerBound..<(r.lowerBound + e.inserted.count)) == e.inserted
        else { throw fail("the change touched more than one place") }
        let doc: TOMLDocument
        do { doc = try TOMLDocument(data: new) } catch { throw fail("the result wouldn't parse") }
        let servers = CodexServers(doc)
        let a = f.servers.entries.filter { $0.key != name }, b = servers.entries.filter { $0.key != name }
        guard Set(a.keys) == Set(b.keys) else { throw fail("another server appeared or went") }
        for (n, x) in a {
            switch (x, b[n]!) {
            case (.standard(let s), .standard(let t)) where CodexBackend.equal(.table(s.value), .table(t.value)): continue
            case (.unsafe, .unsafe): continue
            default: throw fail("another server changed")
            }
        }
        guard CodexBackend.equal(.table(f.servers.tableKeys), .table(servers.tableKeys)) else { throw fail("[mcp_servers] itself changed") }
        var rootBefore = f.doc.root, rootAfter = doc.root
        rootBefore["mcp_servers"] = nil; rootAfter["mcp_servers"] = nil
        guard CodexBackend.equal(.table(rootBefore), .table(rootAfter)) else { throw fail("another setting changed") }
        let after = Loaded(real: f.real, exists: true, data: new, inode: f.inode, mode: f.mode, doc: doc, servers: servers)
        guard matches(after, p.target, name) else { throw fail("it wouldn't read back as asked") }
        return after
    }

    func matches(_ f: Loaded, _ target: Target, _ name: String) -> Bool {
        switch target {
        case .absent:
            return f.servers.entries[name] == nil
        case .exactly(let value):
            guard case .standard(let span)? = f.servers.entries[name] else { return false }
            return CodexBackend.equal(.table(span.value), .table(value))
        case .asked(let def):
            guard case .standard(let span)? = f.servers.entries[name],
                  case .success(let got) = GrokServer.toClaude(name: name, span.value) else { return false }
            return same(got, def)
        }
    }

    func askGrok(_ name: String, _ after: Loaded) throws {
        guard case .standard(let span)? = after.servers.entries[name] else { return }
        let text = after.data.subdata(in: span.headerRange.lowerBound..<span.range.upperBound)
        if check.check(name: name, serverText: text) == .failed { throw PDError.refused(GrokWords.checkFailed) }
    }

    enum SwapResult { case done, raced }

    func swapIn(_ f: Loaded, _ data: Data) throws -> SwapResult {
        let dir = f.real.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".config.toml.pd-\(UUID().uuidString.prefix(8).lowercased()).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PDError.io("Couldn't write next to Grok Build's settings file.") }
        let wrote = data.withUnsafeBytes { buf -> Bool in
            guard let base = buf.baseAddress else { return true }
            var off = 0
            while off < buf.count {
                let n = write(fd, base.advanced(by: off), buf.count - off)
                if n < 0 { if errno == EINTR { continue }; return false }
                off += n
            }
            return true
        }
        let synced = wrote && fsync(fd) == 0 && fchmod(fd, f.exists ? f.mode : 0o600) == 0
        close(fd)
        guard synced else { unlink(tmp.path); throw PDError.io("Couldn't write next to Grok Build's settings file.") }
        beforeSwap?()

        guard f.exists else {
            if renamex_np(tmp.path, f.real.path, UInt32(RENAME_EXCL)) == 0 { return .done }
            let e = errno
            unlink(tmp.path)
            if e == EEXIST { return .raced }
            throw PDError.io("Couldn't create Grok Build's settings file.")
        }
        if renamex_np(tmp.path, f.real.path, UInt32(RENAME_SWAP)) == 0 {
            if CodexBackend.isFile(tmp, inode: f.inode, sha: f.sha) { unlink(tmp.path); return .done }
            _ = renamex_np(tmp.path, f.real.path, UInt32(RENAME_SWAP))
            unlink(tmp.path)
            return .raced
        }
        let e = errno
        guard e == ENOTSUP || e == EINVAL else { unlink(tmp.path); throw PDError.io("Couldn't replace Grok Build's settings file.") }
        guard CodexBackend.isFile(f.real, inode: f.inode, sha: f.sha) else { unlink(tmp.path); return .raced }
        guard rename(tmp.path, f.real.path) == 0 else { unlink(tmp.path); throw PDError.io("Couldn't replace Grok Build's settings file.") }
        return .done
    }

    // MARK: Backups

    @discardableResult
    func backUp(_ f: Loaded) throws -> URL? {
        guard f.exists else { return nil }
        let dir = env.backupsDir.appendingPathComponent(planId ?? "grok-\(Clock.stamp())")
        try FileOps.ensureDirectory(env.backupsDir, mode: 0o700)
        try FileOps.ensureDirectory(dir, mode: 0o700)
        let prefix = "\(identity.slug).", suffix = ".config.toml"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let numbers = names.compactMap { n -> Int? in
            guard n.hasPrefix(prefix), n.hasSuffix(suffix) else { return nil }
            return Int(n.dropFirst(prefix.count).dropLast(suffix.count))
        }
        if let last = numbers.max() {
            let u = dir.appendingPathComponent("\(prefix)\(last)\(suffix)")
            if Hashing.fileSHA256(u) == f.sha { return u }
        }
        let u = dir.appendingPathComponent("\(prefix)\((numbers.max() ?? 0) + 1)\(suffix)")
        try GrokCheck.writeSecure(f.data, to: u)
        return u
    }

    func firstBackUp(_ f: Loaded) throws {
        guard BackupStore.firstWriteBackup(env, slug: identity.slug) == nil else { return }
        let dir = env.backupsDir.appendingPathComponent("first-\(identity.slug)-\(Clock.stamp())")
        try FileOps.ensureDirectory(env.backupsDir, mode: 0o700)
        try FileOps.ensureDirectory(dir, mode: 0o700)
        if f.exists { try GrokCheck.writeSecure(f.data, to: dir.appendingPathComponent("config.toml")) }
        else { try GrokCheck.writeSecure(Data(), to: dir.appendingPathComponent("config.toml.absent")) }
    }

    func savedText(for op: PlanOp) throws -> (text: Data, value: [String: TOMLValue], def: JSONValue)? {
        guard op.kind.isMCP, let path = op.backupPath else { return nil }
        let url = URL(fileURLWithPath: path)
        guard FileOps.exists(url) else { throw PDError.precondition("The backup holding \(op.name)'s previous definition has expired") }
        let data = try Data(contentsOf: url)
        guard let doc = try? TOMLDocument(data: data) else { throw PDError.precondition("The backup holding \(op.name) can't be read") }
        let backup = Loaded(real: url, exists: true, data: data, inode: 0, mode: 0o600, doc: doc, servers: CodexServers(doc))
        guard case .standard(let span)? = backup.servers.entries[op.name] else { throw PDError.precondition("The backup doesn't contain \(op.name)") }
        let text = backup.text(span)
        if let want = op.spanHashBefore, Hashing.sha256Hex(text) != want {
            throw PDError.precondition("The backup of \(op.name) doesn't match what was there, so it can't be put back.")
        }
        return (text, span.value, describe(backup, op.name)!)
    }

    // MARK: Helpers

    func grokKeys(name: String, _ def: JSONValue) throws -> [(String, TOMLValue)] {
        let keys: [(String, TOMLValue)]
        switch GrokServer.fromClaude(name: name, def) {
        case .success(let k): keys = k
        case .failure(let u): throw PDError.refused(u.reason)
        }
        for (k, v) in keys {
            if k == "url", case .string(let s) = v {
                let l = s.lowercased()
                guard l.hasPrefix("http://") || l.hasPrefix("https://") else {
                    throw PDError.invalidDefinition("the address must start with http:// or https://")
                }
            }
            if k == "command", case .string(let s) = v, s.trimmingCharacters(in: .whitespaces).isEmpty {
                throw PDError.invalidDefinition("the command is empty")
            }
        }
        return keys
    }
}
