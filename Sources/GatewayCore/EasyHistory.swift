import Foundation
import SQLite3
import Darwin

/// Copy one committed SQLite snapshot, including WAL frames. Never checkpoint the source or copy a live WAL as a pair.
public enum EasyHistory {
    public struct Copy:Codable,Sendable {public let bytes:Data;public let rows:[String:Int64]}
    public static func snapshot(_ url:URL, inside root:URL) throws -> Copy {
        let real=root.resolvingSymlinksInPath().standardizedFileURL
        guard url.standardizedFileURL.path == real.appendingPathComponent("usage-records/usage.db").path,
              url.resolvingSymlinksInPath().path==url.path else {throw GatewayError.blocked}
        for suffix in ["","-wal","-shm"] {
            var st=stat();if lstat(url.path+suffix,&st) != 0 {if suffix != "" && errno==ENOENT {continue};throw GatewayError.unavailable}
            guard st.st_uid==geteuid(),st.st_nlink==1,st.st_mode & S_IFMT == S_IFREG,st.st_size<=128<<20 else {throw GatewayError.blocked}
        }
        var src:OpaquePointer?,dst:OpaquePointer?
        defer {sqlite3_close(src);sqlite3_close(dst)}
        guard let physical=realpath(url.path,nil) else {throw GatewayError.blocked};defer{free(physical)}
        guard sqlite3_open_v2(physical,&src,SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW,nil)==SQLITE_OK,
              sqlite3_open(":memory:",&dst)==SQLITE_OK else {throw GatewayError.corrupt}
        sqlite3_busy_timeout(src,500)
        guard let b=sqlite3_backup_init(dst,"main",src,"main") else {throw GatewayError.corrupt}
        let code=sqlite3_backup_step(b,-1),done=sqlite3_backup_finish(b)
        guard code==SQLITE_DONE,done==SQLITE_OK else {throw GatewayError.busy}
        func query(_ sql:String,_ parse:(OpaquePointer)throws->Void) throws {
            var st:OpaquePointer?;guard sqlite3_prepare_v2(dst,sql,-1,&st,nil)==SQLITE_OK,let st else {throw GatewayError.corrupt}
            defer {sqlite3_finalize(st)};while true {switch sqlite3_step(st) {case SQLITE_DONE:return;case SQLITE_ROW:try parse(st);default:throw GatewayError.corrupt}}
        }
        try query("PRAGMA trusted_schema=OFF"){_ in}
        try query("PRAGMA quick_check"){st in guard let val=sqlite3_column_text(st,0),String(cString:val)=="ok" else {throw GatewayError.corrupt}}
        var tables=[String](),rows=[String:Int64]()
        try query("SELECT name FROM pragma_table_list WHERE schema='main' AND type='table' AND name NOT LIKE 'sqlite_%'"){ st in
            guard let c=sqlite3_column_text(st,0),tables.count<512 else {throw GatewayError.corrupt};tables.append(String(cString:c))
        }
        for table in tables {
            let escaped=table.replacingOccurrences(of:"\"",with:"\"\""); try query("SELECT COUNT(*) FROM \""+escaped+"\""){st in rows[table]=sqlite3_column_int64(st,0)}
        }
        var n:sqlite3_int64=0
        guard let ptr=sqlite3_serialize(dst,"main",&n,0) else {throw GatewayError.corrupt};defer {sqlite3_free(ptr)}
        guard n>0,n<=128<<20 else {throw GatewayError.blocked}
        return Copy(bytes:Data(bytes:ptr,count:Int(n)),rows:rows)
    }
}
