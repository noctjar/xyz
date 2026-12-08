import AppKit
import SwiftUI
import XYZKit

/// The Mac's file chooser for a Send: several files and folders at once. Nil when the person chose nothing.
@MainActor func chooseSendItems() -> [URL]? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = true
    panel.message = "Choose files and folders to send to a Box."
    panel.prompt = "Choose"
    NSApp.activate()
    guard panel.runModal() == .OK, !panel.urls.isEmpty else { return nil }
    return panel.urls
}

/// The Send screen (XYZ-029.04): Box, Destination, confirmation, progress and the result, one step at a time.
struct SendView: View {
    let store: BoxStore
    let draft: SendDraft
    /// Leaves the screen; a running Send goes on.
    let onClose: () -> Void

    private var box: Box? { draft.boxID.flatMap { id in store.boxes.first { $0.id == id } } }
    private var boxName: String { box?.displayName ?? "the Box" }
    /// What the confirmation's notices set as inline code.
    private var marks: [String?] { [box?.displayName, draft.folder] }

    /// The Box resumed for this Send that the person is asked to Pause again as the screen closes (XYZ-029.07).
    @State private var pauseQuestion: Box?

    private func leave() {
        if let offer = store.sendPauseOffer { pauseQuestion = offer } else { onClose() }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            VStack(alignment: .leading, spacing: Spacing.md) {
                // Named from the first step, so a dropped item XYZ cannot read is not found out at the end.
                if [.box, .resume, .destination, .confirm].contains(draft.step), let errors = draft.plan?.errors, !errors.isEmpty {
                    let detail = Self.listed(errors.map { ($0.path, Self.reason($0.reason)) }, then: ".")
                    Notice(isError: false, title: "This Mac cannot read these, so they are left out", detail: detail.text, items: detail.items)
                }
                if let pauseQuestion {
                    SendPauseQuestion(store: store, box: pauseQuestion, onClose: onClose)
                } else {
                    switch draft.step {
                    case .box: boxStep
                    case .resume: if let box { SendResumeStep(store: store, draft: draft, box: box) }
                    case .destination: DestinationPicker(store: store, draft: draft, boxName: boxName)
                    case .confirm: confirmation
                    case .sending: sending
                    case .done: done
                    }
                }
            }
            .padding(Spacing.lg)
        }
        .animation(Motion.stateChange, value: draft.step)
    }

    private var header: some View {
        HStack(spacing: Spacing.sm) {
            IconButton(symbol: "arrow.left", label: "Back") { if pauseQuestion == nil, !store.sendBack() { leave() } }
                .keyboardShortcut("[", modifiers: .command)
            VStack(alignment: .leading, spacing: 0) {
                Text("Send").textStyle(.titleMd)
                Text(draft.summary ?? "Reading the chosen items")
                    .textStyle(.bodySm)
                    .foregroundStyle(Palette.onSurfaceVariant)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.md)
        .background(Palette.surfaceContainerLowest)
        .overlay(alignment: .bottom) { Hairline() }
    }

    // MARK: Box

    private var boxStep: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text("Choose a Box").textStyle(.labelLg)
            ScrollView {
                VStack(spacing: Spacing.sm) {
                    ForEach(store.sendBoxes) { box in
                        SendBoxRow(store: store, box: box, reason: store.sendUnavailableReason(box))
                    }
                    if let why = store.sendBlocker {
                        Text(why)
                            .textStyle(.bodySm)
                            .foregroundStyle(Palette.onSurfaceVariant)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(Spacing.lg)
                    }
                }
            }
            .frame(maxHeight: 460)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Confirmation

    private var hasWarnings: Bool {
        draft.spaceWarning != nil || draft.replaceWarning != nil || draft.outsideLinksWarning != nil || draft.unavailableChecks != nil
            || draft.plan?.flagged.isEmpty == false || !draft.tooLarge.isEmpty || draft.clashMessage != nil || store.sendWaitMessage(draft) != nil
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            Text("Confirm the Send").textStyle(.labelLg)
            Card {
                SummaryRow(label: "Items") {
                    if let summary = draft.summary {
                        Text(summary).textStyle(.labelMd)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                SummaryRow(label: "Box") { Text(boxName).textStyle(.labelMd).lineLimit(1) }
                SummaryRow(label: "Destination") {
                    Text(draft.folder).textStyle(.monoSm).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                SummaryRow(label: "Free space") { CheckValue(state: draft.checks?.freeSpace) { $0.formatted(.byteCount(style: .file)) } }
                SummaryRow(label: "Already there") { CheckValue(state: draft.checks?.existing) { _ in draft.alreadyThere ?? "" } }
            }
            // The warnings scroll, so the summary and the Send button always show.
            if hasWarnings { ScrollView {
                VStack(alignment: .leading, spacing: Spacing.md) {
                    if let wait = store.sendWaitMessage(draft) {
                        Notice(isError: false, title: "This Send will wait", detail: wait, code: marks)
                    }
                    if let warning = draft.spaceWarning { Notice(isError: false, title: warning.title, detail: warning.detail, code: marks) }
                    if let warning = draft.replaceWarning { Notice(isError: false, title: warning.title, detail: warning.detail.text, items: warning.detail.items, code: marks) }
                    if let warning = draft.outsideLinksWarning { Notice(isError: false, title: warning.title, detail: warning.detail.text, items: warning.detail.items, code: marks) }
                    if let missing = draft.unavailableChecks { Notice(isError: false, title: "Some checks are not available", detail: missing, code: marks) }
                    if let flagged = draft.plan?.flagged, !flagged.isEmpty { FlaggedList(store: store, draft: draft, flagged: flagged) }
                    if let limit = draft.tooLarge.first?.limit {
                        let detail = Self.listed(draft.tooLarge.map { ($0.path, $0.size.formatted(.byteCount(style: .file))) },
                                                 then: ". Each file must be under \(limit.formatted(.byteCount(style: .binary))). Everything else is sent.")
                        Notice(isError: false, title: "Too large to send, so left out", detail: detail.text, items: detail.items)
                    }
                    if let clash = draft.clashMessage {
                        Notice(isError: true, title: "Two items share a name", detail: clash.text, items: clash.items)
                    }
                }
            } }
            if let line = draft.checksLine {
                HStack(spacing: Spacing.sm) {
                    if draft.checks?.overdue != true { ProgressView().controlSize(.small) }
                    Text(line).textStyle(.bodySm).foregroundStyle(Palette.onSurfaceVariant).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            PrimaryButton(symbol: "paperplane.fill", title: draft.sendTitle, enabled: draft.sendReady) { store.startSend() }
                .accessibilityLabel("\(draft.sendTitle) to \(boxName)")
        }
        // An open panel grows only to its content's minimum height, and a ScrollView's minimum is near zero, so the
        // notices were cut to one line. Fixed at its ideal height, capped, the notices scroll only past the cap.
        .frame(maxHeight: BoxListView.maxListHeight)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// "a (why), b (why)" then `end`, each path marked as an item name.
    private static func listed(_ entries: [(path: String, note: String)], then end: String) -> ItemSentence {
        var sentence = ItemSentence()
        for (index, entry) in entries.enumerated() {
            if index > 0 { sentence.append(", ") }
            sentence.append(item: entry.path)
            sentence.append(" (\(entry.note))")
        }
        sentence.append(end)
        return sentence
    }

    private static func reason(_ reason: SendItemError.Reason) -> String {
        switch reason {
        case .denied: "permission denied"
        case .vanished: "no longer there"
        case .changed: "changed while reading"
        case .notAFileOrFolder: "not a file or folder"
        case .unreadable(let code): "error \(code)"
        }
    }

    // MARK: Sending and result

    private var sending: some View {
        // While it waits, the Box's progress belongs to the Send ahead of it.
        let wait = store.sendWaitMessage(draft)
        let progress = wait == nil ? draft.boxID.flatMap { store.sendProgress[$0] } : nil
        let sent = progress?.bytesSent ?? 0, total = progress?.totalBytes ?? 0
        let text = wait == nil ? progress?.text ?? "Preparing" : "Waiting"
        return VStack(alignment: .leading, spacing: Spacing.md) {
            Text(wait == nil ? "Sending to \(boxName)" : "Waiting to send to \(boxName)", code: [boxName], mono: .monoMd).textStyle(.labelLg)
            if let wait { Text(wait, code: [boxName]).textStyle(.bodySm).fixedSize(horizontal: false, vertical: true) }
            Card {
                Text(draft.folder).textStyle(.monoSm).foregroundStyle(Palette.onSurfaceVariant).lineLimit(1).truncationMode(.middle)
                ProgressView(value: Double(sent), total: Double(max(total, 1)))
                    .tint(Palette.primary)
                    .accessibilityLabel("Send progress")
                    .accessibilityValue(text)
                HStack {
                    Text(text).textStyle(.monoSm)
                    Spacer()
                    SecondaryButton(title: "Cancel") { store.cancelSend(draft) }
                        .accessibilityLabel("Cancel the Send to \(boxName)")
                }
            }
            Text("Closing this panel does not stop the Send.")
                .textStyle(.bodySm)
                .foregroundStyle(Palette.onSurfaceVariant)
        }
    }

    @ViewBuilder private var done: some View {
        if let result = draft.result {
            VStack(alignment: .leading, spacing: Spacing.md) {
                Text(result.succeeded ? "Send complete" : "Send ended").textStyle(.labelLg)
                ActionFailureLine(message: result.message, isError: !result.succeeded, code: [boxName, result.destination], items: result.sentence.items)
                if let failure = draft.boxID.flatMap({ store.actionFailures[$0] }) { ActionFailureLine(failure: failure, code: [boxName]) }
                PrimaryButton(symbol: "checkmark", title: "Done", enabled: true, action: leave)
            }
        }
    }
}

/// One Box in the Box step. A Box that cannot receive a Send is shown, dimmed, with the reason.
private struct SendBoxRow: View {
    let store: BoxStore
    let box: Box
    let reason: String?

    @State private var hovered = false

    var body: some View {
        Button { store.chooseSendBox(box.id) } label: {
            HStack(spacing: Spacing.md) {
                BoxIconTile(icons: store.icons, box: box, size: 32)
                VStack(alignment: .leading, spacing: 0) {
                    Text(box.displayName).textStyle(box.name == nil ? .monoMd : .labelLg).lineLimit(1).truncationMode(.middle)
                    if let reason = reason ?? (box.phase == .paused ? "Resume to send" : nil) {
                        Text(reason).textStyle(.bodySm).foregroundStyle(Palette.onSurfaceVariant).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                PhasePill(phase: box.phase)
                if reason == nil {
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.outline)
                }
            }
            .padding(Spacing.md)
            .background(reason == nil ? Palette.surfaceContainerLowest : Palette.surfaceContainerLow, in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(hovered && reason == nil ? Palette.primary : Palette.outlineVariant))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(reason != nil)
        .onHover { hovered = $0 }
        .animation(Motion.stateChange, value: hovered)
        .accessibilityLabel(reason.map { "\(box.displayName). \($0)" }
            ?? (box.phase == .paused ? "Send to \(box.displayName). Paused. Resume to send." : "Send to \(box.displayName)"))
    }
}

/// The folder list on a Box: a path field, Up, New Folder, and the folder's entries, files greyed out.
private struct DestinationPicker: View {
    let store: BoxStore
    let draft: SendDraft
    let boxName: String

    @State private var typed = ""
    /// The New Folder name while its field is open.
    @State private var newFolder: String?
    @State private var creating = false

    var body: some View {
        let parent = SendDraft.parent(of: draft.folder)
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text("Choose a Destination on \(boxName)", code: [boxName], mono: .monoMd).textStyle(.labelLg).lineLimit(1)
            HStack(spacing: Spacing.sm) {
                IconButton(symbol: "arrow.up", label: "Up to the folder above") { parent.map(store.openFolder) }
                    .disabled(parent == nil)
                    .opacity(parent == nil ? 0.4 : 1)
                Field(placeholder: SendDraft.firstDestination, text: $typed, label: "Destination path", mono: true) { store.openFolder(typed) }
                IconButton(symbol: "folder.badge.plus", label: "New Folder") { newFolder = "" }
                    .disabled(draft.listing == .loading)
            }
            if let newFolder { newFolderRow(newFolder) }
            if let failure = draft.folderFailure {
                Text(failure).textStyle(.bodySm).foregroundStyle(Palette.error).fixedSize(horizontal: false, vertical: true)
            }
            folderBox
            PrimaryButton(symbol: "checkmark", title: "Use as Destination", enabled: { if case .loaded = draft.listing { true } else { false } }()) {
                store.useSendDestination()
            }
            .accessibilityLabel("Use \(draft.folder) as the Destination")
        }
        .onAppear { typed = draft.folder }
        .onChange(of: draft.folder) { _, folder in typed = folder }
    }

    private func newFolderRow(_ name: String) -> some View {
        let binding = Binding { newFolder ?? "" } set: { newFolder = $0 }
        return HStack(spacing: Spacing.sm) {
            Field(placeholder: "Folder name", text: binding, label: "New folder name", mono: false, focus: true) { create(name) }
            SecondaryButton(title: "Cancel") { newFolder = nil }
                .accessibilityLabel("Cancel New Folder")
            PrimaryButton(symbol: nil, title: "Create", enabled: !creating, compact: true) { create(name) }
                .accessibilityLabel("Create the folder")
        }
    }

    private func create(_ name: String) {
        creating = true
        Task {
            if await store.makeSendFolder(named: newFolder ?? name) { newFolder = nil }
            creating = false
        }
    }

    @ViewBuilder private var folderBox: some View {
        VStack(spacing: 0) {
            switch draft.listing {
            case .loading:
                FolderState(symbol: nil, title: "Listing the folder", detail: nil)
            case .failed(let message):
                FolderState(symbol: "exclamationmark.triangle", title: "This folder cannot be shown", detail: message, isError: true) {
                    SecondaryButton(title: "Try again", action: store.reloadFolder)
                }
            case .loaded(let listing) where listing.entries.isEmpty:
                FolderState(symbol: "folder", title: "This folder is empty", detail: "Use it as the Destination, or make a New Folder inside it.")
            case .loaded(let listing):
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(listing.entries) { entry in
                            EntryRow(entry: entry) { store.openFolder(SendDraft.child(entry.name, of: draft.folder)) }
                        }
                    }
                    .padding(.vertical, Spacing.xs)
                }
                .frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
                if listing.truncated {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10, weight: .semibold)).accessibilityHidden(true)
                        Text("Only the first \(FolderListing.cap) entries are listed. Type a path to reach a folder not shown.")
                            .textStyle(.bodySm)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(Palette.onWarningContainer)
                    .padding(.horizontal, Spacing.md)
                    .padding(.vertical, Spacing.sm)
                    .background(Palette.warningContainer)
                    .overlay(alignment: .top) { Hairline() }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(Palette.surfaceContainerLowest)
        .clipShape(RoundedRectangle(cornerRadius: Radius.md))
        .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(Palette.outlineVariant))
    }
}

/// One entry in the picker. Folders open; files and anything else are greyed out and cannot be chosen.
private struct EntryRow: View {
    let entry: FolderEntry
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.sm) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(entry.isEnterable ? Palette.primary : Palette.outline)
                    .frame(width: 16)
                Text(entry.name).textStyle(.bodySm).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if entry.isEnterable {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.outline)
                }
            }
            .foregroundStyle(entry.isEnterable ? Palette.onSurface : Palette.outline)
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, 6)
            .background(hovered && entry.isEnterable ? Palette.surfaceContainerLow : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!entry.isEnterable)
        .onHover { hovered = $0 }
        .accessibilityLabel(entry.isEnterable ? "Open \(entry.name)" : "\(entry.name), not a folder")
    }

    private var symbol: String {
        switch entry.kind {
        case .directory: "folder.fill"
        case .symlink: "arrow.turn.up.right"
        case .file: "doc"
        case .other: "questionmark.square.dashed"
        }
    }
}

/// Loading, empty and error inside the folder box: the same place and size, so the box does not jump.
private struct FolderState<Action: View>: View {
    let symbol: String?
    let title: String
    let detail: String?
    var isError = false
    @ViewBuilder var action: Action

    init(symbol: String?, title: String, detail: String?, isError: Bool = false, @ViewBuilder action: () -> Action = { EmptyView() }) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.isError = isError
        self.action = action()
    }

    var body: some View {
        VStack(spacing: Spacing.xs) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(isError ? Palette.error : Palette.outline)
                    // Decoration: the title says it, and VoiceOver would read the symbol's own name.
                    .accessibilityHidden(true)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(title).textStyle(.labelMd).padding(.top, Spacing.xs)
            if let detail {
                Text(detail)
                    .textStyle(.bodySm)
                    .foregroundStyle(Palette.onSurfaceVariant)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            action.padding(.top, Spacing.xs)
        }
        .frame(maxWidth: .infinity, minHeight: 140)
        .padding(.horizontal, Spacing.lg)
        .accessibilityElement(children: .contain)
    }
}

private struct SummaryRow<Value: View>: View {
    let label: String
    @ViewBuilder let value: Value

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Text(label).textStyle(.labelSm).foregroundStyle(Palette.onSurfaceVariant)
            Spacer(minLength: Spacing.sm)
            value
        }
        .accessibilityElement(children: .combine)
    }
}

/// A warning (amber) or a refusal (error) on the confirmation.
struct Notice: View {
    let isError: Bool
    let title: String
    let detail: String
    /// Item names in `detail` (ItemSentence), set as inline code too.
    var items: [Range<String.Index>] = []
    /// Box Names and Destinations in `detail`, set as inline code.
    var code: [String?] = []

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
            Image(systemName: isError ? "xmark.octagon" : "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isError ? Palette.error : Palette.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).textStyle(.labelMd)
                Text(detail, code: code, items: items).textStyle(.bodySm).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(isError ? Palette.onSurface : Palette.onWarningContainer)
        .padding(Spacing.md)
        .background(isError ? Palette.errorContainer.opacity(0.35) : Palette.warningContainer, in: RoundedRectangle(cornerRadius: Radius.md))
        .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(isError ? Palette.error : .clear))
        .accessibilityElement(children: .combine)
    }
}

/// A text field in the inputs' look; Return runs `onSubmit`.
private struct Field: View {
    let placeholder: String
    @Binding var text: String
    let label: String
    let mono: Bool
    var focus = false
    let onSubmit: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .textStyle(mono ? .monoSm : .bodySm)
            .autocorrectionDisabled()
            .focused($focused)
            .onSubmit(onSubmit)
            .accessibilityLabel(label)
            .padding(.horizontal, Spacing.sm)
            .frame(height: 32)
            .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.base))
            .overlay(RoundedRectangle(cornerRadius: Radius.base).strokeBorder(focused ? Palette.primary : Palette.outlineVariant))
            .onAppear { if focus { focused = true } }
    }
}

/// The full-width primary action, as Boot Box; `compact` fits it in a row.
struct PrimaryButton: View {
    let symbol: String?
    let title: String
    let enabled: Bool
    var compact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.sm) {
                if let symbol { Image(systemName: symbol).font(.system(size: 13, weight: .semibold)) }
                Text(title).textStyle(compact ? .labelMd : .labelLg)
            }
            .frame(maxWidth: compact ? nil : .infinity)
            .padding(.horizontal, compact ? Spacing.md : 0)
            .frame(height: 32)
            .foregroundStyle(enabled ? Palette.onPrimary : Palette.outline)
            .background(enabled ? Palette.primary : Palette.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: Radius.base))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

struct SecondaryButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .textStyle(.labelMd)
                .padding(.horizontal, Spacing.md)
                .frame(height: 28)
                .foregroundStyle(Palette.onSurface)
                .overlay(RoundedRectangle(cornerRadius: Radius.base).strokeBorder(Palette.outlineVariant))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
