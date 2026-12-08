import os
import SwiftUI
import UserNotifications
import XYZKit

@main
struct XYZApp: App {
    @NSApplicationDelegateAdaptor private var delegate: StatusItemController

    var body: some Scene {
        // The menu bar item is AppKit (StatusItemController), because a MenuBarExtra cannot take a drop on its icon.
        // An item that is never inserted keeps the SwiftUI lifecycle and main menu (Edit, so Cmd-V pastes) as before.
        MenuBarExtra("XYZ", isInserted: .constant(false)) { EmptyView() }
    }
}

/// Owns the store, the menu bar item and the panel that shows PopoverView under it.
@MainActor
final class StatusItemController: NSObject, NSApplicationDelegate {
    let store: BoxStore
    /// Which screen the popover shows; set it to open the popover on a given screen.
    let navigation = PopoverNavigation()
    /// The item; its button is where a dragging destination attaches.
    private(set) var statusItem: NSStatusItem?
    private let panel = MenuPanel()
    private var outsideClicks: Any?
    private var showCountObservation: NSKeyValueObservation?
    private let log = Logger(subsystem: bundleIdentifier, category: "StatusItem")

    override init() {
        store = BoxStore(client: ZipboxClient(), keyStore: KeychainKeyStore())
        store.icons = LocalIcons(folder: LocalIcons.defaultFolder)
        store.legacyCache = BoxStore.legacyCacheFolder
        store.destinations = .standard
        store.notifier = .system
        super.init()
        UNUserNotificationCenter.current().delegate = NotificationPresenter.shared
        // Started here, not when the popover opens, so polling runs with the popover closed.
        store.start()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        guard let button = item.button else {
            log.error("The status item has no button")
            return
        }
        button.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(toggle)
        // Files dragged from Finder onto the icon start a Send (XYZ-029.08).
        let drop = IconDropView(frame: button.bounds) { [weak self] urls in self?.showSend(urls) }
        drop.autoresizingMask = [.width, .height]
        button.addSubview(drop)

        // The hosting view sizes the panel to the screen shown, keeping its top left corner.
        panel.contentView = NSHostingView(rootView: PopoverView(store: store, navigation: navigation)
            .clipShape(RoundedRectangle(cornerRadius: MenuPanel.cornerRadius)))

        // Mouse downs in other apps; a global monitor of mouse events needs no Accessibility permission.
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeUnlessModal() }
        }
        // Another app becoming active (Cmd-Tab, a Dock click) closes it too; XYZ itself is not made active to open it.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                if pid != ProcessInfo.processInfo.processIdentifier { self?.closeUnlessModal() }
            }
        }
        // The preference lives in UserDefaults, outside the store, so it is watched the way @AppStorage watches it.
        showCountObservation = UserDefaults.standard.observe(\.showRunningCount) { [weak self] _, _ in
            Task { @MainActor in self?.updateItem() }
        }
        updateItem()
        // Finder's Services item; registering it here makes it appear without a logout.
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
    }

    /// Draws the item from the store and redraws on the next change it read, re-armed every time.
    private func updateItem() {
        let shown = withObservationTracking {
            store.menuBarItem(showCount: UserDefaults.standard.showRunningCount)
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateItem() }
        }
        guard let button = statusItem?.button else { return }
        // A status item ignores alpha on its button, so a stale list swaps in a lower-alpha copy of the template mark.
        // A Send in progress adds an arrow badge (XYZ-029.06); the label names its Boxes.
        if let mark = (shown.dimmed ? LogoMark.dimmedImage : LogoMark.image).map({ shown.sending ? LogoMark.sending($0) : $0 }) {
            button.image = mark
            button.title = shown.count ?? ""
        } else {
            // The text alone, without the count, as the MenuBarExtra label showed it.
            button.image = nil
            button.title = "XYZ"
        }
        button.setAccessibilityTitle(shown.accessibilityLabel)
    }

    /// Quitting while a Send is running or waiting asks first and names the Boxes (XYZ-029.06).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let question = store.quitQuestion else { return .terminateNow }
        // The panel floats above alerts, so it goes first.
        close()
        let alert = NSAlert()
        alert.messageText = question
        alert.informativeText = "What has arrived stays on the Box. The rest is not sent."
        alert.addButton(withTitle: "Keep Sending")
        alert.addButton(withTitle: "Quit")
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    @objc private func toggle() {
        if panel.isVisible {
            close()
        } else {
            open()
        }
    }

    /// Shows the panel under the item, its left edge on the item's and 2 pt below the menu bar, as MenuBarExtra placed it.
    func open() {
        guard let button = statusItem?.button, let itemWindow = button.window, let screen = itemWindow.screen else {
            log.error("The status item has no window on a screen")
            return
        }
        let item = itemWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let size = panel.contentView?.fittingSize ?? .zero
        // SwiftUI keeps this top left corner as it resizes the panel for each screen.
        panel.setFrame(NSRect(x: min(item.minX, screen.frame.maxX - size.width), y: itemWindow.frame.minY - 2 - size.height,
                              width: size.width, height: size.height), display: false)
        // A window made key focuses its first text field; MenuBarExtra's did not, so the filter waits for a click.
        let nothingFocused = panel.firstResponder === panel
        panel.makeKeyAndOrderFront(nil)
        if nothingFocused { panel.makeFirstResponder(nil) }
        // The button drops its highlight when the click ends; set it after that, as a menu stays highlighted.
        DispatchQueue.main.async { button.highlight(true) }
    }

    /// Opens the panel on the Send screen with these files and folders chosen, added to an open Send screen that has
    /// not started sending. The entry point for a drop on the icon (XYZ-029.08) and the Services item (XYZ-029.09).
    func showSend(_ urls: [URL]) {
        store.addToSend(urls)
        navigation.screen = .send
        open()
    }

    /// Finder's "Send to a Box with XYZ" (Info.plist NSServices, NSMessage sendToBox). macOS launches XYZ for it
    /// when it is not running, and calls this after launch.
    @objc func sendToBox(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        log.info("Services Send with \(urls.count, privacy: .public) items")
        guard !urls.isEmpty else {
            error.pointee = "XYZ received no files or folders to send."
            return
        }
        showSend(urls)
    }

    func close() {
        panel.orderOut(nil)
        statusItem?.button?.highlight(false)
    }

    /// Kept open while one of the app's own modal panels (Choose image) is up, as it lives in another process.
    private func closeUnlessModal() {
        guard panel.isVisible, NSApp.modalWindow == nil else { return }
        close()
    }
}

/// Covers the item's button and takes file drops on it. Clicks pass through to the button, and the button is
/// highlighted while files hover, as the system does for a drop target.
final class IconDropView: NSView {
    private let onDrop: ([URL]) -> Void
    private var wasHighlighted = false

    init(frame: NSRect, onDrop: @escaping ([URL]) -> Void) {
        self.onDrop = onDrop
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func urls(_ sender: NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !urls(sender).isEmpty, let button = superview as? NSButton else { return [] }
        wasHighlighted = button.isHighlighted
        button.highlight(true)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        (superview as? NSButton)?.highlight(wasHighlighted)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = urls(sender)
        guard !urls.isEmpty else { return false }
        onDrop(urls)
        return true
    }
}

/// A borderless panel under the item, as MenuBarExtra's window: no arrow, and it takes typing without making XYZ the
/// active app, so the app in front stays in front.
final class MenuPanel: NSPanel {
    static let cornerRadius: CGFloat = 16

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool { true }
}

extension UserDefaults {
    /// "Show running count", on by default. The name is the key (BoxStore.showRunningCountKey), so KVO can watch it.
    @objc dynamic var showRunningCount: Bool { object(forKey: BoxStore.showRunningCountKey) as? Bool ?? true }
}

/// Which screen the popover shows, owned by StatusItemController so it can open the popover on a given screen.
@MainActor @Observable
final class PopoverNavigation {
    var screen = PopoverView.Screen.list
}

struct PopoverView: View {
    /// What the popover shows while connected. Later screens (Fork) add a case here.
    enum Screen: Equatable {
        case list, connect, newBox, send
        case detail(String)
    }

    let store: BoxStore
    var navigation = PopoverNavigation()
    private var screen: Screen {
        get { navigation.screen }
        nonmutating set { navigation.screen = newValue }
    }

    /// A detail screen whose Box has left the list falls back to the list, and so does a Send screen with nothing open.
    private var current: Screen {
        if case .detail(let id) = screen, !store.boxes.contains(where: { $0.id == id }) { return .list }
        if screen == .send, store.sendDraft == nil { return .list }
        return screen
    }

    /// The file chooser; choosing nothing leaves the person where they were.
    private func send(on boxID: String? = nil) {
        guard let urls = chooseSendItems() else { return }
        store.openSend(urls, on: boxID)
        screen = .send
    }

    var body: some View {
        let current = current
        VStack(spacing: 0) {
            if store.connection != .connected {
                // Dropped items wait here for a key, then the Send screen opens with them.
                if store.sendDraft != nil, let why = store.sendBlocker {
                    Notice(isError: false, title: "Not sent yet", detail: why).padding([.horizontal, .top], Spacing.lg)
                }
                ConnectView(store: store, onBack: nil)
            } else {
                // The list stays alive under the other screens, collapsed, so its filter and chip survive Back.
                // Disabled while hidden so its filter gives up keyboard focus and cannot take another screen's typing.
                BoxListView(store: store, onSettings: { screen = .connect }, onOpen: { screen = .detail($0) }, onNewBox: { screen = .newBox },
                            onSend: { send() })
                    .frame(height: current == .list ? nil : 0, alignment: .top)
                    .clipped()
                    .allowsHitTesting(current == .list)
                    .disabled(current != .list)
                    .accessibilityHidden(current != .list)
                switch current {
                case .list:
                    EmptyView()
                case .connect:
                    ConnectView(store: store, onBack: { screen = .list })
                case .newBox:
                    NewBoxView(store: store, onDone: { screen = .list })
                case .detail(let id):
                    if let box = store.boxes.first(where: { $0.id == id }) {
                        BoxDetailView(store: store, box: box, onBack: { screen = .list }, onSend: { send(on: id) })
                    }
                case .send:
                    if let draft = store.sendDraft {
                        // Back to the Box's detail screen when the Send started there.
                        SendView(store: store, draft: draft) {
                            let origin = draft.boxFixed ? draft.boxID.map(Screen.detail) : nil
                            store.closeSend()
                            screen = origin ?? .list
                        }
                    }
                }
            }
            Footer(connected: store.connection == .connected)
        }
        .frame(width: 400)
        .background(Palette.surface)
        .foregroundStyle(Palette.onSurface)
        .animation(Motion.surfaceEnter, value: current)
        .onChange(of: store.connection) { _, connection in
            if connection == .connected { screen = store.sendDraft == nil ? .list : .send }
        }
    }
}

struct Footer: View {
    let connected: Bool

    var body: some View {
        HStack(spacing: Spacing.xs) {
            if connected {
                Circle().fill(Palette.success).frame(width: 6, height: 6)
                Text("API key connected to Zipbox").textStyle(.labelSm).foregroundStyle(Palette.onSurfaceVariant)
            }
            Spacer()
            Button("Quit XYZ") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.plain)
                .textStyle(.labelSm)
                .foregroundStyle(Palette.primary)
                .keyboardShortcut("q")
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.md)
        .background(Palette.surfaceContainerLowest)
        .overlay(alignment: .top) { Hairline() }
    }
}

struct Hairline: View {
    var body: some View {
        Rectangle().fill(Palette.outlineVariant).frame(height: 1)
    }
}

/// The XYZ mark (mockups/logo/xyz-menubar-Template.svg) in white on an indigo tile, as in the popover headers.
struct LogoMark: View {
    /// The bundled mark as a template image, so the menu bar and the tile tint it. Nil, and logged, if the bundle lacks it.
    @MainActor static let image: NSImage? = {
        let image = NSImage(named: "XYZMark")
        if image == nil { Logger(subsystem: bundleIdentifier, category: "LogoMark").error("The bundled XYZMark image is missing") }
        return image
    }()

    /// The mark redrawn at reduced alpha and kept a template, so the menu bar tints it lighter while the list is stale.
    @MainActor static let dimmedImage: NSImage? = image.map { mark in
        let dimmed = NSImage(size: mark.size, flipped: false) { rect in
            mark.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.35)
            return true
        }
        dimmed.isTemplate = true
        return dimmed
    }

    /// The mark with an arrow badge cut into its lower right corner, kept a template, while a Send is in progress.
    @MainActor static func sending(_ mark: NSImage) -> NSImage {
        let arrow = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: nil)
        let badged = NSImage(size: mark.size, flipped: false) { rect in
            mark.draw(in: rect)
            let badge = NSRect(x: rect.maxX - rect.width * 0.6, y: 0, width: rect.width * 0.6, height: rect.height * 0.6)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: badge.insetBy(dx: -1, dy: -1)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            arrow?.draw(in: badge)
            return true
        }
        badged.isTemplate = true
        return badged
    }

    var body: some View {
        Group {
            if let image = Self.image {
                Image(nsImage: image).resizable().frame(width: 16, height: 16)
            }
        }
        .foregroundStyle(Palette.onPrimary)
        .frame(width: 32, height: 32)
        .background(Palette.primary, in: RoundedRectangle(cornerRadius: Radius.base))
        .accessibilityHidden(true)
    }
}

extension PauseNotifier {
    /// Local notifications only: no remote notifications, no extension, no action buttons.
    static let system = PauseNotifier {
        try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    } post: { boxName, message in
        let content = UNMutableNotificationContent()
        content.title = boxName
        content.body = message
        content.sound = .default
        try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

/// macOS hides a notification from the active app; XYZ is active while its popover is open, so show it there too.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate, Sendable {
    static let shared = NotificationPresenter()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

/// A square icon button with a hairline border, as in the mockups' header.
struct IconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 32, height: 32)
                .foregroundStyle(Palette.onSurfaceVariant)
                .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.base))
                .overlay(RoundedRectangle(cornerRadius: Radius.base).strokeBorder(Palette.outlineVariant))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}
