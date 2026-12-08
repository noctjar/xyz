import SwiftUI
import XYZKit

/// The inline Fork form that takes the lifecycle strip's place: only a new Name, then Fork.
struct ForkForm: View {
    let store: BoxStore
    let source: Box
    @Binding var name: String
    let onCancel: () -> Void
    let onFork: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        let problem = store.nameProblem(name)
        // An empty field is not an error yet; Fork stays disabled until the Name passes.
        let shown = name.isEmpty ? nil : problem
        VStack(alignment: .leading, spacing: Spacing.sm) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Fork \(source.displayName)", code: [source.displayName], mono: .monoMd).textStyle(.labelLg)
                Text(source.phase == .running
                     ? "The new Box gets a copy of its files. \(source.displayName) pauses for the copy, then resumes."
                     : "The new Box gets a copy of its files. \(source.displayName) stays as it is.", code: [source.displayName])
                    .textStyle(.bodySm)
                    .foregroundStyle(Palette.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Spacing.xs) {
                TextField("New Name", text: $name)
                    .textFieldStyle(.plain)
                    .textStyle(.monoMd)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .onSubmit { if problem == nil { onFork() } }
                Text(".\(NewBox.domain)").textStyle(.monoSm).foregroundStyle(Palette.onSurfaceVariant)
            }
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.sm)
            .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.base))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.base)
                    .strokeBorder(shown != nil ? Palette.error : focused ? Palette.primary : Palette.outlineVariant)
            )
            Text(shown ?? "A Name is permanent and cannot be changed.")
                .textStyle(.bodySm)
                .foregroundStyle(shown != nil ? Palette.error : Palette.onSurfaceVariant)
            HStack(spacing: Spacing.sm) {
                Spacer(minLength: 0)
                Button(action: onCancel) {
                    Text("Cancel")
                        .textStyle(.labelMd)
                        .padding(.horizontal, Spacing.md)
                        .padding(.vertical, Spacing.xs + 2)
                        .foregroundStyle(Palette.onSurface)
                        .overlay(RoundedRectangle(cornerRadius: Radius.base).strokeBorder(Palette.outlineVariant))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                Button(action: onFork) {
                    Text("Fork")
                        .textStyle(.labelMd)
                        .padding(.horizontal, Spacing.md)
                        .padding(.vertical, Spacing.xs + 2)
                        .foregroundStyle(problem == nil ? Palette.onPrimary : Palette.outline)
                        .background(problem == nil ? Palette.primary : Palette.surfaceContainerHigh,
                                    in: RoundedRectangle(cornerRadius: Radius.base))
                }
                .buttonStyle(.plain)
                .disabled(problem != nil)
            }
        }
        .padding(Spacing.md)
        .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.md))
        .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(Palette.outlineVariant))
        .onAppear { focused = true }
    }
}
