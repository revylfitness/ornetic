import Foundation
import ProfileKit

/// Which problems have been notified, kept in Ornetic's `state` folder so quitting and opening again never
/// notifies twice. Pure: the app passes in each check's problems and the time, and posts what comes back.
///
/// - A problem notifies once it's still there a minute after it was first seen.
/// - Once notified, it's forgotten only after it's been gone for 10 minutes, so one that flickers doesn't notify twice.
///   While an account's file can't be read, that account's keys are kept as they are.
/// - At most one notification every 10 minutes; problems due meanwhile are combined into the next one.
public struct NoticeLog: Codable, Equatable, Sendable {
    /// Keys waiting for their minute, with when each was first seen.
    public var pending: [String: Date] = [:]
    /// Keys notified, or recorded without notifying.
    public var notified: Set<String> = []
    /// When a notified key stopped showing up.
    public var goneSince: [String: Date] = [:]
    /// When the last notification went out.
    public var lastPosted: Date?
    /// Notifications that may still be in Notification Centre, by id, with the keys each covers.
    public var delivered: [String: [String]] = [:]

    public init() {}

    public static let wait: TimeInterval = 60
    public static let forget: TimeInterval = 600
    public static let gap: TimeInterval = 600

    /// What one check asks the app to do.
    public struct Outcome: Equatable, Sendable {
        /// A notification to post, with its id.
        public var post: (id: String, notice: MenuNotice)?
        /// Notifications whose problems are all solved, to take out of Notification Centre.
        public var remove: [String] = []
        /// When to check again even if no file changes: a problem's minute is up, or the 10 minutes since the last one.
        public var next: Date?

        public static func == (a: Outcome, b: Outcome) -> Bool {
            a.post?.id == b.post?.id && a.post?.notice == b.post?.notice && a.remove == b.remove && a.next == b.next
        }
    }

    /// The first time, or after "Notify me" was switched back on: everything there now is recorded, nothing notifies.
    public static func seeded(_ problems: [MenuProblem]) -> NoticeLog {
        var log = NoticeLog()
        log.notified = Set(problems.flatMap(\.keys))
        return log
    }

    /// The account a key is about: `extra/2/notion` → `2`, `new/4` → `4`.
    static func slug(_ key: String) -> String? {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count >= 2 ? String(parts[1]) : nil
    }

    /// One check. Don't call it for a check that hit a read error: nothing from it notifies and nothing is gone.
    /// - `unreadable`: accounts whose file can't be read now.
    /// - `ownChange`: the rescan right after Ornetic's own change, so problems first seen now are only recorded.
    /// - `windowInFront`: a Ornetic window is in front and shows them, so everything there now is recorded.
    public mutating func update(_ problems: [MenuProblem], unreadable: Set<String>, now: Date,
                                ownChange: Bool = false, windowInFront: Bool = false) -> Outcome {
        let ps = problems.filter { !$0.keys.isEmpty }
        let current = Set(ps.flatMap(\.keys))
        let frozen = { (k: String) in Self.slug(k).map(unreadable.contains) ?? false }
        let held = { (k: String) in current.contains(k) || frozen(k) }

        // Gone: a notified key is forgotten after 10 minutes; one still waiting starts over if it comes back.
        for k in notified where !current.contains(k) {
            if frozen(k) { goneSince[k] = nil; continue }
            let since = goneSince[k] ?? now
            if now.timeIntervalSince(since) >= Self.forget { notified.remove(k); goneSince[k] = nil } else { goneSince[k] = since }
        }
        for k in pending.keys where !held(k) { pending[k] = nil }

        // There now.
        for k in current {
            goneSince[k] = nil
            guard !notified.contains(k) else { continue }
            if windowInFront || (ownChange && pending[k] == nil) { notified.insert(k); pending[k] = nil }
            else if pending[k] == nil { pending[k] = now }
        }

        var out = Outcome()
        let due = Set(pending.filter { current.contains($0.key) && now.timeIntervalSince($0.value) >= Self.wait }.keys)
        let spaced = lastPosted.map { now.timeIntervalSince($0) >= Self.gap } ?? true
        if !due.isEmpty, spaced {
            let chosen = ps.filter { $0.keys.contains(where: due.contains) }
            if let n = Presenter.menuNotice(chosen) {
                let id = "notice-\(Int(now.timeIntervalSince1970 * 1000))"
                for k in n.keys { notified.insert(k); pending[k] = nil }
                lastPosted = now
                delivered[id] = n.keys
                out.post = (id, n)
            }
        }

        // Solved: every problem a notification was about is gone.
        for (id, keys) in delivered where !keys.contains(where: held) {
            delivered[id] = nil
            out.remove.append(id)
        }
        out.remove.sort()
        // Notifications never solved don't pile up here: the newest 50 are kept.
        if delivered.count > 50 { for id in delivered.keys.sorted().dropLast(50) { delivered[id] = nil } }

        let waiting = pending.filter { current.contains($0.key) }.values.map { $0.addingTimeInterval(Self.wait) }.min()
        out.next = waiting.map { w in lastPosted.map { max(w, $0.addingTimeInterval(Self.gap)) } ?? w }
        return out
    }

    // MARK: What a check read

    /// Accounts whose file can't be read in this check.
    public static func unreadable(_ i: DeckInput) -> Set<String> {
        Set(i.scan.statuses.compactMap { slug, st in if case .unreadable = st.config.status { slug } else { nil } })
    }

    /// The check hit a read error: the shared list or the settings file is there but couldn't be read (mid-write,
    /// for example). Then the problems it shows aren't real, so it isn't passed to `update`.
    public static func readError(_ i: DeckInput) -> Bool {
        let fm = FileManager.default
        if i.catalog == nil && fm.fileExists(atPath: i.env.catalogFile.path) { return true }
        if fm.fileExists(atPath: i.env.settingsFile.path),
           (try? FileOps.readJSON(AppSettings.self, from: i.env.settingsFile)) == nil { return true }
        return false
    }

    // MARK: The file

    public static func file(_ env: PDEnvironment) -> URL { env.stateDir.appendingPathComponent("notified.json") }

    /// Nil when there's no list yet, or it can't be read: then everything is recorded again without notifying.
    public static func load(_ env: PDEnvironment) -> NoticeLog? { try? FileOps.readJSON(NoticeLog.self, from: file(env)) }

    public func save(_ env: PDEnvironment) throws {
        try env.ensureAppDirs()
        try FileOps.writeJSON(self, to: Self.file(env))
    }

    /// "Notify me" switched off: the list goes, so switching it on again starts from what's there then.
    public static func remove(_ env: PDEnvironment) {
        try? FileManager.default.removeItem(at: file(env))
    }
}
