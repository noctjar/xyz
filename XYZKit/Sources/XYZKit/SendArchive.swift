import Foundation

/// One archive of a Send: ustar, with pax records only where ustar cannot hold a value.
public struct SendArchive: Equatable, Sendable {
    /// The entries it holds, in walk order.
    public let entries: [SendItem]
    /// The exact number of bytes `makeStream()` produces, known before the first byte.
    public let byteCount: Int64
    /// Top-level items whose last entry is in this archive: once it is unpacked, they have fully arrived.
    public let completes: [String]

    public func makeStream() -> ArchiveStream { ArchiveStream(self) }
}

/// Produces an archive's bytes in chunks the caller pulls. File contents are read only as their turn comes, so
/// memory stays at one chunk whatever the size of the Send. Not thread-safe: pull from one place at a time.
public final class ArchiveStream {
    public let byteCount: Int64
    public private(set) var bytesProduced: Int64 = 0

    private let entries: [SendItem]
    private var next = 0
    private var pending = Data()
    private var file: Int32 = -1
    private var fileEntry: SendItem?
    private var remaining: Int64 = 0
    private var ended = false
    private var failure: SendItemError?

    init(_ archive: SendArchive) {
        entries = archive.entries
        byteCount = archive.byteCount
    }

    deinit { closeFile() }

    /// The next bytes, at most `maxLength` of them; empty once the whole archive has been produced.
    /// Throws `SendItemError` when a file is refused, gone, or changed since planning; the archive is then
    /// incomplete and must be discarded, and every later call throws the same error.
    public func read(maxLength: Int) throws -> Data {
        if let failure { throw failure }
        precondition(maxLength > 0)
        var out = Data(capacity: maxLength)
        do {
            while out.count < maxLength {
                if !pending.isEmpty {
                    let take = min(pending.count, maxLength - out.count)
                    out.append(pending.prefix(take))
                    pending.removeFirst(take)
                } else if file >= 0 {
                    try readFile(into: &out, upTo: maxLength - out.count)
                } else if next < entries.count {
                    try begin(entries[next])
                    next += 1
                } else if !ended {
                    pending = Data(count: Int(Tar.endBytes))
                    ended = true
                } else {
                    break
                }
            }
        } catch let error as SendItemError {
            closeFile()
            failure = error
            throw error
        }
        bytesProduced += Int64(out.count)
        return out
    }

    /// Opens the entry's file before its header is queued, so a refused or changed file emits nothing.
    private func begin(_ entry: SendItem) throws {
        if entry.kind == .file && entry.size > 0 {
            let fd = open(entry.source, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else {
                throw errno == ELOOP ? SendItemError(path: entry.path, reason: .changed) : SendItemError(path: entry.path, errno: errno)
            }
            file = fd
            fileEntry = entry
            remaining = entry.size
            try checkUnchanged()
        }
        pending = Tar.header(for: entry)
    }

    private func readFile(into out: inout Data, upTo count: Int) throws {
        let want = Int(min(Int64(count), remaining))
        var buffer = [UInt8](repeating: 0, count: want)
        let got = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, want) }
        guard let entry = fileEntry else { return }
        if got < 0 { throw SendItemError(path: entry.path, errno: errno) }
        if got == 0 { throw SendItemError(path: entry.path, reason: .changed) }
        out.append(contentsOf: buffer[..<got])
        remaining -= Int64(got)
        if remaining == 0 {
            try checkUnchanged()
            closeFile()
            pending = Data(count: Int(Tar.padding(entry.size)))
        }
    }

    private func checkUnchanged() throws {
        guard let entry = fileEntry else { return }
        var st = stat()
        guard fstat(file, &st) == 0 else { throw SendItemError(path: entry.path, errno: errno) }
        guard st.st_mode & S_IFMT == S_IFREG, Int64(st.st_size) == entry.size else {
            throw SendItemError(path: entry.path, reason: .changed)
        }
    }

    private func closeFile() {
        if file >= 0 { close(file) }
        file = -1
        fileEntry = nil
    }
}

/// The ustar and pax encoding.
enum Tar {
    static let endBytes: Int64 = 1024
    static let maxOctal11: Int64 = 0o77777777777

    static func padding(_ count: Int64) -> Int64 { (512 - count % 512) % 512 }

    /// The header blocks for one entry: a pax extended header first when a value does not fit ustar.
    static func header(for item: SendItem) -> Data {
        let name = item.kind == .directory ? item.path + "/" : item.path
        let size = item.kind == .file ? item.size : 0
        let link = item.linkTarget ?? ""
        let split = ustarSplit(name)
        var pax: [(String, String)] = []
        if split == nil { pax.append(("path", name)) }
        if !isASCII(link) || link.utf8.count > 100 { pax.append(("linkpath", link)) }
        if size > maxOctal11 { pax.append(("size", String(size))) }
        if item.modified < 0 || item.modified > maxOctal11 { pax.append(("mtime", String(item.modified))) }

        var out = Data()
        if !pax.isEmpty {
            let records = Data(pax.map(record).joined().utf8)
            out += block(name: Array("././@PaxHeader".utf8), prefix: [], mode: 0o644, size: Int64(records.count),
                         modified: 0, type: UInt8(ascii: "x"), link: [])
            out += records + Data(count: Int(padding(Int64(records.count))))
        }
        let type: UInt8 = switch item.kind {
        case .file: UInt8(ascii: "0")
        case .symlink: UInt8(ascii: "2")
        case .directory: UInt8(ascii: "5")
        }
        let (prefix, short) = split ?? ([], fallback(name, max: 100))
        out += block(name: short, prefix: prefix, mode: Int64(item.mode), size: size > maxOctal11 ? 0 : size,
                     modified: (0...maxOctal11).contains(item.modified) ? item.modified : 0, type: type,
                     link: pax.contains { $0.0 == "linkpath" } ? fallback(link, max: 100) : Array(link.utf8))
        return out
    }

    static func isASCII(_ text: String) -> Bool { text.utf8.allSatisfy { $0 < 0x80 } }

    /// Splits an ASCII path into ustar's prefix (155 bytes) and name (100 bytes) at a slash; nil when it cannot.
    static func ustarSplit(_ path: String) -> ([UInt8], [UInt8])? {
        let bytes = Array(path.utf8)
        guard isASCII(path) else { return nil }
        if bytes.count <= 100 { return ([], bytes) }
        for (i, byte) in bytes.enumerated() where byte == UInt8(ascii: "/") {
            let rest = bytes.count - i - 1
            if rest > 100 { continue }
            guard i <= 155, rest > 0 else { return nil }
            return (Array(bytes[..<i]), Array(bytes[(i + 1)...]))
        }
        return nil
    }

    /// An ASCII stand-in for a header field whose real value is in a pax record.
    static func fallback(_ text: String, max: Int) -> [UInt8] {
        Array(text.utf8.map { $0 < 0x80 ? $0 : UInt8(ascii: "_") }.suffix(max))
    }

    /// One pax record, "<length> <key>=<value>\n", where the length counts itself.
    static func record(_ pair: (String, String)) -> String {
        let body = " \(pair.0)=\(pair.1)\n".utf8.count
        var length = body + 1
        while length != body + String(length).count { length = body + String(length).count }
        return "\(length) \(pair.0)=\(pair.1)\n"
    }

    static func block(name: [UInt8], prefix: [UInt8], mode: Int64, size: Int64, modified: Int64, type: UInt8,
                      link: [UInt8]) -> Data {
        var h = [UInt8](repeating: 0, count: 512)
        func put(_ bytes: [UInt8], _ offset: Int) { h.replaceSubrange(offset..<offset + bytes.count, with: bytes) }
        func octal(_ value: Int64, _ offset: Int, _ width: Int) {
            let digits = String(value, radix: 8)
            put(Array((String(repeating: "0", count: width - 1 - digits.count) + digits).utf8), offset)
        }
        put(name, 0)
        octal(mode, 100, 8)
        octal(0, 108, 8)  // uid
        octal(0, 116, 8)  // gid
        octal(size, 124, 12)
        octal(modified, 136, 12)
        put(Array("        ".utf8), 148)
        h[156] = type
        put(link, 157)
        put(Array("ustar\u{0}00".utf8), 257)
        // uname and gname (265, 297) stay empty.
        octal(0, 329, 8)
        octal(0, 337, 8)
        put(prefix, 345)
        let sum = h.reduce(0) { $0 + Int64($1) }
        octal(sum, 148, 7)  // six digits, then a NUL and a space
        h[154] = 0
        return Data(h)
    }
}
