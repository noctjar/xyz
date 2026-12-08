import SwiftUI
import XYZKit

/// The Resume step (XYZ-029.07): the Box is paused, resuming starts billing, and nothing resumes until Resume is pressed.
struct SendResumeStep: View {
    let store: BoxStore
    let draft: SendDraft
    let box: Box

    var body: some View {
        let resuming = store.pendingActions[box.id] == .resume
        // Accepted, and the Box is on its way up: the Destination step opens once a poll shows it running.
        let starting = !resuming && draft.resumedBox == box.id && box.phase != .paused && store.actionFailures[box.id] == nil
        VStack(alignment: .leading, spacing: Spacing.md) {
            Text(starting ? "Resuming \(box.displayName)" : "\(box.displayName) is paused", code: [box.displayName], mono: .monoMd).textStyle(.labelLg).lineLimit(1)
            Card {
                Text(store.sendResumeWarning(box), code: [box.displayName]).textStyle(.bodySm).fixedSize(horizontal: false, vertical: true)
                Toggle(isOn: Binding { draft.pauseWhenDone } set: { store.setPauseWhenDone($0) }) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Pause when done").textStyle(.labelMd)
                        Text("Pauses \(box.displayName) again once everything has arrived.", code: [box.displayName])
                            .textStyle(.bodySm)
                            .foregroundStyle(Palette.onSurfaceVariant)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.checkbox)
            }
            if let failure = store.actionFailures[box.id] {
                ActionFailureLine(failure: failure, code: [box.displayName])
            }
            if starting {
                HStack(spacing: Spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text("Starting \(box.displayName). The Destination step opens when it is running.", code: [box.displayName])
                        .textStyle(.bodySm)
                        .foregroundStyle(Palette.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                PrimaryButton(symbol: "play.fill", title: resuming ? "Resuming" : "Resume", enabled: !resuming) {
                    Task { await store.resumeForSend() }
                }
                .accessibilityLabel("Resume \(box.displayName). This starts billing.")
            }
        }
    }
}

/// Asked as the Send screen closes when the person resumed a Box for this Send and it did not fully arrive.
struct SendPauseQuestion: View {
    let store: BoxStore
    let box: Box
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            Text("Pause \(box.displayName) again?", code: [box.displayName], mono: .monoMd).textStyle(.labelLg).lineLimit(1)
            Card {
                Text("You resumed it for this Send. It is running and billing until it is paused.")
                    .textStyle(.bodySm)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Spacing.sm) {
                    Spacer(minLength: 0)
                    SecondaryButton(title: "Keep Running", action: onClose)
                        .accessibilityLabel("Keep \(box.displayName) running")
                    PrimaryButton(symbol: "pause", title: "Pause", enabled: true, compact: true) {
                        let id = box.id
                        Task { await store.pauseAfterSend(id) }
                        onClose()
                    }
                    .accessibilityLabel("Pause \(box.displayName)")
                }
            }
        }
    }
}
