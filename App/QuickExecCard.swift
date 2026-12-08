import SwiftUI
import XYZKit

/// Quick Exec on the detail screen: one command, its live output and how it ended, as in the detail mockup.
/// Shown for a running Box, and while a run is in flight so Stop stays reachable if the Box changes Phase.
struct QuickExecCard: View {
    let store: BoxStore
    let box: Box

    @State private var command = ""
    @FocusState private var focused: Bool

    private var run: ExecRun? { store.execRuns[box.id] }
    private var busy: Bool { store.isExecuting(box.id) }
    private var canRun: Bool {
        box.phase == .running && !busy && !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        if box.phase == .running || busy {
            Card {
                HStack {
                    Text("Quick Exec").textStyle(.labelMd)
                    Spacer()
                    Text(ExecRun.workingDirectory).textStyle(.monoSm).foregroundStyle(Palette.onSurfaceVariant)
                }
                HStack(spacing: Spacing.xs) {
                    TextField("Command to run", text: $command)
                        .textFieldStyle(.plain)
                        .textStyle(.monoSm)
                        .focused($focused)
                        .onSubmit(start)
                        .padding(.horizontal, Spacing.sm)
                        .padding(.vertical, Spacing.xs + 2)
                        .background(Palette.surfaceContainerLow, in: RoundedRectangle(cornerRadius: Radius.base))
                        .overlay(RoundedRectangle(cornerRadius: Radius.base)
                            .strokeBorder(focused ? Palette.primary : Palette.outlineVariant))
                        .accessibilityLabel("Command to run")
                    if busy {
                        ExecButton(title: "Stop", foreground: Palette.error, background: Palette.surfaceContainerLowest,
                                   border: Palette.error) { store.stopCommand(on: box.id) }
                            .help("Stop the command on \(box.displayName)")
                    } else {
                        ExecButton(title: "Run", foreground: Palette.onPrimary, background: Palette.primary, border: nil, action: start)
                            .disabled(!canRun)
                            .opacity(canRun ? 1 : 0.5)
                            .help("Run the command on \(box.displayName) in \(ExecRun.workingDirectory)")
                    }
                }
                if let run { ExecOutput(run: run) }
            }
            .animation(Motion.stateChange, value: busy)
            .task(id: box.id) { command = store.execRuns[box.id]?.command ?? "" }
        }
    }

    private func start() {
        guard canRun else { return }
        store.runCommand(command, on: box.id)
    }
}

private struct ExecButton: View {
    let title: String
    let foreground: Color
    let background: Color
    let border: Color?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .textStyle(.labelMd)
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.xs + 2)
                .foregroundStyle(foreground)
                .background(background, in: RoundedRectangle(cornerRadius: Radius.base))
                .overlay { if let border { RoundedRectangle(cornerRadius: Radius.base).strokeBorder(border) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The output pane: stdout, stderr and notices told apart by colour on the inverse surface, then how the run ended.
private struct ExecOutput: View {
    let run: ExecRun

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if run.droppedOutput {
                Text("Earlier output was dropped to save memory.").foregroundStyle(Palette.inverseOnSurface.opacity(0.7))
            }
            if !run.chunks.isEmpty {
                ScrollView {
                    Text(output)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .defaultScrollAnchor(.bottom)
                .frame(maxHeight: 160)
                .fixedSize(horizontal: false, vertical: true)
            }
            status
        }
        .textStyle(.monoSm)
        .foregroundStyle(Palette.inverseOnSurface)
        .padding(Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.inverseSurface, in: RoundedRectangle(cornerRadius: Radius.base))
    }

    private var output: AttributedString {
        var text = run.chunks.reduce(into: AttributedString()) { text, chunk in
            var piece = AttributedString(chunk.text)
            switch chunk.stream {
            case .stdout: break
            case .stderr: piece.foregroundColor = Palette.inverseError
            case .notice: piece.foregroundColor = Palette.inversePrimary
            }
            text += piece
        }
        // The usual final newline would leave a blank line above the status.
        if text.characters.last == "\n" { text.characters.removeLast() }
        return text
    }

    @ViewBuilder private var status: some View {
        switch run.state {
        case .connecting:
            Text("Connecting to the Box").foregroundStyle(Palette.inverseOnSurface.opacity(0.7))
        case .running:
            HStack(spacing: Spacing.xs) {
                ProgressView().controlSize(.mini).tint(Palette.inversePrimary)
                Text("Running").foregroundStyle(Palette.inverseOnSurface.opacity(0.7))
            }
        case .exited(let code, let signal):
            if run.isError {
                Label(exitText(code: code, signal: signal), systemImage: "xmark.octagon.fill").foregroundStyle(Palette.inverseError)
            } else {
                Text(exitText(code: code, signal: signal)).foregroundStyle(Palette.inversePrimary)
            }
        case .stopped:
            Text("Stopped").foregroundStyle(Palette.inverseOnSurface.opacity(0.7))
        case .failed(let message):
            Label(message, systemImage: "xmark.octagon.fill")
                .textStyle(.bodySm)
                .foregroundStyle(Palette.inverseError)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func exitText(code: Int?, signal: String?) -> String {
        if let signal { return "Ended by signal \(signal)" + (code.map { ", exit \($0)" } ?? "") }
        guard let code else { return "Ended with an unknown exit code" }
        return "exit \(code)"
    }
}
