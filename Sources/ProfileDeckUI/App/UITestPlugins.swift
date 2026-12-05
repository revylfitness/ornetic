import AppKit
import ProfileKit
import DeckPresenter

/// The Plugins page in each plugin scene (plan §2.12, §2.13): what it shows matches the snapshot, its words are the
/// app's, and its buttons do what they say against the demo's Claude.
extension UITest {
    static func runPluginScene(_ p: PluginDemoScene) {
        let h: Harness
        do { h = try Harness(.allSame, plugins: p) } catch { failures.append("[allSame+\(p.rawValue)] couldn't build: \(error)"); return }
        defer { h.cleanup() }
        let m = h.model
        guard m.input != nil else { h.fail("didn't load"); return }
        checkMenu(h)
        // Tall enough that every section is laid out: a form only makes the rows it shows.
        h.resize(height: 2200)

        // The sidebar marks Plugins exactly when something there needs the user.
        let snap = m.pluginSnapshot
        let marked = h.mainRoot.all().contains { $0.id == "sidebar.page.plugins" && $0.texts.contains { $0.contains("Needs attention") } }
        h.check(marked == snap.needsAttention, "the Plugins row's mark should be \(snap.needsAttention ? "shown" : "hidden")")
        h.check(m.attention.pages.contains(.plugins) == snap.needsAttention, "attention and the snapshot disagree about Plugins")

        h.go(.page(.plugins))
        h.check(h.node("plugins.page") != nil, "the Plugins page isn't shown")
        h.checkWords(h.mainRoot, "plugins page")
        checkPluginsPage(h)

        switch p {
        case .outOfDate: reviewFlow(h)
        case .halted: bannerFlow(h, .halted) { !m.pluginSnapshot.isHalted }
        case .historyDamaged: bannerFlow(h, .historyDamaged) { !m.pluginSnapshot.historyDamaged }
        case .needsSetup: setupFlow(h)
        case .inSync: inSyncFlows(h)
        case .blocked:
            h.check(h.node("plugins.card.\(snap.report.groups.first?.group.id ?? "")") == nil, "a blocked plugin alone made an install card")
        }
        checkAccountCard(h)
    }

    /// Every card, banner, row and switch the snapshot calls for is on the page, and nothing else.
    static func checkPluginsPage(_ h: Harness) {
        let p = h.model.pluginSnapshot
        for card in p.reviewCards {
            let n = h.node("plugins.card.\(card.groupId)")
            h.check(n?.texts.contains { $0.contains(card.title) } == true, "no “\(card.title)” button")
        }
        let cards = Set(h.mainRoot.all().map(\.id).filter { $0.hasPrefix("plugins.card.") })
        h.check(cards.count == p.reviewCards.count, "\(cards.count) install cards shown, \(p.reviewCards.count) expected")
        for b in p.banners {
            h.check(h.node("plugins.banner.\(b.id)") != nil, "no \(b.id) banner")
            h.check((h.node("plugins.banner.action.\(b.id)") != nil) == (b.button != nil), "the \(b.id) banner's button is wrong")
        }
        // A banner's lines all carry its identifier, so count identifiers, not lines.
        let banners = Set(h.mainRoot.all().map(\.id).filter { $0.hasPrefix("plugins.banner.") && !$0.hasPrefix("plugins.banner.action.") })
        h.check(banners.count == p.banners.count, "\(banners.count) banners shown, \(p.banners.count) expected")
        for row in p.setupRows {
            h.check(h.mainRoot.all().contains { $0.id == "plugins.setup.\(row.id)" }, "no setup row for \(row.pair.plugin)")
            h.check(h.node("plugins.setup.check.\(row.id)") != nil, "no Check Again for \(row.pair.plugin)")
        }
        for g in p.report.groups {
            for id in g.plugins {
                h.check(h.node("plugins.row.\(id.description)") != nil, "no row for \(id)")
                for mem in g.members {
                    guard let s = mem.pair(id) else { continue }
                    let want = "\(mem.member.name): \(PluginCtl.headline(s))"
                    let n = h.node("plugins.pair.\(mem.member.id).\(id.description)")
                    h.check(n?.texts.contains { $0.contains(want) } == true, "\(id) should say “\(want)”, says \(n?.texts ?? [])")
                }
            }
        }
        for id in ["plugins.auto.install", "plugins.auto.update", "plugins.check", "plugins.lastCheck", "plugins.footer"] {
            h.check(h.node(id) != nil, "no \(id)")
        }
        h.check((h.node("plugins.empty") != nil) == (p.listedCount == 0), "the empty message is shown wrongly")
        // Each section once: rows that share an identity make the form repeat one section in another's place.
        for heading in ["Automatic", "Keep Plugins in Sync"] where p.listedCount > 0 {
            let n = h.mainRoot.all().filter { $0.role == "AXHeading" && $0.texts.contains(heading) }.count
            h.check(n == 1, "“\(heading)” is shown \(n) times")
        }
        for mem in p.report.groups.flatMap(\.members) where !mem.member.hiddenOnly && p.listedCount > 0 {
            h.check(h.node("plugins.folder.switch.\(mem.member.id)") != nil, "no sync switch for \(mem.member.name)")
        }
    }

    /// Install 1 plugin on Work: the sheet says what will happen and that there's no Undo; Cancel changes nothing;
    /// Install brings Work up to date and closes the sheet.
    static func reviewFlow(_ h: Harness) {
        let m = h.model
        guard let card = m.pluginSnapshot.reviewCards.first else { h.fail("no install card"); return }
        func open() -> String? {
            h.press("plugins.card.\(card.groupId)")
            guard h.wait("the review sheet", { if case .plugins? = m.sheet { return h.window.attachedSheet != nil && !m.busy } else { return false } }),
                  case .plugins(let id)? = m.sheet else { return nil }
            return id
        }
        guard let planId = open() else { return }
        h.checkWords(h.sheetRoot, "review sheet")
        let consent = h.node("plugins.sheet.consent", inSheet: true)
        h.check(consent?.texts.contains { $0.contains(PluginSyncSnapshot.noUndoText) } == true, "the sheet doesn't say there's no Undo")
        let steps = h.sheetRoot?.all().filter { $0.id.hasPrefix("plugins.sheet.step.") } ?? []
        h.check(steps.count == m.pluginSnapshot.plan(planId)?.steps.count && steps.count == 2, "\(steps.count) steps shown, 2 expected")
        h.check(h.node("plugins.sheet.install", inSheet: true) != nil, "no Install button")
        h.press("plugins.sheet.cancel", inSheet: true)
        h.wait("the sheet to close") { h.window.attachedSheet == nil && m.sheet == nil && !m.busy }
        h.check(m.pluginSnapshot.plan(planId)?.status == .cancelled, "Cancel didn't cancel the review")
        h.check(!m.pluginSnapshot.missing.isEmpty, "Cancel installed something")

        guard open() != nil else { return }
        h.press("plugins.sheet.install", inSheet: true)
        h.wait("the install to finish") { h.window.attachedSheet == nil && m.sheet == nil && !m.busy }
        h.check(m.lastError == nil, "Install: \(m.lastError ?? "")")
        let p = m.pluginSnapshot
        h.check(p.missing.isEmpty && p.reviewCards.isEmpty, "after Install, still missing: \(p.missing.count)")
        h.check(h.node("plugins.card.\(card.groupId)") == nil, "the install card stayed after Install")
        h.check(!p.history.isEmpty, "History doesn't list the install")
    }

    /// A banner's button asks first; Yes clears it.
    static func bannerFlow(_ h: Harness, _ banner: PluginSyncSnapshot.Banner, cleared: () -> Bool) {
        h.press("plugins.banner.action.\(banner.id)")
        h.answer(true)
        h.idle()
        h.check(cleared(), "the \(banner.id) banner's action didn't clear it: \(h.model.lastError ?? "")")
        h.check(h.node("plugins.banner.\(banner.id)") == nil, "the \(banner.id) banner stayed")
        h.check(h.model.pluginSnapshot.canChange, "plugins still can't be changed")
    }

    /// Check Again asks Claude, which says nothing's left to enter.
    static func setupFlow(_ h: Harness) {
        guard let row = h.model.pluginSnapshot.setupRows.first else { h.fail("no setup row"); return }
        h.press("plugins.setup.check.\(row.id)")
        h.idle()
        h.check(h.model.pluginSnapshot.setupRows.isEmpty, "Check Again left the row: \(h.model.lastError ?? "")")
        h.check(h.node("plugins.setup.\(row.id)") == nil, "the setup row is still on the page")
    }

    /// The switches change only Ornetic's preferences; Check for Updates records when it ran; a new account that
    /// shares the settings file gets the notice, whose button opens Plugins.
    static func inSyncFlows(_ h: Harness) {
        let m = h.model
        func prefs() -> PluginPrefs? { PluginPrefs.load(m.env).prefs }
        h.press("plugins.auto.install")
        h.wait("automatic installs to turn on") { prefs()?.autoInstall == true && m.pluginSnapshot.prefs.prefs?.autoInstall == true }
        h.press("plugins.auto.install")
        h.wait("automatic installs to turn off") { prefs()?.autoInstall == false && m.pluginSnapshot.prefs.prefs?.autoInstall == false }
        h.press("plugins.auto.update")
        h.wait("automatic updates to turn on") { prefs()?.autoUpdate == true }
        h.press("plugins.auto.update")
        h.wait("automatic updates to turn off") { prefs()?.autoUpdate == false }

        if let work = m.pluginSnapshot.report.groups.flatMap(\.members).first(where: { $0.member.accounts.contains { $0.slug == "work" } }) {
            let key = work.member.key, id = work.member.id
            h.press("plugins.folder.switch.\(id)")
            h.wait("Work's sync to turn off") { prefs()?.isSyncOn(key) == false && m.pluginSnapshot.prefs.prefs?.isSyncOn(key) == false }
            h.press("plugins.folder.switch.\(id)")
            h.wait("Work's sync to turn on") { prefs()?.isSyncOn(key) == true && m.pluginSnapshot.prefs.prefs?.isSyncOn(key) == true }
        } else { h.fail("no folder for Work") }

        h.check(m.pluginSnapshot.lastCheck == nil, "a check ran before Check for Updates")
        h.press("plugins.check")
        h.idle()
        h.wait("the check to be recorded") { m.pluginSnapshot.lastCheck != nil }
        h.check(m.lastError == nil, "Check for Updates: \(m.lastError ?? "")")

        let count = m.accounts.count
        Task { try? await m.createAccount(name: "uitest") }
        h.wait("the new account") { m.accounts.count == count + 1 && !m.busy }
        guard let slug = m.pluginNoticeSlug else { h.fail("no plugin notice after Add Account"); return }
        h.go(.account(slug))
        h.check(h.node("account.pluginNotice") != nil, "the new account's page doesn't show the plugin notice")
        h.checkWords(h.mainRoot, "new account page")
        h.press("account.pluginNotice.show")
        h.check(m.place == .item(.page(.plugins)), "Show Plugins didn't open Plugins")
        h.check(m.pluginNoticeSlug == nil, "the notice stayed after Show Plugins")
        h.go(.account(slug))
        h.check(h.node("account.pluginNotice") == nil, "the notice came back")
    }

    /// Work's page lists what its folder has of each plugin, and Show Plugins opens the Plugins page.
    static func checkAccountCard(_ h: Harness) {
        let m = h.model
        let lines = m.pluginSnapshot.accountLines("work") ?? []
        h.go(.account("work"))
        h.checkWords(h.mainRoot, "work's page")
        for line in lines {
            let n = h.node("account.plugins.\(line.plugin.description)")
            h.check(n?.texts.contains { $0.contains(line.text) } == true, "Work's page should say “\(line.text)” for \(line.plugin)")
        }
        guard !lines.isEmpty else { h.fail("Work lists no plugins"); return }
        h.press("account.plugins.show")
        h.check(m.place == .item(.page(.plugins)), "Show Plugins on Work's page didn't open Plugins")
    }
}
