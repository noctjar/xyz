import SwiftUI
import XYZKit

/// The left side of a Box row: Name and Phase pill over the duration, Tier, CPU and price line.
struct BoxSummary: View {
    let box: Box

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Spacing.sm) {
                Text(box.displayName)
                    .textStyle(box.name == nil ? .monoMd : .titleMd)
                    .lineLimit(1)
                    .truncationMode(.middle)
                NetworkIcon(network: box.network)
                PhasePill(phase: box.phase)
            }
            // Durations tick each minute even when the list is not refreshing.
            TimelineView(.everyMinute) { context in
                let line = box.detailLine(now: context.date)
                if !line.isEmpty {
                    Text(line)
                        .textStyle(.monoSm)
                        .foregroundStyle(Palette.onSurfaceVariant)
                        // Duration, Tier, CPU and price do not fit one line beside the buttons; the price wraps rather than being cut.
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// The search field and the All, Running and Paused chips above the list.
struct BoxFilterBar: View {
    @Binding var query: String
    @Binding var chip: BoxChip
    let matches: [Box]

    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: Spacing.sm) {
            HStack(spacing: Spacing.sm) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Palette.outline)
                TextField("Filter boxes by name or tier...", text: $query)
                    .textFieldStyle(.plain)
                    .textStyle(.bodyMd)
                    .focused($focused)
            }
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.xs + 2)
            .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.base))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.base)
                    .strokeBorder(focused ? Palette.primary : Palette.outlineVariant)
            )
            .animation(Motion.stateChange, value: focused)
            .accessibilityLabel("Filter boxes")

            HStack(spacing: Spacing.xs) {
                ForEach(BoxChip.allCases, id: \.self) { option in
                    let selected = option == chip
                    Button { chip = option } label: {
                        Text("\(option.rawValue) (\(matches.count(where: option.includes)))")
                            .textStyle(.labelMd)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, Spacing.xs)
                            .foregroundStyle(selected ? Palette.onSurface : Palette.onSurfaceVariant)
                            .background(selected ? Palette.surfaceContainerLowest : .clear, in: RoundedRectangle(cornerRadius: Radius.sm))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(Spacing.xs)
            .background(Palette.surfaceContainer, in: RoundedRectangle(cornerRadius: Radius.base))
            .animation(Motion.stateChange, value: chip)
        }
    }
}
