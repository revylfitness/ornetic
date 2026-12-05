import SwiftUI
import ProfileKit
import DeckPresenter

/// Things changed outside the app, each with two plain choices.
struct ReviewSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    var body: some View {
        let rows = model.reviewRows
        SheetFrame(title: "Review", error: error, width: 520) {
            if rows.isEmpty {
                Label("Nothing left to review.", systemImage: "checkmark.circle").foregroundStyle(.green)
                    .accessibilityIdentifier("review.empty")
            }
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 8) {
                    Text(row.text).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        ForEach(Array(row.choices.enumerated()), id: \.offset) { n, choice in
                            Button(choice.title) {
                                Task {
                                    await model.resolve(row.item, choice.decision)
                                    if let e = model.lastError { error = e }
                                }
                            }
                            .buttonStyle(.bordered)
                            .tint(n == 0 ? .accentColor : nil)
                            .disabled(model.busy)
                            .accessibilityIdentifier("review.\(row.item.id).\(choice.decision.rawValue)")
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }
        } buttons: {
            Spacer()
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).accessibilityIdentifier("sheet.done")
        }
    }
}
