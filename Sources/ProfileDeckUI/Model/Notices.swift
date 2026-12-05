import Foundation
import ProfileKit
import DeckPresenter

/// Whether macOS lets Ornetic notify, for Settings.
public enum NoticePermission: Sendable, Equatable { case notAsked, allowed, denied }

/// Posts and removes Ornetic's notifications. Only `SystemNotifier` talks to macOS; the app gets one only
/// from `NoticeGate`, so tests, the demo, `uitest` and `snapshot` never touch notifications.
@MainActor public protocol Notifier: AnyObject {
    func post(_ notice: MenuNotice, id: String, failed: Bool)
    func remove(_ ids: [String])
    /// Asks macOS once, the first time the window closes into the menu bar.
    func askIfNeeded()
    func permission() async -> NoticePermission
    /// System Settings ▸ Notifications, at Ornetic's row.
    func openSettings()
}

/// Keeps what would have been posted, for tests and the Debug build's live check (`PD_NOTIFY_FILE`), where each
/// one is also added to that file as a line of JSON.
@MainActor public final class RecordedNotifier: Notifier {
    public struct Posted: Equatable, Sendable {
        public var id: String
        public var title: String
        public var body: String
        public var keys: [String]
        public var failed: Bool
    }
    public private(set) var posted: [Posted] = []
    public private(set) var removed: [String] = []
    public private(set) var asked = 0
    public private(set) var openedSettings = 0
    public var answer: NoticePermission = .notAsked
    private let file: URL?

    public init(file: URL? = nil) { self.file = file }

    public func post(_ n: MenuNotice, id: String, failed: Bool) {
        posted.append(Posted(id: id, title: n.title, body: n.body, keys: n.keys, failed: failed))
        write(["event": "post", "id": id, "title": n.title, "body": n.body, "failed": failed ? "yes" : "no"])
    }

    public func remove(_ ids: [String]) {
        removed += ids
        for id in ids { write(["event": "remove", "id": id]) }
    }

    public func askIfNeeded() {
        guard answer == .notAsked else { return }
        asked += 1
        write(["event": "ask"])
    }

    public func permission() async -> NoticePermission { answer }

    public func openSettings() {
        openedSettings += 1
        write(["event": "open settings"])
    }

    private func write(_ fields: [String: String]) {
        guard let file else { return }
        var f = fields
        f["at"] = ISO8601DateFormatter().string(from: Date())
        guard var line = try? JSONSerialization.data(withJSONObject: f, options: [.sortedKeys]) else { return }
        line.append(0x0A)
        if let h = try? FileHandle(forWritingTo: file) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: line)
        } else {
            try? line.write(to: file, options: .atomic)
        }
    }
}

/// Notifications: after each check, which problems to notify, and the ones solved to take out of Notification
/// Centre. The rules are `NoticeLog`'s; this feeds it and posts what comes back.
extension AppModel {
    /// After every read of the files.
    func afterLoad() {
        recordKnownAccounts()
        checkNotices()
        pluginAutoAfterLoad()
    }

    /// The first time the app reads the files, every account there is recorded, so only accounts added after
    /// that are asked about. (A check that found no accounts at all waits for one that does.)
    func recordKnownAccounts() {
        guard keepsKnownAccounts, let i = input, i.knownAccounts == nil, !i.scan.identities.isEmpty else { return }
        let all = Set(i.scan.identities.map(\.slug))
        do { try KnownAccounts.save(all, env); input?.knownAccounts = all } catch {}
    }

    /// Whether a change made in Ornetic is running or just finished: its rescan only records.
    var ownChangeJustNow: Bool {
        busy || ownChangeAt.map { now().timeIntervalSince($0) < 5 } == true
    }

    func checkNotices() {
        guard let notifier, let i = input else { return }
        guard i.settings.showInMenuBar, i.settings.notifyOutside else {
            // "Notify me" off: the list goes, so switching it back on starts from what's there then.
            if !noticeLogCleared { NoticeLog.remove(env); noticeLog = nil; noticeLogCleared = true }
            scheduleNoticeCheck(nil)
            return
        }
        noticeLogCleared = false
        guard !NoticeLog.readError(i) else { return }
        let problems = Presenter.menuBar(i).allProblems
        guard var log = noticeLog ?? NoticeLog.load(env) else {
            // The first time, or the list couldn't be read: everything there now is recorded, nothing notifies.
            let seeded = NoticeLog.seeded(problems)
            noticeLog = seeded
            try? seeded.save(env)
            return
        }
        let before = log
        let o = log.update(problems, unreadable: NoticeLog.unreadable(i), now: now(),
                           ownChange: ownChangeJustNow, windowInFront: windowInFront())
        noticeLog = log
        if log != before { try? log.save(env) }
        if let p = o.post { notifier.post(p.notice, id: p.id, failed: false) }
        if !o.remove.isEmpty { notifier.remove(o.remove) }
        scheduleNoticeCheck(o.next)
    }

    /// A problem's minute is up, or the 10 minutes since the last notification: check again even if no file changed.
    private func scheduleNoticeCheck(_ at: Date?) {
        noticeRecheck?.cancel()
        noticeRecheck = nil
        guard let at else { return }
        let wait = max(0, at.timeIntervalSince(now())) + 0.5
        noticeRecheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    /// A fix from the menu didn't finish with the window closed: sent even with "Notify me" off, because it was
    /// just clicked.
    func noticeFailed(_ button: String) {
        guard let notifier, input?.settings.showInMenuBar ?? true else { return }
        notifier.post(Presenter.failedNotice(button), id: "failed-\(Int(now().timeIntervalSince1970 * 1000))", failed: true)
    }

    /// Where a click on a notification goes: History for a fix that didn't finish; the page of the one problem it
    /// was about if that's still there; otherwise the window as it was.
    public func noticeTarget(keys: [String], failed: Bool) -> MenuAction {
        if failed { return .perform(.history) }
        let ps = menuBar.allProblems.filter { p in p.keys.contains(where: keys.contains) }
        if ps.count == 1, let p = ps.first { return p.target }
        return Presenter.menuNotice(ps)?.target ?? .show(nil)
    }
}
