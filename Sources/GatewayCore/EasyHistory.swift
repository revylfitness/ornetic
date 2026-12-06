import Foundation
import SQLite3
import CryptoKit
import Darwin

/// A single SQLite read transaction sees committed WAL frames. Keep large
/// archives out of the JSON envelope; each private chunk is authenticated.
public enum EasyHistory {
    public struct Summary: Codable, Equatable, Sendable {
        public let events, succeeded, failed, canceled, input, output, reasoning, cacheRead, cacheWrite, total: Int64
        public let pendingInbox, failedInbox: Int64
        public var inboxResolved: Bool { pendingInbox == 0 && failedInbox == 0 }
    }
    public struct Copy: Codable, Sendable {
        // Older archives embedded a complete SQLite database in this field.
        let bytes: Data?
        public let rows: [String:Int64]
        let chunks: [String]?, length: Int?, digest: String?
        public let summary: Summary?
        public let report: Report?
    }
    static let chunkSize = 4 << 20, maximum = 1 << 30
    static func query(_ db: OpaquePointer,_ sql: String,_ visit: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&statement,nil) == SQLITE_OK, let stmt = statement else { throw GatewayError.corrupt }
        defer { sqlite3_finalize(stmt) }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return
            case SQLITE_ROW: try visit(stmt)
            default: throw GatewayError.corrupt
            }
        }
    }
    private static func check(_ db: OpaquePointer) throws {
        var ok = false
        try query(db,"PRAGMA quick_check") { stmt in
            guard let c = sqlite3_column_text(stmt,0), String(cString:c) == "ok" else { throw GatewayError.corrupt }; ok = true
        }
        guard ok else { throw GatewayError.corrupt }
    }
    private static func counts(_ db: OpaquePointer) throws -> [String:Int64] {
        var tables: [String] = [], rows: [String:Int64] = [:]
        try query(db,"SELECT name, type FROM pragma_table_list WHERE schema='main' AND name NOT LIKE 'sqlite_%'") { stmt in
            guard let name = sqlite3_column_text(stmt,0), let t = sqlite3_column_text(stmt,1), tables.count < 512 else { throw GatewayError.corrupt }
            switch String(cString:t) { case "table": tables.append(String(cString:name)); case "view": break; default: throw GatewayError.unsupported }
        }
        for name in tables {
            let quoted = name.replacingOccurrences(of:"\"",with:"\"\"")
            try query(db,"SELECT count(*) FROM \"" + quoted + "\"") { rows[name] = sqlite3_column_int64($0,0) }
        }
        return rows
    }
    // Mirror the pinned GUI's summary predicates. Never select prompts, raw inbox
    // records, key displays, failure bodies, or other identifying metadata.
    private static func totals(_ db: OpaquePointer, rows: [String:Int64]) throws -> Summary? {
        guard rows["usage_events"] != nil, rows["usage_inbox"] != nil else { return nil }
        var pending: Int64 = 0, failures: Int64 = 0
        try query(db,"SELECT status,count(*) FROM usage_inbox GROUP BY status") {
            guard let c = sqlite3_column_text($0,0) else { throw GatewayError.corrupt }
            switch String(cString:c) {
            case "processed": break
            case "pending": pending += sqlite3_column_int64($0,1)
            default: failures += sqlite3_column_int64($0,1)
            }
        }
        var summary: Summary?
        try query(db,"""
            SELECT COUNT(*), COUNT(CASE WHEN failed=0 THEN 1 END), COUNT(CASE WHEN failed!=0 AND canceled=0 THEN 1 END),
              COUNT(CASE WHEN canceled!=0 THEN 1 END),
              COALESCE(SUM(input_tokens),0),COALESCE(SUM(output_tokens),0),COALESCE(SUM(reasoning_tokens),0),
              COALESCE(SUM(cache_read_tokens),0),COALESCE(SUM(cache_creation_tokens),0),COALESCE(SUM(total_tokens),0)
              FROM usage_events
            """) { stmt in
            guard (0..<10).allSatisfy({ sqlite3_column_type(stmt,Int32($0)) == SQLITE_INTEGER && sqlite3_column_int64(stmt,Int32($0)) >= 0 }) else { throw GatewayError.corrupt }
            let n = (0..<10).map { sqlite3_column_int64(stmt,Int32($0)) }
            summary = .init(events:n[0],succeeded:n[1],failed:n[2],canceled:n[3],input:n[4],output:n[5],
                            reasoning:n[6],cacheRead:n[7],cacheWrite:n[8],total:n[9],pendingInbox:pending,failedInbox:failures)
        }
        return summary
    }
    private static func hasSidecar(_ path: String, _ suffix: String) throws -> Bool {
        var st = stat()
        if lstat(path+suffix,&st) == 0 { return true }
        guard errno == ENOENT else { throw GatewayError.unavailable }
        return false
    }
    // macOS SQLite can require WAL sidecars even to open a clean checkpointed
    // WAL-mode file read-only. Never let an inspection create them, and never
    // assert that a live database is immutable. Use a checked, private memory copy.
    private static func checkpointed<T>(_ path: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        let fd = open(path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK)
        guard fd >= 0 else { throw GatewayError.unavailable }; defer { close(fd) }
        var first = stat()
        guard fstat(fd,&first) == 0, first.st_uid == geteuid(), first.st_mode & S_IFMT == S_IFREG,
              first.st_nlink == 1, (100...maximum).contains(Int(first.st_size)) else { throw GatewayError.blocked }
        func stable() throws -> Bool {
            var st = stat()
            guard lstat(path,&st) == 0, st.st_dev == first.st_dev, st.st_ino == first.st_ino, st.st_size == first.st_size,
                  st.st_mtimespec.tv_sec == first.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec == first.st_mtimespec.tv_nsec,
                  st.st_ctimespec.tv_sec == first.st_ctimespec.tv_sec, st.st_ctimespec.tv_nsec == first.st_ctimespec.tv_nsec else { return false }
            for name in ["-wal","-shm","-journal"] { if try hasSidecar(path,name) { return false } }
            return true
        }
        guard try stable() else { throw GatewayError.busy }
        let size = Int(first.st_size)
        guard let ptr = sqlite3_malloc64(UInt64(size)) else { throw GatewayError.unavailable }
        var owned = true; defer { if owned { sqlite3_free(ptr) } }
        var offset = 0
        while offset < size {
            let n = pread(fd,ptr.advanced(by:offset),min(chunkSize,size-offset),off_t(offset))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw GatewayError.busy }; offset += n
        }
        guard try stable() else { throw GatewayError.busy }
        let bytes = ptr.assumingMemoryBound(to:UInt8.self)
        if bytes[18] == 2 && bytes[19] == 2 { bytes[18] = 1; bytes[19] = 1 }
        var db: OpaquePointer?; defer { sqlite3_close(db) }
        guard sqlite3_open(":memory:",&db) == SQLITE_OK, let db else { throw GatewayError.corrupt }
        owned = false
        guard sqlite3_deserialize(db,"main",bytes,Int64(size),Int64(size),UInt32(SQLITE_DESERIALIZE_READONLY | SQLITE_DESERIALIZE_FREEONCLOSE)) == SQLITE_OK,
              sqlite3_exec(db,"PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; BEGIN",nil,nil,nil) == SQLITE_OK else { throw GatewayError.corrupt }
        return try body(db)
    }
    private static func source<T>(_ root: URL,_ body: (OpaquePointer) throws -> T) throws -> T {
        let real = root.resolvingSymlinksInPath().standardizedFileURL
        let url = real.appendingPathComponent("usage-records/usage.db")
        guard url.resolvingSymlinksInPath().path == url.path else { throw GatewayError.blocked }
        for suffix in ["","-wal","-shm"] {
            var st = stat()
            if lstat(url.path+suffix,&st) != 0 { if suffix != "" && errno == ENOENT { continue }; throw GatewayError.unavailable }
            guard st.st_uid == geteuid(), st.st_nlink == 1, st.st_mode & S_IFMT == S_IFREG, st.st_size <= maximum else { throw GatewayError.blocked }
        }
        var ptr: OpaquePointer?
        defer { sqlite3_close(ptr) }
        guard let parent = realpath(real.path,nil) else { throw GatewayError.blocked }; defer { free(parent) }
        guard let physical = realpath(url.path,nil) else { throw GatewayError.blocked }; defer { free(physical) }
        guard String(cString:physical) == String(cString:parent) + "/usage-records/usage.db" else { throw GatewayError.blocked }
        let path = String(cString:physical)
        let wal = try hasSidecar(path,"-wal"), shm = try hasSidecar(path,"-shm")
        if !wal && !shm { return try checkpointed(path,body) }
        guard wal && shm else { throw GatewayError.busy }
        guard sqlite3_open_v2(physical,&ptr,SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW,nil) == SQLITE_OK, let db = ptr else { throw GatewayError.corrupt }
        sqlite3_busy_timeout(db,500)
        guard sqlite3_exec(db,"PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; BEGIN",nil,nil,nil) == SQLITE_OK else { throw GatewayError.busy }
        return try body(db)
    }
    public static func inspect(inside root: URL) throws -> Summary? {
        try source(root) { db in try totals(db,rows:counts(db)) }
    }
    static func inspect(inside root: URL, secret: SymmetricKey) throws -> (Summary?,Report?) {
        try source(root) { db in
            let rows = try counts(db)
            return (try totals(db,rows:rows), try report(db,rows:rows,secret:secret))
        }
    }
    /// Compare entire committed SQLite images, including edits that leave every
    /// counter unchanged. Use the same serialization as the archive, without
    /// adding chunks or writing anything to the source.
    static func matches(_ copy: Copy, inside root: URL) throws -> Bool {
        guard let length = copy.length, let digest = copy.digest else { return false }
        return try source(root) { db in
            var pages: Int64 = 0, pageSize: Int64 = 0
            try query(db,"PRAGMA page_count") { pages = sqlite3_column_int64($0,0) }
            try query(db,"PRAGMA page_size") { pageSize = sqlite3_column_int64($0,0) }
            guard pageSize > 0, pages > 0, pages <= Int64(maximum)/pageSize, pages*pageSize == length else { return false }
            var size: Int64 = 0
            guard let bytes = sqlite3_serialize(db,"main",&size,0) else { throw GatewayError.unavailable }
            defer { sqlite3_free(bytes) }
            guard size == length else { return false }
            let data = Data(bytesNoCopy:bytes,count:length,deallocator:.none)
            return Data(SHA256.hash(data:data)).base64EncodedString() == digest
        }
    }
    private static func directory(_ vault: GatewayVault) throws -> URL {
        let stage = vault.root.appendingPathComponent("stage"), dir = stage.appendingPathComponent("history")
        try GatewayDisk.privateDirectory(stage); try GatewayDisk.privateDirectory(dir)
        return dir
    }
    private static func chunkName(_ data: Data, _ vault: GatewayVault) throws -> String {
        try vault.fingerprint(data)
    }
    // SHA-256 HMAC as supplied by GatewayVault is base64; use a single safe path component.
    private static func file(_ name: String, _ dir: URL) throws -> URL {
        guard let raw = Data(base64Encoded:name), raw.count == 32, raw.base64EncodedString() == name else { throw GatewayError.corrupt }
        return dir.appendingPathComponent(raw.map { String(format:"%02x",$0) }.joined()+".sealed")
    }
    static func snapshot(inside root: URL, in vault: GatewayVault) throws -> Copy {
        let dir = try directory(vault)
        return try source(root) { db in
            var pageSize: Int64 = 0, pages: Int64 = 0
            try query(db,"PRAGMA page_size") { pageSize = sqlite3_column_int64($0,0) }
            try query(db,"PRAGMA page_count") { pages = sqlite3_column_int64($0,0) }
            guard pageSize > 0, pages > 0, pages <= Int64(maximum)/pageSize else { throw GatewayError.blocked }
            try check(db)
            let rows = try counts(db), summary = try totals(db,rows:rows)
            let groups = try report(db,rows:rows,secret:SymmetricKey(data:vault.workerKey()))
            var size: sqlite3_int64 = 0
            // sqlite3_serialize reads logical pages from this pinned snapshot, including WAL.
            guard let data = sqlite3_serialize(db,"main",&size,0) else { throw GatewayError.unavailable }
            defer { sqlite3_free(data) }
            guard sqlite3_exec(db,"COMMIT",nil,nil,nil) == SQLITE_OK, size == pages*pageSize else { throw GatewayError.corrupt }
            var hash = SHA256(), chunks: [String] = []
            for offset in stride(from:0,to:Int(size),by:chunkSize) {
                let bytes = Data(bytes:data.advanced(by:offset),count:min(chunkSize,Int(size)-offset))
                hash.update(data:bytes)
                let key = try chunkName(bytes,vault), path = try file(key,dir)
                if !FileManager.default.fileExists(atPath:path.path) {
                    try GatewayDisk.write(vault.seal(bytes,purpose:"easy-history-v1:"+key),to:path)
                }
                chunks.append(key)
            }
            return Copy(bytes:nil,rows:rows,chunks:chunks,length:Int(size),digest:Data(hash.finalize()).base64EncodedString(),summary:summary,report:groups)
        }
    }
    /// Assemble and reopen the sealed copy independently. A missing chunk, altered
    /// row count or mismatched meter fails before a new stage may be published.
    @discardableResult public static func verify(_ copy: Copy, in vault: GatewayVault) throws -> Summary? {
        let size = copy.length ?? copy.bytes?.count ?? 0
        guard (100...maximum).contains(size), let ptr = sqlite3_malloc64(UInt64(size)) else { throw GatewayError.corrupt }
        var owned = true
        defer { if owned { sqlite3_free(ptr) } }
        if let raw = copy.bytes, copy.chunks == nil { raw.copyBytes(to:ptr.assumingMemoryBound(to:UInt8.self),count:size) }
        else {
            guard let keys = copy.chunks, keys.count == (size-1)/chunkSize+1 else { throw GatewayError.corrupt }
            let dir = try directory(vault)
            var offset = 0, hash = SHA256()
            for key in keys {
                let blob = try GatewayDisk.read(file(key,dir),max:chunkSize+128)
                let data = try vault.unseal(blob,purpose:"easy-history-v1:"+key)
                guard data.count == min(chunkSize,size-offset), try chunkName(data,vault) == key else { throw GatewayError.corrupt }
                hash.update(data:data); data.copyBytes(to:ptr.advanced(by:offset).assumingMemoryBound(to:UInt8.self),count:data.count)
                offset += data.count
            }
            guard offset == size, Data(hash.finalize()).base64EncodedString() == copy.digest else { throw GatewayError.corrupt }
        }
        let bytes = ptr.assumingMemoryBound(to:UInt8.self)
        // SQLite's deserialize API cannot attach a WAL sidecar. These two mode bytes
        // belong only to the temporary verification view; the archived bytes stay exact.
        if bytes[18] == 2 && bytes[19] == 2 { bytes[18] = 1; bytes[19] = 1 }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(":memory:",&db) == SQLITE_OK, let db else { throw GatewayError.corrupt }
        owned = false // FREEONCLOSE also frees on a failed deserialize.
        guard sqlite3_deserialize(db,"main",bytes,Int64(size),Int64(size),UInt32(SQLITE_DESERIALIZE_READONLY | SQLITE_DESERIALIZE_FREEONCLOSE)) == SQLITE_OK,
              sqlite3_exec(db,"PRAGMA trusted_schema=OFF; PRAGMA query_only=ON",nil,nil,nil) == SQLITE_OK else { throw GatewayError.corrupt }
        try check(db)
        let rows = try counts(db), summary = try totals(db,rows:rows)
        guard rows == copy.rows, copy.chunks == nil || summary == copy.summary else { throw GatewayError.corrupt }
        if let saved = copy.report {
            guard try report(db,rows:rows,secret:SymmetricKey(data:vault.workerKey())) == saved else { throw GatewayError.corrupt }
        }
        return summary
    }
}
