import Foundation
import Security

/// The privacy-safe snapshot of a shared `settings.json` (plan §2.8): the plugin list as-is, and a keyed hash of each
/// marketplace declaration and plugin config. Values themselves are never kept.
public struct SettingsView: Codable, Hashable, Sendable {
    /// `enabledPlugins`, as-is.
    public var enabled: [String: Bool]
    /// `extraKnownMarketplaces`: name → HMAC of the value.
    public var marketplaces: [String: String]
    /// `pluginConfigs`: key → HMAC of the value.
    public var configs: [String: String]
    /// Top-level key names. Information only: never part of a comparison.
    public var topKeys: [String]

    public init(enabled: [String: Bool] = [:], marketplaces: [String: String] = [:], configs: [String: String] = [:], topKeys: [String] = []) {
        self.enabled = enabled; self.marketplaces = marketplaces; self.configs = configs; self.topKeys = topKeys
    }

    public static func == (a: SettingsView, b: SettingsView) -> Bool {
        a.enabled == b.enabled && a.marketplaces == b.marketplaces && a.configs == b.configs
    }

    public func hash(into h: inout Hasher) {
        h.combine(enabled); h.combine(marketplaces); h.combine(configs)
    }

    /// This view with each of `ids` turned on.
    public func applying(_ ids: [PluginID]) -> SettingsView {
        var v = self
        for id in ids { v.enabled[id.description] = true }
        return v
    }

    /// The entries of `delta` that aren't already on here: what a run may still turn on.
    public func remaining(_ delta: [PluginID]) -> [PluginID] { delta.filter { enabled[$0.description] != true } }

    /// List entries whose value differs from `base`, sorted.
    public func listChanges(from base: SettingsView) -> [String] {
        Set(enabled.keys).union(base.enabled.keys).filter { enabled[$0] != base.enabled[$0] }.sorted()
    }

    public enum ReadError: Error, Equatable { case unreadable }

    /// Reads the file at `path` (already resolved). A missing file is an empty view. Anything that can't be read or
    /// isn't the expected shape throws.
    public static func read(_ path: String, key: Data) throws -> SettingsView {
        let data: Data
        do { data = try Data(contentsOf: URL(fileURLWithPath: path)) } catch {
            if !FileOps.entryExists(URL(fileURLWithPath: path)) { return SettingsView() }
            throw ReadError.unreadable
        }
        guard let v = try? JSONValue.parse(data), let obj = v.objectValue else { throw ReadError.unreadable }
        var view = SettingsView(topKeys: obj.keys.sorted())
        if let ep = obj["enabledPlugins"] {
            guard let o = ep.objectValue else { throw ReadError.unreadable }
            for (k, b) in o {
                guard let b = b.boolValue else { throw ReadError.unreadable }
                view.enabled[k] = b
            }
        }
        view.marketplaces = try hashed(obj["extraKnownMarketplaces"], key: key)
        view.configs = try hashed(obj["pluginConfigs"], key: key)
        return view
    }

    static func hashed(_ v: JSONValue?, key: Data) throws -> [String: String] {
        guard let v else { return [:] }
        guard let o = v.objectValue else { throw ReadError.unreadable }
        return o.mapValues { Hashing.hmacHex(key: key, canonical($0)) }
    }

    /// Sorted keys, no insignificant whitespace, and numbers in their shortest round-trip form (`1.0` is `1`).
    public static func canonical(_ v: JSONValue) -> String { normalized(v).canonicalString }

    static func normalized(_ v: JSONValue) -> JSONValue {
        switch v {
        case .double(let d) where d.isFinite && d == d.rounded() && abs(d) < 9_007_199_254_740_992: .int(Int64(d))
        case .array(let a): .array(a.map(normalized))
        case .object(let o): .object(o.mapValues(normalized))
        default: v
        }
    }
}

/// The 32-byte key the settings view's hashes use, in `plugin-fingerprint.key` (0600).
public enum PluginFingerprintKey {
    public static let size = 32

    /// The key, or nil when it's missing or unreadable. With `create`, a missing key is made first (temp file, then
    /// `link()`, so two processes never end up with different keys).
    public static func load(_ env: PDEnvironment, create: Bool) -> Data? {
        load(at: env.pluginFingerprintKey, create: create)
    }

    public static func load(at url: URL, create: Bool) -> Data? {
        if create, !FileOps.entryExists(url) {
            var bytes = [UInt8](repeating: 0, count: size)
            guard SecRandomCopyBytes(kSecRandomDefault, size, &bytes) == errSecSuccess else { return nil }
            _ = try? FileOps.writeOnce(Data(bytes), to: url)
        }
        guard !FileOps.isSymlink(url), let d = try? Data(contentsOf: url), d.count == size else { return nil }
        return d
    }
}

extension FileOps {
    /// Writes `data` to `url` only if nothing is there: a temp file in the same folder, `fsync`, then `link()`.
    /// Returns false when `url` already exists.
    @discardableResult
    static func writeOnce(_ data: Data, to url: URL, mode: mode_t = 0o600) throws -> Bool {
        let dir = url.deletingLastPathComponent()
        try ensureDirectory(dir)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        guard fd >= 0 else { throw PDError.io("Can't write \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
        defer { unlink(tmp.path) }
        var ok = false
        do {
            defer { close(fd) }
            var n = -1
            repeat { n = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } } while n < 0 && errno == EINTR
            var s: Int32 = -1
            if n == data.count { repeat { s = fsync(fd) } while s != 0 && errno == EINTR }
            ok = s == 0
        }
        guard ok else { throw PDError.io("Can't write \(url.lastPathComponent)") }
        if link(tmp.path, url.path) != 0 {
            if errno == EEXIST { return false }
            throw PDError.io("Can't write \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        return true
    }
}
