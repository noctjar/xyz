import CryptoKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers
import os

/// A symbol or image picked in XYZ for one Box. It stays on this Mac and is never sent to Zipbox.
public enum LocalIcon: Codable, Equatable, Sendable {
    case symbol(String)
    /// A square PNG that XYZ made from the chosen file, at `LocalIcons.imageURL(for:)`.
    case image
}

/// What a Box tile shows, in order of precedence: Local icon, Zipbox image, initials.
public enum BoxPicture: Equatable, Sendable {
    case symbol(String)
    case localImage(URL)
    /// The view falls back to `initials` while it loads or when it fails.
    case zipboxImage(URL, initials: String)
    case initials(String)
}

public enum LocalIconError: LocalizedError, Equatable {
    case notAnImage, tooLarge, notSaved

    public var errorDescription: String? {
        switch self {
        case .notAnImage: "XYZ cannot read that file as an image."
        case .tooLarge: "That image is too large. Choose one under 20 MB and 100 megapixels."
        case .notSaved: "XYZ could not save the icon on this Mac."
        }
    }
}

/// Maps a Box id to its Local icon. The index and the images live in one folder that XYZ owns;
/// tests hand it a temporary folder.
@MainActor @Observable
public final class LocalIcons {
    public private(set) var entries: [String: LocalIcon] = [:]
    /// Tile colours by Box id, independent of the symbol or image. No entry means the theme's default colours.
    public private(set) var colors: [String: IconColor] = [:]
    /// Bumped whenever a stored image changes, so a view re-reads the file at the same URL.
    public private(set) var revision = 0

    /// The New Box form's choice, kept under this key until `adopt` moves it to the created Box. Zipbox ids are never empty.
    public static let draft = ""
    public static let maxFileBytes = 20_000_000
    public static let maxPixels = 100_000_000
    /// Side of the stored square, in pixels: twice the largest tile, for Retina.
    public nonisolated static let side = 128

    public static var defaultFolder: URL {
        URL.applicationSupportDirectory.appending(path: "\(bundleIdentifier)/LocalIcons", directoryHint: .isDirectory)
    }

    private let folder: URL
    private var index: URL { folder.appending(path: "icons.json") }
    private let log = Logger(subsystem: bundleIdentifier, category: "LocalIcons")

    public init(folder: URL) {
        self.folder = folder
        guard let data = try? Data(contentsOf: index) else { return }
        do {
            if let stored = try? JSONDecoder().decode(Index.self, from: data) {
                (entries, colors) = (stored.icons, stored.colors)
            } else {
                // Written before colours existed: the bare id-to-icon map.
                entries = try JSONDecoder().decode([String: LocalIcon].self, from: data)
            }
        } catch {
            log.error("Local icon index is unreadable, starting empty: \(String(describing: error), privacy: .public)")
        }
    }

    /// Named after a hash of the id, so neither Zipbox's id nor the user's file name ever becomes a path.
    public func imageURL(for id: String) -> URL {
        let hash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appending(path: "\(hash).png")
    }

    public func picture(for box: Box) -> BoxPicture {
        switch entries[box.id] {
        case .symbol(let name): .symbol(name)
        case .image: .localImage(imageURL(for: box.id))
        case nil: box.zipboxImageURL.map { .zipboxImage($0, initials: box.initials) } ?? .initials(box.initials)
        }
    }

    public func setSymbol(_ name: String, for id: String) throws {
        if entries[id] == .image { try removeFile(for: id) }
        try save(id, .symbol(name))
    }

    /// Decodes `file`, crops its centre square, and stores a fresh PNG copy. The original is not referenced again.
    public func setImage(from file: URL, for id: String) throws {
        let png = try Self.squarePNG(from: file)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try png.write(to: imageURL(for: id), options: .atomic)
        } catch {
            log.error("Writing a Local icon image failed: \(String(describing: error), privacy: .public)")
            throw LocalIconError.notSaved
        }
        try save(id, .image)
        revision += 1
    }

    /// Nil goes back to the default colours.
    public func setColor(_ color: IconColor?, for id: String) throws {
        var next = colors
        next[id] = color
        try write(entries, next)
    }

    /// Removes the Local icon, its stored image and its colour; the tile goes back to the Zipbox image or initials.
    public func remove(_ id: String) throws {
        guard entries[id] != nil || colors[id] != nil else { return }
        if entries[id] == .image { try removeFile(for: id) }
        var (icons, tints) = (entries, colors)
        icons[id] = nil
        tints[id] = nil
        try write(icons, tints)
    }

    /// Moves the New Box draft to the Box Zipbox just created.
    func adopt(draftFor id: String) throws {
        let (icon, color) = (entries[Self.draft], colors[Self.draft])
        guard icon != nil || color != nil else { return }
        if icon == .image {
            do {
                try? FileManager.default.removeItem(at: imageURL(for: id))
                try FileManager.default.moveItem(at: imageURL(for: Self.draft), to: imageURL(for: id))
            } catch {
                log.error("Moving the New Box image failed: \(String(describing: error), privacy: .public)")
                throw LocalIconError.notSaved
            }
            revision += 1
        }
        var (icons, tints) = (entries, colors)
        (icons[Self.draft], tints[Self.draft]) = (nil, nil)
        (icons[id], tints[id]) = (icon, color)
        try write(icons, tints)
    }

    private func removeFile(for id: String) throws {
        do {
            try FileManager.default.removeItem(at: imageURL(for: id))
        } catch CocoaError.fileNoSuchFile {
            // Already gone.
        } catch {
            log.error("Removing a Local icon image failed: \(String(describing: error), privacy: .public)")
            throw LocalIconError.notSaved
        }
        revision += 1
    }

    private struct Index: Codable {
        var icons: [String: LocalIcon]
        var colors: [String: IconColor]
    }

    private func save(_ id: String, _ icon: LocalIcon?) throws {
        var next = entries
        next[id] = icon
        try write(next, colors)
    }

    private func write(_ icons: [String: LocalIcon], _ tints: [String: IconColor]) throws {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(Index(icons: icons, colors: tints)).write(to: index, options: .atomic)
        } catch {
            log.error("Writing the Local icon index failed: \(String(describing: error), privacy: .public)")
            throw LocalIconError.notSaved
        }
        (entries, colors) = (icons, tints)
    }

    static func squarePNG(from file: URL) throws -> Data {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maxFileBytes else { throw LocalIconError.tooLarge }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
        else { throw LocalIconError.notAnImage }
        guard width * height <= maxPixels else { throw LocalIconError.tooLarge }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side * 4,
        ]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw LocalIconError.notAnImage
        }
        let edge = min(decoded.width, decoded.height)
        let crop = CGRect(x: (decoded.width - edge) / 2, y: (decoded.height - edge) / 2, width: edge, height: edge)
        guard let square = decoded.cropping(to: crop),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw LocalIconError.notAnImage }
        context.interpolationQuality = .high
        context.draw(square, in: CGRect(x: 0, y: 0, width: side, height: side))
        let out = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)
        else { throw LocalIconError.notAnImage }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw LocalIconError.notAnImage }
        return out as Data
    }
}

extension Box {
    /// The first letter of each hyphen-separated part, at most two; a one-part Name gives its first two letters.
    public var initials: String {
        let parts = displayName.split(separator: "-")
        let letters = parts.count > 1 ? parts.prefix(2).compactMap(\.first).map(String.init).joined() : String(parts.first?.prefix(2) ?? "")
        return letters.uppercased()
    }

    /// The Box's image in the Zipbox web app. A relative path is resolved against zipbox.ai; anything not https
    /// on zipbox.ai or one of its subdomains is ignored, so a Box cannot make XYZ fetch from another host.
    public var zipboxImageURL: URL? {
        guard let imageUrl, let url = URL(string: imageUrl, relativeTo: URL(string: "https://zipbox.ai")!)?.absoluteURL,
              url.scheme == "https", let host = url.host()?.lowercased(), host == "zipbox.ai" || host.hasSuffix(".zipbox.ai")
        else { return nil }
        return url
    }
}

/// A Box's Zipbox image, fetched through `HTTPTransport.session` like every other request, so nothing reaches a disk cache.
public enum ZipboxImage {
    /// The largest image body XYZ reads; a longer one is dropped before it is decoded.
    public static let maxBytes = 1 << 20

    /// The image at `url` as a tile-sized bitmap, or nil on any failure: the tile then keeps its initials.
    public static func load(_ url: URL) async -> CGImage? {
        let log = Logger(subsystem: bundleIdentifier, category: "ZipboxImage")
        do {
            let (bytes, response) = try await HTTPTransport.session.bytes(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                log.error("Box image answered \((response as? HTTPURLResponse)?.statusCode ?? 0)")
                return nil
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maxBytes else {
                    log.error("Box image is over \(maxBytes) bytes")
                    return nil
                }
                data.append(byte)
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: LocalIcons.side,
            ]
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else {
                log.error("Box image could not be decoded")
                return nil
            }
            return image
        } catch {
            log.error("Box image failed: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
    }
}
