import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import XYZKit

/// Box tiles and Local icons, driven the way the picker and the tiles would.
@MainActor
@Suite("Box icons and Local icons", .timeLimit(.minutes(1)))
final class IconTests {
    let fake = FakeTransport()
    let sleepGate = Gate()
    let folder = FileManager.default.temporaryDirectory.appending(path: "XYZIconTests-\(UUID().uuidString)")

    deinit { try? FileManager.default.removeItem(at: folder) }

    func connectedStore() async throws -> BoxStore {
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let gate = sleepGate
        let store = BoxStore(client: ZipboxClient(transport: fake.transport), keyStore: InMemoryKeyStore(key: "zb_test_saved"),
                             sleep: { _ in try await gate.wait() })
        store.icons = LocalIcons(folder: folder)
        store.start()
        try await eventually { sleepGate.waits == 1 }
        return store
    }

    static func box(name: String?, imageUrl: String? = nil) throws -> Box {
        var json: [String: Any] = ["id": "sbx_9", "phase": "running"]
        json["name"] = name
        json["imageUrl"] = imageUrl
        return try JSONDecoder().decode(Box.self, from: JSONSerialization.data(withJSONObject: json))
    }

    /// A real PNG of the given size in the test folder, named like a user's file.
    func png(width: Int, height: Int) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let url = folder.appending(path: "My Holiday Photo.png")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    func pixelSize(_ url: URL) throws -> (Int, Int) {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return (image.width, image.height)
    }

    // MARK: Initials and precedence

    @Test(arguments: [
        ("my-agent", "MA"), ("grub", "GR"), ("demo-day-two", "DD"), ("a", "A"), ("x1-9z", "X9"),
    ])
    func initialsFollowTheSpecRule(name: String, initials: String) throws {
        #expect(try Self.box(name: name).initials == initials)
    }

    @Test func aBoxWithNoNameUsesItsId() throws {
        #expect(try Self.box(name: nil).initials == "SB")
    }

    @Test(arguments: [
        ("/images/boxes/a.png", "https://zipbox.ai/images/boxes/a.png"),
        ("https://img.zipbox.ai/a.png", "https://img.zipbox.ai/a.png"),
        ("https://ZIPBOX.ai/a.png", "https://ZIPBOX.ai/a.png"),
        ("http://zipbox.ai/a.png", nil),
        ("https://cdn.example.com/a.png", nil),
        ("https://evilzipbox.ai/a.png", nil),
        ("https://zipbox.ai.evil.example/a.png", nil),
        ("https://zipbox.ai@evil.example/a.png", nil),
        ("//evil.example/a.png", nil),
        ("file:///etc/passwd", nil),
        ("javascript:alert(1)", nil),
    ] as [(String, String?)])
    func zipboxImagesLoadOnlyFromZipboxOverHttps(raw: String, expected: String?) throws {
        #expect(try Self.box(name: "grub", imageUrl: raw).zipboxImageURL?.absoluteString == expected)
    }

    /// The tile fetches only a `.zipboxImage`, so an image on another host is never fetched.
    @Test func anImageOnAnotherHostFallsBackToInitials() throws {
        let icons = LocalIcons(folder: folder)
        #expect(icons.picture(for: try Self.box(name: "my-agent", imageUrl: "https://evilzipbox.ai/a.png")) == .initials("MA"))
    }

    @Test func localIconBeatsZipboxImageWhichBeatsInitials() throws {
        let icons = LocalIcons(folder: folder)
        let withImage = try Self.box(name: "my-agent", imageUrl: "/images/a.png")
        let plain = try Self.box(name: "my-agent")
        let zipbox = BoxPicture.zipboxImage(URL(string: "https://zipbox.ai/images/a.png")!, initials: "MA")

        #expect(icons.picture(for: plain) == .initials("MA"))
        #expect(icons.picture(for: withImage) == zipbox)
        try icons.setSymbol("terminal", for: "sbx_9")
        #expect(icons.picture(for: withImage) == .symbol("terminal"))
        #expect(icons.picture(for: plain) == .symbol("terminal"))
        try icons.setImage(from: png(width: 40, height: 40), for: "sbx_9")
        #expect(icons.picture(for: withImage) == .localImage(icons.imageURL(for: "sbx_9")))
        try icons.remove("sbx_9")
        #expect(icons.picture(for: withImage) == zipbox)
        #expect(icons.picture(for: plain) == .initials("MA"))
    }

    @Test func theListFixtureCarriesTheZipboxImage() throws {
        let boxes = try JSONDecoder().decode([Box].self, from: Fixture.data("sandbox-list"))
        #expect(boxes.first?.zipboxImageURL?.absoluteString == "https://zipbox.ai/images/boxes/example.png")
    }

    // MARK: Symbol search

    func symbolFolder(availability: Any, restrictions: Any = ["airplay.audio": "Apple's AirPlay"]) throws -> URL {
        let resources = folder.appending(path: "CoreGlyphs")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        for (file, object) in [("name_availability.plist", availability), ("symbol_restrictions.strings", restrictions)] {
            try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
                .write(to: resources.appending(path: file))
        }
        return resources
    }

    @Test func symbolNamesAreReadFromTheSystemFileLeavingOutRestrictedSymbolsAndScriptVariants() throws {
        let symbols = ["terminal", "terminal.fill", "0.circle", "0.circle.ar", "0.circle.rtl", "cloud", "cloud.sun",
                       "airplay.audio", "character.ja"]
        let resources = try symbolFolder(availability: ["symbols": Dictionary(uniqueKeysWithValues: symbols.map { ($0, "2019") })])
        #expect(SymbolSearch.load(from: resources) == ["0.circle", "character.ja", "cloud", "cloud.sun", "terminal", "terminal.fill"])
    }

    @Test func missingMalformedOrOversizedSystemFilesGiveNoNames() throws {
        #expect(SymbolSearch.load(from: folder.appending(path: "absent")).isEmpty)
        let resources = try symbolFolder(availability: ["symbols": ["terminal": "2019"]])
        #expect(SymbolSearch.load(from: resources) == ["terminal"])
        try Data("not a plist".utf8).write(to: resources.appending(path: "symbol_restrictions.strings"))
        #expect(SymbolSearch.load(from: resources).isEmpty)
        _ = try symbolFolder(availability: ["symbols": ["terminal", "globe"]])
        #expect(SymbolSearch.load(from: resources).isEmpty)
        _ = try symbolFolder(availability: ["symbols": ["terminal": "2019"], "padding": Data(count: 4_000_001)])
        #expect(SymbolSearch.load(from: resources).isEmpty)
    }

    @Test func withNoNamesAnExactSymbolNameStillMatches() {
        #expect(SymbolSearch.search("Terminal", in: [], limit: 10) == ["terminal"])
        #expect(SymbolSearch.search("server.rack", in: [], limit: 10) == ["server.rack"])
        #expect(SymbolSearch.search("term", in: [], limit: 10).isEmpty)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: SymbolSearch.systemResources.appending(path: "name_availability.plist").path)))
    func thisMacsSystemFileHoldsTheSymbols() {
        #expect(SymbolSearch.names.count > 5000)
        #expect(SymbolSearch.names.contains("terminal"))
        #expect(!SymbolSearch.names.contains("xmark.icloud.fill"), "Apple product symbols are restricted")
        #expect(!SymbolSearch.names.contains("0.circle.ar"), "script variants are left out")
    }

    @Test func searchMatchesInOrderAndRanksPrefixThenSubstringThenSubsequence() {
        let names = ["server.rack", "apple.terminal", "terminal.fill", "terminal", "tray", "rectangle.and.text.magnifyingglass"]
        #expect(SymbolSearch.search("term", in: names, limit: 10, isDrawable: { _ in true })
            == ["terminal", "terminal.fill", "apple.terminal"])
        #expect(SymbolSearch.search("trml", in: names, limit: 10, isDrawable: { _ in true })
            == ["terminal", "terminal.fill", "apple.terminal"])
        #expect(SymbolSearch.search("Server Rack", in: names, limit: 10, isDrawable: { _ in true }) == ["server.rack"])
        #expect(SymbolSearch.search("term", in: names, limit: 1, isDrawable: { _ in true }) == ["terminal"])
        #expect(SymbolSearch.search("  ", in: names, limit: 10, isDrawable: { _ in true }).isEmpty)
    }

    @Test func searchShowsOnlySymbolsThisMacCanDraw() {
        let names = ["terminal", "terminal.not.a.real.symbol"]
        #expect(SymbolSearch.search("terminal", in: names, limit: 10) == ["terminal"])
        #expect(SymbolSearch.search("globe", limit: 3).first == "globe")
    }

    // MARK: Storing and removing

    @Test func chosenImageIsCroppedSquareAndStoredAsXYZsOwnCopy() throws {
        let icons = LocalIcons(folder: folder)
        let original = try png(width: 300, height: 120)
        try icons.setImage(from: original, for: "sbx_9")

        let stored = icons.imageURL(for: "sbx_9")
        #expect(icons.entries["sbx_9"] == .image)
        #expect(stored.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL)
        #expect(!stored.lastPathComponent.contains("Holiday") && !stored.lastPathComponent.contains("sbx_9"))
        let (width, height) = try pixelSize(stored)
        #expect(width == LocalIcons.side && height == LocalIcons.side)

        try FileManager.default.removeItem(at: original)
        #expect(LocalIcons(folder: folder).entries["sbx_9"] == .image, "kept across launches without the original")
        #expect(FileManager.default.fileExists(atPath: stored.path()))
    }

    @Test func aFileThatIsNotAnImageIsRefused() throws {
        let icons = LocalIcons(folder: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let text = folder.appending(path: "notes.png")
        try Data("not an image".utf8).write(to: text)
        #expect(throws: LocalIconError.notAnImage) { try icons.setImage(from: text, for: "sbx_9") }
        #expect(icons.entries.isEmpty)
    }

    @Test func aFileOverTheSizeBoundIsRefusedBeforeDecoding() throws {
        let icons = LocalIcons(folder: folder)
        let big = try png(width: 8, height: 8)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(LocalIcons.maxFileBytes + 1))
        try handle.close()
        #expect(throws: LocalIconError.tooLarge) { try icons.setImage(from: big, for: "sbx_9") }
        #expect(icons.entries.isEmpty)
    }

    @Test func removingALocalIconDeletesItsStoredImage() throws {
        let icons = LocalIcons(folder: folder)
        try icons.setImage(from: png(width: 50, height: 50), for: "sbx_9")
        try icons.remove("sbx_9")
        #expect(icons.entries["sbx_9"] == nil)
        #expect(!FileManager.default.fileExists(atPath: icons.imageURL(for: "sbx_9").path()))
        #expect(LocalIcons(folder: folder).entries.isEmpty)
    }

    @Test func aSymbolReplacesAStoredImage() throws {
        let icons = LocalIcons(folder: folder)
        try icons.setImage(from: png(width: 50, height: 50), for: "sbx_9")
        try icons.setSymbol("globe", for: "sbx_9")
        #expect(icons.entries["sbx_9"] == .symbol("globe"))
        #expect(!FileManager.default.fileExists(atPath: icons.imageURL(for: "sbx_9").path()))
    }

    // MARK: New Box and delete

    @Test func theNewBoxIconIsAttachedToTheCreatedBox() async throws {
        let store = try await connectedStore()
        fake.stub("POST /sandbox/identity/claim", fixture: "claim-created")
        store.newBox = NewBox(name: "staging-bot", tier: "s", mailbox: false)
        try store.icons.setImage(from: png(width: 64, height: 32), for: LocalIcons.draft)
        try store.icons.setColor(IconColor(rgb: 0x0D9488), for: LocalIcons.draft)
        #expect(await store.createBox())

        #expect(store.icons.entries["sbx_0100"] == .image)
        #expect(store.icons.colors["sbx_0100"] == IconColor(rgb: 0x0D9488))
        #expect(store.icons.entries[LocalIcons.draft] == nil)
        #expect(store.icons.colors[LocalIcons.draft] == nil)
        #expect(LocalIcons(folder: folder).colors == ["sbx_0100": IconColor(rgb: 0x0D9488)])
        #expect(FileManager.default.fileExists(atPath: store.icons.imageURL(for: "sbx_0100").path()))
        #expect(!FileManager.default.fileExists(atPath: store.icons.imageURL(for: LocalIcons.draft).path()))
    }

    @Test func aColourChosenOnNewBoxWithNoSymbolFollowsTheCreatedBox() async throws {
        let store = try await connectedStore()
        fake.stub("POST /sandbox/identity/claim", fixture: "claim-created")
        store.newBox = NewBox(name: "staging-bot", tier: "s", mailbox: false)
        try store.icons.setColor(IconColor(rgb: 0xDB2777), for: LocalIcons.draft)
        #expect(await store.createBox())

        #expect(store.icons.colors == ["sbx_0100": IconColor(rgb: 0xDB2777)])
        #expect(store.icons.entries.isEmpty)
    }

    @Test func deletingABoxFromXYZRemovesItsLocalIconOnceItIsGone() async throws {
        let store = try await connectedStore()
        try store.icons.setImage(from: png(width: 50, height: 50), for: "sbx_0001")
        try store.icons.setColor(IconColor(rgb: 0xBA1A1A), for: "sbx_0001")
        try store.icons.setSymbol("globe", for: "sbx_0002")
        try store.icons.setColor(IconColor(rgb: 0x0284C7), for: "sbx_0003")
        fake.stub("DELETE /sandbox/sbx_0001") { _ in (200, Data(#"{"success":true}"#.utf8)) }
        let deleting = ActionTests.box("sbx_0001", phase: "deleting", actions: [])
        fake.stub("GET /sandbox") { _ in (200, Data("[\(String(decoding: deleting, as: UTF8.self))]".utf8)) }
        #expect(await store.delete("sbx_0001", keepBackup: true))
        #expect(store.icons.entries["sbx_0001"] == .image, "kept while the Box is still deleting")

        fake.stub("GET /sandbox") { _ in (200, Data("[]".utf8)) }
        sleepGate.open()
        try await eventually { store.icons.entries["sbx_0001"] == nil }
        #expect(store.icons.colors == ["sbx_0003": IconColor(rgb: 0x0284C7)], "a colour-only Box not deleted keeps its colour")
        #expect(!FileManager.default.fileExists(atPath: store.icons.imageURL(for: "sbx_0001").path()))
        #expect(store.icons.entries["sbx_0002"] == .symbol("globe"), "a Box not deleted from XYZ keeps its icon")
    }

    @Test func noImageSymbolOrColourChoiceIsSentToZipbox() async throws {
        let store = try await connectedStore()
        fake.stub("POST /sandbox/identity/claim", fixture: "claim-created")
        fake.stub("DELETE /sandbox/sbx_0001") { _ in (200, Data(#"{"success":true}"#.utf8)) }
        try store.icons.setSymbol("tortoise.fill", for: LocalIcons.draft)
        try store.icons.setColor(IconColor(rgb: 0x0D9488), for: LocalIcons.draft)
        store.newBox = NewBox(name: "staging-bot", tier: "s", mailbox: false)
        #expect(await store.createBox())
        try store.icons.setImage(from: png(width: 50, height: 50), for: "sbx_0001")
        try store.icons.setColor(IconColor(rgb: 0xDB2777), for: "sbx_0001")
        #expect(store.icons.colors.count == 2)
        #expect(await store.delete("sbx_0001", keepBackup: true))

        #expect(!fake.requests.isEmpty)
        let stored = try Data(contentsOf: store.icons.imageURL(for: "sbx_0001"))
        for request in fake.requests {
            let sent = [request.url?.absoluteString ?? "", String(describing: request.allHTTPHeaderFields ?? [:])].joined()
                + String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            #expect(!sent.contains("tortoise"))
            #expect(!sent.lowercased().contains("0d9488") && !sent.lowercased().contains("db2777"))
            #expect(!sent.lowercased().contains("color") && !sent.lowercased().contains("colour"))
            #expect(!sent.lowercased().contains("icon") && !sent.lowercased().contains("image"))
            #expect(request.httpBody.map { $0.range(of: stored) == nil } ?? true)
        }
    }
}
