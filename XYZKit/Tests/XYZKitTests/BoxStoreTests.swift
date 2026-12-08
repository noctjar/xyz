import Foundation
import Testing
@testable import XYZKit

@Suite("Decoding")
struct DecodingTests {
    @Test func decodesTheLiveListShapeWithUnknownFieldsAndValues() throws {
        let boxes = try JSONDecoder().decode([Box].self, from: Fixture.data("sandbox-list"))
        #expect(boxes.map(\.id) == ["sbx_0001", "sbx_0002", "sbx_0003", "sbx_0004", "sbx_0005", "sbx_0006"])
        #expect(boxes[0].name == "my-agent")
        #expect(boxes[0].phase == .running)
        #expect(boxes[3].phase.rawValue == "hibernating")
        #expect(boxes[3].phase.tone == .neutral)
        #expect(boxes[3].displayName == "sbx_0004")
    }

    @Test(arguments: [
        ("running", Phase.Tone.running),
        ("starting", .transit), ("stopping", .transit), ("resizing", .transit),
        ("forking", .transit), ("deleting", .transit),
        ("start_failed", .failed), ("delete_failed", .failed), ("pause_failed", .failed), ("resize_failed", .failed),
        ("paused", .paused),
        ("something_new", .neutral),
    ])
    func phasePillTone(raw: String, tone: Phase.Tone) {
        #expect(Phase(rawValue: raw).tone == tone)
    }

    @Test func mapsTheErrorEnvelope() {
        let error = ZipboxError(status: 401, body: Fixture.data("error-unauthorized"))
        #expect(error.code == "unauthorized")
        #expect(error.message == "Invalid API key.")
        #expect(error.retryable == false)
    }

    @Test func mapsAResponseWithoutAnEnvelope() {
        let error = ZipboxError(status: 502, body: Data("<html>bad gateway</html>".utf8))
        #expect(error.code == "http_502")
        #expect(error.message == "Zipbox answered with HTTP 502.")
    }
}

@MainActor
@Suite("Box store", .timeLimit(.minutes(1)))
struct BoxStoreTests {
    let fake = FakeTransport()
    let keys = InMemoryKeyStore()
    let sleepGate = Gate()

    func makeStore() -> BoxStore {
        let gate = sleepGate
        return BoxStore(client: ZipboxClient(transport: fake.transport), keyStore: keys, sleep: { _ in try await gate.wait() })
    }

    @Test func withNoKeySavedItStaysOnConnect() {
        let store = makeStore()
        store.start()
        #expect(store.connection == .disconnected(message: nil))
        #expect(fake.requests.isEmpty)
    }

    @Test func withASavedKeyItListsBoxesAndCountsRunningOnes() async throws {
        keys.key = "zb_test_saved"
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let store = makeStore()
        store.start()
        #expect(store.connection == .connected)
        try await eventually { !store.boxes.isEmpty }
        // The gone Box is dropped; the Box whose status is running but whose Phase is unknown is not counted.
        #expect(store.boxes.map(\.id) == ["sbx_0001", "sbx_0002", "sbx_0003", "sbx_0004", "sbx_0006"])
        #expect(store.runningCount == 2)
        #expect(fake.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer zb_test_saved")
    }

    @Test func savingAnAcceptedKeyStoresItAndConnects() async throws {
        fake.stub("GET /account/whoami", fixture: "whoami")
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let store = makeStore()
        await store.saveKey("  zb_test_new \n")
        #expect(fake.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer zb_test_new")
        #expect(keys.key == "zb_test_new")
        #expect(store.hasStoredKey)
        #expect(store.connection == .connected)
        try await eventually { store.boxes.count == 5 }
    }

    @Test func aRejectedKeyIsNotSavedOrConnected() async {
        fake.stub("GET /account/whoami", status: 401, fixture: "error-unauthorized")
        let store = makeStore()
        await store.saveKey("zb_test_wrong")
        #expect(store.connection == .disconnected(message: "Zipbox rejected this API key. Check it and try again."))
        #expect(keys.key == nil)
        #expect(fake.requestCount("GET /sandbox") == 0)
    }

    @Test func aKeyThatCannotBeCheckedIsNotSaved() async {
        fake.stub("GET /account/whoami") { _ in throw URLError(.notConnectedToInternet) }
        let store = makeStore()
        await store.saveKey("zb_test_offline")
        #expect(store.connection == .disconnected(message: "XYZ could not reach Zipbox to check the key."))
        #expect(keys.key == nil)
    }

    @Test func anEmptyKeyIsRefusedWithoutAsking() async {
        let store = makeStore()
        await store.saveKey("   ")
        #expect(store.connection == .disconnected(message: "Paste a Zipbox API key first."))
        #expect(fake.requests.isEmpty)
    }

    @Test func itRefreshesOnEveryTick() async throws {
        keys.key = "zb_test_saved"
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let store = makeStore()
        store.start()
        for tick in 1...3 {
            try await eventually { sleepGate.waits == tick }
            #expect(fake.requestCount("GET /sandbox") == tick)
            sleepGate.open()
        }
    }

    @Test func aSlowRequestNeverOverlapsTheNextOne() async throws {
        keys.key = "zb_test_saved"
        let slow = Gate()
        fake.stub("GET /sandbox") { _ in
            try await slow.wait()
            return (200, Fixture.data("sandbox-list"))
        }
        let store = makeStore()
        store.start()
        try await eventually { slow.waits == 1 }
        // Ticks that fire while the request is held must not start another one.
        sleepGate.open()
        try await Task.sleep(for: .milliseconds(20))
        #expect(fake.requestCount("GET /sandbox") == 1)
        #expect(sleepGate.waits == 0)
        slow.open()
        try await eventually { sleepGate.waits == 1 }
        sleepGate.open()
        try await eventually { slow.waits == 2 }
        slow.open()
        try await eventually { sleepGate.waits == 2 }
        #expect(fake.maxInFlight == 1)
    }

    @Test func runningCountFollowsTheLatestList() async throws {
        keys.key = "zb_test_saved"
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let store = makeStore()
        store.start()
        try await eventually { store.runningCount == 2 && sleepGate.waits == 1 }
        fake.stub("GET /sandbox") { _ in (200, Data(#"[{"id":"sbx_0002","name":"demo-day","phase":"paused"}]"#.utf8)) }
        sleepGate.open()
        try await eventually { store.boxes.count == 1 }
        #expect(store.runningCount == 0)
    }

    @Test func removingTheKeyDeletesItAndStopsPolling() async throws {
        keys.key = "zb_test_saved"
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let store = makeStore()
        store.start()
        try await eventually { sleepGate.waits == 1 }
        store.removeKey()
        #expect(keys.key == nil)
        #expect(store.connection == .disconnected(message: nil))
        #expect(store.boxes.isEmpty)
        sleepGate.open()
        try await Task.sleep(for: .milliseconds(20))
        #expect(fake.requestCount("GET /sandbox") == 1)
    }

    // MARK: Header title (XYZ-017)

    @Test(arguments: [
        ("pelican", "Pelican"), ("PELICAN", "Pelican"), ("@Pelican", "Pelican"),
        ("my-cool_user name", "My-Cool_User Name"), ("--a", "--A"),
        (nil, "XYZ"), ("", "XYZ"), ("@", "XYZ"),
    ] as [(String?, String)])
    func headerTitle(username: String?, title: String) {
        #expect(BoxStore.title(for: username) == title)
    }

    func whoami(_ username: String) -> FakeTransport.Handler {
        { _ in (200, Data(#"{"userId":"usr_example","username":"\#(username)"}"#.utf8)) }
    }

    @Test func savingAKeyShowsItsUsername() async {
        fake.stub("GET /account/whoami", handler: whoami("@made-up"))
        let store = makeStore()
        #expect(store.title == "XYZ")
        await store.saveKey("zb_test_new")
        #expect(store.title == "Made-Up")
        #expect(fake.requestCount("GET /account/whoami") == 1)
    }

    @Test func launchingWithASavedKeyFetchesTheUsernameOnce() async throws {
        keys.key = "zb_test_saved"
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        fake.stub("GET /account/whoami", fixture: "whoami")
        let store = makeStore()
        store.start()
        try await eventually { store.title == "You" && sleepGate.waits == 1 }
        sleepGate.open()
        try await eventually { sleepGate.waits == 2 }
        #expect(fake.requestCount("GET /account/whoami") == 1)
        #expect(fake.requestCount("GET /sandbox") == 2)
    }

    @Test func aFailedLookupAtLaunchKeepsXYZAndTheList() async throws {
        keys.key = "zb_test_saved"
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        fake.stub("GET /account/whoami") { _ in throw URLError(.notConnectedToInternet) }
        let store = makeStore()
        store.start()
        try await eventually { sleepGate.waits == 1 }
        #expect(fake.requestCount("GET /account/whoami") == 1)
        #expect(store.title == "XYZ")
        #expect(store.connection == .connected)
        #expect(store.boxes.count == 5)
    }

    @Test func removingTheKeyClearsTheUsername() async {
        fake.stub("GET /account/whoami", handler: whoami("pelican"))
        let store = makeStore()
        await store.saveKey("zb_test_new")
        #expect(store.username == "pelican")
        store.removeKey()
        #expect(store.username == nil)
        #expect(store.title == "XYZ")
    }

    @Test func aRejectedKeyClearsTheUsername() async throws {
        fake.stub("GET /account/whoami", handler: whoami("pelican"))
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let store = makeStore()
        await store.saveKey("zb_test_new")
        try await eventually { sleepGate.waits == 1 }
        #expect(store.username == "pelican")
        fake.stub("GET /sandbox", status: 401, fixture: "error-unauthorized")
        sleepGate.open()
        try await eventually { store.connection != .connected }
        #expect(store.username == nil)
    }

    // MARK: Removing a rejected key (XYZ-012)

    /// Starts with a saved key that Zipbox rejects on the first list call.
    func rejectedStore() async throws -> BoxStore {
        keys.key = "zb_test_saved"
        fake.stub("GET /sandbox", status: 401, fixture: "error-unauthorized")
        let store = makeStore()
        store.start()
        try await eventually { store.connection != .connected }
        return store
    }

    @Test func aRejectedKeyCanStillBeRemoved() async throws {
        let store = try await rejectedStore()
        #expect(store.connection == .disconnected(message: "Zipbox no longer accepts the saved API key. Paste a new key to reconnect."))
        #expect(keys.key == "zb_test_saved")
        #expect(store.hasStoredKey)
        store.removeKey()
        #expect(keys.key == nil)
        #expect(!store.hasStoredKey)
        #expect(store.connection == .disconnected(message: nil))
    }

    @Test func aRejectedKeyThatCannotBeRemovedCanBeTriedAgain() async throws {
        let store = try await rejectedStore()
        keys.failure = URLError(.unknown)
        store.removeKey()
        #expect(store.hasStoredKey)
        #expect(store.connection == .disconnected(message: "XYZ disconnected, but could not remove the key from the Keychain."))
    }

    @Test func aNewKeyReplacesARejectedOne() async throws {
        let store = try await rejectedStore()
        fake.stub("GET /account/whoami", fixture: "whoami")
        await store.saveKey("zb_test_new")
        #expect(keys.key == "zb_test_new")
        #expect(store.hasStoredKey)
        #expect(store.connection == .connected)
    }

    @Test func noStoredKeyMeansNoRemoveKey() async {
        let store = makeStore()
        store.start()
        #expect(!store.hasStoredKey)
        fake.stub("GET /account/whoami", status: 401, fixture: "error-unauthorized")
        await store.saveKey("zb_test_wrong")
        #expect(!store.hasStoredKey)
    }

    // MARK: Old network cache (XYZ-015)

    /// A stand-in for the cache folder an older build left, in a temporary folder so the real one is never touched.
    func legacyCache() throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: "XYZ-cache-\(UUID().uuidString)/\(bundleIdentifier)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("made up".utf8).write(to: folder.appending(path: "Cache.db-wal"))
        return folder
    }

    @Test func launchingDeletesTheOldCache() throws {
        let store = makeStore()
        store.legacyCache = try legacyCache()
        store.start()
        #expect(!FileManager.default.fileExists(atPath: store.legacyCache!.path()))
    }

    @Test func removingTheKeyDeletesTheOldCache() async throws {
        keys.key = "zb_test_saved"
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let store = makeStore()
        store.start()
        try await eventually { sleepGate.waits == 1 }
        let folder = try legacyCache()
        store.legacyCache = folder
        store.removeKey()
        #expect(!FileManager.default.fileExists(atPath: folder.path()))
        #expect(store.connection == .disconnected(message: nil))
    }

    @Test func aRejectedKeyDeletesTheOldCache() async throws {
        keys.key = "zb_test_saved"
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let store = makeStore()
        store.start()
        try await eventually { sleepGate.waits == 1 }
        let folder = try legacyCache()
        store.legacyCache = folder
        fake.stub("GET /sandbox", status: 401, fixture: "error-unauthorized")
        sleepGate.open()
        try await eventually { store.connection != .connected }
        #expect(!FileManager.default.fileExists(atPath: folder.path()))
    }

    /// Sandboxed, `legacyCacheFolder` is inside the app's container, where no build ever wrote a cache, so removing
    /// the key must stay quiet when the folder is not there (XYZ-016).
    @Test func anOldCacheThatIsNotThereIsNotReported() throws {
        let folder = try legacyCache()
        try FileManager.default.removeItem(at: folder)
        let store = makeStore()
        store.legacyCache = folder
        store.start()
        store.removeKey()
        #expect(store.connection == .disconnected(message: nil))
    }

    @Test func anOldCacheThatCannotBeDeletedIsReported() async throws {
        let folder = try legacyCache()
        let parent = folder.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path())
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path()) }
        let store = makeStore()
        store.legacyCache = folder
        store.removeKey()
        #expect(store.connection == .disconnected(message: "XYZ disconnected, but could not clear its old network cache."))
    }
}
