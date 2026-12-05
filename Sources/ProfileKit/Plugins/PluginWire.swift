import Foundation

/// Decoders for what `claude plugin install|update … --json` and `claude plugin configure <id> --json` print
/// (plan F7, F19, §2.6, §2.7.4). Raw output is only ever held in memory: nothing here is Codable, and the configure
/// decoder keeps nothing but key names.
public enum PluginWire {
    /// Failure codes kept in the journal. Anything else is stored as `other`.
    public static let failureCodes: Set<String> = [
        "command_source_refused", "not_found", "not_configured", "not_installed", "invalid_source",
    ]

    public static func failureCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        return failureCodes.contains(raw) ? raw : "other"
    }

    /// One install or update result. `message` is for showing live and is never stored.
    public struct InstallResult: Equatable, Sendable {
        public enum Outcome: String, Sendable { case ok, failed }
        public enum UpdateOutcome: String, Sendable { case updated, upToDate = "up_to_date" }
        public var outcome: Outcome
        public var updateOutcome: UpdateOutcome?
        public var failureCode: String?
        public var oldVersion: String?
        public var newVersion: String?
        public var unsetOptionCount: Int?
        public var message: String?

        public init(outcome: Outcome, updateOutcome: UpdateOutcome? = nil, failureCode: String? = nil,
                    oldVersion: String? = nil, newVersion: String? = nil, unsetOptionCount: Int? = nil, message: String? = nil) {
            self.outcome = outcome; self.updateOutcome = updateOutcome; self.failureCode = failureCode
            self.oldVersion = oldVersion; self.newVersion = newVersion
            self.unsetOptionCount = unsetOptionCount; self.message = message
        }
    }

    public enum Parsed: Equatable, Sendable {
        case result(InstallResult)
        /// The result names a different plugin (F9: an install answered by the built-in directory's copy).
        case otherId(PluginID?)
        /// No usable JSON object. The read-back decides what happened.
        case noResult
    }

    /// The last stdout line that parses as a JSON object, checked against the requested plugin.
    /// The ID comes from `pluginId`, falling back to `plugin` (a `not_found` failure carries only `plugin`).
    public static func parseInstallResult(stdout: Data, expected: PluginID, update: Bool) -> Parsed {
        let text = String(decoding: stdout, as: UTF8.self)
        var object: [String: JSONValue]?
        for line in text.split(whereSeparator: \.isNewline).reversed() {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("{"), let v = try? JSONValue.parse(t), let o = v.objectValue else { continue }
            object = o
            break
        }
        guard let o = object else { return .noResult }
        let idString = o["pluginId"]?.stringValue ?? o["plugin"]?.stringValue
        guard let idString else { return .noResult }
        guard let id = PluginID(idString) else { return .otherId(nil) }
        guard id == expected else { return .otherId(id) }
        if let scope = o["scope"], scope.stringValue != "user" { return .noResult }
        guard let outcome = o["outcome"]?.stringValue.flatMap(InstallResult.Outcome.init(rawValue:)) else { return .noResult }
        var r = InstallResult(outcome: outcome)
        if update, outcome == .ok {
            guard let u = o["updateOutcome"]?.stringValue.flatMap(InstallResult.UpdateOutcome.init(rawValue:)) else { return .noResult }
            r.updateOutcome = u
        } else if update {
            r.updateOutcome = o["updateOutcome"]?.stringValue.flatMap(InstallResult.UpdateOutcome.init(rawValue:))
        }
        if outcome == .failed { r.failureCode = failureCode(o["failureCode"]?.stringValue ?? "") }
        r.oldVersion = o["oldVersion"]?.stringValue.flatMap(safeVersion)
        r.newVersion = o["newVersion"]?.stringValue.flatMap(safeVersion)
        if case .int(let n) = o["unsetOptionCount"], n >= 0, n < 10_000 { r.unsetOptionCount = Int(n) }
        r.message = o["message"]?.stringValue
        return .result(r)
    }

    /// A version string safe to keep: 1 to 64 of `A–Z a–z 0–9 . _ + -`.
    public static func safeVersion(_ s: String) -> String? {
        guard (1...64).contains(s.count) else { return nil }
        let ok = s.unicodeScalars.allSatisfy { c in
            (c.value >= 48 && c.value <= 57) || (c.value >= 65 && c.value <= 90) || (c.value >= 97 && c.value <= 122)
                || c == "." || c == "_" || c == "+" || c == "-"
        }
        return ok ? s : nil
    }

    public enum Configure: Equatable, Sendable {
        /// Required options that aren't set (key names only, sorted). Empty: nothing left to set.
        case required([String])
        case unavailable
    }

    /// Decodes the whole `configure --json` stdout as one object. Keeps only the names of keys that are required
    /// (`schema[k].required == true`) and unconfigured. Never reads `inputs`, which echoes stored values.
    public static func parseConfigure(stdout: Data, expected: PluginID) -> Configure {
        guard let v = try? JSONValue.parse(stdout), let o = v.objectValue else { return .unavailable }
        guard let s = o["pluginId"]?.stringValue, PluginID(s) == expected else { return .unavailable }
        guard let schema = o["schema"]?.objectValue, let list = o["unconfigured"]?.arrayValue else { return .unavailable }
        var unconfigured: Set<String> = []
        for item in list {
            guard let k = item.stringValue else { return .unavailable }
            unconfigured.insert(k)
        }
        var out: [String] = []
        for (k, def) in schema where def["required"]?.boolValue == true && unconfigured.contains(k) {
            guard isSafeKey(k) else { return .unavailable }
            out.append(k)
        }
        return .required(out.sorted())
    }

    /// Option key names shown to the user: 1 to 64 of `A–Z a–z 0–9 _ - .`.
    public static func isSafeKey(_ k: String) -> Bool {
        guard (1...64).contains(k.count) else { return false }
        return k.unicodeScalars.allSatisfy { c in
            (c.value >= 48 && c.value <= 57) || (c.value >= 65 && c.value <= 90) || (c.value >= 97 && c.value <= 122)
                || c == "_" || c == "-" || c == "."
        }
    }
}
