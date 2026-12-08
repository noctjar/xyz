import Foundation

/// The colour chosen for a Box tile, kept as the exact #RRGGBB the user picked. Stored with the Local icon, never sent to Zipbox.
public struct IconColor: Hashable, Sendable, Codable {
    public let rgb: UInt32

    public init(rgb: UInt32) { self.rgb = rgb & 0xFFFFFF }

    /// Accepts #RGB or #RRGGBB, with or without the #, in any case. Anything else, including alpha, gives nil.
    public init?(hex: String) {
        var digits = Substring(hex.trimmingCharacters(in: .whitespaces))
        if digits.first == "#" { digits = digits.dropFirst() }
        guard digits.count == 3 || digits.count == 6, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let value = UInt32(digits, radix: 16)
        else { return nil }
        if digits.count == 6 {
            self.init(rgb: value)
        } else {
            let (r, g, b) = ((value >> 8) & 0xF, (value >> 4) & 0xF, value & 0xF)
            self.init(rgb: r * 0x110000 + g * 0x1100 + b * 0x11)
        }
    }

    /// Components from 0 to 1, as the colour panel gives them in sRGB; out of range values are clamped.
    public init(red: Double, green: Double, blue: Double) {
        func byte(_ c: Double) -> UInt32 { UInt32((min(max(c, 0), 1) * 255).rounded()) }
        self.init(rgb: byte(red) << 16 | byte(green) << 8 | byte(blue))
    }

    /// Upper case #RRGGBB.
    public var hex: String { String(format: "#%06X", rgb) }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let color = IconColor(hex: text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a #RRGGBB colour"))
        }
        self = color
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }

    /// The picker's swatches. The first, Default, stands for no stored colour: the tile keeps the theme's colours.
    public static let swatches: [(name: String, color: IconColor)] = [
        ("Default", IconColor(rgb: 0x5B45FF)), ("Red", IconColor(rgb: 0xBA1A1A)), ("Orange", IconColor(rgb: 0xB45309)),
        ("Green", IconColor(rgb: 0x15803D)), ("Teal", IconColor(rgb: 0x0D9488)), ("Blue", IconColor(rgb: 0x0284C7)),
        ("Pink", IconColor(rgb: 0xDB2777)), ("Slate", IconColor(rgb: 0x474556)),
    ]

    /// The lowest WCAG contrast ratio allowed between the glyph and its tint: the 3:1 asked of graphics and large text.
    public static let minimumContrast = 3.0

    /// How a tile in this colour is drawn over `surface`: a flat tint (the colour at 16% in light mode, 30% in dark)
    /// and the glyph in this colour, pushed toward black (light) or white (dark) in 5% steps until it has
    /// `minimumContrast` against the tint. The stored colour is never changed.
    // ponytail: mixes in sRGB, not a perceptual space; good enough for a 3:1 floor, move to OKLCH if hues shift visibly.
    public func tile(on surface: IconColor, dark: Bool) -> (glyph: IconColor, tint: IconColor) {
        let tint = mix(with: surface, amount: dark ? 0.7 : 0.84)
        let target = IconColor(rgb: dark ? 0xFFFFFF : 0x000000)
        var glyph = self
        var step = 0.0
        while glyph.contrast(with: tint) < Self.minimumContrast && step < 1 {
            step += 0.05
            glyph = mix(with: target, amount: step)
        }
        return (glyph, tint)
    }

    /// WCAG 2 contrast ratio, from 1 to 21.
    public func contrast(with other: IconColor) -> Double {
        let (a, b) = (luminance, other.luminance)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// WCAG 2 relative luminance.
    var luminance: Double {
        func linear(_ shift: UInt32) -> Double {
            let c = Double((rgb >> shift) & 0xFF) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
    }

    /// `amount` of `other` over this colour, per sRGB channel.
    func mix(with other: IconColor, amount: Double) -> IconColor {
        func channel(_ shift: UInt32) -> Double {
            let (a, b) = (Double((rgb >> shift) & 0xFF), Double((other.rgb >> shift) & 0xFF))
            return (a + (b - a) * amount) / 255
        }
        return IconColor(red: channel(16), green: channel(8), blue: channel(0))
    }
}
