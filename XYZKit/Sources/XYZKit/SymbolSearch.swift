import AppKit
import os

/// Fuzzy search over SF Symbol names for the Local icon picker.
///
/// macOS has no public API that lists SF Symbol names, so they are read once from the running Mac's
/// `name_availability.plist` in CoreGlyphs (an undocumented location), leaving out the names in
/// `symbol_restrictions.strings` (Apple product symbols) and script variants of a listed name (`.ar`, `.rtl` and the
/// like). If the files cannot be read, the list is empty and `search` still finds an exact symbol name.
public enum SymbolSearch {
    public static let systemResources = URL(filePath: "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources")

    public static let names: [String] = load(from: systemResources)

    private static let scripts: Set<Substring> = ["ar", "bg", "bn", "el", "gu", "he", "hi", "ja", "kk", "km", "kn", "ko",
                                                  "ml", "mni", "mr", "my", "or", "pa", "ru", "sat", "si", "ta", "te", "th",
                                                  "uk", "ur", "zh", "rtl"]

    /// The symbol names in `folder`, or none (with one log line) when its files are missing, too large or
    /// not the expected shape.
    static func load(from folder: URL) -> [String] {
        do {
            guard let symbols = try dictionary(folder.appending(path: "name_availability.plist"))["symbols"] as? [String: Any]
            else { throw CocoaError(.fileReadCorruptFile) }
            let restricted = try dictionary(folder.appending(path: "symbol_restrictions.strings"))
            let all = Set(symbols.keys)
            return all.filter { name in
                guard restricted[name] == nil else { return false }
                guard let dot = name.lastIndex(of: ".") else { return true }
                return !(scripts.contains(name[name.index(after: dot)...]) && all.contains(String(name[..<dot])))
            }.sorted()
        } catch {
            Logger(subsystem: bundleIdentifier, category: "SymbolSearch")
                .error("SF Symbol names are unavailable, the picker shows its defaults: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    private static func dictionary(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= 4_000_000,
              let dictionary = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw CocoaError(.fileReadCorruptFile) }
        return dictionary
    }

    public static func drawable(_ name: String) -> Bool {
        NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
    }

    /// Names that contain the query's characters in order, ignoring spaces and case: those that start with it first,
    /// then those that contain it, then the rest, shorter names first. Only names this macOS can draw are returned.
    /// With no names (the system list could not be read) the query itself is the only candidate.
    public static func search(_ query: String, in names: [String] = names, limit: Int,
                              isDrawable: (String) -> Bool = drawable) -> [String] {
        let needle = query.lowercased().filter { !$0.isWhitespace }
        guard !needle.isEmpty else { return [] }
        let ranked = (names.isEmpty ? [needle] : names).compactMap { name in rank(needle, name).map { (rank: $0, name: name) } }
            .sorted { ($0.rank, $0.name.count, $0.name) < ($1.rank, $1.name.count, $1.name) }
        var found: [String] = []
        for hit in ranked where found.count < limit && isDrawable(hit.name) {
            found.append(hit.name)
        }
        return found
    }

    private static func rank(_ needle: String, _ name: String) -> Int? {
        if name.hasPrefix(needle) { return 0 }
        if name.contains(needle) { return 1 }
        var rest = needle[...]
        for character in name where character == rest.first {
            rest = rest.dropFirst()
            if rest.isEmpty { return 2 }
        }
        return nil
    }
}
