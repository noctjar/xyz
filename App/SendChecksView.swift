import SwiftUI
import XYZKit

// The confirmation's check results (XYZ-029.05), in the Send screen's look.

/// A Box-side check's value in a summary row: a spinner while it runs, "Not available" when it could not run.
struct CheckValue<Value: Equatable & Sendable>: View {
    let state: CheckState<Value>?
    let text: (Value) -> String

    var body: some View {
        switch state {
        case .done(let value)?: Text(text(value)).textStyle(.labelMd)
        case .unavailable?: Text("Not available").textStyle(.labelMd).foregroundStyle(Palette.onSurfaceVariant)
        case .running?, nil: ProgressView().controlSize(.small)
        }
    }
}

/// Heavy or private items, each with a leave-out checkbox, unticked by default.
struct FlaggedList: View {
    let store: BoxStore
    let draft: SendDraft
    let flagged: [FlaggedItem]

    var body: some View {
        Card {
            Text("Heavy or private items").textStyle(.labelMd)
            Text("Everything is sent unless you leave it out.").textStyle(.bodySm).foregroundStyle(Palette.onSurfaceVariant)
            VStack(spacing: Spacing.sm) {
                ForEach(flagged, id: \.path) { item in row(item) }
            }
        }
    }

    private func row(_ item: FlaggedItem) -> some View {
        let leftOut = Binding { draft.plan?.leftOut.contains(item.path) == true } set: { store.leaveOut(item.path, $0) }
        return HStack(spacing: Spacing.sm) {
            VStack(alignment: .leading, spacing: 0) {
                Text(item.path).textStyle(.monoSm).lineLimit(1).truncationMode(.middle)
                Text("\(item.category.reason), \(item.size.formatted(.byteCount(style: .file)))")
                    .textStyle(.bodySm)
                    .foregroundStyle(Palette.onSurfaceVariant)
            }
            Spacer(minLength: Spacing.sm)
            Toggle("Leave out", isOn: leftOut)
                .toggleStyle(.checkbox)
                .textStyle(.bodySm)
                .accessibilityLabel("Leave out \(item.path)")
        }
    }
}
