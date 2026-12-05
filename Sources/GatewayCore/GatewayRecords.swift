import Foundation
import SQLite3
import Darwin

/// Durable, independently encrypted rows. The UI reads a window; exporting and retention do not depend on that window.
public struct GatewayRecords:Sendable {
    public let vault:GatewayVault
    public init(_ vault:GatewayVault){self.vault=vault}
    private var file:URL {vault.root.appendingPathComponent("activity.sqlite")}
    private var legacy:URL {vault.root.appendingPathComponent("activity.sealed")}
    private func execute(_ db:OpaquePointer,_ sql:String) throws {guard sqlite3_exec(db,sql,nil,nil,nil)==SQLITE_OK else {throw GatewayError.corrupt}}
    private func withDB<T>(_ body:(OpaquePointer)throws->T) throws ->T {
        let guardLock=try GatewayFileLock(vault.root.appendingPathComponent("activity.lock"),wait:true);defer{withExtendedLifetime(guardLock){}}
        let fd=open(file.path,O_RDWR|O_CREAT|O_NOFOLLOW,0o600);guard fd>=0 else {throw GatewayError.locked}
        var st=stat();let valid=fstat(fd,&st)==0 && st.st_uid==geteuid() && st.st_mode&S_IFMT==S_IFREG && st.st_mode&0o077==0 && st.st_nlink==1;close(fd)
        guard valid,let physical=realpath(file.path,nil) else {throw GatewayError.locked};defer{free(physical)}
        var db:OpaquePointer?;defer{sqlite3_close(db)}
        guard sqlite3_open_v2(physical,&db,SQLITE_OPEN_READWRITE|SQLITE_OPEN_NOFOLLOW,nil)==SQLITE_OK,let db else {throw GatewayError.corrupt}
        try execute(db,"PRAGMA trusted_schema=OFF; PRAGMA synchronous=FULL; CREATE TABLE IF NOT EXISTS activity(seq INTEGER PRIMARY KEY, key TEXT UNIQUE NOT NULL, sealed BLOB NOT NULL);")
        if FileManager.default.fileExists(atPath:legacy.path){
            let rows=try JSONDecoder().decode([GatewayReceipt].self,from:vault.unseal(GatewayDisk.read(legacy),purpose:"gateway-activity-v1"))
            try execute(db,"BEGIN IMMEDIATE")
            for r in rows {try insert(r,db)}
            try execute(db,"COMMIT")
            // The old encrypted copy remains recoverable. A crash before rename only repeats deduplicated inserts.
            let kept=vault.root.appendingPathComponent("activity-v1.sealed")
            guard rename(legacy.path,kept.path)==0 else {throw GatewayError.locked};try GatewayDisk.syncDir(vault.root)
        }
        return try body(db)
    }
    private func insert(_ r:GatewayReceipt,_ db:OpaquePointer)throws {
        let key=try vault.fingerprint(Data(r.id.utf8)),bytes=try vault.seal(JSONEncoder().encode(r),purpose:"activity-v2:"+key)
        var sql:OpaquePointer?;guard sqlite3_prepare_v2(db,"INSERT INTO activity(key,sealed) VALUES(?,?) ON CONFLICT(key) DO NOTHING",-1,&sql,nil)==SQLITE_OK,let sql else {throw GatewayError.corrupt};defer{sqlite3_finalize(sql)}
        let copy=unsafeBitCast(-1,to:sqlite3_destructor_type.self)
        guard sqlite3_bind_text(sql,1,key,-1,copy)==SQLITE_OK,bytes.withUnsafeBytes({sqlite3_bind_blob(sql,2,$0.baseAddress,Int32($0.count),copy)})==SQLITE_OK,
              sqlite3_step(sql)==SQLITE_DONE else {throw GatewayError.locked}
    }
    public func append(_ receipt:GatewayReceipt)throws {try withDB{try insert(receipt,$0)}}
    public func list(limit:Int=512)throws->[GatewayReceipt] {
        guard FileManager.default.fileExists(atPath:file.path) || FileManager.default.fileExists(atPath:legacy.path) else {return []}
        return try withDB{db in
            var st:OpaquePointer?;guard sqlite3_prepare_v2(db,"SELECT key,sealed FROM activity ORDER BY seq DESC LIMIT ?",-1,&st,nil)==SQLITE_OK,let st else {throw GatewayError.corrupt};defer{sqlite3_finalize(st)}
            sqlite3_bind_int(st,1,Int32(max(1,min(4096,limit))));var results=[GatewayReceipt]()
            while true {switch sqlite3_step(st) {
            case SQLITE_DONE:return results.reversed()
            case SQLITE_ROW:
                guard let k=sqlite3_column_text(st,0),let b=sqlite3_column_blob(st,1) else {throw GatewayError.corrupt}
                let data=Data(bytes:b,count:Int(sqlite3_column_bytes(st,1))),key=String(cString:k)
                results.append(try JSONDecoder().decode(GatewayReceipt.self,from:vault.unseal(data,purpose:"activity-v2:"+key)))
            default:throw GatewayError.corrupt}}
        }
    }
}

public struct GatewayReadiness: Codable, Sendable {
    public var generation: String
    public var instance: String
    public var port: Int
    public var pid: Int32
    public var started: Date
    public init(generation: String, instance: String, port: Int, pid: Int32) {
        self.generation = generation; self.instance = instance; self.port = port; self.pid = pid; started = Date()
    }
}
