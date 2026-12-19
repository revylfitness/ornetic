import SwiftUI
import ProfileKit
import DeckPresenter

/// The main window, laid out like System Settings: a sidebar of pages and accounts, and the selected one's page.
public struct HomeView: View {
    @Environment(AppModel.self) private var model

    public init() {}

    public var body: some View {
        @Bindable var model = model
        NavigationSplitView(columnVisibility: .constant(.all)) {
            SidebarView()
                // Both, and WindowSetup as well: the column width alone is put back to SwiftUI's own when the page changes.
                .frame(width: WindowSetup.sidebarWidth)
                .navigationSplitViewColumnWidth(WindowSetup.sidebarWidth)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            DetailView()
        }
        .background(WindowSetup())
        .sheet(item: $model.sheet) { sheet in
            Group {
                switch sheet {
                case .newAccount: NewAccountSheet()
                case .server(let id): ServerSheet(serverId: id)
                case .review: ReviewSheet()
                case .removeAccount(let slug): RemoveAccountSheet(slug: slug)
                case .plugins(let id): PluginReviewSheet(planId: id)
                }
            }
            .environment(model)
            .onDisappear { model.clearError() }
        }
        // The warning a Log In press can get. Only the coordinator's warning says whether it is up, and a sheet
        // that goes away by anything but its own buttons counts as Cancel.
        .sheet(item: Binding(get: { model.shownLoginSheet }, set: { if $0 == nil { model.loginSheetDismissed() } })) { shown in
            AccountLoginSheetView(shown, coordinator: model.login)
        }
        .alert(model.alert ?? "", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK") { model.alert = nil }
        }
        // A question before something an account has is replaced or removed.
        .alert(model.ask?.confirmation.title ?? "", isPresented: Binding(get: { model.ask != nil }, set: { if !$0 { model.ask = nil } }),
               presenting: model.ask) { ask in
            Button(ask.confirmation.button, role: ask.confirmation.button == "Remove" ? .destructive : nil) {
                Task { await model.answer(ask, true) }
            }
            Button("Cancel", role: .cancel) { Task { await model.answer(ask, false) } }
        } message: { ask in
            Text(ask.confirmation.message)
        }
    }
}

func primaryIntent(_ row: AccountRow) -> Intent {
    row.primary == .open ? .openAccount(slug: row.id) : .logIn(slug: row.id)
}

/// What needs doing on this page, with the one button that does it.
struct StatusRow: View {
    @Environment(AppModel.self) private var model
    var status: StatusLine

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            symbol(status.tone).font(.title3).frame(width: 24)
            Text(status.message)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("status.text")
            Spacer(minLength: 8)
            if model.busy, model.flipping.isEmpty { ProgressView().controlSize(.small) }
            if let b = status.button, let intent = status.intent {
                // Should the one button ever be a Log In, it takes along the reference the account has while it is drawn.
                Button(b) { [reference = model.loginReference(for: intent)] in model.perform(intent, carrying: reference) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy)
                    .accessibilityIdentifier("status.action")
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder func symbol(_ tone: StatusLine.Tone) -> some View {
        switch tone {
        case .good: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .start: Image(systemName: "info.circle").foregroundStyle(.secondary)
        case .attention: Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }
}
