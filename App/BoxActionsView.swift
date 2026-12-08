import SwiftUI
import XYZKit

/// The row's Pause, Resume and Cancel buttons: only those in the Box's allowedActions, no confirmation, except Pause
/// while a Send to the Box runs or waits, which sets `askingPause` (XYZ-031). Open ZipOS is always offered.
struct RowActions: View {
    let store: BoxStore
    let box: Box
    @Binding var askingPause: Bool

    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: Spacing.xs) {
            if store.pendingActions[box.id] != nil {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 32, height: 32)
                    .accessibilityLabel("Working on \(box.displayName)")
            } else {
                if box.allows(.cancelTransition) {
                    RowButton(symbol: "xmark", title: "Cancel", label: "Cancel the change to \(box.displayName)",
                              fill: Palette.surfaceContainer, text: Palette.onSurfaceVariant) {
                        await store.cancelTransition(box.id)
                    }
                }
                if box.allows(.pause) {
                    RowButton(symbol: "pause", title: nil, label: "Pause \(box.displayName)",
                              fill: Palette.surfaceContainer, text: Palette.onSurfaceVariant) {
                        if await !store.pauseUnlessSending(box.id) { askingPause = true }
                    }
                }
                if box.allows(.resume) {
                    RowButton(symbol: "play.fill", title: nil, label: "Resume \(box.displayName)",
                              fill: Palette.secondaryContainer, text: Palette.onSecondaryContainer) {
                        await store.resume(box.id)
                    }
                }
            }
            RowButton(symbol: "arrow.up.right.square", title: nil, label: "Open ZipOS for \(box.displayName)",
                      fill: Palette.surfaceContainer, text: Palette.primary) {
                openURL(box.zipOSURL)
            }
        }
    }
}

/// A 32 pt row button from the mockup: icon only, or icon and a short label.
private struct RowButton: View {
    let symbol: String
    let title: String?
    let label: String
    let fill: Color
    let text: Color
    let action: () async -> Void

    var body: some View {
        Button { Task { await action() } } label: {
            HStack(spacing: Spacing.xs) {
                Image(systemName: symbol).font(.system(size: title == nil ? 14 : 12, weight: .semibold))
                if let title { Text(title).textStyle(.labelSm) }
            }
            .padding(.horizontal, title == nil ? 0 : Spacing.sm)
            .frame(minWidth: 32, minHeight: 32)
            .foregroundStyle(text)
            .background(fill, in: RoundedRectangle(cornerRadius: Radius.base))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}

/// Zipbox's message for the last failed action on this Box, with a billing link when Credit ran out.
/// On a Box it ends with a dismiss button (XYZ-028); the New Box form passes no `boxName` and gets none.
/// A Send's result uses it too; one that fully arrived is not an error and is drawn with a check in the body colour.
struct ActionFailureLine: View {
    let message: String
    var needsCredit = false
    var isError = true
    var boxName: String?
    /// Box Names and Destinations set as inline code; `boxName` is one too.
    var code: [String?] = []
    /// Item names in `message` (ItemSentence), set as inline code too.
    var items: [Range<String.Index>] = []
    var onDismiss: () -> Void = {}

    init(failure: ActionFailure, boxName: String? = nil, code: [String?] = [], onDismiss: @escaping () -> Void = {}) {
        self.init(message: failure.message, needsCredit: failure.needsCredit, boxName: boxName, code: code, onDismiss: onDismiss)
    }

    init(message: String, needsCredit: Bool = false, isError: Bool = true, boxName: String? = nil, code: [String?] = [],
         items: [Range<String.Index>] = [], onDismiss: @escaping () -> Void = {}) {
        self.message = message
        self.needsCredit = needsCredit
        self.isError = isError
        self.boxName = boxName
        self.code = code
        self.items = items
        self.onDismiss = onDismiss
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            Image(systemName: isError ? "exclamationmark.circle" : "checkmark.circle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isError ? Palette.error : Palette.success)
                // The message says whether it worked; VoiceOver would read the tick as "Selected".
                .accessibilityHidden(true)
            Text(message, code: code + [boxName], items: items).textStyle(.bodySm)
            if needsCredit {
                Link("Add Credit", destination: ActionFailure.billing)
                    .textStyle(.labelSm)
                    .foregroundStyle(Palette.primary)
            }
            if let boxName {
                Spacer(minLength: 0)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Palette.onSurfaceVariant)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // A 16 pt target that does not make a one-line message taller.
                .padding(.vertical, -2)
                .accessibilityLabel("Dismiss message for \(boxName)")
                .help("Dismiss")
            }
        }
        .foregroundStyle(isError ? Palette.error : Palette.onSurface)
        .fixedSize(horizontal: false, vertical: true)
    }
}
