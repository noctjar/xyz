import Foundation

/// Where a Box Name or a Destination sits in a sentence, so the view can set it as inline code (DESIGN.md, Inline code).
/// The messages stay plain text; this finds the first occurrence that stands alone, not inside a longer word or path,
/// so the Name "n" is not found in "running" and "/root/workspace" is not found in "/root/workspace/site".
public func inlineCodeRange(of mark: String, in sentence: String) -> Range<String.Index>? {
    guard !mark.isEmpty else { return nil }
    func joins(_ character: Character?) -> Bool {
        character.map { $0.isLetter || $0.isNumber || "-_/".contains($0) } ?? false
    }
    var start = sentence.startIndex
    while let range = sentence.range(of: mark, range: start..<sentence.endIndex) {
        let before = range.lowerBound == sentence.startIndex ? nil : sentence[sentence.index(before: range.lowerBound)]
        let after = range.upperBound == sentence.endIndex ? nil : sentence[range.upperBound]
        if !joins(before), !joins(after) { return range }
        start = sentence.index(after: range.lowerBound)
    }
    return nil
}

/// A sentence that names files or folders, and where each name sits in it (DESIGN.md, Inline code). The view sets
/// exactly these ranges as inline code, so every name is styled, a name that is a prefix of another ("site",
/// "site-old") stays whole, and a name that is also a word of the sentence ("Send", "arrived") is styled only where
/// it is the name. `text` is the plain sentence, for VoiceOver and notifications.
public struct ItemSentence: Equatable, Sendable {
    public private(set) var text: String
    /// UTF-8 offsets, so they stay right as the sentence grows.
    private var offsets: [Range<Int>] = []

    public init(_ text: String = "") { self.text = text }

    /// Where each name sits in `text`.
    public var items: [Range<String.Index>] {
        offsets.map { text.utf8.index(text.startIndex, offsetBy: $0.lowerBound)..<text.utf8.index(text.startIndex, offsetBy: $0.upperBound) }
    }

    /// The names as marked, in order.
    public var names: [String] { items.map { String(text[$0]) } }

    public mutating func append(_ words: String) { text += words }

    public mutating func append(item name: String) {
        let start = text.utf8.count
        text += name
        offsets.append(start..<text.utf8.count)
    }

    /// "a, b, c", or "a, b, c and 2 more", each name marked.
    public mutating func append(items names: [String]) {
        for (index, name) in names.prefix(3).enumerated() {
            if index > 0 { append(", ") }
            append(item: name)
        }
        if names.count > 3 { append(" and \(names.count - 3) more") }
    }
}
