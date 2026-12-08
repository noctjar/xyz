import Foundation
import Testing
@testable import XYZKit

/// Tile colours: hex parsing, the swatches, the contrast rule, and how they are stored with the Local icon.
@MainActor
@Suite("Box icon colours")
final class IconColorTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "XYZIconColorTests-\(UUID().uuidString)")

    deinit { try? FileManager.default.removeItem(at: folder) }

    static let red = IconColor(rgb: 0xBA1A1A)

    // MARK: Hex

    @Test(arguments: [
        ("#BA1A1A", 0xBA1A1A), ("ba1a1a", 0xBA1A1A), ("#ba1A1a", 0xBA1A1A), (" #0284c7 ", 0x0284C7),
        ("#fff", 0xFFFFFF), ("F0a", 0xFF00AA), ("#000", 0x000000), ("000000", 0x000000),
    ] as [(String, UInt32)])
    func validHexCodesParse(text: String, rgb: UInt32) {
        #expect(IconColor(hex: text)?.rgb == rgb)
    }

    @Test(arguments: ["", "#", "#ff", "#ffff", "#fffff", "#BA1A1AFF", "#GGGGGG", "+fff", "-ff", "##fff", "#f f", "rgb(1,2,3)", "１２３"])
    func anythingElseIsRefused(text: String) {
        #expect(IconColor(hex: text) == nil)
    }

    @Test func hexIsShownAsUpperCaseRRGGBB() {
        #expect(IconColor(hex: "#0d9")?.hex == "#00DD99")
        #expect(IconColor(rgb: 0x0284C7).hex == "#0284C7")
        #expect(IconColor(rgb: 0).hex == "#000000")
    }

    @Test func colourPanelComponentsRoundAndClamp() {
        #expect(IconColor(red: 1, green: 0.5, blue: 0).hex == "#FF8000")
        #expect(IconColor(red: 1.2, green: -0.1, blue: 0.0039).hex == "#FF0001")
    }

    @Test func theSwatchesAreTheEightFromTheSpecWithDefaultFirst() {
        #expect(IconColor.swatches.map(\.name) == ["Default", "Red", "Orange", "Green", "Teal", "Blue", "Pink", "Slate"])
        #expect(IconColor.swatches.map(\.color.hex) == ["#5B45FF", "#BA1A1A", "#B45309", "#15803D", "#0D9488", "#0284C7", "#DB2777", "#474556"])
    }

    // MARK: Contrast

    static let light = IconColor(rgb: 0xFCF8FF)
    static let dark = IconColor(rgb: 0x13121C)

    @Test(arguments: [0xFFFFFF, 0x000000, 0x5B45FF, 0xBA1A1A, 0xB45309, 0x15803D, 0x0D9488, 0x0284C7, 0xDB2777, 0x474556, 0xFFFF00, 0x111111] as [UInt32])
    func everyGlyphHasAtLeastThreeToOneAgainstItsTintInBothSchemes(rgb: UInt32) {
        for (surface, dark) in [(Self.light, false), (Self.dark, true)] {
            let tile = IconColor(rgb: rgb).tile(on: surface, dark: dark)
            #expect(tile.glyph.contrast(with: tile.tint) >= IconColor.minimumContrast, "\(IconColor(rgb: rgb).hex) dark: \(dark)")
        }
    }

    @Test func whiteAndBlackAreNudgedOnlyWhereTheyWouldVanish() {
        let white = IconColor(rgb: 0xFFFFFF), black = IconColor(rgb: 0x000000)
        #expect(white.tile(on: Self.light, dark: false).glyph != white, "white on a light tint is darkened")
        #expect(white.tile(on: Self.dark, dark: true).glyph == white, "white on a dark tint already reads")
        #expect(black.tile(on: Self.dark, dark: true).glyph != black, "black on a dark tint is lightened")
        #expect(black.tile(on: Self.light, dark: false).glyph == black, "black on a light tint already reads")
    }

    @Test func aColourWithEnoughContrastIsDrawnExactlyAndTheTintIsAFlatMix() {
        let tile = Self.red.tile(on: IconColor(rgb: 0xFFFFFF), dark: false)
        #expect(tile.glyph == Self.red)
        #expect(tile.tint.hex == "#F4DADA")
    }

    @Test func contrastFollowsWCAG() {
        #expect(IconColor(rgb: 0xFFFFFF).contrast(with: IconColor(rgb: 0)) == 21)
        #expect(abs(IconColor(rgb: 0x777777).contrast(with: IconColor(rgb: 0xFFFFFF)) - 4.48) < 0.01)
    }

    // MARK: Storing

    @Test func aColourIsStoredWithoutASymbolAndSurvivesARelaunch() throws {
        let icons = LocalIcons(folder: folder)
        try icons.setColor(Self.red, for: "sbx_9")
        #expect(icons.entries["sbx_9"] == nil)
        #expect(LocalIcons(folder: folder).colors["sbx_9"] == Self.red)
        let json = try String(decoding: Data(contentsOf: folder.appending(path: "icons.json")), as: UTF8.self)
        #expect(json.contains("#BA1A1A"))
    }

    @Test func colourAndSymbolAreSeparateChoices() throws {
        let icons = LocalIcons(folder: folder)
        try icons.setColor(Self.red, for: "sbx_9")
        try icons.setSymbol("globe", for: "sbx_9")
        try icons.setSymbol("terminal", for: "sbx_9")
        #expect(icons.colors["sbx_9"] == Self.red)
        try icons.setColor(nil, for: "sbx_9")
        #expect(icons.colors["sbx_9"] == nil)
        #expect(LocalIcons(folder: folder).entries["sbx_9"] == .symbol("terminal"))
        #expect(LocalIcons(folder: folder).colors.isEmpty)
    }

    @Test func anIndexWrittenBeforeColoursStillLoads() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = try JSONEncoder().encode(["sbx_1": LocalIcon.symbol("globe"), "sbx_2": .image])
        try old.write(to: folder.appending(path: "icons.json"))
        let icons = LocalIcons(folder: folder)
        #expect(icons.entries == ["sbx_1": .symbol("globe"), "sbx_2": .image])
        #expect(icons.colors.isEmpty)
        try icons.setColor(Self.red, for: "sbx_1")
        let reloaded = LocalIcons(folder: folder)
        #expect(reloaded.entries == ["sbx_1": .symbol("globe"), "sbx_2": .image])
        #expect(reloaded.colors == ["sbx_1": Self.red])
    }

    @Test func removeClearsTheColourEvenWithNoSymbol() throws {
        let icons = LocalIcons(folder: folder)
        try icons.setColor(Self.red, for: "sbx_9")
        try icons.setColor(IconColor(rgb: 0x0284C7), for: "sbx_8")
        try icons.remove("sbx_9")
        #expect(icons.colors["sbx_9"] == nil)
        #expect(LocalIcons(folder: folder).colors == ["sbx_8": IconColor(rgb: 0x0284C7)])

        try icons.setSymbol("globe", for: "sbx_8")
        try icons.remove("sbx_8")
        #expect(icons.entries.isEmpty && icons.colors.isEmpty)
    }
}
