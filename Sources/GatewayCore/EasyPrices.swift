import Foundation
import SQLite3

/// Offline estimates use the pinned GUI's catalog, stored overrides, alias
/// precedence, context buckets and service-tier multipliers. No network pricing.
struct EasyPrices {
    struct Rate {
        var input, output, read, write: Double
        var manual: Bool
        var inputConfigured = true, outputConfigured = true
        init(_ input:Double,_ output:Double,_ read:Double,_ write:Double,manual:Bool=false) {
            self.input=input; self.output=output; self.read=read; self.write=write; self.manual=manual
        }
    }
    private var rates = bundled
    static func text(_ s:OpaquePointer,_ i:Int32) throws -> String {
        let n = sqlite3_column_bytes(s,i)
        guard n <= 8192, sqlite3_column_type(s,i) == SQLITE_TEXT, let ptr = sqlite3_column_text(s,i),
              let value = String(bytes:UnsafeBufferPointer(start:ptr,count:Int(n)),encoding:.utf8) else { throw GatewayError.corrupt }
        return value
    }
    private static func tail(_ s:String) -> String {
        s.trimmingCharacters(in:.whitespacesAndNewlines).split(separator:"/").last { !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && $0.lowercased() != "models" }.map { $0.lowercased() } ?? s.lowercased()
    }
    private static func exact(_ model:String, in table:[String:Rate], accepting:(Rate)->Bool) -> Rate? {
        let name = model.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if let r = table[name], accepting(r) { return r }
        let lower = name.lowercased(), ci = table.filter { $0.key.lowercased() == lower && accepting($0.value) }
        if ci.count == 1 { return ci.first?.value }
        let canonical = tail(name).filter { $0.isLetter || $0.isNumber }
        let matches = table.filter { tail($0.key).filter { $0.isLetter || $0.isNumber } == canonical && accepting($0.value) }
        return matches.count == 1 ? matches.first?.value : nil
    }
    private static func defaultRate(_ name:String) -> Rate? {
        if let r = exact(name,in:bundled,accepting:{ _ in true }) {return r}
        let wanted = tail(name)
        let prefixes = bundled.filter { wanted.hasPrefix(tail($0.key)+"-") }
        let n = prefixes.keys.map {tail($0).count}.max()
        let best = prefixes.filter {tail($0.key).count == n}
        return best.count == 1 ? best.first?.value : nil
    }
    init(_ db:OpaquePointer) throws {
        var casing = Dictionary(uniqueKeysWithValues:Self.bundled.keys.map { ($0.lowercased(),$0) })
        try EasyHistory.query(db,"""
            SELECT model,prompt_per_1m,completion_per_1m,cache_read_per_1m,cache_creation_per_1m,
                   prompt_configured,completion_configured,source FROM model_prices ORDER BY model
            """) { s in
            let name = try Self.text(s,0), source = try Self.text(s,7)
            guard source != "litellm" else { return } // the GUI skips this older cache
            guard !name.isEmpty, rates.count < 65536 else { throw GatewayError.corrupt }
            let nums = (1...4).map { sqlite3_column_double(s,Int32($0)) }
            guard (1...4).allSatisfy({[SQLITE_FLOAT,SQLITE_INTEGER].contains(sqlite3_column_type(s,Int32($0)))}),
                  nums.allSatisfy({$0.isFinite && $0 >= 0}) else { throw GatewayError.corrupt }
            var r = Rate(nums[0],nums[1],nums[2],nums[3],manual:source=="manual")
            r.inputConfigured = sqlite3_column_int(s,5) != 0; r.outputConfigured = sqlite3_column_int(s,6) != 0
            if let old = casing.updateValue(name,forKey:name.lowercased()) {rates.removeValue(forKey:old)}
            rates[name]=r
        }
    }
    func resolve(_ model:String,_ alias:String) -> Rate? {
        guard var r = Self.exact(model,in:rates,accepting:{!$0.manual}) ?? Self.exact(model,in:Self.bundled,accepting:{_ in true})
                ?? Self.exact(model,in:rates,accepting:{$0.manual}) ?? Self.exact(alias,in:rates,accepting:{$0.manual}) else {return nil}
        if (!r.inputConfigured && r.input==0 || !r.outputConfigured && r.output==0), let fallback = Self.defaultRate(model) {
            if !r.inputConfigured && r.input==0 {r.input=fallback.input}
            if !r.outputConfigured && r.output==0 {r.output=fallback.output}
        }
        return r
    }
    static func charge(_ r:Rate,model:String,tier:String,long:Bool,tokens:[Int64]) -> Double {
        let tail = model.trimmingCharacters(in:.whitespacesAndNewlines).lowercased().components(separatedBy:"/").last ?? ""
        func family(_ n:String)->Bool {tail==n || tail.hasPrefix(n+"-")}
        let priority = tier == "priority" || tier == "fast"
        let boost = family("gpt-5.5") ? 2.5 : (["gpt-6","gpt-5.6","gpt-5.4","gpt-5.3-codex"].contains(where:family) ? 2.0 : 1.0)
        let tierRate = ["flex","batch"].contains(tier) ? 0.5 : (priority && (!long || family("gpt-6")) ? boost : 1.0)
        let prompt = max(0,max(0,tokens[0]-tokens[2])-tokens[3])
        let inCost = Double(prompt)*r.input + Double(tokens[2])*r.read + Double(tokens[3])*r.write
        return (inCost*(long ? 2 : 1) + Double(tokens[1])*r.output*(long ? (family("grok-4.7") ? 2 : 1.5) : 1))*tierRate/1e6
    }
}
