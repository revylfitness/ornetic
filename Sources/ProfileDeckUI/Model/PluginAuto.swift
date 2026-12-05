import Foundation
import ProfileKit
import DeckPresenter

/// Plugin sync's background work in the app (plan §2.10): the coordinator starts after launch, hears when the app is
/// busy, looks again after each rescan, and what it finished becomes one notification.
extension AppModel {
    /// The app is in the middle of something the coordinator waits for: a change being written, a sheet, a question
    /// or alert, a switch mid-change, or a new account being made.
    var autoBusy: Bool {
        busy || sheet != nil || ask != nil || alert != nil || !flipping.isEmpty || creatingAccount
    }

    func pushAutoBusy() { pluginAuto?.setBusy(autoBusy) }

    /// Whether any account's settings say an organization manages Claude.
    var pluginOrgManaged: Bool {
        guard let i = input else { return false }
        return i.scan.identities.contains { i.scan.status($0.slug)?.settings.orgManaged == true }
    }

    /// Once, from `start`, after the launch reconcile. Never in the demo.
    func startPluginAuto() {
        guard !deps.isDemo, pluginAuto == nil else { return }
        let c = PluginAutoCoordinator(env: env, claude: deps.runner)
        c.onNotice = { [weak self] batch in
            Task { @MainActor [weak self] in self?.pluginNotice(batch) }
        }
        c.onChange = { [weak self] in
            Task { @MainActor [weak self] in await self?.refresh() }
        }
        c.setOrgManaged(pluginOrgManaged)
        c.setBusy(autoBusy)
        pluginAuto = c
        c.launch()
    }

    /// After every rescan: settings may have changed what's managed or what's missing.
    func pluginAutoAfterLoad() {
        if let c = pluginAuto {
            c.setOrgManaged(pluginOrgManaged)
            c.trigger(.refresh)
        }
        postPluginNotice()
    }

    /// The Mac woke: the coordinator's timers stop while it sleeps.
    public func pluginAutoWake() { pluginAuto?.trigger(.wake) }

    /// The coordinator has nothing left to do and hands over what it finished.
    func pluginNotice(_ batch: [PluginAutoCoordinator.Done]) {
        pluginDone += batch
        postPluginNotice()
    }

    /// Posts what the coordinator finished, under the same rules as every other notification: only in the menu bar
    /// with "Notify me" on, not while a window is in front, and at most one every 10 minutes (`NoticeLog`).
    func postPluginNotice() {
        guard !pluginDone.isEmpty else { return }
        guard let notifier, let i = input else {
            if notifier == nil { pluginDone = [] }
            return
        }
        guard i.settings.showInMenuBar, i.settings.notifyOutside, !windowInFront(),
              let text = PluginAutoCoordinator.noticeText(pluginDone) else {
            pluginDone = []
            return
        }
        // `checkNotices` reads or seeds the log first. Until it can, the batch waits for the next rescan.
        guard var log = noticeLog else { return }
        let t = now()
        if let last = log.lastPosted, t < last.addingTimeInterval(NoticeLog.gap) {
            schedulePluginNotice(last.addingTimeInterval(NoticeLog.gap))
            return
        }
        log.lastPosted = t
        noticeLog = log
        try? log.save(env)
        let notice = MenuNotice(title: text.title, body: text.body, keys: [], target: .show(.page(.plugins)))
        notifier.post(notice, id: "plugins-\(Int(t.timeIntervalSince1970 * 1000))", failed: false)
        pluginDone = []
        pluginNoticeRetry?.cancel()
        pluginNoticeRetry = nil
    }

    private func schedulePluginNotice(_ at: Date) {
        pluginNoticeRetry?.cancel()
        let wait = max(0, at.timeIntervalSince(now())) + 0.5
        pluginNoticeRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.postPluginNotice()
        }
    }
}
