import AppKit
import SwiftUI
import XYZKit

/// One Box: its resources, addresses and network, with Pause, Resume and Cancel at once as on the row,
/// and Restart and Delete behind an inline confirmation. Pause asks the same way while a Send to the Box runs (XYZ-031).
struct BoxDetailView: View {
    let store: BoxStore
    let box: Box
    let onBack: () -> Void
    /// Send files: the file chooser, then the Send screen with this Box chosen.
    var onSend: () -> Void = {}

    @Environment(\.openURL) private var openURL
    @State private var confirming: Box.Action?
    @State private var keepBackup = true
    @State private var forkName = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            VStack(alignment: .leading, spacing: Spacing.md) {
                lifecycle
                if let failure = store.actionFailures[box.id] {
                    ActionFailureLine(failure: failure, boxName: box.displayName) { store.dismissFailure(box.id) }
                }
                SendProgressLine(store: store, box: box)
                ForEach(Array((store.sendResults[box.id] ?? []).enumerated()), id: \.offset) { index, result in
                    ActionFailureLine(message: result.message, isError: !result.succeeded, boxName: box.displayName, code: [result.destination], items: result.sentence.items) { store.dismissSendResult(box.id, at: index) }
                }
                resources
                if box.phase == .running { SendFilesCard(box: box, onSend: onSend) }
                QuickExecCard(store: store, box: box)
                addresses
            }
            .padding(Spacing.lg)
        }
        .animation(Motion.stateChange, value: confirming)
        // The Send ended while Pause was asking: nothing is left to cut off, so the question goes.
        .onChange(of: store.runningSend(on: box.id) == nil) { _, ended in if ended && confirming == .pause { confirming = nil } }
    }

    private var header: some View {
        HStack(spacing: Spacing.sm) {
            IconButton(symbol: "arrow.left", label: "Back to Boxes", action: onBack)
                .keyboardShortcut("[", modifiers: .command)
            BoxIconButton(icons: store.icons, box: box)
            // Name and pill share the first line as in the mockup; Open ZipOS is icon only so the Name keeps its width.
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Spacing.sm) {
                    Text(box.displayName)
                        .textStyle(box.name == nil ? .monoMd : .titleMd)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    NetworkIcon(network: box.network)
                    PhasePill(phase: box.phase)
                }
                TimelineView(.everyMinute) { context in
                    Text(box.detailLine(now: context.date, cpu: false)).textStyle(.monoSm).foregroundStyle(Palette.onSurfaceVariant).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Button { openURL(box.zipOSURL) } label: {
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .foregroundStyle(Palette.onPrimary)
                    .background(Palette.primary, in: RoundedRectangle(cornerRadius: Radius.base))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open ZipOS")
            .help("Open ZipOS: the page of \(box.displayName) in your browser")
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.md)
        .background(Palette.surfaceContainerLowest)
        .overlay(alignment: .bottom) { Hairline() }
    }

    // MARK: Action strip

    @ViewBuilder private var lifecycle: some View {
        if let action = store.pendingActions[box.id] {
            HStack(spacing: Spacing.sm) {
                ProgressView().controlSize(.small)
                Text(working(action), code: [box.displayName]).textStyle(.bodySm).foregroundStyle(Palette.onSurfaceVariant)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
        } else if confirming == .pause, let warning = store.sendCutOffWarning(on: box.id) {
            Confirmation(title: "Pause \(box.displayName)?", detail: warning, confirm: "Pause", destructive: false,
                         code: sendCode, onCancel: { confirming = nil }) {
                confirming = nil
                Task { await store.pause(box.id) }
            }
        } else if confirming == .restart {
            Confirmation(title: "Restart \(box.displayName)?",
                         detail: "Running work stops. Files are kept." + sendWarning,
                         confirm: "Restart", destructive: false, code: sendCode, onCancel: { confirming = nil }) {
                confirming = nil
                Task { await store.restart(box.id) }
            }
        } else if confirming == .delete {
            Confirmation(title: "Delete \(box.displayName)?",
                         detail: (keepBackup ? "Zipbox keeps a backup for 30 days." : "The Box and its files are gone for good.") + sendWarning,
                         confirm: "Delete", destructive: true, code: sendCode, onCancel: { confirming = nil }) {
                confirming = nil
                let id = box.id, backup = keepBackup
                Task { if await store.delete(id, keepBackup: backup) { onBack() } }
            } extra: {
                Toggle("Keep 30-day backup", isOn: $keepBackup)
                    .toggleStyle(.checkbox)
                    .textStyle(.labelSm)
            }
        } else if confirming == .fork {
            // Stays open on a failure so the Name can be fixed; the failure line shows below it.
            ForkForm(store: store, source: box, name: $forkName, onCancel: { confirming = nil }) {
                let id = box.id, name = forkName
                Task { if await store.fork(id, name: name) { onBack() } }
            }
        } else if [.cancelTransition, .pause, .resume, .restart, .fork, .delete].contains(where: box.allows) {
            HStack(spacing: Spacing.sm) {
                // The state card, with the row's symbols and no confirmation (XYZ-026).
                if box.allows(.cancelTransition) {
                    StripButton(symbol: "xmark", title: "Cancel", destructive: false,
                                label: "Cancel the change to \(box.displayName)") { Task { await store.cancelTransition(box.id) } }
                }
                if box.allows(.pause) {
                    StripButton(symbol: "pause", title: "Pause", destructive: false,
                                label: "Pause \(box.displayName)") {
                        Task { if await !store.pauseUnlessSending(box.id) { confirming = .pause } }
                    }
                }
                if box.allows(.resume) {
                    StripButton(symbol: "play.fill", title: "Resume", destructive: false,
                                label: "Resume \(box.displayName)") { Task { await store.resume(box.id) } }
                }
                if box.allows(.restart) {
                    StripButton(symbol: "arrow.clockwise", title: "Restart", destructive: false) { confirming = .restart }
                }
                if box.allows(.fork) {
                    StripButton(symbol: "arrow.triangle.branch", title: "Fork", destructive: false) {
                        forkName = ""
                        confirming = .fork
                    }
                }
                if box.allows(.delete) {
                    StripButton(symbol: "trash", title: "Delete", destructive: true) {
                        keepBackup = true
                        confirming = .delete
                    }
                }
            }
        }
    }

    /// The Send a confirmation would cut off, after its own sentence; empty with no Send to the Box.
    private var sendWarning: String { store.sendCutOffWarning(on: box.id).map { " " + $0 } ?? "" }
    /// The Box Name and the running Send's Destination, set as inline code in a confirmation.
    private var sendCode: [String?] { [box.displayName, store.runningSend(on: box.id)?.destination] }

    private func working(_ action: Box.Action) -> String {
        switch action {
        case .restart: "Restarting \(box.displayName)"
        case .delete: "Deleting \(box.displayName)"
        case .fork: "Forking \(box.displayName)"
        case .pause: "Pausing \(box.displayName)"
        case .resume: "Resuming \(box.displayName)"
        case .cancelTransition: "Cancelling the change to \(box.displayName)"
        default: "Working on \(box.displayName)"
        }
    }

    // MARK: Resources

    private var resources: some View {
        Card {
            HStack {
                Text("Resources").textStyle(.labelMd)
                Spacer()
                if let size = box.sizeText {
                    Text(size).textStyle(.monoSm).foregroundStyle(Palette.onSurfaceVariant)
                }
            }
            HStack(spacing: Spacing.sm) {
                Metric(label: "CPU", value: box.cpuText)
                Metric(label: "Memory", value: box.memoryText)
                Metric(label: "Disk", value: box.diskText)
            }
            .padding(.top, Spacing.xs)
        }
    }

    // MARK: Addresses and network

    private var addresses: some View {
        Card {
            AddressRow(label: "Public address", value: box.publicURL.map { $0.host() ?? $0.absoluteString },
                       copyText: box.publicURL?.absoluteString, open: box.publicURL)
            AddressRow(label: "Mailbox", value: box.mailbox, copyText: box.mailbox, open: nil)
            HStack(alignment: .center, spacing: Spacing.md) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Private mode").textStyle(.labelMd)
                    Text(box.network.meaning)
                        .textStyle(.bodySm)
                        .foregroundStyle(Palette.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                HStack(spacing: Spacing.xs) {
                    Image(systemName: box.privateMode == true ? "lock.fill" : "lock.open")
                        .font(.system(size: 11, weight: .semibold))
                    Text(box.privateMode == true ? "On" : "Off").textStyle(.labelSm)
                }
                .foregroundStyle(box.privateMode == true ? Palette.primary : Palette.onSurfaceVariant)
            }
            .padding(.top, Spacing.sm)
            .overlay(alignment: .top) { Hairline() }
            .accessibilityElement(children: .combine)
        }
    }
}

/// The icon after a Box's Name: nothing for a plain public Box, otherwise its network state with the meaning on hover.
struct NetworkIcon: View {
    let network: Box.Network

    var body: some View {
        if let symbol {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
                .help(network.meaning)
                .accessibilityLabel(network.meaning)
        }
    }

    private var symbol: String? {
        switch network {
        case .none: nil
        case .tailnet: "point.3.connected.trianglepath.dotted"
        case .privateMode: "lock.fill"
        case .needsAttention: "exclamationmark.triangle.fill"
        }
    }

    private var color: Color {
        if case .needsAttention = network { return Palette.warning }
        return Palette.primary
    }
}

/// Send files from this Mac to this Box. The strip is full at four cards, so it sits in the body as one pressable card.
private struct SendFilesCard: View {
    let box: Box
    let onSend: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: onSend) {
            HStack(spacing: Spacing.md) {
                Image(systemName: "paperplane")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .foregroundStyle(Palette.onSecondaryContainer)
                    .background(Palette.secondaryContainer, in: RoundedRectangle(cornerRadius: Radius.base))
                VStack(alignment: .leading, spacing: 0) {
                    Text("Send files").textStyle(.labelMd)
                    Text("Copy files and folders from this Mac to a folder on this Box.")
                        .textStyle(.bodySm)
                        .foregroundStyle(Palette.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.outline)
            }
            .padding(Spacing.md)
            .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(hovered ? Palette.primary : Palette.outlineVariant))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(Motion.stateChange, value: hovered)
        .accessibilityLabel("Send files to \(box.displayName)")
    }
}

struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) { content }
            .padding(Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(Palette.outlineVariant))
    }
}

private struct Metric: View {
    let label: String
    let value: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(label).textStyle(.labelSm).foregroundStyle(Palette.onSurfaceVariant)
            Text(value ?? "n/a").textStyle(.monoMd).foregroundStyle(value == nil ? Palette.outline : Palette.onSurface)
        }
        .padding(Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surfaceContainerLow, in: RoundedRectangle(cornerRadius: Radius.base))
        .accessibilityElement(children: .combine)
    }
}

private struct AddressRow: View {
    let label: String
    let value: String?
    let copyText: String?
    let open: URL?

    @Environment(\.openURL) private var openURL
    @State private var copied = false

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Text(label).textStyle(.labelSm).foregroundStyle(Palette.onSurfaceVariant)
            Spacer(minLength: Spacing.sm)
            Text(value ?? "None")
                .textStyle(.monoSm)
                .foregroundStyle(value == nil ? Palette.outline : open == nil ? Palette.onSurface : Palette.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            if let copyText {
                SmallButton(symbol: copied ? "checkmark" : "doc.on.doc", label: "Copy \(label.lowercased())") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(copyText, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                }
            }
            if let open {
                SmallButton(symbol: "arrow.up.right.square", label: "Open \(label.lowercased()) in your browser") { openURL(open) }
            }
        }
    }
}

private struct SmallButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24)
                .foregroundStyle(Palette.onSurfaceVariant)
                .background(Palette.surfaceContainer, in: RoundedRectangle(cornerRadius: Radius.sm))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}

/// A button in the lifecycle strip, as in the detail mockup.
private struct StripButton: View {
    let symbol: String
    let title: String
    let destructive: Bool
    var label: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: Spacing.xs) {
                // A fixed symbol height keeps the four titles on one baseline.
                Image(systemName: symbol).font(.system(size: 15, weight: .medium)).frame(height: 20)
                Text(title).textStyle(.labelSm)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .foregroundStyle(destructive ? Palette.error : Palette.onSurface)
            .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.base))
            .overlay(RoundedRectangle(cornerRadius: Radius.base).strokeBorder(Palette.outlineVariant))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label ?? title)
    }
}

/// The inline confirmation that takes the strip's place until the person confirms or cancels; the row's Pause uses it too.
struct Confirmation<Extra: View>: View {
    let title: String
    let detail: String
    let confirm: String
    let destructive: Bool
    /// The Box Name in `title` and `detail`, and a Destination in `detail`, set as inline code.
    let code: [String?]
    let onCancel: () -> Void
    let onConfirm: () -> Void
    @ViewBuilder let extra: Extra

    init(title: String, detail: String, confirm: String, destructive: Bool, code: [String?] = [], onCancel: @escaping () -> Void,
         onConfirm: @escaping () -> Void, @ViewBuilder extra: () -> Extra = { EmptyView() }) {
        self.title = title
        self.detail = detail
        self.confirm = confirm
        self.destructive = destructive
        self.code = code
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        self.extra = extra()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title, code: code, mono: .monoMd).textStyle(.labelLg)
                // Wraps: with a Send to the Box the sentence runs to several lines (XYZ-031).
                Text(detail, code: code).textStyle(.bodySm).foregroundStyle(Palette.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Spacing.sm) {
                extra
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
                Button(action: onConfirm) {
                    Text(confirm)
                        .textStyle(.labelMd)
                        .padding(.horizontal, Spacing.md)
                        .padding(.vertical, Spacing.xs + 2)
                        .foregroundStyle(destructive ? Palette.onError : Palette.onPrimary)
                        .background(destructive ? Palette.error : Palette.primary, in: RoundedRectangle(cornerRadius: Radius.base))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(Spacing.md)
        .background(destructive ? Palette.errorContainer.opacity(0.35) : Palette.surfaceContainerLowest,
                    in: RoundedRectangle(cornerRadius: Radius.md))
        .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(destructive ? Palette.error : Palette.outlineVariant))
    }
}
