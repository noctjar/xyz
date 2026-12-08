import Foundation

/// What a Send contains, worked out from file metadata alone: no file contents are read while planning.
/// Paths are relative to the Destination ("site/sub/a.txt"), written exactly as the file system returned them.
public struct SendPlan: Equatable, Sendable {
    /// The largest archive, headers and end-of-archive blocks included, that one Box request accepts.
    public static let archiveLimit: Int64 = 134_217_728

    /// Every entry walked, in walk order, including flagged and left-out ones.
    public let allItems: [SendItem]
    /// The top-level item names, as the Destination will receive them, in walk order.
    public let allTopLevel: [String]
    /// The topmost flagged item of each flagged subtree, with its recursive size.
    public let flagged: [FlaggedItem]
    /// Paths the person chose to leave out; each removes its whole subtree.
    public let leftOut: Set<String>
    let walkErrors: [SendItemError]

    /// Plans a Send of the chosen files and folders.
    public init(_ urls: [URL]) {
        var walker = Walker()
        let roots = urls.map { url in
            let source = url.standardizedFileURL.path(percentEncoded: false)
            return (source: source, name: Self.storedName(source) ?? url.lastPathComponent)
        }
        for root in roots.sorted(by: { Self.walkOrder($0.name, $1.name) }) {
            walker.walk(root.source, path: root.name, underFlag: false)
        }
        allItems = walker.items
        allTopLevel = walker.items.filter { !$0.path.contains("/") }.map(\.path)
        flagged = walker.items.compactMap { item in item.flag.map { FlaggedItem(path: item.path, category: $0, size: item.size) } }
        walkErrors = walker.errors
        leftOut = []
    }

    private init(_ plan: SendPlan, leftOut: Set<String>) {
        allItems = plan.allItems
        allTopLevel = plan.allTopLevel
        flagged = plan.flagged
        walkErrors = plan.walkErrors
        self.leftOut = leftOut
    }

    /// The same plan with these paths (and everything under them) left out. Replaces any earlier set.
    public func leavingOut(_ paths: Set<String>) -> SendPlan { SendPlan(self, leftOut: paths) }

    public func isLeftOut(_ path: String) -> Bool {
        guard !leftOut.isEmpty else { return false }
        var prefix = Substring("")
        for part in path.split(separator: "/", omittingEmptySubsequences: false) {
            prefix = prefix.isEmpty ? part : Substring("\(prefix)/\(part)")
            if leftOut.contains(String(prefix)) { return true }
        }
        return false
    }

    /// The entries that will be sent, in walk order.
    public var items: [SendItem] { allItems.filter { !isLeftOut($0.path) } }
    public var topLevel: [String] { allTopLevel.filter { !isLeftOut($0) } }
    public var count: Int { items.count }
    /// Bytes of file contents that will be sent.
    public var totalBytes: Int64 { items.reduce(0) { $0 + ($1.kind == .file ? $1.size : 0) } }
    /// Read errors and skipped sockets or fifos, outside left-out subtrees.
    public var errors: [SendItemError] { walkErrors.filter { !isLeftOut($0.path) } }

    /// Symlinks that will not resolve on the Box: absolute targets, and relative ones that leave what is sent.
    public var outsideLinks: [SendItem] {
        let tops = Set(topLevel)
        return items.filter { $0.kind == .symlink && !resolvesInside($0, tops: tops) }
    }

    private func resolvesInside(_ link: SendItem, tops: Set<String>) -> Bool {
        guard let target = link.linkTarget, !target.hasPrefix("/") else { return false }
        var parts = link.path.split(separator: "/").dropLast().map(String.init)
        for part in target.split(separator: "/") where part != "." {
            if part == ".." {
                guard !parts.isEmpty else { return false }
                parts.removeLast()
            } else {
                parts.append(String(part))
            }
        }
        guard let first = parts.first, tops.contains(first) else { return false }
        return !isLeftOut(parts.joined(separator: "/"))
    }

    /// Files too large to fit one archive on their own. They are not packed; everything else still is.
    public func tooLarge(limit: Int64 = archiveLimit) -> [TooLargeFile] {
        items.filter { $0.kind == .file && Self.cost($0) + Tar.endBytes > limit }
            .map { TooLargeFile(path: $0.path, size: $0.size, limit: limit) }
    }

    /// The included entries packed greedily, in walk order, into archives of at most `limit` bytes. A file is
    /// never split; files listed by `tooLarge(limit:)` are left out of every archive.
    public func archives(limit: Int64 = archiveLimit) -> [SendArchive] {
        var archives: [SendArchive] = []
        var current: [SendItem] = []
        var bytes = Tar.endBytes
        for item in items {
            let cost = Self.cost(item)
            if cost + Tar.endBytes > limit { continue }
            if bytes + cost > limit {
                archives.append(SendArchive(entries: current, byteCount: bytes, completes: []))
                current = []
                bytes = Tar.endBytes
            }
            current.append(item)
            bytes += cost
        }
        if !current.isEmpty { archives.append(SendArchive(entries: current, byteCount: bytes, completes: []))}
        var last: [String: Int] = [:]
        for (index, archive) in archives.enumerated() {
            for entry in archive.entries { last[entry.topLevel] = index }
        }
        return archives.enumerated().map { index, archive in
            SendArchive(entries: archive.entries, byteCount: archive.byteCount,
                        completes: topLevel.filter { last[$0] == index })
        }
    }

    static func cost(_ item: SendItem) -> Int64 {
        let data = item.kind == .file ? item.size : 0
        return Int64(Tar.header(for: item).count) + data + Tar.padding(data)
    }

    static func walkOrder(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }

    /// The item's name as stored on disk. Foundation's file URLs decompose their path, so the URL's own last
    /// component can be NFD where the disk holds NFC. Needs no read access to the parent folder.
    static func storedName(_ path: String) -> String? {
        var request = attrlist(bitmapcount: u_short(ATTR_BIT_MAP_COUNT), reserved: 0,
                               commonattr: attrgroup_t(bitPattern: ATTR_CMN_NAME), volattr: 0, dirattr: 0, fileattr: 0,
                               forkattr: 0)
        var buffer = [UInt8](repeating: 0, count: 12 + 4 * Int(NAME_MAX))
        guard getattrlist(path, &request, &buffer, buffer.count, UInt32(FSOPT_NOFOLLOW)) == 0 else { return nil }
        // A u_int32 total length, then an attrreference_t whose offset counts from the reference itself.
        let (offset, length) = buffer.withUnsafeBytes {
            (Int($0.loadUnaligned(fromByteOffset: 4, as: Int32.self)), Int($0.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
        }
        let start = 4 + offset
        guard length > 1, start + length <= buffer.count else { return nil }
        return String(decoding: buffer[start..<(start + length - 1)], as: UTF8.self)
    }
}

/// One entry of a Send.
public struct SendItem: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case file, directory, symlink }

    /// Path relative to the Destination, starting with the top-level item name.
    public let path: String
    /// The file system path it is read from.
    public let source: String
    public let kind: Kind
    /// File size; for a folder, the recursive size of the files under it; 0 for a symlink.
    public internal(set) var size: Int64
    /// Permission bits, including setuid, setgid and sticky.
    public let mode: UInt16
    public let modified: Int64
    /// The literal target of a symlink.
    public let linkTarget: String?
    /// Set on the topmost item of a flagged subtree only.
    public let flag: FlagCategory?

    public var topLevel: String { String(path.prefix { $0 != "/" }) }
    /// The path in Unicode NFC, for comparing with names on the Box. Never used for writing.
    public var normalizedPath: String { path.precomposedStringWithCanonicalMapping }
}

public enum FlagCategory: Equatable, Sendable {
    case dependencies, versionControl, `private`

    static let dependencyNames: Set<String> = [
        "node_modules", "bower_components", ".venv", "venv", "__pycache__", ".tox", ".mypy_cache", ".pytest_cache",
        ".ruff_cache", "target", "vendor", ".bundle", "Pods", ".build", "DerivedData", ".gradle", "build", "dist", "out",
        ".next", ".nuxt", ".svelte-kit", ".turbo", ".parcel-cache", "deps", "_build", ".dart_tool", ".terraform",
        "elm-stuff", ".stack-work",
    ]
    static let versionControlNames: Set<String> = [".git", ".hg", ".svn"]
    static let privateNames: Set<String> = [
        ".env", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", ".ssh", ".aws", ".gnupg", ".netrc",
    ]
    static let privateSuffixes = [".pem", ".key", ".p12", ".pfx"]

    /// Dependency and build output names are flagged only as folders: a file named `build` is not build output.
    static func of(name: String, isDirectory: Bool) -> FlagCategory? {
        if isDirectory && dependencyNames.contains(name) { return .dependencies }
        if versionControlNames.contains(name) { return .versionControl }
        if privateNames.contains(name) || name.hasPrefix(".env.") || privateSuffixes.contains(where: name.hasSuffix) {
            return .private
        }
        return nil
    }
}

public struct FlaggedItem: Equatable, Sendable {
    public let path: String
    public let category: FlagCategory
    public let size: Int64
}

public struct TooLargeFile: Equatable, Sendable {
    public let path: String
    public let size: Int64
    public let limit: Int64
}

/// A problem with one item, found while planning or while producing an archive.
public struct SendItemError: Error, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        /// The system refused the read (the sandbox, or permissions).
        case denied
        /// The item was there when planned and is gone now.
        case vanished
        /// The file's size or type changed after it was planned; the archive holding it is not produced.
        case changed
        /// A socket, fifo or device: never sent.
        case notAFileOrFolder
        /// Any other system error, with its errno.
        case unreadable(Int32)
    }

    public let path: String
    public let reason: Reason

    init(path: String, errno code: Int32) {
        self.path = path
        switch code {
        case EACCES, EPERM: reason = .denied
        case ENOENT, ENOTDIR: reason = .vanished
        default: reason = .unreadable(code)
        }
    }

    init(path: String, reason: Reason) {
        self.path = path
        self.reason = reason
    }
}

/// Depth-first walk that never follows symlinks and lists each folder in name order.
private struct Walker {
    var items: [SendItem] = []
    var errors: [SendItemError] = []

    /// Returns the bytes of files at and under `source`.
    @discardableResult
    mutating func walk(_ source: String, path: String, underFlag: Bool) -> Int64 {
        let name = (path as NSString).lastPathComponent
        if name == ".DS_Store" { return 0 }
        var st = stat()
        guard lstat(source, &st) == 0 else {
            errors.append(SendItemError(path: path, errno: errno))
            return 0
        }
        let kind: SendItem.Kind
        var target: String?
        switch st.st_mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .directory
        case S_IFLNK:
            kind = .symlink
            guard let link = Self.readLink(source, size: Int(st.st_size)) else {
                errors.append(SendItemError(path: path, errno: errno))
                return 0
            }
            target = link
        default:
            errors.append(SendItemError(path: path, reason: .notAFileOrFolder))
            return 0
        }
        // A file the sandbox or its permissions will not let us read is named now, not when the Send reaches it.
        if kind == .file, access(source, R_OK) != 0 {
            errors.append(SendItemError(path: path, errno: errno))
            return 0
        }
        let flag = underFlag ? nil : FlagCategory.of(name: name, isDirectory: kind == .directory)
        let index = items.count
        items.append(SendItem(path: path, source: source, kind: kind, size: kind == .file ? Int64(st.st_size) : 0,
                              mode: UInt16(st.st_mode & 0o7777), modified: Int64(st.st_mtimespec.tv_sec),
                              linkTarget: target, flag: flag))
        guard kind == .directory else { return items[index].size }
        guard let names = Self.list(source) else {
            errors.append(SendItemError(path: path, errno: errno))
            return 0
        }
        var total: Int64 = 0
        for child in names {
            total += walk(source + "/" + child, path: path + "/" + child, underFlag: underFlag || flag != nil)
        }
        items[index].size = total
        return total
    }

    static func readLink(_ source: String, size: Int) -> String? {
        var buffer = [UInt8](repeating: 0, count: max(size, Int(PATH_MAX)))
        let count = buffer.withUnsafeMutableBufferPointer { readlink(source, $0.baseAddress, $0.count) }
        guard count >= 0 else { return nil }
        return String(decoding: buffer[..<count], as: UTF8.self)
    }

    /// Names in the folder, sorted by their bytes; nil with errno set when it cannot be listed.
    static func list(_ source: String) -> [String]? {
        guard let dir = opendir(source) else { return nil }
        defer { closedir(dir) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(dir) else { break }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
            if name != "." && name != ".." { names.append(name) }
        }
        guard errno == 0 else { return nil }
        return names.sorted(by: SendPlan.walkOrder)
    }
}
