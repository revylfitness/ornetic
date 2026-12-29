import Foundation
import Darwin
import GatewayCore

/// Only stable model IDs have a meaningful, comparable release number.
/// In particular, never turn a dated snapshot, preview or custom alias into a moving target.
struct ModelRelease: Equatable {
    let family: String
    let version: [Int]

    init?(_ id: String) {
        guard id.utf8.count <= 96 else { return nil }
        if let m = id.wholeMatch(of: /claude-(opus|sonnet|haiku|fable)-([0-9]{1,3})(?:-([0-9]{1,3}))?/) {
            family = String(m.1)
            version = [Int(m.2)!, m.3.flatMap { Int($0) } ?? 0]
        } else if let m = id.wholeMatch(of: /gpt-([0-9]{1,3})(?:\.([0-9]{1,3}))?(-[a-z]+)?/) {
            family = "gpt" + String(m.3 ?? "")
            version = [Int(m.1)!, m.2.flatMap { Int($0) } ?? 0]
        } else { return nil }
    }
}

/// Explicit client edits and opt-in upgrades of existing T3 favorites.
public struct ModelDefaults: Sendable {
    public enum Failure: String, LocalizedError {
        case unavailable = "Couldn’t verify local settings. Check the settings file and its permissions."
        case endpoint = "Connect the default Claude Code profile to this Local API first."
        case changed = "The settings changed. Reopen this panel and try again."
        case custom = "This selection is custom or pinned to a snapshot. It was left unchanged."
        case missing = "No matching release was confirmed by both T3 Code and the live provider."
        case noDefault = "T3 Code has no supported local default. Choose Claude or Codex in T3 Code first."
        public var errorDescription: String? { rawValue }
    }

    public static let families = ["opus", "sonnet", "haiku", "fable"]
    private let home: URL
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home.resolvingSymlinksInPath().standardizedFileURL
    }
    private var claude: URL { home.appendingPathComponent(".claude/settings.json") }
    private var t3: URL { home.appendingPathComponent(".t3/userdata/settings.json") }
    private var manifest: URL { home.appendingPathComponent(".t3/userdata/model-manifest.json") }

    private typealias Document = [String: Any]
    private func read(_ file: URL) throws -> (Data, Document) {
        guard file.resolvingSymlinksInPath().standardizedFileURL.path == file.path else { throw Failure.unavailable }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        let limit = 4 << 20
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFREG,
              st.st_nlink == 1, st.st_mode & 0o022 == 0, st.st_size <= limit,
              let bytes = try handle.read(upToCount: limit + 1), bytes.count <= limit,
              let doc = try JSONSerialization.jsonObject(with: bytes) as? Document else { throw Failure.unavailable }
        return (bytes, doc)
    }

    private func save(_ doc: Document, to file: URL, previous: Data) throws {
        let bytes = try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let backups = home.appendingPathComponent("Library/Application Support/ProfileDeck/Model Backups")
        try GatewayDisk.privateDirectory(backups)
        let lock = try GatewayFileLock(backups.appendingPathComponent("edit.lock"), wait: false)
        try withExtendedLifetime(lock) {
            let name = file == t3 ? "t3" : "claude"
            let backup = backups.appendingPathComponent("\(name)-\(UUID().uuidString).json")
            try GatewayDisk.write(previous, to: backup)
            guard try read(file).0 == previous else { throw Failure.changed }
            try GatewayDisk.write(bytes, to: file)
            guard try read(file).0 == bytes else { throw Failure.changed }
        }
    }

    private func environment(_ doc: Document, port: Int) throws -> Document {
        guard let env = doc["env"] as? Document, let url = env["ANTHROPIC_BASE_URL"] as? String,
              ["127.0.0.1", "localhost"].contains(where: { url == "http://\($0):\(port)" || url == "http://\($0):\(port)/" })
        else { throw Failure.endpoint }
        return env
    }
    private func key(_ family: String) -> String { "ANTHROPIC_DEFAULT_\(family.uppercased())_MODEL" }

    public func claudePins(port: Int) throws -> [String: String] {
        let env = try environment(read(claude).1, port: port)
        var pins = [String: String]()
        for family in Self.families {
            if let value = env[key(family)] { pins[family] = value as? String ?? "Custom" }
        }
        return pins
    }

    public static func versions(_ models: [String], family: String) -> [String] {
        models.filter { ModelRelease($0)?.family == family }
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
    }

    /// A nil version delegates to Claude Code's native family alias. Explicit session and
    /// profile selections (including the top-level model) always take precedence.
    public func selectClaude(family: String, version: String?, expected: String?, port: Int, models: [String]) throws {
        let (bytes, original) = try read(claude)
        var doc = original, env = try environment(doc, port: port)
        let field = key(family)
        guard Self.families.contains(family), env[field] == nil || env[field] is String,
              (env[field] as? String) == expected else { throw Failure.changed }
        if let expected, ModelRelease(expected)?.family != family { throw Failure.custom }
        let choices = Self.versions(models, family: family)
        guard !choices.isEmpty, version.map(choices.contains) ?? true else { throw GatewayError.unavailable }
        guard version != expected else { return }
        env[field] = version
        env[field + "_NAME"] = nil
        env[field + "_DESCRIPTION"] = nil
        doc["env"] = env
        try save(doc, to: claude, previous: bytes)
    }

    public func t3Default() throws -> String {
        guard let selection = try read(t3).1["defaultModelSelection"] as? Document,
              let model = selection["model"] as? String, ModelRelease(model) != nil,
              let instance = selection["instanceId"] as? String,
              (instance == "claudeAgent" && model.hasPrefix("claude-")) ||
              (instance == "codex" && model.hasPrefix("gpt-")) else { throw Failure.noDefault }
        return model
    }

    public func updateT3(expected: String, fresh: [String: [String]]) throws -> String {
        let (bytes, original) = try read(t3)
        var doc = original
        guard var selection = doc["defaultModelSelection"] as? Document,
              let instance = selection["instanceId"] as? String,
              let current = selection["model"] as? String, current == expected else { throw Failure.changed }
        guard let old = ModelRelease(current),
              (instance == "claudeAgent" && current.hasPrefix("claude-")) ||
              (instance == "codex" && current.hasPrefix("gpt-")) else { throw Failure.noDefault }
        let candidates = try t3Candidates(in: doc, fresh: fresh)[instance] ?? []
        let choices = Self.versions(candidates, family: old.family)
        guard let next = choices.first, let release = ModelRelease(next) else { throw Failure.missing }
        guard old.version.lexicographicallyPrecedes(release.version) else {
            guard current == next else { throw Failure.missing }
            return "T3 Code already uses \(current)."
        }
        selection["model"] = next
        doc["defaultModelSelection"] = selection
        try save(doc, to: t3, previous: bytes)
        return "Updated T3 Code from \(current) to \(next) for new threads."
    }

    /// The server preference file owns favorites for local T3 instances. The separate
    /// client preferences can contain an older list and must not be copied over it.
    public func updateT3Favorites(fresh: [String: [String]], includeNewFamilies: Bool) throws -> String {
        try editFavorites(fresh: fresh, includeNewFamilies: includeNewFamilies, onlyUpgrades: false)
    }

    func upgradeT3Favorites(fresh: [String: [String]]) throws -> String {
        try editFavorites(fresh: fresh, includeNewFamilies: false, onlyUpgrades: true)
    }

    private func editFavorites(fresh: [String: [String]], includeNewFamilies: Bool, onlyUpgrades: Bool) throws -> String {
        let (bytes, original) = try read(t3)
        var doc = original
        guard doc["favorites"] == nil || doc["favorites"] is [Document] else { throw Failure.unavailable }
        var favorites = doc["favorites"] as? [Document] ?? []
        let candidates = try t3Candidates(in: doc, fresh: fresh)
        guard !candidates.isEmpty else { throw Failure.missing }
        var added = 0, removed = 0
        for provider in candidates.keys.sorted() {
            let ids = candidates[provider] ?? []
            // Follow manifest order when appending families. Compare versions numerically
            // even if the catalog lists several current releases of the same family.
            var seen = Set<String>()
            for id in ids {
                guard let family = ModelRelease(id)?.family, seen.insert(family).inserted,
                      let latest = Self.versions(ids, family: family).first,
                      let target = ModelRelease(latest) else { continue }
                let matches = favorites.indices.filter { index in
                    guard favorites[index]["provider"] as? String == provider,
                          let model = favorites[index]["model"] as? String else { return false }
                    return ModelRelease(model)?.family == family
                }
                if matches.isEmpty {
                    if includeNewFamilies {
                        favorites.append(["provider": provider, "model": latest])
                        added += 1
                    }
                    continue
                }
                // Keep the current entry in its original position. Otherwise upgrade the
                // newest old entry in place, retaining its options, and retire older copies.
                let versions = matches.compactMap { favorites[$0]["model"] as? String }
                guard let newest = Self.versions(versions, family: family).first,
                      let old = ModelRelease(newest),
                      let keep = matches.first(where: { favorites[$0]["model"] as? String == newest }) else { continue }
                if old.version.lexicographicallyPrecedes(target.version) {
                    favorites[keep]["model"] = latest
                    added += 1
                    removed += 1
                } else if onlyUpgrades || latest != newest {
                    // A scheduled check without a new release must leave manually added older copies alone.
                    continue
                }
                for index in matches.reversed() where index != keep {
                    favorites.remove(at: index)
                    removed += 1
                }
            }
        }
        let skipped: [String] = [("claudeAgent", "Claude"), ("codex", "Codex")].compactMap { key, name in
            candidates[key] == nil && (includeNewFamilies || favorites.contains { $0["provider"] as? String == key }) ? name : nil
        }
        let note = skipped.isEmpty ? "" : " Skipped " + skipped.joined(separator: " and ") + " because no releases were verified."
        guard added + removed > 0 else { return "No changes to verified T3 Code favorites." + note }
        doc["favorites"] = favorites
        try save(doc, to: t3, previous: bytes)
        return "Updated T3 Code favorites. Added \(added), removed \(removed)." + note
    }

    private func t3Candidates(in doc: Document, fresh: [String: [String]]) throws -> [String: [String]] {
        guard let info = try read(manifest).1["manifest"] as? Document,
              let releases = info["currentModels"] as? Document else { throw Failure.missing }
        let preferences = doc["providerModelPreferences"] as? Document
        var candidates: [String: [String]] = [:]
        for (instance, provider, prefix) in [("claudeAgent", "claude", "claude-"), ("codex", "codex", "gpt-")] {
            guard let live = fresh[provider], let supported = releases[instance] as? [String] else { continue }
            let hidden = (preferences?[instance] as? Document)?["hiddenModels"] as? [String] ?? []
            let verified = supported.filter {
                $0.hasPrefix(prefix) && live.contains($0) && !hidden.contains($0) && ModelRelease($0) != nil
            }
            if !verified.isEmpty { candidates[instance] = verified }
        }
        return candidates
    }
}
