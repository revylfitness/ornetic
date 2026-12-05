import Foundation

/// Comparison-only normalization (§6.3). Never used to produce what gets written.
public enum Normalizer {
    public static func normalize(_ def: JSONValue) -> JSONValue {
        guard var o = def.objectValue else { return def }
        let type = o["type"]?.stringValue
        if type == nil, o["command"] != nil { o["type"] = "stdio" }
        if type == "streamable-http" { o["type"] = "http" }
        if let a = o["args"]?.arrayValue, a.isEmpty { o["args"] = nil }
        if let e = o["env"]?.objectValue, e.isEmpty { o["env"] = nil }
        if let h = o["headers"]?.objectValue {
            if h.isEmpty { o["headers"] = nil } else {
                var lower: [String: JSONValue] = [:]
                for (k, v) in h { lower[k.lowercased()] = v }
                o["headers"] = .object(lower)
            }
        }
        return .object(o)
    }

    public static func equal(_ a: JSONValue, _ b: JSONValue) -> Bool { normalize(a) == normalize(b) }

    public static func hash(_ def: JSONValue) -> String { normalize(def).sha256 }

    /// Human-readable list of differing fields ("env.API_KEY: inline vs variable").
    public static func differences(_ actual: JSONValue, _ desired: JSONValue) -> [String] {
        var out: [String] = []
        func walk(_ a: JSONValue?, _ d: JSONValue?, _ path: String) {
            if a == d { return }
            if let ao = a?.objectValue, let dob = d?.objectValue {
                for k in Set(ao.keys).union(dob.keys).sorted() { walk(ao[k], dob[k], path.isEmpty ? k : "\(path).\(k)") }
                return
            }
            let label = path.isEmpty ? "definition" : path
            switch (a, d) {
            case (nil, _): out.append("\(label): missing here")
            case (_, nil): out.append("\(label): extra here")
            case (.string(let x)?, .string(let y)?) where x.contains("${") != y.contains("${"):
                out.append("\(label): inline vs variable")
            default: out.append("\(label): different value")
            }
        }
        walk(normalize(actual), normalize(desired), "")
        return out
    }
}

/// Produces the exact form Claude Code will store, by running `claude mcp add-json`
/// in a scratch `CLAUDE_CONFIG_DIR` and reading the result back (F4).
/// String values inside args/env/headers are swapped for placeholders first, so secrets
/// never reach the scratch folder or the cache.
public final class Canonicalizer: @unchecked Sendable {
    public typealias Outcome = Result<JSONValue, PDError>

    let runner: ClaudeRunning
    let env: PDEnvironment
    let lock = NSLock()
    var cache: [String: CacheEntry]
    let version: String

    struct CacheEntry: Codable { var canonical: JSONValue?; var error: String? }

    public init(runner: ClaudeRunning, env: PDEnvironment) {
        self.runner = runner
        self.env = env
        self.version = runner.version() ?? "unknown"
        self.cache = (try? FileOps.readJSON([String: CacheEntry].self, from: env.canonCacheFile)) ?? [:]
    }

    /// Canonicalize many definitions; one scratch folder per call.
    public func canonicalize(_ defs: [JSONValue]) -> [Outcome] {
        var skeletons: [(skeleton: JSONValue, values: [String: JSONValue])] = []
        var keys: [String] = []
        for d in defs {
            let s = Self.skeleton(d)
            skeletons.append(s)
            keys.append(Hashing.sha256Hex(version + "|" + s.skeleton.canonicalString))
        }
        lock.lock()
        let missing = Array(Set(keys.enumerated().filter { cache[$0.element] == nil }.map(\.element)))
        lock.unlock()

        if !missing.isEmpty {
            let fresh = runScratch(missing.map { k in skeletons[keys.firstIndex(of: k)!].skeleton })
            lock.lock()
            for (k, e) in zip(missing, fresh) { cache[k] = e }
            let snapshot = cache
            lock.unlock()
            try? FileOps.writeJSON(snapshot, to: env.canonCacheFile)
        }

        lock.lock(); defer { lock.unlock() }
        return zip(keys, skeletons).map { key, sk in
            guard let entry = cache[key] else { return .failure(.invalidDefinition("not checked")) }
            if let err = entry.error { return .failure(.invalidDefinition(err)) }
            return .success(Self.fill(entry.canonical ?? .null, sk.values))
        }
    }

    public func canonicalize(_ def: JSONValue) -> Outcome { canonicalize([def])[0] }

    private func runScratch(_ skeletons: [JSONValue]) -> [CacheEntry] {
        let scratch = env.tmpDir.appendingPathComponent("canon-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: scratch) }
        do { try FileOps.ensureDirectory(scratch) } catch {
            return skeletons.map { _ in CacheEntry(canonical: nil, error: "couldn't create scratch folder") }
        }
        var errors: [Int: String] = [:]
        for (i, s) in skeletons.enumerated() {
            do {
                let r = try runner.run(["mcp", "add-json", "pdcanon\(i)", s.canonicalString, "-s", "user"],
                                       target: .dir(scratch), allowCreate: true, timeout: 45)
                if !r.ok { errors[i] = Self.cleanError(r.stderr.isEmpty ? r.stdout : r.stderr) }
            } catch {
                errors[i] = error.localizedDescription
            }
        }
        let cfg = ClaudeConfig.read(scratch.appendingPathComponent(".claude.json"))
        return skeletons.indices.map { i in
            if let e = errors[i] { return CacheEntry(canonical: nil, error: e) }
            guard let v = cfg.mcpServers["pdcanon\(i)"] else { return CacheEntry(canonical: nil, error: "claude didn't store the server") }
            return CacheEntry(canonical: v, error: nil)
        }
    }

    static func cleanError(_ s: String) -> String {
        let line = s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? "rejected by claude"
        return String(line.prefix(300))
    }

    /// Replace string leaves in args/env/headers with unique placeholders.
    static func skeleton(_ def: JSONValue) -> (skeleton: JSONValue, values: [String: JSONValue]) {
        guard var o = def.objectValue else { return (def, [:]) }
        var values: [String: JSONValue] = [:]
        var n = 0
        func ph(_ v: JSONValue) -> JSONValue {
            guard case .string = v else { return v }
            n += 1
            let token = "__PD_V\(n)__"
            values[token] = v
            return .string(token)
        }
        if let a = o["args"]?.arrayValue { o["args"] = .array(a.map(ph)) }
        for key in ["env", "headers"] {
            if let m = o[key]?.objectValue {
                var out: [String: JSONValue] = [:]
                for k in m.keys.sorted() { out[k] = ph(m[k]!) }
                o[key] = .object(out)
            }
        }
        return (.object(o), values)
    }

    static func fill(_ v: JSONValue, _ values: [String: JSONValue]) -> JSONValue {
        switch v {
        case .string(let s): return values[s] ?? v
        case .array(let a): return .array(a.map { fill($0, values) })
        case .object(let o): return .object(o.mapValues { fill($0, values) })
        default: return v
        }
    }
}
