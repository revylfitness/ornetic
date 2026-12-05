import Foundation
import Darwin

/// What Ornetic says about Codex writes. None of these ever include text from the file.
public enum CodexWords {
    public static let busy = "Codex's settings file is being changed. Try again in a moment."
    public static let stale = "This changed while you were looking at it. Try again."
    public static let checkFailed = "Codex couldn't read this server, so nothing was changed."
    public static let unsafeForm = "Codex's settings file has this server in a form Ornetic can't change safely. Change it in that file, or remove it there and add it again here."
    public static let undoChanged = "Can't undo: Codex changed this server since."
    public static let alsoChanged = "Codex also changed the file."
    public static let brokenLink = "Codex's settings file is a link to a file that isn't there, so nothing was changed."
    public static let manyNames = "Codex's settings file has more than one name on disk, so Ornetic won't change it."
    public static let otherOwner = "Codex's settings file belongs to another user, so Ornetic won't change it."
    public static let notAFile = "Codex's settings file isn't a plain file, so Ornetic won't change it."
    public static let tooBig = "Codex's settings file is too large to change safely."
    public static func unreadable(_ why: String) -> String { "Codex's settings file couldn't be read (\(why)), so nothing was changed." }
    /// A Codex server that comes with the ChatGPT app (`node_repl`).
    public static let chatGPTAppServer = "Comes with the ChatGPT app"
    /// A Codex server that sends `${NAME}` as written (`posthog`): its row says this, with no switch.
    public static let onInCodex = "On in Codex"
    /// The caption under "On in Codex". Only the `${NAME}` parts are ever shown.
    public static func sentAsWritten(_ names: [String]) -> String {
        let refs = names.map { "${\($0)}" }
        let list = refs.count <= 1 ? (refs.first ?? "") : refs.dropLast().joined(separator: ", ") + " and " + refs.last!
        return "Codex sends \(list) as written. It doesn't fill \(refs.count == 1 ? "it" : "them") in."
    }

    public static func sameName(_ name: String, kind: CodexOtherLayer.Kind) -> String {
        switch kind {
        case .project: return "A project's Codex settings also have a server called \(name), so Codex wouldn't start there. Nothing was changed."
        case .profile: return "Another Codex settings file also has a server called \(name), so Codex wouldn't start with it. Nothing was changed."
        }
    }
}

/// A Codex server that can't be compared with Claude's form (it uses something only one side understands, or it's
/// written in a form we won't edit). It stands in for the server so it's never equal to anything in the shared list,
/// while two reads of the same text are equal.
public enum CodexPlaceholder {
    public static let reasonKey = "x-codex-unsupported"
    public static let textKey = "x-codex-span"
    public static func make(reason: String, textHash: String) -> JSONValue {
        .object([reasonKey: .string(reason), textKey: .string(textHash)])
    }
    public static func reason(_ def: JSONValue) -> String? { def.objectValue?[reasonKey]?.stringValue }
    public static func isPlaceholder(_ def: JSONValue) -> Bool { reason(def) != nil }
}

/// Codex: servers live in `$CODEX_HOME/config.toml`. Each change edits one server's text and leaves every other
/// byte of the file as it was (PLAN-codex §4, steps 1–10).
public final class CodexBackend: ConfigBackend, @unchecked Sendable {
    public let identity: Identity
    let env: PDEnvironment
    let check: CodexChecking
    /// `/etc/codex/config.toml` (from the environment); tests point it elsewhere.
    var systemFile: URL
    /// Test hooks standing in for another app: after the bytes are read, before the swap, after the swap.
    var afterRead: (() -> Void)?
    var beforeSwap: (() -> Void)?
    var afterSwap: (() -> Void)?
    /// Whose file Ornetic may change; tests pretend to be someone else.
    var ownerUID: uid_t = getuid()
    /// The live check's test server goes in turned off (`enabled = false`), so no Codex session ever starts it.
    var addsTurnedOff = false
    /// How many swaps found the file changed underneath them (each one is retried once).
    private(set) var races = 0
    static let maxBytes = 16 << 20

    private var planId: String?
    /// Each server's text fingerprint as last seen: at `prepare`, then after each of this change's own writes.
    private var lastScan: [String: String]?
    private var note: String?

    public init(env: PDEnvironment, check: CodexChecking, identity: Identity) {
        self.env = env
        self.check = check
        self.identity = identity
        self.systemFile = env.codexSystemConfig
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

        func hashes() -> [String: String] {
            var out: [String: String] = [:]
            for (n, e) in servers.entries {
                switch e {
                case .standard(let s): out[n] = Hashing.sha256Hex(text(s))
                case .unsafe: out[n] = "unsafe"
                }
            }
            return out
        }
    }

    /// Step 1: the real file. A missing file is fine (it counts as empty); a broken link isn't.
    func resolve() throws -> URL {
        var st = stat()
        if lstat(file.path, &st) != 0 {
            if errno == ENOENT { return file }
            throw PDError.io("Codex's settings file can't be opened.")
        }
        guard (st.st_mode & S_IFMT) == S_IFLNK else { return file }
        var target = stat()
        guard stat(file.path, &target) == 0 else { throw PDError.refused(CodexWords.brokenLink) }
        return URL(fileURLWithPath: FileOps.realPath(file))
    }

    /// Steps 1–3: read, check nobody is mid-write, parse.
    func load() throws -> Loaded {
        let real = try resolve()
        let fd = open(real.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            guard errno == ENOENT else { throw PDError.io("Codex's settings file can't be opened.") }
            let doc = try parse(Data())
            return Loaded(real: real, exists: false, data: Data(), inode: 0, mode: 0o600, doc: doc, servers: CodexServers(doc))
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw PDError.io("Codex's settings file can't be opened.") }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw PDError.refused(CodexWords.notAFile) }
        guard st.st_nlink <= 1 else { throw PDError.refused(CodexWords.manyNames) }
        guard st.st_uid == ownerUID else { throw PDError.refused(CodexWords.otherOwner) }
        guard st.st_size <= Int64(Self.maxBytes) else { throw PDError.refused(CodexWords.tooBig) }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR { continue }; throw PDError.io("Codex's settings file can't be read.") }
            if n == 0 { break }
            data.append(contentsOf: buf[0..<n])
            if data.count > Self.maxBytes { throw PDError.refused(CodexWords.tooBig) }
        }
        afterRead?()
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_size == Int64(data.count) else { throw PDError.refused(CodexWords.busy) }
        let doc = try parse(data)
        return Loaded(real: real, exists: true, data: data, inode: UInt64(st.st_ino), mode: st.st_mode & 0o7777,
                      doc: doc, servers: CodexServers(doc))
    }

    /// `load`, giving Codex a moment when it's in the middle of writing.
    func loadSettled() throws -> Loaded {
        for _ in 0..<3 {
            do { return try load() } catch PDError.refused(let why) where why == CodexWords.busy { usleep(100_000) }
        }
        return try load()
    }

    func parse(_ data: Data) throws -> TOMLDocument {
        do { return try TOMLDocument(data: data) } catch let e as TOMLError {
            throw PDError.refused(CodexWords.unreadable(e.errorDescription ?? "line \(e.line)"))
        }
    }

    /// What the app shows about a server besides its compared form.
    static func facts(_ e: CodexServerEntry, name: String) -> CodexServerFacts {
        switch e {
        case .unsafe: return CodexServerFacts(unsupported: CodexWords.unsafeForm)
        case .standard(let span):
            var f = CodexServerFacts(chatGPTApp: CodexServer.isChatGPTAppServer(span.value), enabled: CodexServer.isEnabled(span.value))
            switch CodexServer.toClaude(name: name, span.value) {
            case .success(let t): f.literalVariables = t.literalVariables
            case .failure(let u): f.unsupported = u.reason
            }
            return f
        }
    }

    /// How a server reads in the compared (Claude) form.
    func describe(_ f: Loaded, _ name: String) -> JSONValue? {
        switch f.servers.entries[name] {
        case nil: return nil
        case .unsafe?: return CodexPlaceholder.make(reason: CodexWords.unsafeForm, textHash: "unsafe")
        case .standard(let span)?:
            switch CodexServer.toClaude(name: name, span.value) {
            case .success(let t): return t.def
            case .failure(let u): return CodexPlaceholder.make(reason: u.reason, textHash: Hashing.sha256Hex(f.text(span)))
            }
        }
    }

    // MARK: ConfigBackend

    public func prepare(planId: String) throws -> URL? {
        self.planId = planId
        guard FileOps.isDirectory(home) else { throw PDError.precondition("Codex's folder for \(identity.displayName) isn't there.") }
        lastScan = try loadSettled().hashes()
        return nil
    }

    public func read() -> ClaudeConfig {
        guard FileOps.isDirectory(home) else { return .missing }
        do {
            let f = try loadSettled()
            var servers: [String: JSONValue] = [:]
            var facts: [String: CodexServerFacts] = [:]
            for n in f.servers.entries.keys {
                servers[n] = describe(f, n)
                facts[n] = Self.facts(f.servers.entries[n]!, name: n)
            }
            var c = ClaudeConfig(status: .ok, mcpServers: servers, account: nil, connectorsEverConnected: [], needsAuth: [],
                                 projectServerCount: 0, fileHash: f.exists ? f.sha : nil)
            c.codex = facts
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
        guard let entry = f.servers.entries[name] else { throw PDError.refused(CodexWords.stale) }
        guard case .standard(let span) = entry else { throw PDError.refused(CodexWords.unsafeForm) }
        let copy = try backUp(f)
        return UndoReference(masked: Masking.mask(old), backupPath: copy?.path, anchor: span.anchor,
                             spanHashBefore: Hashing.sha256Hex(f.text(span)))
    }

    public func add(_ name: String, _ def: JSONValue, op: PlanOp) throws {
        if let saved = try savedText(for: op) {
            // Undo of a remove: the exact text goes back after the server it used to follow.
            try change(name, codexCheck: true) { f in
                guard f.servers.entries[name] == nil else { throw PDError.refused(CodexWords.stale) }
                let edit = CodexServerEditor.insert(f.doc, servers: f.servers, text: saved.text, anchor: op.anchor)
                return Planned(edit: edit, target: .exactly(saved.value))
            }
            return
        }
        var keys = try codexKeys(def)
        if addsTurnedOff { keys.append(("enabled", .bool(false))) }
        try change(name, codexCheck: true) { f in
            guard f.servers.entries[name] == nil else { throw PDError.precondition("\(name) is already in Codex's settings file") }
            var text = CodexServerEditor.serverText(name: name, keys: keys, crlf: f.doc.usesCRLF)
            // A new file starts with the header, not a blank line.
            if f.data.isEmpty { text = String(text.drop(while: \.isNewline)) }
            let edit = CodexServerEditor.insert(f.doc, servers: f.servers, text: Data(text.utf8), anchor: nil)
            return Planned(edit: edit, target: .asked(def))
        }
    }

    public func remove(_ name: String, op: PlanOp) throws {
        try change(name, codexCheck: false) { f in
            guard let entry = f.servers.entries[name] else { return nil }
            guard case .standard(let span) = entry else { throw PDError.refused(CodexWords.unsafeForm) }
            try self.unchanged(f, name, since: op)
            var edit = CodexServerEditor.remove(f.doc, span: span)
            if op.removesFinalNewline == true { edit = Self.withoutAddedFinalNewline(edit, original: f.data, span: span) }
            return Planned(edit: edit, target: .absent)
        }
    }

    public func replace(_ name: String, _ def: JSONValue, old: JSONValue, op: PlanOp) throws {
        if let saved = try savedText(for: op) {
            // Undo of a replace: the server's whole text goes back as it was.
            try change(name, codexCheck: true) { f in
                guard case .standard(let span)? = f.servers.entries[name] else { throw PDError.refused(CodexWords.stale) }
                let edit = Self.splice(f.data, span.range, saved.text)
                return Planned(edit: edit, target: .exactly(saved.value))
            }
            return
        }
        let keys = try codexKeys(def)
        try change(name, codexCheck: true) { f in
            guard let entry = f.servers.entries[name] else { throw PDError.refused(CodexWords.stale) }
            guard case .standard(let span) = entry else { throw PDError.refused(CodexWords.unsafeForm) }
            try self.unchanged(f, name, since: op)
            let body = CodexServerEditor.bodyText(keys: CodexServer.withKeptKeys(keys, from: span.value), crlf: f.doc.usesCRLF)
            let edit = CodexServerEditor.replaceBody(f.doc, span: span, body: Data(body.utf8))
            return Planned(edit: edit, target: .asked(def))
        }
    }

    public func same(_ a: JSONValue, _ b: JSONValue) -> Bool { Self.equal(a, b) }

    /// Codex's comparison: both sides in the compared form; a placeholder only ever equals itself.
    public static func equal(_ a: JSONValue, _ b: JSONValue) -> Bool {
        if CodexPlaceholder.isPlaceholder(a) || CodexPlaceholder.isPlaceholder(b) { return a == b }
        guard case .success(let ca) = CodexServer.compared(a), case .success(let cb) = CodexServer.compared(b) else { return false }
        return Normalizer.equal(ca, cb)
    }

    public func addInverse(_ name: String, _ def: JSONValue, op: PlanOp) -> PlanOp {
        var inv = PlanOp(kind: .mcpRemove, identitySlug: identity.slug, name: name)
        // If the add will also give the file its final line ending, removing the server takes that back too.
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
        /// Must read back the same as this definition.
        case asked(JSONValue)
        /// Must hold exactly this table (text put back from a backup).
        case exactly([String: TOMLValue])
    }

    struct Planned {
        var edit: TOMLEdit
        var target: Target
    }

    /// Steps 2–10 for one server. `build` makes the edit from the file as read, or returns nil when there's nothing to do.
    func change(_ name: String, codexCheck: Bool, _ build: (Loaded) throws -> Planned?) throws {
        note = nil
        var checked = false
        for attempt in 0..<2 {
            let f = try loadSettled()                                         // 1–2
            let before = f.hashes()
            if let seen = lastScan, seen != before { throw PDError.refused(CodexWords.stale) }   // 3
            guard let planned = try build(f) else { lastScan = before; return } // 5
            let after = try verify(f, planned, name)                          // 6
            try backUp(f)                                                     // 4
            try firstBackUp(f)
            if codexCheck && !checked {                                       // 7
                try askCodex(name, after)
                checked = true
            }
            switch try swapIn(f, planned.edit.data) {                         // 8–9
            case .raced:
                races += 1
                if attempt == 0 { continue }
                throw PDError.refused(CodexWords.busy)
            case .done:
                afterSwap?()
            }
            // 10: read back.
            guard let now = try? loadSettled() else { lastScan = nil; return }
            lastScan = now.hashes()
            if now.data != planned.edit.data, matches(now, planned.target, name) { note = CodexWords.alsoChanged }
            return
        }
    }

    /// Step 3: the server must still read as it did when the switch was built (`oldDef`).
    func unchanged(_ f: Loaded, _ name: String, since op: PlanOp) throws {
        guard let want = op.oldDef else { return }
        guard let now = describe(f, name), now == want || same(now, want) else { throw PDError.refused(CodexWords.stale) }
    }

    /// Step 6: our own parser's view of the result.
    func verify(_ f: Loaded, _ p: Planned, _ name: String) throws -> Loaded {
        let e = p.edit, old = f.data, new = e.data, r = e.replacedRange
        func fail(_ why: String) -> PDError { .verifyMismatch("\(name): \(why)") }
        // Exactly one contiguous edit of the bytes that were read.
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
            case (.standard(let s), .standard(let t)) where Self.equal(.table(s.value), .table(t.value)): continue
            case (.unsafe, .unsafe): continue
            default: throw fail("another server changed")
            }
        }
        guard Self.equal(.table(f.servers.tableKeys), .table(servers.tableKeys)) else { throw fail("[mcp_servers] itself changed") }
        var rootBefore = f.doc.root, rootAfter = doc.root
        rootBefore["mcp_servers"] = nil; rootAfter["mcp_servers"] = nil
        guard Self.equal(.table(rootBefore), .table(rootAfter)) else { throw fail("another setting changed") }
        let after = Loaded(real: f.real, exists: true, data: new, inode: f.inode, mode: f.mode, doc: doc, servers: servers)
        guard matches(after, p.target, name) else { throw fail("it wouldn't read back as asked") }
        return after
    }

    /// Whether the file holds the server as asked.
    func matches(_ f: Loaded, _ target: Target, _ name: String) -> Bool {
        switch target {
        case .absent:
            return f.servers.entries[name] == nil
        case .exactly(let value):
            guard case .standard(let span)? = f.servers.entries[name] else { return false }
            return Self.equal(.table(span.value), .table(value))
        case .asked(let def):
            guard case .standard(let span)? = f.servers.entries[name],
                  case .success(let t) = CodexServer.toClaude(name: name, span.value) else { return false }
            return same(t.def, def)
        }
    }

    /// Step 7: ask each Codex build to read the new table, alone and next to any other file that also defines it.
    func askCodex(_ name: String, _ after: Loaded) throws {
        guard case .standard(let span)? = after.servers.entries[name] else { return }
        let text = after.data.subdata(in: span.headerRange.lowerBound..<span.range.upperBound)
        if check.check(serverText: text, layer: nil) == .failed { throw PDError.refused(CodexWords.checkFailed) }
        for layer in otherLayers(defining: name, doc: after.doc) where check.check(serverText: text, layer: layer) == .failed {
            throw PDError.refused(CodexWords.sameName(name, kind: layer.kind))
        }
    }

    /// Other files Codex merges servers from that also define `name`: `<profile>.config.toml` files next to
    /// `config.toml`, trusted projects' `.codex/config.toml`, and `/etc/codex/config.toml`. Never written.
    func otherLayers(defining name: String, doc: TOMLDocument) -> [CodexOtherLayer] {
        var files: [(CodexOtherLayer.Kind, URL)] = []
        let items = (try? FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)) ?? []
        for u in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where u.lastPathComponent.hasSuffix(".config.toml") && u.lastPathComponent != "config.toml" {
            files.append((.profile, u))
        }
        if case .table(let projects)? = doc.root["projects"] {
            for path in projects.keys.sorted() {
                guard case .table(let p)? = projects[path], p["trust_level"] == .string("trusted") else { continue }
                files.append((.project, URL(fileURLWithPath: path).appendingPathComponent(".codex/config.toml")))
            }
        }
        files.append((.project, systemFile))
        var out: [CodexOtherLayer] = []
        for (kind, url) in files {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  ((attrs[.size] as? NSNumber)?.intValue ?? 0) <= Self.maxBytes,
                  let data = try? Data(contentsOf: url), let d = try? TOMLDocument(data: data) else { continue }
            switch CodexServers(d).entries[name] {
            case .standard(let s)?: out.append(CodexOtherLayer(kind: kind, table: data.subdata(in: s.headerRange.lowerBound..<s.range.upperBound)))
            case .unsafe?: out.append(CodexOtherLayer(kind: kind, table: data))
            case nil: continue
            }
        }
        return out
    }

    enum SwapResult { case done, raced }

    /// Steps 8–9: write a temporary file next to the real one, then swap it in, making sure what's swapped out is
    /// exactly what was read.
    func swapIn(_ f: Loaded, _ data: Data) throws -> SwapResult {
        let dir = f.real.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".config.toml.pd-\(UUID().uuidString.prefix(8).lowercased()).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PDError.io("Couldn't write next to Codex's settings file.") }
        let wrote = data.withUnsafeBytes { buf -> Bool in
            var off = 0
            while off < buf.count {
                let n = write(fd, buf.baseAddress!.advanced(by: off), buf.count - off)
                if n < 0 { if errno == EINTR { continue }; return false }
                off += n
            }
            return true
        }
        let synced = wrote && fsync(fd) == 0 && fchmod(fd, f.exists ? f.mode : 0o600) == 0
        close(fd)
        guard synced else { unlink(tmp.path); throw PDError.io("Couldn't write next to Codex's settings file.") }
        beforeSwap?()

        guard f.exists else {
            if renamex_np(tmp.path, f.real.path, UInt32(RENAME_EXCL)) == 0 { return .done }
            let e = errno
            unlink(tmp.path)
            if e == EEXIST { return .raced }
            throw PDError.io("Couldn't create Codex's settings file.")
        }
        if renamex_np(tmp.path, f.real.path, UInt32(RENAME_SWAP)) == 0 {
            // The temporary path now holds what was there. It must be exactly what was read.
            if Self.isFile(tmp, inode: f.inode, sha: f.sha) { unlink(tmp.path); return .done }
            _ = renamex_np(tmp.path, f.real.path, UInt32(RENAME_SWAP))
            unlink(tmp.path)
            return .raced
        }
        let e = errno
        guard e == ENOTSUP || e == EINVAL else { unlink(tmp.path); throw PDError.io("Couldn't replace Codex's settings file.") }
        // A volume without swap: check, then rename over it.
        guard Self.isFile(f.real, inode: f.inode, sha: f.sha) else { unlink(tmp.path); return .raced }
        guard rename(tmp.path, f.real.path) == 0 else { unlink(tmp.path); throw PDError.io("Couldn't replace Codex's settings file.") }
        return .done
    }

    static func isFile(_ url: URL, inode: UInt64, sha: String) -> Bool {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, UInt64(st.st_ino) == inode else { return false }
        guard let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data() else { return false }
        return Hashing.sha256Hex(data) == sha
    }

    // MARK: Backups

    /// Step 4: these exact bytes, for this change, at `<backups>/<change>/<slug>.<n>.config.toml` (0600, folders 0700).
    /// The newest copy for this account is reused when it already holds the same bytes.
    @discardableResult
    func backUp(_ f: Loaded) throws -> URL? {
        guard f.exists else { return nil }
        let dir = env.backupsDir.appendingPathComponent(planId ?? "codex-\(Clock.stamp())")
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
        try CodexCheck.writeSecure(f.data, to: u)
        return u
    }

    /// Before an account's first-ever write, a copy kept until the user deletes it.
    func firstBackUp(_ f: Loaded) throws {
        guard BackupStore.firstWriteBackup(env, slug: identity.slug) == nil else { return }
        let dir = env.backupsDir.appendingPathComponent("first-\(identity.slug)-\(Clock.stamp())")
        try FileOps.ensureDirectory(env.backupsDir, mode: 0o700)
        try FileOps.ensureDirectory(dir, mode: 0o700)
        if f.exists { try CodexCheck.writeSecure(f.data, to: dir.appendingPathComponent("config.toml")) }
        else { try CodexCheck.writeSecure(Data(), to: dir.appendingPathComponent("config.toml.absent")) }
    }

    /// The server's text kept in an op's own backup (Undo). Its fingerprint must match what was recorded.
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

    /// Codex's keys for a definition from the shared list, or why Codex can't have it.
    func codexKeys(_ def: JSONValue) throws -> [(String, TOMLValue)] {
        let keys: [(String, TOMLValue)]
        switch CodexServer.fromClaude(def) {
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

    static func splice(_ data: Data, _ range: Range<Int>, _ text: Data) -> TOMLEdit {
        var out = data.subdata(in: 0..<range.lowerBound)
        out.append(text)
        out.append(data.subdata(in: range.upperBound..<data.count))
        return TOMLEdit(data: out, replacedRange: range, inserted: text, addedFinalNewline: false)
    }

    /// Removing a server that was added to a file without a final line ending: also take back the line ending the
    /// add put before it, so Undo gives the original bytes.
    static func withoutAddedFinalNewline(_ edit: TOMLEdit, original: Data, span: CodexServerSpan) -> TOMLEdit {
        guard edit.replacedRange == span.range, edit.inserted.isEmpty, span.range.upperBound == original.count else { return edit }
        let lo = span.range.lowerBound
        let crlf = lo >= 2 && original[lo - 2] == 0x0D && original[lo - 1] == 0x0A
        let lf = lo >= 1 && original[lo - 1] == 0x0A
        guard crlf || lf else { return edit }
        let start = lo - (crlf ? 2 : 1)
        guard start > 0 else { return edit }
        return splice(original, start..<span.range.upperBound, Data())
    }

    /// Value equality where NaN equals NaN (a file can hold `nan`).
    static func equal(_ a: TOMLValue, _ b: TOMLValue) -> Bool {
        switch (a, b) {
        case (.float(let x), .float(let y)): return x == y || (x.isNaN && y.isNaN)
        case (.array(let x), .array(let y)): return x.count == y.count && zip(x, y).allSatisfy { equal($0, $1) }
        case (.table(let x), .table(let y)):
            return x.count == y.count && x.allSatisfy { k, v in y[k].map { equal(v, $0) } ?? false }
        default: return a == b
        }
    }
}
