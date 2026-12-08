import AppKit
import os
import SwiftUI
import UniformTypeIdentifiers
import XYZKit

/// A Box's picture: its Local icon, else its Zipbox image, else initials.
struct BoxIconTile: View {
    let icons: LocalIcons
    let box: Box
    var size: CGFloat = 40

    var body: some View {
        IconFace(picture: icons.picture(for: box), color: icons.colors[box.id], revision: icons.revision, size: size)
            .accessibilityHidden(true)
    }
}

/// Draws one picture in the rounded tile from the mockups. A chosen colour tints the glyph and the tile, never an image.
private struct IconFace: View {
    let picture: BoxPicture
    var color: IconColor?
    let revision: Int
    let size: CGFloat

    var body: some View {
        ZStack {
            switch picture {
            case .symbol(let name):
                Image(systemName: name).font(.system(size: size / 2, weight: .medium))
            case .localImage(let url):
                // Re-read when `revision` changes: a new image keeps the same file name.
                if let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().id(revision)
                }
            case .zipboxImage(let url, let initials):
                ZipboxImageView(url: url, initials: initials, size: size)
            case .initials(let text):
                Initials(text: text, size: size)
            }
        }
        .frame(width: size, height: size)
        .foregroundStyle(color?.tileColors.glyph ?? Palette.onSecondaryContainer)
        .background(color?.tileColors.tint ?? Palette.secondaryContainer)
        .clipShape(RoundedRectangle(cornerRadius: Radius.md * size / 40))
    }
}

/// Loading or failing both show initials, never an error. Not AsyncImage: it uses the shared session and its disk cache.
private struct ZipboxImageView: View {
    let url: URL
    let initials: String
    let size: CGFloat

    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 1).resizable() } else { Initials(text: initials, size: size) }
        }
        .task(id: url) { image = await ZipboxImage.load(url) }
    }
}

private struct Initials: View {
    let text: String
    let size: CGFloat

    var body: some View {
        Text(text).font(.custom("Mulish", fixedSize: size * 0.38).weight(.heavy))
    }
}

/// The detail header's tile: clicking it opens the Local icon picker.
struct BoxIconButton: View {
    let icons: LocalIcons
    let box: Box

    @State private var picking = false

    var body: some View {
        Button { picking.toggle() } label: { BoxIconTile(icons: icons, box: box, size: 36) }
            .buttonStyle(.plain)
            .help("Change the Local icon of \(box.displayName)")
            .accessibilityLabel("Local icon of \(box.displayName)")
            .popover(isPresented: $picking, arrowEdge: .bottom) {
                LocalIconPicker(icons: icons, id: box.id)
                    .padding(Spacing.lg)
                    .frame(width: 340)
                    .background(Palette.surface)
            }
    }
}

/// Symbol search, the symbol grid, Choose image, the Color row and Remove, for one Box id (or the New Box draft).
struct LocalIconPicker: View {
    let icons: LocalIcons
    let id: String

    @State private var query = ""
    @State private var failure: String?
    @State private var hexText = ""
    @State private var hexProblem: String?
    @FocusState private var searching: Bool
    @FocusState private var editingHex: Bool

    /// Shown before anything is typed, standing in for the mockup's terminal, rocket, bot, globe and database.
    private static let suggested = ["terminal", "globe", "cpu", "server.rack", "cylinder.split.1x2", "flask",
                                    "hammer", "brain", "cloud", "bolt", "sparkles"]
    private static let columns = Array(repeating: GridItem(.flexible(), spacing: Spacing.sm), count: 6)

    var body: some View {
        let current = icons.entries[id]
        let color = icons.colors[id]
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack {
                Text("Box icon or image").textStyle(.labelMd)
                Spacer()
                // Default alone stores nothing, so there is nothing to remove and no link.
                if current != nil || color != nil {
                    Button("Remove") { attempt { try icons.remove(id) } }
                        .buttonStyle(.plain)
                        .textStyle(.labelSm)
                        .foregroundStyle(Palette.primary)
                        .help("Go back to the Zipbox image or initials and the default color")
                }
            }
            searchField
            LazyVGrid(columns: Self.columns, spacing: Spacing.sm) {
                if current == .image {
                    Tile(selected: true, label: "Chosen image") {
                        IconFace(picture: .localImage(icons.imageURL(for: id)), revision: icons.revision, size: 44)
                    } action: {}
                }
                ForEach(symbols(current: current), id: \.self) { name in
                    Tile(selected: current == .symbol(name), color: color, label: name) {
                        Image(systemName: name).font(.system(size: 20, weight: .medium))
                    } action: {
                        attempt { try icons.setSymbol(name, for: id) }
                    }
                }
                Tile(selected: false, dashed: true, label: "Choose image") {
                    Image(systemName: "photo.badge.plus").font(.system(size: 20, weight: .medium))
                } action: {
                    chooseImage()
                }
            }
            colorRow(color)
            if let failure {
                Text(failure).textStyle(.bodySm).foregroundStyle(Palette.error).fixedSize(horizontal: false, vertical: true)
            }
            Text("Local icons stay on this Mac. Zipbox never sees them.")
                .textStyle(.bodySm)
                .foregroundStyle(Palette.onSurfaceVariant)
        }
        .task { _ = await Task.detached(priority: .utility) { SymbolSearch.names.count }.value }
    }

    private var searchField: some View {
        HStack(spacing: Spacing.sm) {
            Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.outline)
            TextField("Search SF Symbols", text: $query)
                .textFieldStyle(.plain)
                .textStyle(.bodyMd)
                .autocorrectionDisabled()
                .focused($searching)
                .accessibilityLabel("Search SF Symbols")
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.xs + 2)
        .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.base))
        .overlay(RoundedRectangle(cornerRadius: Radius.base).strokeBorder(searching ? Palette.primary : Palette.outlineVariant))
        .animation(Motion.stateChange, value: searching)
    }

    /// One line: the swatches, the hex field and the colour panel button.
    private func colorRow(_ color: IconColor?) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text("Color").textStyle(.labelMd)
            HStack(spacing: Spacing.xs) {
                ForEach(Array(IconColor.swatches.enumerated()), id: \.offset) { index, swatch in
                    // Default stores no colour, so the tile keeps the theme's own.
                    let stored = index == 0 ? nil : swatch.color
                    Swatch(name: swatch.name, color: swatch.color, selected: color == stored) {
                        attempt { try icons.setColor(stored, for: id) }
                    }
                }
                Spacer(minLength: Spacing.sm)
                TextField("#RRGGBB", text: $hexText)
                    .textFieldStyle(.plain)
                    .textStyle(.monoSm)
                    .autocorrectionDisabled()
                    .focused($editingHex)
                    .onSubmit { applyHex(color) }
                    .accessibilityLabel("Hex color")
                    .padding(.horizontal, Spacing.sm)
                    .frame(width: 72, height: 32)
                    .background(Palette.surfaceContainerLowest, in: RoundedRectangle(cornerRadius: Radius.base))
                    .overlay(RoundedRectangle(cornerRadius: Radius.base).strokeBorder(
                        hexProblem != nil ? Palette.error : editingHex ? Palette.primary : Palette.outlineVariant))
                    .animation(Motion.stateChange, value: editingHex)
                IconButton(symbol: "paintpalette", label: "Show colors") {
                    ColorPanelRelay.shared.show(icons: icons, id: id, current: color ?? IconColor.swatches[0].color)
                }
            }
            if let hexProblem {
                Text(hexProblem).textStyle(.bodySm).foregroundStyle(Palette.error)
            }
        }
        .onAppear { if hexText.isEmpty { hexText = (color ?? IconColor.swatches[0].color).hex } }
        .onChange(of: color) { _, new in
            hexText = (new ?? IconColor.swatches[0].color).hex
            hexProblem = nil
        }
        .onChange(of: editingHex) { _, editing in
            if !editing { applyHex(color) }
        }
    }

    /// A valid code different from the one shown is saved and shown as #RRGGBB; anything else changes nothing.
    private func applyHex(_ color: IconColor?) {
        let shown = color ?? IconColor.swatches[0].color
        guard let typed = IconColor(hex: hexText) else {
            hexProblem = "Use a hex code like #0D9488 or #0D9."
            return
        }
        hexProblem = nil
        hexText = typed.hex
        if typed != shown { attempt { try icons.setColor(typed, for: id) } }
    }

    /// Two rows: the Choose image tile and, if there is one, the chosen image take a slot each.
    private func symbols(current: LocalIcon?) -> [String] {
        let room = current == .image ? 10 : 11
        if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            return SymbolSearch.search(query, limit: room)
        }
        guard case .symbol(let chosen) = current, !Self.suggested.contains(chosen) else {
            return Array(Self.suggested.prefix(room))
        }
        return [chosen] + Self.suggested.prefix(room - 1)
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose an image for this Box. XYZ keeps a square copy on this Mac."
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        attempt { try icons.setImage(from: url, for: id) }
    }

    private func attempt(_ change: () throws -> Void) {
        do {
            try change()
            failure = nil
        } catch {
            failure = (error as? LocalizedError)?.errorDescription ?? "XYZ could not change the Local icon."
        }
    }
}

/// One 44 pt square in the picker grid, ringed in primary when chosen, and in the chosen colour if there is one.
private struct Tile<Content: View>: View {
    let selected: Bool
    var dashed = false
    var color: IconColor?
    let label: String
    @ViewBuilder let content: Content
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            content
                .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
                .foregroundStyle(selected ? color?.tileColors.glyph ?? Palette.onSecondaryContainer : Palette.onSurfaceVariant)
                .background(selected ? color?.tileColors.tint ?? Palette.secondaryContainer : dashed ? Palette.surfaceContainerLow : Palette.surfaceContainerLowest,
                            in: RoundedRectangle(cornerRadius: Radius.md))
                .clipShape(RoundedRectangle(cornerRadius: Radius.md))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.md).strokeBorder(
                        selected || hovered ? Palette.primary : dashed ? Palette.outline : Palette.outlineVariant,
                        style: StrokeStyle(lineWidth: selected ? 2 : 1, dash: dashed ? [3, 2] : [])
                    )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(Motion.stateChange, value: hovered)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// One round colour swatch, ringed in primary when chosen.
private struct Swatch: View {
    let name: String
    let color: IconColor
    let selected: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(Color(hex: color.rgb))
                .padding(3)
                .overlay(Circle().strokeBorder(selected ? Palette.primary : hovered ? Palette.outlineVariant : .clear, lineWidth: 2))
                .frame(width: 20, height: 20)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(Motion.stateChange, value: hovered)
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Drives the shared macOS colour panel for one Box. It lives as long as the app, not the picker, so a colour
/// picked after the popover has closed is still saved to `LocalIcons`.
@MainActor
final class ColorPanelRelay: NSObject {
    static let shared = ColorPanelRelay()

    private var target: (icons: LocalIcons, id: String)?
    private let log = Logger(subsystem: bundleIdentifier, category: "ColorPanel")

    func show(icons: LocalIcons, id: String, current: IconColor) {
        let panel = NSColorPanel.shared
        // Detached while the colour is set, so showing the current colour is not taken for a pick.
        panel.setTarget(nil)
        panel.showsAlpha = false
        panel.color = NSColor(srgbRed: CGFloat(current.rgb >> 16 & 0xFF) / 255, green: CGFloat(current.rgb >> 8 & 0xFF) / 255,
                              blue: CGFloat(current.rgb & 0xFF) / 255, alpha: 1)
        target = (icons, id)
        panel.setTarget(self)
        panel.setAction(#selector(picked(_:)))
        NSApp.activate()
        panel.orderFront(nil)
    }

    // ponytail: the panel is continuous, so a drag writes icons.json on every step; debounce if that ever shows up.
    @objc private func picked(_ panel: NSColorPanel) {
        guard let target else { return }
        guard let srgb = panel.color.usingColorSpace(.sRGB) else {
            log.error("The color panel gave a color with no sRGB form")
            return
        }
        let color = IconColor(red: srgb.redComponent, green: srgb.greenComponent, blue: srgb.blueComponent)
        guard color != target.icons.colors[target.id] else { return }
        do {
            try target.icons.setColor(color, for: target.id)
        } catch {
            log.error("Saving the color panel's color failed: \(String(describing: error), privacy: .public)")
        }
    }
}
