import Foundation
import ProfileKit
import DeckPresenter

/// Set from a change's background build when its problem turned out to be different by then.
final class ChangedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Fixes clicked in the menu bar's menu. Each one finds its problem again in fresh data, applies through the same
/// code as the window, and leaves an Undo row. None of them goes into Edit ▸ Undo, which stays the window's.
extension AppModel {
    /// Runs the fix behind a clicked menu item. The item carries only its key, so what it does is looked up again.
    public func menuFix(_ key: MenuKey) async {
        guard let action = menuBar.action(for: key), action.isFix, menuBar.isEnabled(action) else { return }
        if action == .undo { await menuUndoRow(); return }
        guard case .button(let problemID, let button) = key else { return }
        await refresh()
        // Another change, a sheet or a question may have started while the files were read again.
        guard menuBarState.busy == .idle, let fresh = input else { return }
        switch Presenter.menuCheck(action, problemID: problemID, fresh) {
        case .gone: return
        case .changed: setMenuResult(.changed); return
        case .ready: break
        }
        let subtitle = Presenter.menuUndoSubtitle(action, fresh)
        switch action {
        case .decide(let item, .ignore, _):
            await saveMenuChoice(button, subtitle: subtitle) { s in
                if let new = Deck.resolve(item, .ignore, scan: fresh.scan, report: fresh.report, catalog: fresh.catalog, settings: s).settings { s = new }
            }
        case .keepSeparate(let slug):
            await saveMenuChoice(button, subtitle: subtitle) { s in
                if !s.keptSeparate.contains(slug) { s.keptSeparate.append(slug) }
            }
        case .decide(let item, let d, _):
            let r = Deck.resolve(item, d, scan: fresh.scan, report: fresh.report, catalog: fresh.catalog, settings: fresh.settings)
            guard r.catalog != nil || !r.ops.isEmpty else { return }
            await menuChange(button, subtitle: subtitle, writing: d == .addToAll ? [] : item.slugs) {
                await self.changeRun(r.title, catalog: r.catalog, extra: r.ops, undoable: false)
            }
        case .update(let slugs, let fingerprint):
            let changed = ChangedFlag()
            await menuChange(button, subtitle: subtitle, writing: slugs, changed: changed) {
                await self.run(undoable: false) { ctx in
                    // The same check again, on the data this change is built from.
                    guard let c = ctx.catalog else { changed.set(); return nil }
                    let p = Deck.syncPlan(scan: ctx.scan, report: ctx.report(c), only: Set(slugs))
                    guard !Deck.writes(p).isEmpty, Presenter.fingerprint(p) == fingerprint else { changed.set(); return nil }
                    return (p, nil)
                }
            }
        case .useShared(let slug):
            await menuChange(button, subtitle: subtitle, writing: [slug]) {
                await self.keepServersInStep(slug, on: true, undoable: false)
            }
        default:
            return
        }
    }

    /// A change from the menu. It replaces the Undo row when something was written; a failure goes to the result
    /// line (or the window's alert while a window is showing).
    private func menuChange(_ button: String, subtitle: String, writing slugs: [String], changed: ChangedFlag? = nil,
                            _ apply: () async -> (ok: Bool, plan: ChangePlan?, failure: String?)) async {
        updatingSlug = slugs.count == 1 ? slugs[0] : nil
        menuChangeRunning = true
        let r = await apply()
        menuChangeRunning = false
        updatingSlug = nil
        if changed?.isSet == true { setMenuResult(.changed); return }
        if let plan = r.plan { menuUndo = MenuUndo(button: button, subtitle: subtitle, kind: .change(planId: plan.id)) }
        if !r.ok || r.failure != nil { menuFailed(button, r.failure ?? lastError) }
    }

    /// "Keep on… Only", "Leave As Is" and "Keep Separate": the settings file is read, one value changes and it's
    /// saved, all while no other change can run.
    private func saveMenuChoice(_ button: String, subtitle: String, _ edit: (inout AppSettings) -> Void) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let before = AppSettings.load(env)
        var s = before
        edit(&s)
        let ignored = s.ignored.filter { !before.ignored.contains($0) }
        let kept = s.keptSeparate.filter { !before.keptSeparate.contains($0) }
        guard !ignored.isEmpty || !kept.isEmpty else { return }
        do { try env.ensureAppDirs(); try s.save(env) } catch { menuFailed(button, Copy.scrub(error.localizedDescription)); return }
        input?.settings = s
        menuUndo = MenuUndo(button: button, subtitle: subtitle, kind: .settings(ignored: ignored, keptSeparate: kept))
        await refresh()
    }

    /// The Undo row: History's undo for a change, or the one settings value put back.
    func menuUndoRow() async {
        guard let u = menuUndo, menuBarState.busy == .idle else { return }
        switch u.kind {
        case .change(let id):
            menuChangeRunning = true
            let done = await undo(id)
            menuChangeRunning = false
            if done != nil { menuUndo = nil; return }
            if !canStillUndo(id) { menuUndo = nil }
            menuFailed(u.title, lastError)
        case .settings(let ignored, let kept):
            guard !busy else { return }
            busy = true
            defer { busy = false }
            var s = AppSettings.load(env)
            s.ignored.removeAll { ignored.contains($0) }
            s.keptSeparate.removeAll { kept.contains($0) }
            do { try env.ensureAppDirs(); try s.save(env) } catch { menuFailed(u.title, Copy.scrub(error.localizedDescription)); return }
            input?.settings = s
            menuUndo = nil
            await refresh()
        }
    }

    /// A fix from the menu didn't finish. While a window is showing it says so there, as the window's own changes
    /// do; otherwise the menu's first line says it until the menu has been opened once.
    func menuFailed(_ button: String, _ reason: String?) {
        if showingWindow {
            if alert == nil, let reason { show(message: reason) }
            return
        }
        alert = nil
        clearError()
        setMenuResult(.failed(button, reason: reason))
        noticeFailed(button)
    }

    func setMenuResult(_ r: MenuResult) {
        menuResult = r
        menuResultSeen = menuIsOpen
    }

    /// The menu opened: checks the files at once, and a result line shown now goes when it closes.
    public func menuOpened() {
        menuIsOpen = true
        menuResultSeen = menuResult != nil
        checkNow()
    }

    public func menuClosed() {
        menuIsOpen = false
        if menuResultSeen { menuResult = nil; menuResultSeen = false }
    }

    /// The Undo row goes once its change is undone or gone from History, or its settings values are gone. (A
    /// backup that expired is found when Undo is clicked, so a rescan doesn't read every account's file for it.)
    func dropStaleMenuUndo() {
        guard let u = menuUndo, !menuChangeRunning, let input else { return }
        switch u.kind {
        case .change(let id):
            if input.plans.first(where: { $0.id == id }).map(undone) ?? true { menuUndo = nil }
        case .settings(let ignored, let kept):
            let s = input.settings
            if !ignored.contains(where: s.ignored.contains) && !kept.contains(where: s.keptSeparate.contains) { menuUndo = nil }
        }
    }

    /// "Keep Separate" lasts until the account's "Use shared servers" switch changes: off keeps it separate on
    /// purpose, on forgets it.
    func rememberKeptSeparate(_ slug: String, _ keep: Bool) {
        var s = AppSettings.load(env)
        guard s.keptSeparate.contains(slug) != keep else { return }
        if keep { s.keptSeparate.append(slug) } else { s.keptSeparate.removeAll { $0 == slug } }
        ownChangeAt = now()
        do { try env.ensureAppDirs(); try s.save(env); input?.settings = s } catch { show(error) }
    }
}
