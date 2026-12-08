import SwiftUI
import XYZKit

struct BoxListView: View {
    /// The tallest the Box list grows before it scrolls; the Send confirmation stays within it too.
    static let maxListHeight: CGFloat = 460

    let store: BoxStore
    let onSettings: () -> Void
    var onOpen: (String) -> Void = { _ in }
    var onNewBox: () -> Void = {}
    /// The file chooser, then the Send screen, which asks for the Box.
    var onSend: () -> Void = {}

    @State private var query = ""
    @State private var chip = BoxChip.all

    var body: some View {
        let matches = store.boxes.matching(query)
        let shown = matches.filter(chip.includes)
        VStack(spacing: 0) {
            header
            if let credit = store.credit, credit.graceUntil != nil { GraceWarning(credit: credit) }
            if store.isStale { notUpdated }
            if store.boxes.isEmpty {
                if store.lastRefresh == nil {
                    ProgressView().controlSize(.small).padding(Spacing.xl)
                } else {
                    emptyState
                }
            } else {
                BoxFilterBar(query: $query, chip: $chip, matches: matches)
                    .padding(.horizontal, Spacing.lg)
                    .padding(.top, Spacing.md)
                ScrollView {
                    LazyVStack(spacing: Spacing.sm) {
                        ForEach(shown) { box in BoxRow(store: store, box: box, onOpen: { onOpen(box.id) }) }
                        if shown.isEmpty {
                            Text("No Boxes match.")
                                .textStyle(.bodySm)
                                .foregroundStyle(Palette.onSurfaceVariant)
                                .padding(Spacing.lg)
                        }
                    }
                    .padding(.horizontal, Spacing.lg)
                    .padding(.vertical, Spacing.md)
                }
                .frame(maxHeight: Self.maxListHeight)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var notUpdated: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "wifi.slash").font(.system(size: 11, weight: .semibold))
            Text(store.lastRefresh.map { "Not updated since \($0.formatted(date: .omitted, time: .shortened))" } ?? "Not updated")
                .textStyle(.labelSm)
            Spacer()
        }
        .foregroundStyle(Palette.onSurfaceVariant)
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.xs + 2)
        .background(Palette.surfaceContainer)
        .overlay(alignment: .bottom) { Hairline() }
        .accessibilityElement(children: .combine)
    }

    private var emptyState: some View {
        VStack(spacing: Spacing.xs) {
            Image(systemName: "shippingbox")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(Palette.outline)
                .padding(.bottom, Spacing.xs)
            Text("No Boxes yet").textStyle(.titleMd)
            Text("Use New Box to create your first one.")
                .textStyle(.bodySm)
                .foregroundStyle(Palette.onSurfaceVariant)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Spacing.section)
    }

    private var header: some View {
        HStack(spacing: Spacing.sm) {
            LogoMark()
            VStack(alignment: .leading, spacing: 0) {
                Text(store.title).textStyle(.titleMd).lineLimit(1)
                if let credit = store.credit {
                    Text("\(credit.formatted) credit").textStyle(.monoSm).foregroundStyle(Palette.primary)
                }
            }
            Spacer(minLength: 0)
            // Icon only, in the secondary tint, so the username keeps room beside New Box and the gear at 400 pt.
            Button(action: onSend) {
                Image(systemName: "paperplane")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .foregroundStyle(Palette.onSecondaryContainer)
                    .background(Palette.secondaryContainer, in: RoundedRectangle(cornerRadius: Radius.base))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Send files to a Box")
            .help("Send: copy files and folders from this Mac to a Box")
            Button(action: onNewBox) {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: "plus").font(.system(size: 12, weight: .semibold))
                    Text("New Box").textStyle(.labelMd)
                }
                .padding(.horizontal, Spacing.md)
                .frame(height: 32)
                .foregroundStyle(Palette.onPrimary)
                .background(Palette.primary, in: RoundedRectangle(cornerRadius: Radius.base))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            IconButton(symbol: "gearshape", label: "Connect and preferences", action: onSettings)
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.top, Spacing.lg)
        .padding(.bottom, Spacing.md)
        .background(Palette.surfaceContainerLowest)
        .overlay(alignment: .bottom) { Hairline() }
    }
}

/// Credit is at zero and Zipbox's grace hour is counting down.
struct GraceWarning: View {
    let credit: Credit

    var body: some View {
        TimelineView(.everyMinute) { context in
            HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.warning)
                Text(credit.graceWarning(now: context.date) ?? "")
                    .textStyle(.bodySm)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Link("Add Credit", destination: ActionFailure.billing)
                    .textStyle(.labelMd)
                    .foregroundStyle(Palette.primary)
            }
        }
        .foregroundStyle(Palette.onWarningContainer)
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.sm)
        .background(Palette.warningContainer)
        .overlay(alignment: .bottom) { Hairline() }
    }
}

struct BoxRow: View {
    let store: BoxStore
    let box: Box
    var onOpen: () -> Void = {}

    @State private var hovered = false
    @State private var askingPause = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack(spacing: Spacing.sm) {
                BoxIconTile(icons: store.icons, box: box).padding(.trailing, Spacing.xs)
                BoxSummary(box: box)
                Spacer(minLength: 0)
                RowActions(store: store, box: box, askingPause: $askingPause)
            }
            if askingPause, let warning = store.sendCutOffWarning(on: box.id) {
                Confirmation(title: "Pause \(box.displayName)?", detail: warning, confirm: "Pause", destructive: false,
                             code: [box.displayName, store.runningSend(on: box.id)?.destination], onCancel: { askingPause = false }) {
                    askingPause = false
                    Task { await store.pause(box.id) }
                }
            }
            if let failure = store.actionFailures[box.id] {
                ActionFailureLine(failure: failure, boxName: box.displayName) { store.dismissFailure(box.id) }
            }
            SendProgressLine(store: store, box: box)
            ForEach(Array((store.sendResults[box.id] ?? []).enumerated()), id: \.offset) { index, result in
                ActionFailureLine(message: result.message, isError: !result.succeeded, boxName: box.displayName, code: [result.destination], items: result.sentence.items) { store.dismissSendResult(box.id, at: index) }
            }
        }
        .padding(Spacing.md)
        .frame(minHeight: 64)
        .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.md))
        .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(hovered ? Palette.primary : Palette.outlineVariant))
        // The buttons inside keep their own clicks; anywhere else on the card opens the detail screen.
        .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        .onTapGesture(perform: onOpen)
        .onHover { hovered = $0 }
        .animation(Motion.stateChange, value: hovered)
        .animation(Motion.stateChange, value: askingPause)
        // The Send ended while Pause was asking: nothing is left to cut off, so the question goes.
        .onChange(of: store.runningSend(on: box.id) == nil) { _, ended in if ended { askingPause = false } }
        // One button for VoiceOver that still contains the row's own buttons. With Full Keyboard Access, Tab reaches it and Space
        // opens it; Space on a focused inner button is taken by that button first.
        .focusable(interactions: .activate)
        .onKeyPress(.space) { onOpen(); return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(box.displayName)
        .accessibilityAction(.default, onOpen)
    }
}

/// The Send running on a Box, on its row and detail screen (XYZ-029.06): where it goes, how far it has got, Cancel,
/// and how many more Sends to the Box wait behind it.
struct SendProgressLine: View {
    let store: BoxStore
    let box: Box

    var body: some View {
        if let job = store.runningSend(on: box.id) {
            let progress = store.sendProgress[box.id]
            let text = progress?.text ?? "Preparing"
            let waiting = store.waitingSends(on: box.id)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: "arrow.up.circle")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.primary)
                        .accessibilityHidden(true)
                    Text("Sending to \(job.destination)", code: [job.destination]).textStyle(.bodySm).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    SecondaryButton(title: "Cancel") { store.cancelSend(on: box.id) }
                        .accessibilityLabel("Cancel the Send to \(box.displayName)")
                }
                ProgressView(value: Double(progress?.bytesSent ?? 0), total: Double(max(progress?.totalBytes ?? 0, 1)))
                    .tint(Palette.primary)
                    .accessibilityLabel("Send progress for \(box.displayName)")
                    .accessibilityValue(text)
                HStack {
                    Text(text).textStyle(.monoSm)
                    Spacer(minLength: 0)
                    if waiting > 0 { Text(waiting == 1 ? "1 more Send waiting" : "\(waiting) more Sends waiting").textStyle(.bodySm) }
                }
                .foregroundStyle(Palette.onSurfaceVariant)
            }
        }
    }
}

struct PhasePill: View {
    let phase: Phase

    var body: some View {
        let colors = colors(for: phase.tone)
        HStack(spacing: Spacing.xs) {
            Circle().fill(colors.dot).frame(width: 6, height: 6)
            Text(phase.rawValue.uppercased()).textStyle(.labelSm)
        }
        .padding(.horizontal, Spacing.sm)
        .padding(.vertical, 1)
        .foregroundStyle(colors.text)
        .background {
            // Fill and outline drawn as one shape; an outline overlaid separately was clipped at the ends.
            Capsule(style: .circular).fill(colors.fill).strokeBorder(phase.tone == .neutral ? Palette.outlineVariant : .clear)
        }
        // Never wraps; the Name next to it truncates instead.
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Phase \(phase.rawValue)")
    }

    private func colors(for tone: Phase.Tone) -> (fill: Color, text: Color, dot: Color) {
        switch tone {
        case .running: (Palette.successContainer, Palette.onSuccessContainer, Palette.success)
        case .transit: (Palette.warningContainer, Palette.onWarningContainer, Palette.warning)
        case .failed: (Palette.errorContainer, Palette.onErrorContainer, Palette.error)
        case .paused: (Palette.surfaceContainerHighest, Palette.onSurfaceVariant, Palette.outline)
        case .neutral: (Palette.surfaceContainer, Palette.onSurfaceVariant, Palette.outlineVariant)
        }
    }
}
