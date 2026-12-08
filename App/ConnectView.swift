import os
import ServiceManagement
import SwiftUI
import XYZKit

struct ConnectView: View {
    let store: BoxStore
    /// Set when the person came here from the Box list; nil when there is no key yet.
    let onBack: (() -> Void)?

    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            VStack(alignment: .leading, spacing: Spacing.lg) {
                VStack(alignment: .leading, spacing: Spacing.sm) {
                    HStack {
                        Text("Zipbox API key").textStyle(.labelMd)
                        Spacer()
                        Text(ZipboxClient.controlPlane.host() ?? "").textStyle(.monoSm).foregroundStyle(Palette.onSurfaceVariant)
                    }
                    if store.connection == .connected {
                        connected
                    } else {
                        entry
                    }
                }
                .padding(Spacing.md)
                .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.md))
                .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(Palette.outlineVariant))
                Preferences()
            }
            .padding(Spacing.lg)
        }
    }

    private var header: some View {
        HStack(spacing: Spacing.sm) {
            if let onBack {
                IconButton(symbol: "arrow.left", label: "Back to Boxes", action: onBack)
            } else {
                LogoMark()
            }
            Text("Connect and preferences").textStyle(.titleMd)
            Spacer()
            Text("v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                .textStyle(.monoSm)
                .foregroundStyle(Palette.onSurfaceVariant)
        }
        .frame(minHeight: 32)
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.md)
        .background(Palette.surfaceContainerLowest)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private var entry: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text("Paste an API key from Zipbox Settings. XYZ keeps it in your Keychain.")
                .textStyle(.bodySm)
                .foregroundStyle(Palette.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Spacing.xs) {
                SecureField("API key", text: $draft)
                    .textFieldStyle(.plain)
                    .textStyle(.monoSm)
                    .focused($fieldFocused)
                    .onSubmit(save)
                    .padding(.horizontal, Spacing.md)
                    .padding(.vertical, Spacing.xs + 2)
                    .background(Palette.surfaceContainerLow, in: RoundedRectangle(cornerRadius: Radius.base))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.base)
                            .strokeBorder(fieldFocused ? Palette.primary : Palette.outlineVariant)
                    )
                    .animation(Motion.stateChange, value: fieldFocused)
                Button(action: save) {
                    Group {
                        if store.connection == .checking {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Save").textStyle(.labelMd)
                        }
                    }
                    .frame(minWidth: 40)
                    .padding(.horizontal, Spacing.md)
                    .padding(.vertical, Spacing.xs + 2)
                    .foregroundStyle(Palette.onPrimary)
                    .background(Palette.primary, in: RoundedRectangle(cornerRadius: Radius.base))
                }
                .buttonStyle(.plain)
                .disabled(store.connection == .checking || draft.isEmpty)
            }
            if case .disconnected(let message?) = store.connection {
                Text(message)
                    .textStyle(.bodySm)
                    .foregroundStyle(Palette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // A key Zipbox rejected stays in the Keychain until it is replaced or removed here.
            if store.hasStoredKey {
                HStack {
                    Spacer()
                    removeKey.disabled(store.connection == .checking)
                }
            }
        }
        .onAppear { fieldFocused = true }
    }

    private var connected: some View {
        HStack(spacing: Spacing.xs) {
            Circle().fill(Palette.success).frame(width: 8, height: 8)
            Text("API key connected").textStyle(.bodySm).foregroundStyle(Palette.onSurfaceVariant)
            Spacer()
            removeKey
        }
    }

    private var removeKey: some View {
        Button(action: store.removeKey) {
            Text("Remove key")
                .textStyle(.labelMd)
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.xs + 2)
                .foregroundStyle(Palette.error)
                .overlay(RoundedRectangle(cornerRadius: Radius.base).strokeBorder(Palette.outlineVariant))
        }
        .buttonStyle(.plain)
    }

    private func save() {
        let key = draft
        Task {
            await store.saveKey(key)
            if store.connection == .connected { draft = "" }
        }
    }
}

/// Launch at login and Show running count, as on the mockup's Connect screen.
private struct Preferences: View {
    @AppStorage(BoxStore.showRunningCountKey) private var showCount = true
    /// Read from macOS, never cached, so the toggle shows the real login item state.
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginFailure: String?
    private let log = Logger(subsystem: bundleIdentifier, category: "Preferences")

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text("Menu bar").textStyle(.labelMd).foregroundStyle(Palette.onSurfaceVariant)
            row("Launch XYZ at login", "Start XYZ when you log in to this Mac.", isOn: Binding(
                get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                set: setLaunchAtLogin
            )) {
                if loginStatus == .requiresApproval {
                    HStack(spacing: Spacing.xs) {
                        Text("macOS needs your approval in Login Items.").textStyle(.bodySm)
                        Button("Open Settings", action: SMAppService.openSystemSettingsLoginItems)
                            .buttonStyle(.plain)
                            .textStyle(.labelSm)
                            .foregroundStyle(Palette.primary)
                    }
                    .foregroundStyle(Palette.onSurfaceVariant)
                }
                if let loginFailure {
                    Text(loginFailure).textStyle(.bodySm).foregroundStyle(Palette.error).fixedSize(horizontal: false, vertical: true)
                }
            }
            row("Show running count", "Show the number of running Boxes beside the mark.", isOn: $showCount) {}
        }
        .onAppear { loginStatus = SMAppService.mainApp.status }
    }

    private func row(_ title: String, _ detail: String, isOn: Binding<Bool>, @ViewBuilder note: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Toggle(isOn: isOn) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).textStyle(.labelMd)
                    // One line, as MenuBarExtra laid it out; the AppKit panel would wrap it only sometimes (XYZ-030).
                    Text(detail).textStyle(.bodySm).foregroundStyle(Palette.onSurfaceVariant).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .tint(Palette.primary)
            .accessibilityLabel(title)
            note()
        }
        .padding(Spacing.md)
        .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.md))
        .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(Palette.outlineVariant))
    }

    private func setLaunchAtLogin(_ on: Bool) {
        loginFailure = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log.error("Login item \(on ? "register" : "unregister", privacy: .public) failed: \(String(describing: error), privacy: .public)")
            loginFailure = "macOS did not \(on ? "add XYZ to" : "remove XYZ from") your login items: \(error.localizedDescription)"
        }
        loginStatus = SMAppService.mainApp.status
    }
}
