import Foundation

/// Version and commit rules for plugin records (plan §2.5). Never plain string equality for "at the target".
public enum PluginVersions {
    public enum Relation: String, Hashable, Sendable { case same, differs, unknown }

    /// Compares two records of one plugin.
    public static func compare(_ a: PluginRecord, _ b: PluginRecord) -> Relation {
        if let x = a.gitCommitSha?.lowercased(), let y = b.gitCommitSha?.lowercased() { return x == y ? .same : .differs }
        if let va = a.version, let vb = b.version, let pa = suffixed(va), let pb = suffixed(vb) {
            return pa.numbers == pb.numbers && pa.suffix == pb.suffix ? .same : .differs
        }
        if let va = a.version, va == b.version { return .same }
        return .unknown
    }

    /// `x.y.z` with an optional `-<12 hex>` suffix.
    static func suffixed(_ v: String) -> (numbers: [Int], suffix: String?)? {
        let parts = v.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let nums = plain(String(parts[0])) else { return nil }
        if parts.count == 2 {
            let s = String(parts[1])
            guard isHex(s, count: 12) else { return nil }
            return (nums, s.lowercased())
        }
        return (nums, nil)
    }

    /// Plain `x.y.z` numbers, or nil.
    public static func plain(_ v: String) -> [Int]? {
        let p = v.split(separator: ".", omittingEmptySubsequences: false)
        guard p.count == 3 else { return nil }
        var out: [Int] = []
        for s in p {
            guard !s.isEmpty, s.count <= 9, s.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(s) else { return nil }
            out.append(n)
        }
        return out
    }

    /// Removes a trailing `-<12 hex>`.
    public static func stripHashSuffix(_ v: String) -> String {
        guard let dash = v.lastIndex(of: "-") else { return v }
        let tail = String(v[v.index(after: dash)...])
        return isHex(tail, count: 12) ? String(v[..<dash]) : v
    }

    static func isHex(_ s: String, count: Int? = nil) -> Bool {
        if let count, s.count != count { return false }
        return !s.isEmpty && s.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains($0) }
    }

    /// Whether a commit pin is long enough to trust (12 to 64 hex digits).
    public static func isPin(_ s: String) -> Bool { (12...64).contains(s.count) && isHex(s) }

    /// Whether a record is at a proof node's target.
    /// Version: the record's version without a hash suffix equals the target.
    /// Pinned commit: the record's commit starts with the pin. Relative commit: equal to the clone's HEAD.
    public static func isAtTarget(_ r: PluginRecord, target: ProofNode.Target, kind: ProofNode.Kind) -> Bool {
        switch target {
        case .version(let t):
            guard let v = r.version else { return false }
            return stripHashSuffix(v) == t || v == t
        case .commit(let c):
            guard let sha = r.gitCommitSha?.lowercased() else { return false }
            return kind == .pinned ? sha.hasPrefix(c.lowercased()) : sha == c.lowercased()
        }
    }

    /// Ordering of two version strings when both are plain `x.y.z` after removing a hash suffix.
    public static func order(_ a: String, _ b: String) -> ComparisonResult? {
        guard let x = plain(stripHashSuffix(a)), let y = plain(stripHashSuffix(b)) else { return nil }
        if x == y { return .orderedSame }
        return x.lexicographicallyPrecedes(y) ? .orderedAscending : .orderedDescending
    }
}
