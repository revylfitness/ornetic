import SwiftUI
import ProfileKit
import DeckPresenter

/// The window's left column: the parts of the shared setup, then the accounts. Typing in its search field lists
/// matching servers, skills, agents, commands and accounts instead.
struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @FocusState private var searching: Bool

    var body: some View {
        @Bindable var model = model
        let hits = model.input.map { Presenter.search($0, model.search) } ?? []
        let asking = !model.search.trimmingCharacters(in: .whitespaces).isEmpty
        List(selection: $model.selection) {
            if asking {
                results(hits)
            } else {
                row(.localAPI, title: "Local API", marked: false) { Tile(symbol: "network", size: 20) }
                ForEach(SetupPage.sidebar) { page in
                    row(.page(page), title: page.title, marked: model.attention.pages.contains(page)) { Tile(page, size: 20) }
                        // Clicking the page that's already selected goes back up from one of its servers.
                        .simultaneousGesture(TapGesture().onEnded {
                            if page == .servers, case .server = model.place { model.go(.item(.page(.servers))) }
                        })
                }
                // No heading, as in Settings: the gap is what separates the accounts from the pages, and each app's
                // accounts from the next.
                let claude = model.accounts.filter { $0.tool == .claude }
                let codex = model.accounts.filter { $0.tool == .codex }
                let grok = model.accounts.filter { $0.tool == .grok }
                let antigravity = model.accounts.filter { $0.tool == .antigravity }
                Section {
                    ForEach(claude) { accountRow($0) }
                    if codex.isEmpty && grok.isEmpty && antigravity.isEmpty { addAccount }
                }
                if !codex.isEmpty {
                    Section {
                        ForEach(codex) { accountRow($0) }
                        if grok.isEmpty && antigravity.isEmpty { addAccount }
                    }
                }
                if !grok.isEmpty {
                    Section {
                        ForEach(grok) { accountRow($0) }
                        if antigravity.isEmpty { addAccount }
                    }
                }
                if !antigravity.isEmpty {
                    Section {
                        ForEach(antigravity) { accountRow($0) }
                        addAccount
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $model.search, placement: .sidebar, prompt: "Search")
        .searchFocused($searching)
        .onSubmit(of: .search) { if let first = hits.first { model.go(first.place) } }
        .onChange(of: model.focusSearch) { _, on in
            if on { searching = true; model.focusSearch = false }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // The toolbar no longer has room to say so.
            if model.deps.isDemo {
                Text("Demo").font(.caption).foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.vertical, 8)
                    .accessibilityIdentifier("demo.mark")
            }
        }
    }

    func accountRow(_ a: AccountRow) -> some View {
        row(.account(a.id), title: a.name, marked: model.attention.accounts.contains(a.id)) {
            Monogram(name: a.name, size: 20, dim: a.primary == .logIn)
        }
        .contextMenu {
            Button(a.primary == .logIn ? "Log In" : "Open \(Presenter.appName(a.tool))") { [reference = model.loginReference(a.id)] in
                model.perform(primaryIntent(a), carrying: reference)
            }
            if let i = model.identity(a.id) { Button("Show in Finder") { model.reveal(i.dir) } }
        }
    }

    /// A button, not a row: it can't be selected, and the arrow keys pass over it.
    var addAccount: some View {
        Button { model.perform(.addAccount) } label: {
            Label { Text("Add Account").lineLimit(1) } icon: {
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).frame(width: 20, height: 20)
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Add an account (⌘N)")
        .accessibilityIdentifier("account.add")
    }

    func row<Icon: View>(_ item: SidebarItem, title: String, marked: Bool, @ViewBuilder icon: () -> Icon) -> some View {
        HStack(spacing: 4) {
            Label { Text(title).lineLimit(1) } icon: { icon() }
            Spacer(minLength: 4)
            if marked { Warning().font(.caption).accessibilityIdentifier("sidebar.mark.\(item.rawValue)") }
        }
        .tag(item)
        .accessibilityElement(children: .combine)
        .accessibilityValue(marked ? "Needs attention" : "")
        .accessibilityIdentifier("sidebar.\(item.rawValue)")
    }

    @ViewBuilder func results(_ hits: [SearchHit]) -> some View {
        if hits.isEmpty {
            Text("No Results").foregroundStyle(.secondary).accessibilityIdentifier("search.none")
        } else {
            ForEach(hits) { hit in
                Button { model.go(hit.place) } label: {
                    // A label, so the icon and text line up with the rows this list shows when not searching.
                    Label {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(hit.title).lineLimit(1)
                            if !hit.detail.isEmpty { Text(hit.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        }
                    } icon: { icon(hit) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("search.hit.\(hit.id)")
            }
        }
    }

    @ViewBuilder func icon(_ hit: SearchHit) -> some View {
        switch hit.place {
        case .server: Tile(server: hit.local, size: 20)
        case .item(.page(let p)): Tile(p, size: 20)
        case .item(.localAPI): Tile(symbol: "network", size: 20)
        case .item(.account): Monogram(name: hit.title, size: 20)
        }
    }
}
