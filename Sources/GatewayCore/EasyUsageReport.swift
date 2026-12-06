import CryptoKit
import Foundation
import SQLite3

extension EasyHistory {
    /// Group IDs are local HMACs; the source key/hash and historical labels do
    /// not leave the reader. A missing price is not a zero-dollar estimate.
    public struct Group: Codable, Equatable, Sendable {
        public let id: String, hasKey: Bool
        public var events, tokens, priced: Int64
        public var estimatedUSD: Double
    }
    public struct Report: Codable, Equatable, Sendable {
        public let groups: [Group], priceRows: Int64
    }
    static func keyGroup(_ plain: String, secret: SymmetricKey) -> String {
        let hash = SHA256.hash(data:Data(plain.utf8)).map { String(format:"%02x",$0) }.joined()
        return groupID(hash, hasKey:true, secret:secret)
    }
    private static func groupID(_ source: String, hasKey: Bool, secret: SymmetricKey) -> String {
        let data = Data(((hasKey ? "easy-key-v1" : "easy-unkeyed-v1") + "\0" + source).utf8)
        return Data(HMAC<SHA256>.authenticationCode(for:data,using:secret)).base64EncodedString()
    }
    static func report(_ db: OpaquePointer, rows: [String:Int64], secret: SymmetricKey) throws -> Report? {
        func columns(_ table: String) throws -> Set<String> {
            var names = Set<String>()
            try query(db,"SELECT name FROM pragma_table_info('" + table + "')") { s in
                if let v = sqlite3_column_text(s,0) { names.insert(String(cString:v)) }
            }
            return names
        }
        let events = try columns("usage_events"), prices = try columns("model_prices")
        guard Set(["api_key_hash","api_group_key","total_tokens"]).isSubset(of:events) else { return nil }
        let supportsPrices = Set(["model","source","prompt_per_1m","completion_per_1m","cache_read_per_1m","cache_creation_per_1m",
                                  "prompt_configured","completion_configured"]).isSubset(of:prices) &&
            Set(["model","alias","service_tier","response_service_tier","executor_type","provider","auth_type",
                 "input_tokens","output_tokens","cache_read_tokens","cache_creation_tokens"]).isSubset(of:events)
        let table = supportsPrices ? try EasyPrices(db) : nil
        let identity = "CASE WHEN api_key_hash='' THEN api_group_key ELSE api_key_hash END, api_key_hash!=''"
        // Classify the context length per event before grouping, just as the GUI
        // does. A mix of long and short requests must not share one multiplier.
        let sql: String
        if supportsPrices {
            sql = """
                SELECT \(identity),count(*),sum(total_tokens),model,alias,
                    CASE WHEN lower(executor_type||' '||provider||' '||auth_type) LIKE '%codex%' OR trim(response_service_tier)=''
                         THEN lower(trim(service_tier)) ELSE lower(trim(response_service_tier)) END,
                    input_tokens>272000 OR (input_tokens>200000 AND (lower(trim(model))='grok-4.7' OR lower(trim(model)) LIKE 'grok-4.7-%'
                         OR lower(trim(model)) LIKE '%/grok-4.7' OR lower(trim(model)) LIKE '%/grok-4.7-%')),
                    sum(input_tokens),sum(output_tokens),sum(cache_read_tokens),sum(cache_creation_tokens)
                FROM usage_events GROUP BY 1,2,model,alias,service_tier,response_service_tier,executor_type,provider,auth_type,8
                """
        } else { sql = "SELECT " + identity + ",count(*),sum(total_tokens) FROM usage_events GROUP BY 1,2" }
        var groups = [String:Group](), count: Int64 = 0
        try query(db,sql) { s in
            let name = try EasyPrices.text(s,0), key = sqlite3_column_int(s,1)==1
            let id = groupID(name,hasKey:key,secret:secret)
            guard groups[id] != nil || groups.count < 65536,
                  (2...3).allSatisfy({sqlite3_column_type(s,Int32($0))==SQLITE_INTEGER && sqlite3_column_int64(s,Int32($0)) >= 0})
            else { throw GatewayError.corrupt }
            var g = groups[id] ?? Group(id:id,hasKey:key,events:0,tokens:0,priced:0,estimatedUSD:0)
            let n = sqlite3_column_int64(s,2)
            g.events = try add(g.events,n); g.tokens = try add(g.tokens,sqlite3_column_int64(s,3)); count = try add(count,n)
            if let table {
                let model = try EasyPrices.text(s,4), alias = try EasyPrices.text(s,5), tier = try EasyPrices.text(s,6)
                if let price = table.resolve(model,alias) {
                    let amounts = (8...11).map { sqlite3_column_int64(s,Int32($0)) }
                    guard amounts.allSatisfy({$0 >= 0}), (8...11).allSatisfy({sqlite3_column_type(s,Int32($0))==SQLITE_INTEGER}) else {throw GatewayError.corrupt}
                    g.priced = try add(g.priced,n)
                    g.estimatedUSD += EasyPrices.charge(price,model:model,tier:tier,long:sqlite3_column_int(s,7) != 0,tokens:amounts)
                    guard g.estimatedUSD.isFinite else {throw GatewayError.corrupt}
                }
            }
            groups[id]=g
        }
        guard count == rows["usage_events"] else { throw GatewayError.corrupt }
        return Report(groups:groups.values.sorted { $0.id < $1.id },priceRows:rows["model_prices"] ?? 0)
    }
    private static func add(_ lhs:Int64,_ rhs:Int64) throws -> Int64 {
        let (n,o)=lhs.addingReportingOverflow(rhs); guard !o else {throw GatewayError.corrupt}; return n
    }
    /// Normalize the identifier emitted by Ornetic's redacted queue back to its
    /// original historical group. Keep retired keys and unkeyed groups distinct.
    static func linked(_ report: Report, aliases: [String:String]) throws -> Report {
        var joined = [String:Group]()
        for row in report.groups {
            let id = aliases[row.id] ?? row.id
            var group = joined[id] ?? Group(id:id,hasKey:row.hasKey,events:0,tokens:0,priced:0,estimatedUSD:0)
            group.events = try add(group.events,row.events); group.tokens = try add(group.tokens,row.tokens)
            group.priced = try add(group.priced,row.priced); group.estimatedUSD += row.estimatedUSD
            guard group.estimatedUSD.isFinite else { throw GatewayError.corrupt }
            joined[id] = group
        }
        return Report(groups:joined.values.sorted { $0.id < $1.id },priceRows:report.priceRows)
    }
}
