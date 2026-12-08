import SwiftUI
import XYZKit

/// The New Box form from the mockup: Local icon, Name, Tier, mailbox, Boot Box.
struct NewBoxView: View {
    @Bindable var store: BoxStore
    /// Back to the list: after Boot Box succeeds, or from the back button.
    let onDone: () -> Void

    @FocusState private var nameFocused: Bool

    var body: some View {
        let problem = store.nameProblem(store.newBox.name)
        VStack(spacing: 0) {
            header
            VStack(alignment: .leading, spacing: Spacing.lg) {
                LocalIconPicker(icons: store.icons, id: LocalIcons.draft)
                nameField(problem: problem)
                tiers
                mailbox
                VStack(alignment: .leading, spacing: Spacing.sm) {
                    bootButton(enabled: problem == nil && !store.isCreating)
                    if let failure = store.createFailure { ActionFailureLine(failure: failure) }
                }
            }
            .padding(Spacing.lg)
        }
    }

    private var header: some View {
        HStack(spacing: Spacing.sm) {
            IconButton(symbol: "arrow.left", label: "Back to Boxes", action: onDone)
            Text("New Box").textStyle(.titleMd)
            Spacer()
            if let credit = store.credit {
                Text("\(credit.formatted) credit").textStyle(.monoSm).foregroundStyle(Palette.onSurfaceVariant)
            }
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.md)
        .background(Palette.surfaceContainerLowest)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func nameField(problem: String?) -> some View {
        // An empty field is not an error yet; Boot Box stays disabled until the Name passes.
        let shown = store.newBox.name.isEmpty ? nil : problem
        return VStack(alignment: .leading, spacing: Spacing.xs) {
            Text("Name").textStyle(.labelMd)
            HStack(spacing: Spacing.xs) {
                TextField("my-agent", text: $store.newBox.name)
                    .textFieldStyle(.plain)
                    .textStyle(.monoMd)
                    .autocorrectionDisabled()
                    .focused($nameFocused)
                    .onSubmit(boot)
                    .accessibilityLabel("Name")
                Text(".\(NewBox.domain)").textStyle(.monoSm).foregroundStyle(Palette.onSurfaceVariant)
            }
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.sm)
            .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.base))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.base)
                    .strokeBorder(shown != nil ? Palette.error : nameFocused ? Palette.primary : Palette.outlineVariant)
            )
            .animation(Motion.stateChange, value: nameFocused)
            if let shown {
                Text(shown).textStyle(.bodySm).foregroundStyle(Palette.error)
            }
            Text("A Name is permanent. It becomes the Box's address and cannot be changed.")
                .textStyle(.bodySm)
                .foregroundStyle(Palette.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { nameFocused = true }
    }

    private var tiers: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text("Tier").textStyle(.labelMd)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: Spacing.sm), GridItem(.flexible(), spacing: Spacing.sm)], spacing: Spacing.sm) {
                ForEach(Tier.table, id: \.code) { tier in
                    TierCard(tier: tier, selected: store.newBox.tier == tier.code) { store.newBox.tier = tier.code }
                }
            }
        }
    }

    private var mailbox: some View {
        Toggle(isOn: $store.newBox.mailbox) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Mailbox").textStyle(.labelMd)
                Text("Create \(store.newBox.name.isEmpty ? "name" : store.newBox.name)@\(NewBox.domain) at boot.")
                    .textStyle(.bodySm)
                    .foregroundStyle(Palette.onSurfaceVariant)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .tint(Palette.primary)
        .accessibilityLabel("Mailbox")
        .padding(Spacing.md)
        .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.md))
        .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(Palette.outlineVariant))
    }

    private func bootButton(enabled: Bool) -> some View {
        Button(action: boot) {
            HStack(spacing: Spacing.sm) {
                if store.isCreating {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "bolt.fill").font(.system(size: 14, weight: .semibold))
                }
                Text("Boot Box").textStyle(.labelLg)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Spacing.sm)
            .foregroundStyle(enabled || store.isCreating ? Palette.onPrimary : Palette.outline)
            .background(enabled || store.isCreating ? Palette.primary : Palette.surfaceContainerHigh,
                        in: RoundedRectangle(cornerRadius: Radius.base))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private func boot() {
        Task {
            if await store.createBox() { onDone() }
        }
    }
}

/// One Tier in the grid: name and hourly price, then its specs. The chosen one is outlined in primary.
private struct TierCard: View {
    let tier: Tier
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(tier.name).textStyle(.labelMd).foregroundStyle(selected ? Palette.primary : Palette.onSurface)
                    Spacer(minLength: Spacing.xs)
                    Text(tier.priceLabel)
                        .textStyle(.monoSm)
                        .foregroundStyle(selected ? Palette.primary : Palette.onSurfaceVariant)
                }
                Group {
                    Text("\(tier.vcpus) vCPU · \(tier.memoryGb) GB RAM")
                    Text("\(tier.diskGb) GB disk")
                }
                .textStyle(.bodySm)
                .foregroundStyle(selected ? Palette.onSurface : Palette.onSurfaceVariant)
            }
            .padding(Spacing.sm)
            .background(selected ? Palette.secondaryContainer.opacity(0.4) : Palette.surfaceContainerLowest,
                        in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md)
                    .strokeBorder(selected ? Palette.primary : Palette.outlineVariant, lineWidth: selected ? 2 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tier.accessibilityLabel)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .animation(Motion.stateChange, value: selected)
    }
}
