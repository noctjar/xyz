import AppKit
import SwiftUI
import XYZKit

// Tokens from DESIGN.md. Colours follow the system light or dark setting.

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        })
    }

    init(hex: UInt32) { self.init(light: hex, dark: hex) }
}

enum Palette {
    // DESIGN.md gives success and warning one value for both schemes. Not in DESIGN.md: the dark values below.
    // Containers swap with their on-container colours, and the dots use lighter tones (4ADE80, FBBF24) that read on dark.
    static let success = Color(light: 0x15803D, dark: 0x4ADE80)
    static let onSuccess = Color(hex: 0xFFFFFF)
    static let successContainer = Color(light: 0xDCFCE7, dark: 0x14532D)
    static let onSuccessContainer = Color(light: 0x14532D, dark: 0xDCFCE7)
    static let warning = Color(light: 0xB45309, dark: 0xFBBF24)
    static let onWarning = Color(hex: 0xFFFFFF)
    static let warningContainer = Color(light: 0xFEF3C7, dark: 0x78350F)
    static let onWarningContainer = Color(light: 0x78350F, dark: 0xFEF3C7)

    static let primary = Color(light: 0x411FE7, dark: 0xC5C0FF)
    static let onPrimary = Color(light: 0xFFFFFF, dark: 0x2500A2)
    static let primaryContainer = Color(light: 0x5B45FF, dark: 0x5B45FF)
    static let onPrimaryContainer = Color(light: 0xFFFFFF, dark: 0xE9E4FF)
    static let secondary = Color(light: 0x5A53A9, dark: 0xC5C0FF)
    static let onSecondary = Color(light: 0xFFFFFF, dark: 0x2B2277)
    static let secondaryContainer = Color(light: 0xE3DFFF, dark: 0x443D92)
    static let onSecondaryContainer = Color(light: 0x2500A2, dark: 0xE3DFFF)
    static let tertiary = Color(light: 0x8B3300, dark: 0xFFB596)
    static let onTertiary = Color(light: 0xFFFFFF, dark: 0x581E00)
    static let tertiaryContainer = Color(light: 0xFFDBCD, dark: 0xB24400)
    static let onTertiaryContainer = Color(light: 0x581E00, dark: 0xFFE0D5)
    static let error = Color(light: 0xBA1A1A, dark: 0xFFB4AB)
    static let onError = Color(light: 0xFFFFFF, dark: 0x690005)
    static let errorContainer = Color(light: 0xFFDAD6, dark: 0x93000A)
    static let onErrorContainer = Color(light: 0x93000A, dark: 0xFFDAD6)
    static let background = Color(light: 0xFCF8FF, dark: 0x13121C)
    static let onBackground = Color(light: 0x1B1A25, dark: 0xE5E0EF)
    static let surfaceHex: (light: UInt32, dark: UInt32) = (0xFCF8FF, 0x13121C)
    static let surface = Color(light: surfaceHex.light, dark: surfaceHex.dark)
    static let surfaceDim = Color(light: 0xDCD8E7, dark: 0x13121C)
    static let surfaceBright = Color(light: 0xFFFFFF, dark: 0x393843)
    static let surfaceContainerLowest = Color(light: 0xFFFFFF, dark: 0x0E0D17)
    static let surfaceContainerLow = Color(light: 0xF6F1FF, dark: 0x1B1A25)
    static let surfaceContainer = Color(light: 0xF0ECFB, dark: 0x1F1E29)
    static let surfaceContainerHigh = Color(light: 0xEAE6F5, dark: 0x2A2934)
    static let surfaceContainerHighest = Color(light: 0xE5E0EF, dark: 0x35333F)
    static let onSurface = Color(light: 0x1B1A25, dark: 0xE5E0EF)
    static let surfaceVariant = Color(light: 0xE4E0F6, dark: 0x474556)
    static let onSurfaceVariant = Color(light: 0x474556, dark: 0xC8C4D9)
    static let outline = Color(light: 0x777588, dark: 0x918EA2)
    static let outlineVariant = Color(light: 0xC8C4D9, dark: 0x474556)
    static let inverseSurface = Color(light: 0x302F3A, dark: 0xE5E0EF)
    static let inverseOnSurface = Color(light: 0xF3EFFE, dark: 0x302F3A)
    static let inversePrimary = Color(light: 0xC5C0FF, dark: 0x5138F6)
    /// Not in DESIGN.md: the error tone on the inverse surface, which is the other scheme's error.
    static let inverseError = Color(light: 0xFFB4AB, dark: 0xBA1A1A)
    /// Inline code: a Box Name, a Destination or an item name inside a sentence (DESIGN.md). Deep cyan, the complement of the indigo.
    static let code = Color(light: 0x0B6E80, dark: 0x5FE0F0)
}

extension Text {
    /// `sentence` with each Box Name or Destination in `code`, and each item name at `items` (ItemSentence), set as
    /// inline code: monospaced, in `Palette.code`. Only attributes change, so VoiceOver reads the sentence as written.
    init(_ sentence: String, code: [String?], items: [Range<String.Index>] = [], mono: TextStyle = .monoSm) {
        var text = AttributedString(sentence)
        for item in items {
            guard let range = Range(item, in: text) else { continue }
            text[range].font = mono.font
            text[range].foregroundColor = Palette.code
        }
        for mark in code.compactMap({ $0 }) {
            guard let found = inlineCodeRange(of: mark, in: sentence), let range = Range(found, in: text) else { continue }
            text[range].font = mono.font
            text[range].foregroundColor = Palette.code
        }
        self.init(text)
    }
}

struct TextStyle {
    let family: String
    let size: CGFloat
    let weight: Font.Weight
    let lineHeight: CGFloat
    let tracking: CGFloat

    static let displayLg = TextStyle(family: "Mulish", size: 36, weight: .heavy, lineHeight: 42, tracking: -0.5)
    static let headlineLg = TextStyle(family: "Mulish", size: 22, weight: .bold, lineHeight: 28, tracking: -0.25)
    static let headlineMd = TextStyle(family: "Mulish", size: 18, weight: .bold, lineHeight: 24, tracking: -0.15)
    static let titleMd = TextStyle(family: "Mulish", size: 15, weight: .bold, lineHeight: 20, tracking: 0)
    static let bodyMd = TextStyle(family: "Instrument Sans", size: 14, weight: .regular, lineHeight: 20, tracking: 0)
    static let bodySm = TextStyle(family: "Instrument Sans", size: 12, weight: .regular, lineHeight: 16, tracking: 0)
    static let labelLg = TextStyle(family: "Instrument Sans", size: 14, weight: .semibold, lineHeight: 20, tracking: 0)
    static let labelMd = TextStyle(family: "Instrument Sans", size: 12, weight: .semibold, lineHeight: 16, tracking: 0.1)
    static let labelSm = TextStyle(family: "Instrument Sans", size: 12, weight: .medium, lineHeight: 16, tracking: 0.2)
    static let monoMd = TextStyle(family: "Source Code Pro", size: 13, weight: .medium, lineHeight: 18, tracking: 0)
    static let monoSm = TextStyle(family: "Source Code Pro", size: 12, weight: .medium, lineHeight: 16, tracking: 0)

    var font: Font { .custom(family, fixedSize: size).weight(weight) }
}

extension View {
    func textStyle(_ style: TextStyle) -> some View {
        font(style.font)
            .tracking(style.tracking)
            // ponytail: approximates CSS line-height with the font's default 1.2 leading.
            .lineSpacing(max(0, style.lineHeight - style.size * 1.2))
            .monospacedDigit()
    }
}

enum Spacing {
    static let xs: CGFloat = 4
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 24
    static let section: CGFloat = 32
    static let pageMargin: CGFloat = 16
}

enum Radius {
    static let sm: CGFloat = 6
    static let base: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 20
}

enum Motion {
    static let stateChange = Animation.easeOut(duration: 0.12)
    static let surfaceEnter = Animation.timingCurve(0.2, 0, 0, 1, duration: 0.2)
    static let surfaceExit = Animation.timingCurve(0.3, 0, 1, 1, duration: 0.15)
}

extension IconColor {
    /// A tile in this colour for each scheme: the glyph, nudged by `IconColor.tile` where it would not read, on a flat tint.
    var tileColors: (glyph: Color, tint: Color) {
        let light = tile(on: IconColor(rgb: Palette.surfaceHex.light), dark: false)
        let dark = tile(on: IconColor(rgb: Palette.surfaceHex.dark), dark: true)
        return (Color(light: light.glyph.rgb, dark: dark.glyph.rgb), Color(light: light.tint.rgb, dark: dark.tint.rgb))
    }
}
