import CryptoKit
import Foundation
import Testing
@testable import XYZKit

/// Planning and packing a Send, checked against real files in a temp folder and unpacked with /usr/bin/tar.
@Suite("Send plan and archives")
struct SendTests {
    let temp = TempFolder()

    // MARK: Plan

    @Test func planListsEveryItemWithKindAndSizeAndNeverDSStore() throws {
        let site = temp.url("src/site")
        try temp.write("src/site/a.txt", Data(count: 10))
        try temp.write("src/site/sub/b.txt", Data(count: 30))
        try temp.write("src/site/.DS_Store", Data(count: 5))
        try temp.write("src/site/sub/.DS_Store", Data(count: 5))
        try temp.write("src/one.txt", Data(count: 7))
        try temp.link("src/site/l", to: "a.txt")

        let plan = SendPlan([temp.url("src/one.txt"), site])
        #expect(plan.items.map(\.path) == ["one.txt", "site", "site/a.txt", "site/l", "site/sub", "site/sub/b.txt"])
        #expect(plan.items.map(\.kind) == [.file, .directory, .file, .symlink, .directory, .file])
        #expect(plan.items.map(\.size) == [7, 40, 10, 0, 30, 30])
        #expect(plan.topLevel == ["one.txt", "site"])
        #expect(plan.count == 6)
        #expect(plan.totalBytes == 47)
        #expect(plan.errors.isEmpty)
        let archive = try #require(plan.archives().first)
        #expect(!archive.entries.contains { $0.path.hasSuffix(".DS_Store") })
    }

    @Test func flaggedItemsAreReportedOnceWithSizeAndCategory() throws {
        try temp.write("p/node_modules/pkg/index.js", Data(count: 100))
        try temp.write("p/node_modules/pkg/.git/HEAD", Data(count: 20))
        try temp.write("p/.git/config", Data(count: 50))
        try temp.write("p/.env", Data(count: 3))
        try temp.write("p/.env.local", Data(count: 4))
        try temp.write("p/certs/server.pem", Data(count: 6))
        try temp.write("p/deep/er/.ssh/id_ed25519", Data(count: 8))
        try temp.write("p/build", Data(count: 9))  // a file named build is not build output
        try temp.write("p/src/target/out.o", Data(count: 11))
        try temp.write("p/src/main.swift", Data(count: 12))

        let plan = SendPlan([temp.url("p")])
        let flagged = plan.flagged.map { "\($0.path) \($0.category) \($0.size)" }
        #expect(flagged == [
            "p/.env private 3", "p/.env.local private 4", "p/.git versionControl 50", "p/certs/server.pem private 6",
            "p/deep/er/.ssh private 8", "p/node_modules dependencies 120", "p/src/target dependencies 11",
        ])
    }

    @Test func leavingOutRemovesTheWholeSubtreeAndRecomputesTotals() throws {
        try temp.write("p/node_modules/pkg/index.js", Data(count: 100))
        try temp.write("p/node_modules/pkg/lib/a.js", Data(count: 50))
        try temp.write("p/node_modules2.txt", Data(count: 1))
        try temp.write("p/.env", Data(count: 3))
        try temp.write("p/main.swift", Data(count: 12))

        let full = SendPlan([temp.url("p")])
        #expect(full.totalBytes == 166)
        let plan = full.leavingOut(["p/node_modules", "p/.env"])
        #expect(plan.items.map(\.path) == ["p", "p/main.swift", "p/node_modules2.txt"])
        #expect(plan.count == 3)
        #expect(plan.totalBytes == 13)
        #expect(plan.flagged.count == 2)  // still listed, so the confirmation can offer them back
        let packed = try #require(plan.archives().first).entries.map(\.path)
        #expect(packed == ["p", "p/main.swift", "p/node_modules2.txt"])
        #expect(plan.leavingOut([]).totalBytes == 166)
    }

    @Test func symlinksPointingOutsideAreReportedAndKeptAsLinks() throws {
        try temp.write("a/sub/x.txt", Data(count: 1))
        try temp.write("b/y.txt", Data(count: 1))
        try temp.write("a/vendor/z.txt", Data(count: 1))
        try temp.link("a/inside", to: "sub/x.txt")
        try temp.link("a/sub/up-inside", to: "../sub/./x.txt")
        try temp.link("a/up-outside", to: "../outside.txt")
        try temp.link("a/absolute", to: "/etc/hosts")
        try temp.link("a/to-b", to: "../b/y.txt")
        try temp.link("a/to-vendor", to: "vendor/z.txt")
        try temp.link("a/to-destination", to: "..")

        let onlyA = SendPlan([temp.url("a")])
        #expect(onlyA.outsideLinks.map(\.path) == ["a/absolute", "a/to-b", "a/to-destination", "a/up-outside"])
        #expect(onlyA.items.filter { $0.kind == .symlink }.count == 7)
        let both = SendPlan([temp.url("a"), temp.url("b")])
        #expect(both.outsideLinks.map(\.path) == ["a/absolute", "a/to-destination", "a/up-outside"])
        let withoutVendor = both.leavingOut(["a/vendor"])
        #expect(withoutVendor.outsideLinks.map(\.path) == ["a/absolute", "a/to-destination", "a/to-vendor", "a/up-outside"])
        let link = try #require(both.items.first { $0.path == "a/up-outside" })
        #expect(link.linkTarget == "../outside.txt")
    }

    @Test func aFileThatCannotBeReadIsNamedWhenPlannedAndLeftOut() throws {
        try temp.write("p/locked.txt", Data(count: 1))
        try temp.write("p/ok.txt", Data(count: 1))
        try temp.chmod("p/locked.txt", 0o000)
        let plan = SendPlan([temp.url("p")])
        #expect(plan.errors == [SendItemError(path: "p/locked.txt", reason: .denied)])
        #expect(plan.items.map(\.path) == ["p", "p/ok.txt"])
    }

    @Test func unreadableFoldersAndSpecialFilesAreReportedPerItem() throws {
        try temp.write("p/locked/secret.txt", Data(count: 1))
        try temp.write("p/ok.txt", Data(count: 1))
        #expect(mkfifo(temp.url("p/pipe").path, 0o644) == 0)
        try temp.chmod("p/locked", 0o000)

        let plan = SendPlan([temp.url("p"), temp.url("gone")])
        #expect(plan.errors == [
            SendItemError(path: "gone", reason: .vanished),
            SendItemError(path: "p/locked", reason: .denied),
            SendItemError(path: "p/pipe", reason: .notAFileOrFolder),
        ])
        #expect(plan.items.map(\.path) == ["p", "p/locked", "p/ok.txt"])
        #expect(plan.leavingOut(["p/locked"]).errors.count == 2)
    }

    @Test func normalizedPathIsNFCButThePathIsKeptAsReturned() throws {
        let nfd = "nai\u{0308}ve.txt"
        try temp.write("p/" + nfd, Data(count: 1))
        let item = try #require(SendPlan([temp.url("p")]).items.last)
        #expect(Array(item.path.utf8) == Array(("p/" + nfd).utf8))
        #expect(Array(item.normalizedPath.utf8) == Array("p/na\u{00EF}ve.txt".utf8))
        // A chosen item keeps its name as stored on disk, although Foundation's URL decomposes it to NFD.
        let nfc = "caf\u{00E9}"
        #expect(mkdir(temp.root.path + "/" + nfc, 0o755) == 0)
        let root = SendPlan([temp.url(nfc)])
        #expect(root.topLevel.map { Array($0.utf8) } == [Array(nfc.utf8)])
    }

    // MARK: Archives

    /// Criterion 6, unpacked by macOS tar. bsdtar on APFS rewrites an NFC name as NFD when it extracts, so this
    /// one comparison matches names after NFC normalisation; `rawArchiveHoldsExactNamesAndNoMacOSExtras`
    /// checks the archive itself holds each name byte for byte.
    @Test func fidelitySetUnpacksToAnExactCopy() throws {
        try buildFidelitySet()
        let plan = SendPlan([temp.url("src/site")])
        let archives = plan.archives()
        #expect(archives.count == 1)
        let out = try temp.untar(try pull(archives[0]).data, into: "out")
        let source = try manifest(temp.url("src"), skipping: [".DS_Store", "outside-target.txt"])
        let arrived = try manifest(out)
        #expect(normalized(arrived) == normalized(source))
        #expect(source.count == plan.count)
        #expect(source["site/run.sh"]?.mode == 0o755 && source["site/secret.txt"]?.mode == 0o600)
        #expect(arrived["site/hard-link"]?.type == "f" && arrived["site/hard-link"]?.hash == source["site/run.sh"]?.hash)
        #expect(arrived["site/link-up-outside"]?.hash == "../outside-target.txt")
    }

    @Test func rawArchiveHoldsExactNamesAndNoMacOSExtras() throws {
        try buildFidelitySet()
        let data = try pull(try #require(SendPlan([temp.url("src/site")]).archives().first)).data
        let entries = try TarReader.entries(data)
        #expect(entries.allSatisfy { $0.magic == "ustar\u{0}00" && $0.uid == "0000000" && $0.gid == "0000000" })
        #expect(entries.allSatisfy { $0.uname.isEmpty && $0.gname.isEmpty })
        #expect(!entries.contains { ($0.path as NSString).lastPathComponent.hasPrefix("._") })
        #expect(!entries.contains { $0.path.hasSuffix(".DS_Store") })
        #expect(Set(entries.flatMap { $0.pax.keys }).isSubset(of: ["path", "linkpath"]))
        let paths = entries.map { Array($0.path.utf8) }
        #expect(paths.contains(Array("site/caf\u{00E9}-\u{65E5}\u{672C}\u{8A9E}.txt".utf8)))
        #expect(paths.contains(Array("site/nai\u{0308}ve-u\u{0308}.txt".utf8)))
        // Pax only where ustar cannot hold the value: non-ASCII names, a component over 100 bytes, over 256 bytes
        // (the deepest folders on the way to very-long.txt need it too).
        #expect(entries.filter { $0.type == "5" && !$0.pax.isEmpty }.allSatisfy { $0.path.utf8.count > 255 })
        let withPax = entries.filter { $0.type != "5" && !$0.pax.isEmpty }.map(\.path).sorted()
        #expect(withPax == [
            "site/caf\u{00E9}-\u{65E5}\u{672C}\u{8A9E}.txt", "site/nai\u{0308}ve-u\u{0308}.txt",
            "site/" + String(repeating: "deep/", count: 60) + "very-long.txt",
            "site/" + String(repeating: "n", count: 120) + ".txt",
        ].sorted())
        let split = try #require(entries.first { $0.path.hasPrefix("site/deep/deep") && $0.path.count < 200 && $0.type == "0" })
        #expect(split.pax.isEmpty && split.path.utf8.count > 100)
    }

    @Test func exactSizeIsKnownBeforehandAndEqualsTheBytesProduced() throws {
        try FileManager.default.createDirectory(at: temp.url("empty-dir"), withIntermediateDirectories: true)
        try temp.write("sizes/zero", Data())
        try temp.write("sizes/511", Data(count: 511))
        try temp.write("sizes/512", Data(count: 512))
        try temp.write("sizes/513", Data(count: 513))
        try temp.write("pax/" + String(repeating: "long/", count: 60) + "f\u{00E9}.bin", Data(count: 70_000))
        try temp.link("pax/link", to: String(repeating: "t", count: 150))
        for shape in ["empty-dir", "sizes", "pax"] {
            let archive = try #require(SendPlan([temp.url(shape)]).archives().first)
            for chunk in [1, 7, 512, 4096, 1 << 20] {
                let stream = archive.makeStream()
                var total = 0
                while true {
                    let bytes = try stream.read(maxLength: chunk)
                    if bytes.isEmpty { break }
                    total += bytes.count
                }
                #expect(Int64(total) == archive.byteCount, "\(shape) at \(chunk)")
                #expect(stream.bytesProduced == archive.byteCount)
            }
            #expect(archive.byteCount % 512 == 0)
            _ = try temp.untar(try pull(archive).data, into: "out-\(shape)")
        }
    }

    @Test func splittingPacksGreedilyNeverSplitsAndRefusesTheOversizedFile() throws {
        for (name, size) in [("a", 1000), ("b", 3000), ("c", 2000), ("d-too-big", 10_000), ("e", 500), ("f", 4000)] {
            try temp.write("src/s/\(name)", Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) }))
        }
        try temp.write("src/t.txt", Data(count: 100))
        let limit: Int64 = 8192
        let plan = SendPlan([temp.url("src/s"), temp.url("src/t.txt")])
        #expect(plan.tooLarge(limit: limit) == [TooLargeFile(path: "s/d-too-big", size: 10_000, limit: limit)])
        #expect(plan.tooLarge().isEmpty)
        let archives = plan.archives(limit: limit)
        #expect(archives.count > 1)
        let packed = archives.flatMap { $0.entries.map(\.path) }
        #expect(packed == plan.items.map(\.path).filter { $0 != "s/d-too-big" })
        for (index, archive) in archives.enumerated() {
            #expect(archive.byteCount <= limit)
            if index > 0, let first = archive.entries.first {
                #expect(archives[index - 1].byteCount + SendPlan.cost(first) > limit, "the previous archive had room")
            }
        }
        #expect(archives.flatMap(\.completes) == ["s", "t.txt"])
        let completesS = try #require(archives.firstIndex { $0.completes.contains("s") })
        #expect(!archives[(completesS + 1)...].contains { $0.entries.contains { $0.topLevel == "s" } })

        var union: [String: ManifestEntry] = [:]
        for (index, archive) in archives.enumerated() {
            let produced = try pull(archive).data
            #expect(Int64(produced.count) == archive.byteCount)
            let out = try temp.untar(produced, into: "out\(index)")
            union.merge(try manifest(out).filter { $0.value.type != "d" }) { a, _ in a }
        }
        let source = try manifest(temp.url("src"), skipping: ["d-too-big"]).filter { $0.value.type != "d" }
        #expect(union == source)
    }

    // MARK: Errors while producing

    @Test func aRefusedReadFailsTheArchiveWithThatItem() throws {
        try temp.write("p/a.txt", Data(count: 10))
        let archive = try #require(SendPlan([temp.url("p")]).archives().first)
        try temp.chmod("p/a.txt", 0o000)
        let stream = archive.makeStream()
        #expect(throws: SendItemError(path: "p/a.txt", reason: .denied)) { try drain(stream) }
        #expect(throws: SendItemError(path: "p/a.txt", reason: .denied)) { try stream.read(maxLength: 512) }
    }

    @Test func aVanishedFileFailsTheArchiveWithThatItem() throws {
        try temp.write("p/a.txt", Data(count: 10))
        let archive = try #require(SendPlan([temp.url("p")]).archives().first)
        try FileManager.default.removeItem(at: temp.url("p/a.txt"))
        #expect(throws: SendItemError(path: "p/a.txt", reason: .vanished)) { try drain(archive.makeStream()) }
    }

    @Test func aFileThatChangedSizeSincePlanningFailsBeforeItsHeader() throws {
        try temp.write("p/a.txt", Data(count: 10))
        try temp.write("p/b.txt", Data(count: 10))
        let archive = try #require(SendPlan([temp.url("p")]).archives().first)
        try temp.write("p/b.txt", Data(count: 11))
        let stream = archive.makeStream()
        var produced = Data()
        #expect(throws: SendItemError(path: "p/b.txt", reason: .changed)) {
            while true {
                let bytes = try stream.read(maxLength: 512)
                if bytes.isEmpty { break }
                produced += bytes
            }
        }
        #expect(produced.count == 3 * 512)  // p/, then a.txt's header and data; nothing of b.txt
    }

    // MARK: Streaming

    @Test func streamsInBoundedChunksAndReadsFilesIncrementally() throws {
        let size = 3 << 20
        try temp.write("p/big.bin", Data((0..<size).map { UInt8(truncatingIfNeeded: $0 >> 3) }))
        let archive = try #require(SendPlan([temp.url("p")]).archives().first)
        let chunk = 64 << 10
        let (_, sizes) = try pull(archive, chunk: chunk)
        #expect(sizes.max() == chunk)
        #expect(sizes.dropLast().allSatisfy { $0 == chunk })
        #expect(sizes.count == Int((archive.byteCount + Int64(chunk) - 1) / Int64(chunk)))
        #expect(try pull(archive, chunk: 100).sizes.max() == 100)  // smaller than one header block

        // The file is read as the stream reaches it, not up front: cutting it short mid-way is noticed.
        let stream = archive.makeStream()
        for _ in 0..<3 { _ = try stream.read(maxLength: chunk) }
        #expect(stream.bytesProduced == Int64(3 * chunk))
        #expect(truncate(temp.url("p/big.bin").path, 100_000) == 0)
        #expect(throws: SendItemError(path: "p/big.bin", reason: .changed)) { try drain(stream) }
    }

    // MARK: Fixtures and helpers

    func buildFidelitySet() throws {
        let s = "src/site/"
        try temp.write(s + "run.sh", Data("#!/bin/sh\necho hi\n".utf8), mode: 0o755)
        try temp.write(s + "secret.txt", Data("only me\n".utf8), mode: 0o600)
        try temp.write(s + "sub/a.txt", Data("a\n".utf8))
        try temp.write("src/outside-target.txt", Data("out\n".utf8))
        try temp.link(s + "link-inside", to: "sub/a.txt")
        try temp.link(s + "link-up-outside", to: "../outside-target.txt")
        try temp.link(s + "link-to-dir", to: "sub")
        try FileManager.default.createDirectory(at: temp.url(s + "empty-dir"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: temp.url(s + "private-dir"), withIntermediateDirectories: true)
        try temp.chmod(s + "private-dir", 0o700)
        try temp.write(s + ".hidden", Data("hidden\n".utf8))
        try temp.write(s + "name with spaces.txt", Data("spaces\n".utf8))
        try temp.write(s + "caf\u{00E9}-\u{65E5}\u{672C}\u{8A9E}.txt", Data("nfc\n".utf8))
        try temp.write(s + "nai\u{0308}ve-u\u{0308}.txt", Data("nfd\n".utf8))
        try temp.write(s + "-dash-start.txt", Data("dash\n".utf8))
        try temp.write(s + String(repeating: "deep/", count: 30) + "split.txt", Data("ustar prefix\n".utf8))
        try temp.write(s + String(repeating: "deep/", count: 60) + "very-long.txt", Data("pax path\n".utf8))
        try temp.write(s + String(repeating: "n", count: 120) + ".txt", Data("long name\n".utf8))
        try temp.write(s + ".DS_Store", Data("never\n".utf8))
        #expect(link(temp.url(s + "run.sh").path, temp.url(s + "hard-link").path) == 0)
        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-w", "com.example.note", "hello", temp.url(s + "secret.txt").path]
        try xattr.run()
        xattr.waitUntilExit()
        #expect(xattr.terminationStatus == 0)
    }

    func pull(_ archive: SendArchive, chunk: Int = 65_536) throws -> (data: Data, sizes: [Int]) {
        let stream = archive.makeStream()
        var data = Data()
        var sizes: [Int] = []
        while true {
            let bytes = try stream.read(maxLength: chunk)
            if bytes.isEmpty { return (data, sizes) }
            data += bytes
            sizes.append(bytes.count)
        }
    }

    func drain(_ stream: ArchiveStream) throws {
        while try !stream.read(maxLength: 4096).isEmpty {}
    }

    func normalized(_ m: [String: ManifestEntry]) -> [String: ManifestEntry] {
        Dictionary(uniqueKeysWithValues: m.map { ($0.key.precomposedStringWithCanonicalMapping, $0.value) })
    }
}

struct ManifestEntry: Equatable {
    var type: String
    var mode: Int?
    var size: Int?
    /// sha256 of a file, or the target of a symlink.
    var hash: String?
}

/// Path to type, mode, size and checksum for everything under `root`, without following symlinks.
func manifest(_ root: URL, skipping: Set<String> = []) throws -> [String: ManifestEntry] {
    var out: [String: ManifestEntry] = [:]
    func visit(_ url: URL, _ rel: String) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { throw POSIXError(.init(rawValue: errno)!) }
        let mode = Int(st.st_mode & 0o7777)
        switch st.st_mode & S_IFMT {
        case S_IFLNK:
            out[rel] = ManifestEntry(type: "l", hash: try FileManager.default.destinationOfSymbolicLink(atPath: url.path))
        case S_IFDIR:
            out[rel] = ManifestEntry(type: "d", mode: mode)
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path) where !skipping.contains(name) {
                try visit(url.appending(path: name), rel + "/" + name)
            }
        default:
            let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
            out[rel] = ManifestEntry(type: "f", mode: mode, size: Int(st.st_size), hash: digest)
        }
    }
    for name in try FileManager.default.contentsOfDirectory(atPath: root.path) where !skipping.contains(name) {
        try visit(root.appending(path: name), name)
    }
    return out
}

/// A temp folder removed when the test ends, permissions restored first.
final class TempFolder: @unchecked Sendable {
    let root = FileManager.default.temporaryDirectory.appending(path: "xyz-send-\(UUID().uuidString)")

    init() { try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }

    deinit {
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["-R", "u+rwX", root.path]
        try? chmod.run()
        chmod.waitUntilExit()
        try? FileManager.default.removeItem(at: root)
    }

    func url(_ rel: String) -> URL { root.appending(path: rel) }

    func write(_ rel: String, _ data: Data, mode: Int? = nil) throws {
        let file = url(rel)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // POSIX, not Data.write: Foundation's file APIs decompose names, and the NFC fixture must stay NFC.
        let fd = open(root.path + "/" + rel, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno)!) }
        defer { close(fd) }
        guard data.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) == data.count else {
            throw POSIXError(.EIO)
        }
        if let mode { try chmod(rel, mode) }
    }

    func link(_ rel: String, to target: String) throws {
        try FileManager.default.createDirectory(at: url(rel).deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: url(rel).path, withDestinationPath: target)
    }

    func chmod(_ rel: String, _ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url(rel).path)
    }

    /// Unpacks with the system tar, keeping modes, into a new folder; returns it.
    func untar(_ archive: Data, into rel: String) throws -> URL {
        let out = url(rel)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let file = url(rel + ".tar")
        try archive.write(to: file)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-x", "-p", "-f", file.path, "-C", out.path]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0, "tar failed for \(rel)")
        return out
    }
}

/// Just enough of a tar reader to inspect headers and pax records.
enum TarReader {
    struct Entry {
        var path: String
        var type: String
        var magic: String
        var uid: String
        var gid: String
        var uname: String
        var gname: String
        var pax: [String: String]
    }

    static func entries(_ data: Data) throws -> [Entry] {
        let bytes = [UInt8](data)
        var out: [Entry] = []
        var offset = 0
        var pax: [String: String] = [:]
        func field(_ start: Int, _ length: Int) -> String {
            let slice = bytes[(offset + start)..<(offset + start + length)]
            return String(decoding: slice.prefix { $0 != 0 }, as: UTF8.self)
        }
        while offset + 512 <= bytes.count {
            if bytes[offset..<(offset + 512)].allSatisfy({ $0 == 0 }) { break }
            let size = Int(field(124, 12), radix: 8) ?? 0
            let type = field(156, 1)
            let body = Array(bytes[(offset + 512)..<(offset + 512 + size)])
            if type == "x" {
                for line in String(decoding: body, as: UTF8.self).split(separator: "\n") {
                    let record = line.drop { $0 != " " }.dropFirst()
                    let parts = record.split(separator: "=", maxSplits: 1)
                    pax[String(parts[0])] = String(parts[1])
                }
            } else {
                let prefix = field(345, 155)
                let name = prefix.isEmpty ? field(0, 100) : prefix + "/" + field(0, 100)
                let path = pax["path"] ?? name
                out.append(Entry(path: path.hasSuffix("/") ? String(path.dropLast()) : path, type: type,
                                 magic: field(257, 6) + "\u{0}" + field(263, 2), uid: field(108, 8), gid: field(116, 8),
                                 uname: field(265, 32), gname: field(297, 32), pax: pax))
                pax = [:]
            }
            offset += 512 + size + (512 - size % 512) % 512
        }
        return out
    }
}
