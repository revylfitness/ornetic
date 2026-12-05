import Foundation

/// Write-ahead journal: one JSON line per event, fsynced. An op's `intent` line is written
/// before the op runs, so a crash can always be reconciled (§6.5).
public struct JournalEntry: Codable, Sendable, Equatable, Identifiable {
    public enum Status: String, Codable, Sendable { case intent, done, failed, undone }

    public var id: String
    public var ts: Date
    public var planId: String
    public var opId: String
    public var identitySlug: String
    public var kind: OpKind
    public var name: String
    public var argsMasked: String
    public var inverse: PlanOp?
    public var status: Status
    public var preSha256: String?
    public var postSha256: String?
    public var error: String?
    /// Done lines of server steps: the fingerprint of that one server's entry right after the step ("absent" if
    /// it's gone), so undo can tell a change to this server from an unrelated rewrite of the file.
    public var postEntryHash: String? = nil

    public static let absent = "absent"
}

public final class Journal: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()

    public init(url: URL) { self.url = url }

    public func append(_ e: JournalEntry) throws {
        lock.lock(); defer { lock.unlock() }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        // A torn last line from a crash gets its newline first, so this line never joins it.
        try FileOps.appendLine(try enc.encode(e), to: url)
    }

    /// Throws when the journal exists but can't be read. A missing journal is fine.
    public func checkReadable() throws {
        do { _ = try Data(contentsOf: url) } catch {
            if !FileOps.entryExists(url) { return }
            throw PDError.io("Can't read Ornetic's history")
        }
    }

    /// All lines in order (malformed lines skipped).
    public func lines() -> [JournalEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return data.split(separator: 0x0A).compactMap { try? dec.decode(JournalEntry.self, from: Data($0)) }
    }

    /// Latest status per entry id, in first-seen order.
    public func entries() -> [JournalEntry] {
        var order: [String] = []
        var latest: [String: JournalEntry] = [:]
        for l in lines() {
            if latest[l.id] == nil { order.append(l.id) }
            var merged = l
            if let prev = latest[l.id] {
                merged.inverse = l.inverse ?? prev.inverse
                merged.preSha256 = l.preSha256 ?? prev.preSha256
                merged.postEntryHash = l.postEntryHash ?? prev.postEntryHash
            }
            latest[l.id] = merged
        }
        return order.compactMap { latest[$0] }
    }

    public func entries(forPlan planId: String) -> [JournalEntry] { entries().filter { $0.planId == planId } }

    /// Intents that never finished (the app stopped mid-op).
    public func unfinished() -> [JournalEntry] { entries().filter { $0.status == .intent } }
}
