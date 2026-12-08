import Foundation
import os
import Testing
@testable import XYZKit

/// A Box behind the fake transport: control-plane access, `POST /files/write` and the exec route, with every
/// write and script recorded. Each test swaps in the answers it needs.
final class FakeBox: @unchecked Sendable {
    struct Script: Decodable, Equatable {
        let argv: [String]
        let env: [String: String]
        let cwd: String
        var text: String { argv.last ?? "" }
    }

    struct Write: Equatable {
        let dir: String
        let name: String
        let bytes: Int
    }

    let fake = FakeTransport()
    private let lock = NSLock()
    private var _writes: [Write] = []
    private var _scripts: [Script] = []
    private var _logs: [String] = []
    private var _sleeps: [Duration] = []
    private var _progress: [SendProgress] = []
    var writes: [Write] { lock.withLock { _writes } }
    var scripts: [Script] { lock.withLock { _scripts } }
    var logs: [String] { lock.withLock { _logs } }
    var sleeps: [Duration] { lock.withLock { _sleeps } }
    var progress: [SendProgress] { lock.withLock { _progress } }

    /// The answer to the n-th write (from 1); by default the shape of the 200 a Box gave in the prototype's live run.
    var onWrite: @Sendable (Int, Write) async throws -> (Int, Data) = { _, _ in (200, Fixture.data("files-write")) }
    /// The answer to a script: HTTP status, then its exit code and stderr (nil code: the stream ends without exit;
    /// a negative code: killed by a signal).
    var onScript: @Sendable (Script) async throws -> (Int, Int?, String) = { _ in (200, 0, "") }
    /// What a script prints on stdout, before its stderr (the send checks read it).
    var onStdout: @Sendable (Script) -> String = { _ in "" }

    static let detail = String(decoding: Fixture.data("sandbox-detail"), as: UTF8.self)
    static let paused = detail.replacingOccurrences(of: #""baseUrl":"https://box--my-agent.zbox.sh","boxToken":"bt_made_up_token_0001","#,
                                                    with: "")

    init(detail: String = FakeBox.detail) {
        fake.stub("GET /sandbox/sbx_0001") { _ in (200, Data(detail.utf8)) }
        fake.stub("POST /files/write") { [unowned self] request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let write = Write(dir: items.first { $0.name == "dir" }?.value ?? "", name: items.first { $0.name == "name" }?.value ?? "",
                              bytes: request.httpBody?.count ?? 0)
            let count = lock.withLock {
                _writes.append(write)
                return _writes.count
            }
            return try await onWrite(count, write)
        }
        fake.stubLines("POST /exec") { [weak self] request in
            // Weak: a store task may still call after the test ended (XYZ-029.05 checks).
            guard let self else { throw URLError(.cancelled) }
            let script = try JSONDecoder().decode(Script.self, from: request.httpBody ?? Data())
            lock.withLock { _scripts.append(script) }
            let (status, code, stderr) = try await onScript(script)
            guard status == 200 else {
                return (status, AsyncThrowingStream { $0.yield(#"{"error":"busy"}"#); $0.finish() })
            }
            var lines = ["event: start", #"data: {"id":"cmd_1"}"#]
            let stdout = onStdout(script)
            if !stdout.isEmpty { lines += ["event: stdout", "data: \(String(decoding: try JSONEncoder().encode(["data": stdout]), as: UTF8.self))"] }
            if !stderr.isEmpty { lines += ["event: stderr", "data: \(String(decoding: try JSONEncoder().encode(["data": stderr]), as: UTF8.self))"] }
            if let code, code < 0 { lines += ["event: exit", #"data: {"state":"exited","exitCode":null,"signal":"KILL"}"#] }
            if let code, code >= 0 { lines += ["event: exit", #"data: {"state":"exited","exitCode":\#(code),"signal":null}"#] }
            return (200, AsyncThrowingStream { continuation in
                lines.forEach { continuation.yield($0) }
                continuation.finish()
            })
        }
    }

    func delivery(transport: HTTPTransport? = nil, deadlines: SendDelivery.Deadlines = .init()) -> SendDelivery {
        SendDelivery(client: ZipboxClient(transport: transport ?? fake.transport),
                     sleep: { [unowned self] duration in lock.withLock { _sleeps.append(duration) } },
                     log: { [unowned self] line in lock.withLock { _logs.append(line) } },
                     deadlines: deadlines)
    }

    func record(_ progress: SendProgress) { lock.withLock { _progress.append(progress) } }

    /// The fake transport, but the n-th upload (from 1) stops pulling after `bytes(n)` and then answers `then(n)`.
    func cutUploads(after bytes: @escaping @Sendable (Int) -> Int,
                    then: @escaping @Sendable (Int, URLRequest) async throws -> (Data, HTTPURLResponse)) -> HTTPTransport {
        var transport = fake.transport
        let calls = Counter()
        transport.upload = { request, _, body, progress in
            let call = calls.next()
            let bytes = bytes(call)
            var pulled = 0
            while pulled < bytes, case let chunk = try body(min(512, bytes - pulled)), !chunk.isEmpty {
                pulled += chunk.count
                progress(Int64(pulled))
            }
            return try await then(call, request)
        }
        return transport
    }

    func scripts(_ text: String) -> [Script] { scripts.filter { $0.text == text } }
}

@Suite("Deliver a Send (XYZ-029.03)", .timeLimit(.minutes(1)))
struct DeliveryTests {
    static let key = "zb_test_send_key_0001"
    static let token = "bt_made_up_token_0001"
    static let destination = "/root/workspace/drop"
    static let limit: Int64 = 4096

    let temp = TempFolder()

    /// Two top-level items in two archives under the 4096-byte test limit: "one.txt" in the first, "site" (a folder
    /// and its file) split so the folder header is in the first and its file, so its completion, in the second.
    func twoArchivePlan() throws -> SendPlan {
        try temp.write("src/one.txt", Data(repeating: 1, count: 2000))
        try temp.write("src/site/a.txt", Data(repeating: 2, count: 2000))
        let plan = SendPlan([temp.url("src/one.txt"), temp.url("src/site")])
        let archives = plan.archives(limit: Self.limit)
        precondition(archives.map(\.completes) == [["one.txt"], ["site"]])
        return plan
    }

    func send(_ box: FakeBox, _ plan: SendPlan, to destination: String = destination, transport: HTTPTransport? = nil,
              deadlines: SendDelivery.Deadlines = .init()) async -> SendResult {
        await box.delivery(transport: transport, deadlines: deadlines)
            .run(plan, to: destination, on: "sbx_0001", key: Self.key, limit: Self.limit, progress: box.record)
    }

    func failure(_ result: SendResult) -> ActionFailure? {
        if case .failed(let failure) = result.outcome { return failure }
        return nil
    }

    /// Every temporary archive that was written was later named by an unpack or a delete.
    func everyWrittenArchiveWasRemoved(_ box: FakeBox, written: Int) {
        let removed = box.scripts.filter { $0.text != SendDelivery.prepareScript }.compactMap { $0.env["A"] }
        let names = box.writes.prefix(written).map { "\($0.dir)/\($0.name)" }
        #expect(Set(names).isSubset(of: Set(removed)), "a written archive was neither unpacked nor deleted")
    }

    // MARK: Happy path

    @Test func twoArchivesAreWrittenToHiddenNamesInsideTheDestinationAndUnpackedInOrder() async throws {
        let box = FakeBox()
        let plan = try twoArchivePlan()
        let archives = plan.archives(limit: Self.limit)
        let result = await send(box, plan)

        #expect(result.outcome == .arrived)
        #expect(result.arrived == ["one.txt", "site"])
        #expect(result.notArrived.isEmpty)
        #expect(result.destination == Self.destination)
        #expect(result.bytesSent == archives.reduce(0) { $0 + $1.byteCount })
        #expect(result.leftover == nil)

        // Written whole, under hidden unique names inside the Destination, never in /tmp.
        #expect(box.writes.map(\.dir) == [Self.destination, Self.destination])
        #expect(box.writes.map(\.bytes) == archives.map { Int($0.byteCount) })
        #expect(box.writes.allSatisfy { $0.name.hasPrefix(".xyz-send-") && $0.name.hasSuffix(".tar") })
        #expect(Set(box.writes.map(\.name)).count == 2)
        #expect(!box.fake.requests.contains { $0.url!.absoluteString.contains("tmp") })

        // One mkdir -p, then each archive unpacked with the parent's tar line, paths only in the environment.
        let scripts = box.scripts
        #expect(scripts.map(\.text) == [SendDelivery.prepareScript, SendDelivery.unpackScript, SendDelivery.unpackScript])
        #expect(SendDelivery.unpackScript == #"tar -x -p --no-same-owner --no-overwrite-dir -f "$A" -C "$D"; rc=$?; rm -f -- "$A"; exit $rc"#)
        #expect(scripts.allSatisfy { $0.argv.prefix(2) == ["bash", "-c"] && !$0.text.contains(Self.destination) })
        #expect(scripts[0].env == ["D": Self.destination])
        #expect(scripts[1].env == ["A": "\(Self.destination)/\(box.writes[0].name)", "D": Self.destination])
        #expect(scripts[2].env == ["A": "\(Self.destination)/\(box.writes[1].name)", "D": Self.destination])

        // In order: write 1, unpack 1, write 2, unpack 2.
        let routes = box.fake.requests.map { "\($0.httpMethod ?? "GET") \($0.url!.path())" }
        #expect(routes == ["GET /sandbox/sbx_0001", "POST /exec", "POST /files/write", "POST /exec", "POST /files/write", "POST /exec"])
        let write = try #require(box.fake.requests.first { $0.url!.path() == "/files/write" })
        #expect(write.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.token)")

        // Byte progress, rising to the total.
        let sent = box.progress.map(\.bytesSent)
        #expect(sent == sent.sorted())
        #expect(sent.last == result.bytesSent)
        #expect(box.progress.allSatisfy { $0.totalBytes == result.bytesSent && $0.archiveCount == 2 })
    }

    @Test func requestsGoOnlyToTheBoxAndTheControlPlaneAndNothingSensitiveIsLogged() async throws {
        let box = FakeBox()
        let plan = try twoArchivePlan()
        _ = await send(box, plan)
        // A failing Send logs too.
        box.onScript = { _ in (200, 2, "tar: one.txt: Cannot open: Permission denied") }
        _ = await send(box, plan)

        let hosts = Set(box.fake.requests.map { $0.url!.host()! })
        #expect(hosts == ["api.tribes.xyz", "box--my-agent.zbox.sh"])
        #expect(box.fake.requests.filter { $0.url!.host() == "api.tribes.xyz" }.allSatisfy { $0.url!.path() == "/sandbox/sbx_0001" })
        #expect(box.fake.requests.filter { $0.url!.host() == "api.tribes.xyz" }
            .allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.key)" })
        #expect(box.fake.requests.filter { $0.url!.host() != "api.tribes.xyz" }
            .allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.token)" })

        #expect(!box.logs.isEmpty)
        let secrets = [Self.key, Self.token, "one.txt", "site", "a.txt", "drop", "workspace", ".xyz-send", temp.root.path, "Permission"]
        for line in box.logs {
            for secret in secrets { #expect(!line.contains(secret), "a log line holds \(secret)") }
        }
    }

    // MARK: Destination

    @Test func aMissingNestedDestinationIsCreatedWithOneMkdirBeforeAnyWrite() async throws {
        let box = FakeBox()
        let nested = "/root/workspace/new/deeper/still"
        let result = await send(box, try twoArchivePlan(), to: nested + "/")
        #expect(result.outcome == .arrived)
        #expect(box.scripts.first == FakeBox.Script(argv: ["bash", "-c", #"mkdir -p -- "$D" && [ -d "$D" ]"#], env: ["D": nested], cwd: "/"))
        #expect(box.scripts(SendDelivery.prepareScript).count == 1)
        #expect(box.writes.map(\.dir) == [nested, nested])
    }

    @Test func aDestinationThatIsAFileIsRefusedWithTheBoxsReason() async throws {
        let box = FakeBox()
        box.onScript = { _ in (200, 1, "mkdir: cannot create directory '/root/workspace/drop': File exists\n") }
        let result = await send(box, try twoArchivePlan())
        let failure = try #require(failure(result))
        #expect(failure.message == "The Destination could not be created: mkdir: cannot create directory '/root/workspace/drop': File exists")
        #expect(failure.kind == .refusal)
        #expect(box.writes.isEmpty)
        #expect(result.arrived.isEmpty)
        #expect(result.notArrived == ["one.txt", "site"])
    }

    @Test func aReadOnlyDestinationIsRefusedWithZipboxsReasonAndNothingIsDeleted() async throws {
        let box = FakeBox()
        box.onWrite = { _, _ in (403, Data(#"{"error":"EROFS: read-only file system"}"#.utf8)) }
        let result = await send(box, try twoArchivePlan())
        let failure = try #require(failure(result))
        #expect(failure.message == "EROFS: read-only file system")
        #expect(failure.kind == .refusal)
        // The write was refused, so there is nothing to unpack or delete.
        #expect(box.scripts.map(\.text) == [SendDelivery.prepareScript])
        #expect(result.notArrived == ["one.txt", "site"])
    }

    @Test(arguments: ["root/workspace", "", "/root/\0x"])
    func aDestinationThatIsNotAnAbsolutePathIsRefusedBeforeAnyRequest(_ destination: String) async throws {
        let box = FakeBox()
        let result = await send(box, try twoArchivePlan(), to: destination)
        #expect(failure(result)?.message == "The Destination must be a full path that starts with /.")
        #expect(box.fake.requests.isEmpty)
    }

    @Test func aBoxThatIsNotRunningOrNotHttpsIsRefusedBeforeTheTokenIsUsed() async throws {
        let paused = FakeBox(detail: FakeBox.paused)
        #expect(failure(await send(paused, try twoArchivePlan()))?.message == "The Box is not running, so nothing was sent.")
        let plain = FakeBox(detail: FakeBox.detail.replacingOccurrences(of: "https://box--", with: "http://box--"))
        #expect(failure(await send(plain, try twoArchivePlan()))?.message == BoxStore.notHttpsMessage)
        #expect((paused.fake.requests + plain.fake.requests).allSatisfy { $0.url!.host() == "api.tribes.xyz" })
    }

    // MARK: Proof of arrival

    @Test func aShortUploadIsAFailureEvenThoughTarWouldExitZero() async throws {
        let box = FakeBox()
        // The Box says 200 and tar would say 0 for anything, but only half of the first archive went out.
        let transport = box.cutUploads(after: { _ in 2048 }) { _, request in
            (Data(#"{"path":"x"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let result = await send(box, try twoArchivePlan(), transport: transport)
        let failure = try #require(failure(result))
        #expect(failure.message == "The Box accepted fewer bytes than the archive holds, so it was not unpacked.")
        #expect(box.scripts(SendDelivery.unpackScript).isEmpty)
        // The short file the Box kept is deleted.
        let removed = box.scripts(SendDelivery.removeScript)
        #expect(removed.count == 1)
        #expect(removed.first?.env["A"]?.hasPrefix(Self.destination + "/.xyz-send-") == true)
        #expect(result.arrived.isEmpty)
        #expect(result.bytesSent == 0)
        #expect(result.leftover == nil)
    }

    @Test func anUnpackThatExitsNonZeroIsAFailureAndItsArchiveIsDeletedByTheSameCommand() async throws {
        let box = FakeBox()
        box.onScript = { script in
            script.text == SendDelivery.unpackScript && script.env["A"]!.hasSuffix("-2.tar")
                ? (200, 2, "tar: Unexpected EOF in archive\ntar: Error is not recoverable: exiting now\n") : (200, 0, "")
        }
        let result = await send(box, try twoArchivePlan())
        let failure = try #require(failure(result))
        #expect(failure.message == "The Box could not unpack the files: tar: Error is not recoverable: exiting now")
        #expect(failure.kind == .refusal)
        #expect(result.arrived == ["one.txt"])
        // The folder came in the first archive and its file in the failed second, which tar may have begun.
        #expect(result.partlyArrived == ["site"] && result.notArrived.isEmpty)
        #expect(box.scripts(SendDelivery.removeScript).isEmpty)
        everyWrittenArchiveWasRemoved(box, written: 2)
    }

    @Test func aFileThatChangedSincePlanningStopsTheSendWithThatItemAndUploadsNothing() async throws {
        let box = FakeBox()
        let plan = try twoArchivePlan()
        try temp.write("src/site/a.txt", Data(count: 10))
        let result = await send(box, plan)
        #expect(result.itemError == SendItemError(path: "site/a.txt", reason: .changed))
        #expect(failure(result)?.message == "XYZ could not read site/a.txt, so the rest of the Send stopped.")
        #expect(result.arrived == ["one.txt"])
        // The second archive never reached the Box, so there is nothing of it to delete.
        #expect(box.writes.count == 1)
        #expect(box.scripts(SendDelivery.removeScript).isEmpty)
    }

    @Test func anItemHoldingAFileTooLargeToSendIsNeverReportedAsArrived() async throws {
        try temp.write("src/site/a.txt", Data(count: 100))
        try temp.write("src/site/huge.bin", Data(count: 8000))
        let box = FakeBox()
        let result = await send(box, SendPlan([temp.url("src/site")]))
        #expect(result.outcome == .arrived)
        #expect(result.arrived.isEmpty)
        #expect(result.partlyArrived == ["site"] && result.notArrived.isEmpty)
        #expect(result.message == "Sent 0 of 1 item to /root/workspace/drop. Partly arrived: site.")
        #expect(!result.succeeded)
    }

    // MARK: Cancel

    @Test func cancellingDuringAnUploadStopsItAndReportsNothingArrived() async throws {
        let box = FakeBox()
        box.onWrite = { _, _ in
            try await Task.sleep(for: .seconds(60))
            return (200, Data())
        }
        let plan = try twoArchivePlan()
        let send = Task { await self.send(box, plan) }
        for _ in 0..<10_000 where box.writes.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        send.cancel()
        let result = await send.valueOrCancel
        #expect(result.outcome == .cancelled)
        #expect(result.arrived.isEmpty)
        #expect(result.notArrived == ["one.txt", "site"])
        #expect(box.writes.count == 1)
        #expect(box.scripts(SendDelivery.unpackScript).isEmpty)
        // Every byte had gone out, so the Box may have kept the file: it is deleted, not left behind.
        everyWrittenArchiveWasRemoved(box, written: 1)
        #expect(result.leftover == nil)
    }

    @Test func cancellingBetweenArchivesFinishesTheUnpackAndSendsNoMore() async throws {
        let box = FakeBox()
        let gate = Gate()
        box.onScript = { script in
            if script.text == SendDelivery.unpackScript { try await gate.wait() }
            return (200, 0, "")
        }
        let plan = try twoArchivePlan()
        let send = Task { await self.send(box, plan) }
        // Opening the gate before the unpack waits on it would hold the Send for ever, so this must not time out.
        for _ in 0..<10_000 where gate.waits == 0 { try await Task.sleep(for: .milliseconds(1)) }
        try #require(gate.waits == 1)
        send.cancel()
        gate.open()
        let result = await send.valueOrCancel
        #expect(result.outcome == .cancelled)
        #expect(result.arrived == ["one.txt"])
        #expect(result.partlyArrived == ["site"] && result.notArrived.isEmpty)
        #expect(result.message == "The Send to /root/workspace/drop was cancelled. Arrived: one.txt. Partly arrived: site.")
        #expect(box.writes.count == 1)
        everyWrittenArchiveWasRemoved(box, written: 1)
    }

    // MARK: Failures part-way

    @Test func goingOfflineMidSendKeepsWhatArrivedAndSaysTheConnectionWasLost() async throws {
        let box = FakeBox()
        let plan = try twoArchivePlan()
        let first = Int(plan.archives(limit: Self.limit)[0].byteCount)
        // The first archive goes whole; the connection drops part-way through the second.
        let transport = box.cutUploads(after: { $0 == 1 ? first : 1024 }) { call, request in
            guard call == 1 else { throw URLError(.networkConnectionLost) }
            return (Data(#"{"path":"x"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let result = await send(box, plan, transport: transport)
        let failure = try #require(failure(result))
        #expect(failure.message == "XYZ lost the connection to the Box, so the Send stopped.")
        #expect(failure.kind == .unreachable)
        #expect(result.arrived == ["one.txt"])
        #expect(result.partlyArrived == ["site"] && result.notArrived.isEmpty)
        #expect(result.message == "The Send to /root/workspace/drop stopped. XYZ lost the connection to the Box, so the Send stopped. "
                + "Arrived: one.txt. Partly arrived: site.")
        #expect(result.bytesSent == Int64(first))
        // Not every byte of the second went out, so the atomic write kept nothing: no delete is needed.
        #expect(box.scripts(SendDelivery.removeScript).isEmpty)
    }

    @Test func aBoxThatPausesMidSendIsNamedAsTheReason() async throws {
        let box = FakeBox()
        let plan = try twoArchivePlan()
        let first = Int(plan.archives(limit: Self.limit)[0].byteCount)
        let transport = box.cutUploads(after: { $0 == 1 ? first : 1024 }) { call, request in
            guard call == 1 else {
                box.fake.stub("GET /sandbox/sbx_0001") { _ in (200, Data(FakeBox.paused.utf8)) }
                throw URLError(.cannotConnectToHost)
            }
            return (Data(#"{"path":"x"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let result = await send(box, plan, transport: transport)
        #expect(failure(result) == ActionFailure(message: "The Box stopped running during the Send.", kind: .unreachable))
        #expect(result.arrived == ["one.txt"])
    }

    /// A paused Box stops reading but keeps the connection open: the upload neither moves nor fails.
    func stopWhileWaiting(_ box: FakeBox, transport: HTTPTransport? = nil, until held: Gate) async throws -> SendResult {
        let stopped = OSAllocatedUnfairLock(initialState: false)
        let plan = try twoArchivePlan()
        let send = Task {
            await box.delivery(transport: transport).run(plan, to: Self.destination, on: "sbx_0001", key: Self.key, limit: Self.limit,
                                                          stopped: stopped)
        }
        for _ in 0..<10_000 where held.waits == 0 { try await Task.sleep(for: .milliseconds(1)) }
        try #require(held.waits == 1)
        stopped.withLock { $0 = true }
        send.cancel()
        return await send.valueOrCancel
    }

    @Test func aBoxSeenStoppedMidUploadEndsTheSendAtOnceWithoutTheUploadAnswering() async throws {
        let box = FakeBox()
        let plan = try twoArchivePlan()
        let first = Int(plan.archives(limit: Self.limit)[0].byteCount)
        let never = Gate()
        // The first archive goes whole; the second stops part-way and is never answered.
        let transport = box.cutUploads(after: { $0 == 1 ? first : 1024 }) { call, request in
            if call == 2 { try await never.wait() }
            return (Data(#"{"path":"x"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let result = try await stopWhileWaiting(box, transport: transport, until: never)
        #expect(failure(result) == ActionFailure(message: "The Box stopped running during the Send.", kind: .unreachable))
        #expect(result.message == "The Send to /root/workspace/drop stopped. The Box stopped running during the Send. "
                + "Arrived: one.txt. Partly arrived: site.")
        // A cut write keeps nothing, so there is no file to name, and nothing more is asked of a Box that is not running.
        #expect(result.leftover == nil)
        #expect(box.scripts(SendDelivery.removeScript).isEmpty)
        #expect(box.fake.requestCount("GET /sandbox/sbx_0001") == 1)
    }

    @Test func aBoxSeenStoppedMidUnpackEndsTheSendAtOnceAndNamesTheArchiveThatMayRemain() async throws {
        let box = FakeBox()
        let never = Gate()
        box.onScript = { script in
            if script.text == SendDelivery.unpackScript { try await never.wait() }
            return (200, 0, "")
        }
        let result = try await stopWhileWaiting(box, until: never)
        #expect(failure(result)?.message == "The Box stopped running during the Send.")
        // tar may have written some of the first archive before the Box stopped: never reported as not arrived.
        #expect(result.partlyArrived == ["one.txt", "site"] && result.notArrived.isEmpty)
        #expect(result.message.contains(" Partly arrived: one.txt, site. XYZ could not delete its temporary file "))
        #expect(result.leftover == "\(Self.destination)/\(box.writes[0].name)")
        #expect(box.scripts(SendDelivery.removeScript).isEmpty)
    }

    @Test func anUploadTheBoxStopsTakingEndsAfterTheStallLimit() async throws {
        let box = FakeBox()
        let never = Gate()
        let transport = box.cutUploads(after: { _ in 1024 }) { _, _ in
            try await never.wait()
            throw URLError(.cancelled)
        }
        // The upload's own deadline is 30 s or more; the stall limit ends it long before.
        let start = ContinuousClock.now
        let result = await send(box, try twoArchivePlan(), transport: transport, deadlines: .init(stall: .milliseconds(300)))
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(failure(result) == ActionFailure(message: "The Box did not answer in time, so the Send stopped.", kind: .unreachable))
        #expect(result.message.hasSuffix(" Nothing arrived. Did not arrive: one.txt, site."))
        #expect(box.scripts(SendDelivery.removeScript).isEmpty)
    }

    @Test func aBusyBoxIsWaitedForAndThenTheSendGoesOn() async throws {
        let box = FakeBox()
        box.onWrite = { count, write in
            count <= 2 ? (429, Data(#"{"error":"too many transfers"}"#.utf8)) : (200, Data(#"{"path":"\#(write.dir)"}"#.utf8))
        }
        let result = await send(box, try twoArchivePlan())
        #expect(result.outcome == .arrived)
        #expect(box.sleeps == [.milliseconds(500), .seconds(1)])
        #expect(box.writes.count == 4)
        // A retried write sends the whole archive again.
        #expect(Set(box.writes.prefix(3).map(\.bytes)).count == 1)
    }

    @Test func aBoxThatStaysBusyEndsTheSendAsNotGettingThrough() async throws {
        let box = FakeBox()
        box.onWrite = { _, _ in (429, Data(#"{"error":"too many transfers"}"#.utf8)) }
        let result = await send(box, try twoArchivePlan())
        #expect(failure(result) == ActionFailure(message: "The Box stayed busy with other transfers, so the Send stopped. Try again.",
                                                 kind: .unreachable))
        #expect(box.sleeps == SendDelivery.busyWaits)
        #expect(box.writes.count == SendDelivery.busyWaits.count + 1)
    }

    @Test func aBusyExecIsWaitedForToo() async throws {
        let box = FakeBox()
        let calls = Counter()
        box.onScript = { _ in calls.next() == 2 ? (429, nil, "") : (200, 0, "") }
        #expect(await send(box, try twoArchivePlan()).outcome == .arrived)
        #expect(box.sleeps == [.milliseconds(500)])
    }

    @Test func anUploadRefusedAsTooLargeShowsItsSize() async throws {
        let box = FakeBox()
        box.onWrite = { _, _ in (413, Data()) }
        let plan = try twoArchivePlan()
        let size = plan.archives(limit: Self.limit)[0].byteCount
        let result = await send(box, plan)
        let failure = try #require(failure(result))
        #expect(failure.message == "The Box refused an archive of \(size) bytes as too large. XYZ expects it to accept up to 134217728 bytes, so that limit needs checking.")
        #expect(box.logs.contains("The Box refused \(size) bytes as too large (413)"))
    }

    @Test func aServerThatNeverAnswersEndsInAFailureNotAHang() async throws {
        let quick = SendDelivery.Deadlines(call: .milliseconds(200), uploadFloor: .milliseconds(200), uploadRate: 1 << 40,
                                           unpackFloor: .milliseconds(200), unpackRate: 1 << 40)
        let silent = FakeBox()
        silent.onWrite = { _, _ in
            try await Task.sleep(for: .seconds(3600))
            return (200, Data())
        }
        let start = ContinuousClock.now
        let upload = await send(silent, try twoArchivePlan(), deadlines: quick)
        #expect(failure(upload)?.message == "The Box did not answer in time, so the Send stopped.")
        #expect(failure(upload)?.kind == .unreachable)

        // An unpack that never ends: the archive is deleted by a separate command.
        let stuck = FakeBox()
        stuck.onScript = { script in
            if script.text == SendDelivery.unpackScript { try await Task.sleep(for: .seconds(3600)) }
            return (200, 0, "")
        }
        let unpack = await send(stuck, try twoArchivePlan(), deadlines: quick)
        #expect(failure(unpack)?.message == "The Box did not answer in time, so the Send stopped.")
        #expect(unpack.arrived.isEmpty)
        #expect(unpack.partlyArrived == ["one.txt", "site"] && unpack.notArrived.isEmpty)
        everyWrittenArchiveWasRemoved(stuck, written: 1)
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test func anUnpackWhoseConnectionDropsHasItsArchiveDeletedOrNamedAsLeftOver() async throws {
        let box = FakeBox()
        box.onScript = { script in (200, script.text == SendDelivery.unpackScript ? nil : 0, "") }
        let result = await send(box, try twoArchivePlan())
        #expect(failure(result)?.message == "The connection to the Box closed before it finished.")
        #expect(result.partlyArrived == ["one.txt", "site"] && result.notArrived.isEmpty)
        everyWrittenArchiveWasRemoved(box, written: 1)
        #expect(result.leftover == nil)

        let worse = FakeBox()
        worse.onScript = { script in
            if script.text == SendDelivery.removeScript { throw URLError(.notConnectedToInternet) }
            return (200, script.text == SendDelivery.unpackScript ? nil : 0, "")
        }
        let left = await send(worse, try twoArchivePlan())
        #expect(left.leftover == "\(Self.destination)/\(worse.writes[0].name)")

        // Killed by a signal, the unpack line never reached its rm.
        let killed = FakeBox()
        killed.onScript = { script in (200, script.text == SendDelivery.unpackScript ? -1 : 0, "") }
        let signalled = await send(killed, try twoArchivePlan())
        #expect(failure(signalled)?.message == "The Box could not unpack the files.")
        #expect(killed.scripts(SendDelivery.removeScript).count == 1)
        everyWrittenArchiveWasRemoved(killed, written: 1)
    }

    @Test func a401IsRetriedOnlyOnTheFirstCallAfterAResume() async throws {
        let box = FakeBox()
        let calls = Counter()
        box.onScript = { _ in calls.next() <= 2 ? (401, nil, "") : (200, 0, "") }
        #expect(await send(box, try twoArchivePlan()).outcome == .arrived)
        #expect(box.sleeps == [.milliseconds(500), .seconds(1)])

        let later = FakeBox()
        later.onWrite = { _, _ in (401, Data(#"{"error":"unauthorized"}"#.utf8)) }
        let result = await send(later, try twoArchivePlan())
        #expect(failure(result)?.message == "The Box did not accept its token. Try again in a moment.")
        #expect(later.writes.count == 1)
        #expect(later.sleeps.isEmpty)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}
