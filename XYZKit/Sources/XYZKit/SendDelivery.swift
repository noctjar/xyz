import Foundation
import os

/// How far a Send has got: archive bytes the Box accepted, plus the bytes of the upload in flight.
public struct SendProgress: Equatable, Sendable {
    public let bytesSent: Int64
    public let totalBytes: Int64
    /// The archive being sent, from 0.
    public let archive: Int
    public let archiveCount: Int
}

/// How a Send ended. A cancelled Send is a result, not an error.
public struct SendResult: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case arrived
        case cancelled
        case failed(ActionFailure)
    }

    public let destination: String
    public internal(set) var outcome: Outcome
    /// Top-level items that arrived complete, in walk order.
    public let arrived: [String]
    /// Top-level items of which nothing arrived, in walk order.
    public let notArrived: [String]
    /// Bytes of archives the Box accepted.
    public let bytesSent: Int64
    /// The file that stopped its archive being produced (refused, gone or changed since planning).
    public let itemError: SendItemError?
    /// A temporary archive XYZ wrote but could not confirm it deleted, so the person can remove it by hand.
    public let leftover: String?
    /// Top-level items of which some but not all arrived (a folder split over archives that did not all unpack, or
    /// holding a file that could not be sent), in walk order.
    public var partlyArrived: [String] = []
}

/// Delivers a planned Send to a Destination on one Box (XYZ-029.03). For each archive, in order: write it to a
/// hidden temporary file inside the Destination (`POST /files/write` is atomic, so a cut-off upload keeps nothing),
/// then one exec that unpacks it and deletes it. An archive counts as arrived only when the Box accepted exactly its
/// byte count and the unpack exited 0, because GNU tar also exits 0 on an archive cut at a block boundary.
///
/// Archives go one at a time: a later archive may write into a folder an earlier one created, so they are unpacked
/// in order, and one upload at a time keeps the "what arrived" answer exact. Cancel by cancelling the calling task.
public struct SendDelivery: Sendable {
    /// Deadlines for each call. An upload or unpack gets a floor plus its size at a slow rate.
    struct Deadlines: Sendable {
        var call: Duration = .seconds(20)
        /// An upload ends once the Box has taken no byte for this long. A paused Box keeps the connection open but
        /// stops reading, which otherwise holds the Send until the size-scaled deadline, minutes away. At the slowest
        /// measured 1 MiB/s a 64 KiB chunk goes about every 60 ms, so a minute without one means the Box is not
        /// reading. A minute is also URLSession's default idle limit, outlasts a Wi-Fi roam, and covers the Box
        /// writing 128 MiB after the last byte before it answers.
        var stall: Duration = .seconds(60)
        var uploadFloor: Duration = .seconds(30)
        /// The slowest upload rate XYZ waits for; measured uplinks to a Box ran at 1 to 6 MiB/s.
        var uploadRate: Int64 = 256 * 1024
        var unpackFloor: Duration = .seconds(60)
        /// tar unpacked 10 MiB in 0.3 s on a Box; this allows for a slow disk.
        var unpackRate: Int64 = 4 * 1024 * 1024

        func upload(_ bytes: Int64) -> Duration { uploadFloor + .seconds(Double(bytes) / Double(uploadRate)) }
        func unpack(_ bytes: Int64) -> Duration { unpackFloor + .seconds(Double(bytes) / Double(unpackRate)) }
    }

    /// The parent's (XYZ-029) unpack line. The paths arrive as environment variables, never in the command text.
    static let unpackScript = #"tar -x -p --no-same-owner --no-overwrite-dir -f "$A" -C "$D"; rc=$?; rm -f -- "$A"; exit $rc"#
    static let prepareScript = #"mkdir -p -- "$D" && [ -d "$D" ]"#
    static let removeScript = #"rm -f -- "$A""#
    /// Waits after a 429 (the Box runs at most 8 transfers and 32 commands at once); then the Send fails.
    static let busyWaits: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8)]

    let client: ZipboxClient
    let sleep: @Sendable (Duration) async throws -> Void
    let log: @Sendable (String) -> Void
    let deadlines: Deadlines

    public init(client: ZipboxClient = ZipboxClient()) {
        self.init(client: client, sleep: { try await Task.sleep(for: $0) })
    }

    init(client: ZipboxClient, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         log: @escaping @Sendable (String) -> Void = { Self.logger.info("\($0, privacy: .public)") },
         deadlines: Deadlines = Deadlines()) {
        self.client = client
        self.sleep = sleep
        self.log = log
        self.deadlines = deadlines
    }

    private static let logger = Logger(subsystem: bundleIdentifier, category: "Send")

    static let notRunning = "The Box is not running, so nothing was sent."
    static let stoppedRunning = "The Box stopped running during the Send."

    /// Sends `plan` into `destination` (an absolute path, created if missing) on the Box `boxID`. Never throws:
    /// every ending, cancellation included, is a result. `progress` is called from any thread. Setting `stopped`
    /// before cancelling says a poll saw the Box no longer running: the Send ends at once as stopped, an unpack in
    /// flight is abandoned, and no delete is tried, since nothing can run on the Box.
    public func run(_ plan: SendPlan, to destination: String, on boxID: String, key: String,
                    limit: Int64 = SendPlan.archiveLimit, stopped: OSAllocatedUnfairLock<Bool> = .init(initialState: false),
                    progress: @escaping @Sendable (SendProgress) -> Void = { _ in }) async -> SendResult {
        let archives = plan.archives(limit: limit)
        // Items holding a file too large to send or one that could not be read are never complete on the Box.
        let partial = Set(plan.tooLarge(limit: limit).map { Self.topLevel($0.path) } + plan.errors.map { Self.topLevel($0.path) })
        let total = archives.reduce(0) { $0 + $1.byteCount }
        var done: Set<String> = []
        // Items with an entry in an archive whose unpack was sent: some of each may be on the Box.
        var touched: Set<String> = []
        var sent: Int64 = 0
        var leftover: String?
        var isPrivate = false
        log("Send started: \(archives.count) archives, \(total) bytes")

        func result(_ outcome: SendResult.Outcome, item: SendItemError? = nil) -> SendResult {
            let arrived = plan.topLevel.filter { done.contains($0) && !partial.contains($0) }
            let partly = plan.topLevel.filter { touched.contains($0) && !arrived.contains($0) }
            let ending = switch outcome {
            case .arrived: "arrived"
            case .cancelled: "cancelled"
            case .failed: "failed"
            }
            log("Send \(ending): \(arrived.count) of \(plan.topLevel.count) items arrived, \(partly.count) in part, \(sent) bytes accepted")
            return SendResult(destination: destination, outcome: outcome, arrived: arrived,
                              notArrived: plan.topLevel.filter { !arrived.contains($0) && !partly.contains($0) }, bytesSent: sent,
                              itemError: item, leftover: leftover, partlyArrived: partly)
        }

        guard destination.hasPrefix("/"), !destination.contains("\0") else {
            return result(.failed(ActionFailure(message: "The Destination must be a full path that starts with /.")))
        }
        let directory = destination.count > 1 && destination.hasSuffix("/") ? String(destination.dropLast()) : destination
        let sendID = UUID().uuidString.prefix(8).lowercased()
        do {
            let box = try await connect(boxID, key: key)
            isPrivate = box.isPrivate
            try await prepare(directory, box: box)
            for (index, archive) in archives.enumerated() {
                try Task.checkCancellation()
                let name = ".xyz-send-\(sendID)-\(index + 1).tar"
                let path = (directory == "/" ? "" : directory) + "/" + name
                let before = sent
                progress(SendProgress(bytesSent: before, totalBytes: total, archive: index, archiveCount: archives.count))
                // Whether the Box may hold the temporary archive, which then must be removed.
                var onBox = false
                do {
                    let produced = try await write(archive, directory: directory, name: name, box: box) { bytes in
                        progress(SendProgress(bytesSent: before + bytes, totalBytes: total, archive: index, archiveCount: archives.count))
                    }
                    onBox = true
                    guard produced == archive.byteCount else {
                        throw ActionFailure(message: "The Box accepted fewer bytes than the archive holds, so it was not unpacked.")
                    }
                    sent += archive.byteCount
                    // Once the unpack is sent, tar may write some of these whatever comes back (a failure, a stop,
                    // nothing at all), so the report never says they did not arrive.
                    touched.formUnion(archive.entries.map(\.topLevel))
                    // Not cancelled part-way: the unpack is short, and finishing it removes the archive and keeps
                    // the result exact.
                    let unpacked = try await shielded(unless: stopped) {
                        try await self.script(Self.unpackScript, env: ["A": path, "D": directory], box: box,
                                              deadline: self.deadlines.unpack(archive.byteCount))
                    }
                    // The unpack line removed the archive whatever tar did, unless a signal ended it first.
                    onBox = unpacked.code == nil
                    log("Archive \(index + 1) of \(archives.count): unpack exited \(unpacked.code.map(String.init) ?? "by signal")")
                    guard unpacked.code == 0 else {
                        throw ActionFailure(message: "The Box could not unpack the files" + Self.reason(unpacked.stderr))
                    }
                    done.formUnion(archive.completes)
                } catch {
                    // An upload that failed after its last byte went out may still have been written.
                    if onBox || error is UploadMayHaveLanded {
                        // A Box that is not running cannot run the delete, so the file is named at once.
                        if stopped.withLock({ $0 }) { leftover = path } else if await !remove(path, box: box) { leftover = path }
                    }
                    throw error
                }
            }
            return result(.arrived)
        } catch let error as SendItemError {
            log("Send stopped: a file could not be read")
            return result(.failed(ActionFailure(message: "XYZ could not read \(error.path), so the rest of the Send stopped.")),
                          item: error)
        } catch {
            if Task.isCancelled {
                return result(stopped.withLock { $0 } ? .failed(ActionFailure(message: Self.stoppedRunning, kind: .unreachable)) : .cancelled)
            }
            return result(.failed(await failure(for: error, boxID: boxID, key: key, isPrivate: isPrivate)))
        }
    }

    // MARK: Steps

    struct BoxConnection: Sendable {
        let base: URL
        let token: String
        let isPrivate: Bool
    }

    /// The Box's own address and token, as Quick Exec gets them. The Destination picker uses it too.
    func connect(_ id: String, key: String, notRunning: String = notRunning) async throws -> BoxConnection {
        let access = try await withDeadline(deadlines.call) { try await client.boxAccess(id, key: key) }
        guard let base = access.baseUrl.flatMap(URL.init(string:)), let token = access.boxToken else {
            throw ActionFailure(message: notRunning)
        }
        guard base.scheme?.lowercased() == "https" else { throw ActionFailure(message: BoxStore.notHttpsMessage) }
        let isPrivate = access.privateMode == true
        if isPrivate, await !client.canReach(base) {
            try Task.checkCancellation()
            throw ActionFailure(message: BoxStore.tailnetMessage, kind: .unreachable)
        }
        return BoxConnection(base: base, token: token, isPrivate: isPrivate)
    }

    /// Creates the Destination with one `mkdir -p`. The first call to the Box, so it alone retries a 401 for the
    /// window after a Resume in which the Box may not know its token yet.
    private func prepare(_ directory: String, box: BoxConnection) async throws {
        var waited = Duration.zero
        var delay = Duration.milliseconds(500)
        while true {
            do {
                let made = try await script(Self.prepareScript, env: ["D": directory], box: box, deadline: deadlines.call)
                guard made.code == 0 else {
                    throw ActionFailure(message: "The Destination could not be created" + Self.reason(made.stderr))
                }
                return
            } catch let error as BoxAPIError where error.status == 401 && waited + delay <= BoxStore.execRetryWindow {
                try await sleep(delay)
                waited += delay
                delay = min(delay * 2, .seconds(4))
            }
        }
    }

    /// The upload ended in a way that leaves unknown whether the Box kept the file (every byte had gone out).
    struct UploadMayHaveLanded: Error {
        let underlying: Error
    }

    /// Writes one archive under `name` in the Destination and returns how many bytes went into the body the Box
    /// accepted with a 200. A Box refusal throws `BoxAPIError` and a read failure throws `SendItemError`.
    private func write(_ archive: SendArchive, directory: String, name: String, box: BoxConnection,
                       progress: @escaping @Sendable (Int64) -> Void) async throws -> Int64 {
        var parts = URLComponents(url: box.base.appending(path: "files/write"), resolvingAgainstBaseURL: false)!
        parts.percentEncodedQueryItems = [URLQueryItem(name: "dir", value: Self.queryEncoded(directory)),
                                          URLQueryItem(name: "name", value: Self.queryEncoded(name))]
        let deadline = deadlines.upload(archive.byteCount)
        var request = URLRequest(url: parts.url!, timeoutInterval: deadline / .seconds(1))
        request.httpMethod = "POST"
        request.setValue("Bearer \(box.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let ready = request
        return try await busyRetrying {
            let stream = LockedStream(archive.makeStream())
            let pushed = Pushed()
            let data: Data, response: HTTPURLResponse
            do {
                (data, response) = try await withDeadline(deadline, stall: pushed) {
                    try await client.transport.upload(ready, archive.byteCount, stream.read) { bytes in
                        pushed.set(bytes)
                        progress(bytes)
                    }
                }
            } catch let error as SendItemError {
                throw error
            } catch {
                throw pushed.value >= archive.byteCount ? UploadMayHaveLanded(underlying: error) : error
            }
            log("Write answered \(response.statusCode) for \(archive.byteCount) bytes")
            guard response.statusCode == 200 else {
                throw BoxAPIError(status: response.statusCode, body: String(decoding: data, as: UTF8.self), bytes: archive.byteCount)
            }
            return stream.produced
        }
    }

    /// Deletes a temporary archive; true when the Box confirmed it.
    private func remove(_ path: String, box: BoxConnection) async -> Bool {
        do {
            let removed = try await shielded(unless: nil) {
                try await self.script(Self.removeScript, env: ["A": path], box: box, deadline: self.deadlines.call)
            }
            return removed.code == 0
        } catch {
            log("Removing a temporary archive failed: \(String(describing: type(of: error)))")
            return false
        }
    }

    struct ScriptRequest: Encodable {
        let argv: [String]
        let env: [String: String]
        let cwd: String
    }

    /// Runs `script` with `bash -c` (spawned directly, so no login profile runs) and reads it to its exit event.
    /// The send checks (SendChecks.swift) read its stdout.
    func script(_ script: String, env: [String: String], box: BoxConnection,
                deadline: Duration) async throws -> (code: Int?, stderr: String, stdout: String) {
        try await busyRetrying {
            try await withDeadline(deadline) {
                let lines = try await client.exec(ScriptRequest(argv: ["bash", "-c", script], env: env, cwd: "/"),
                                                  base: box.base, token: box.token, timeout: deadline / .seconds(1))
                var parser = ExecEventParser()
                var stderr = "", stdout = ""
                for try await line in lines {
                    switch try parser.feed(line) {
                    case .output(.stderr, let text) where stderr.utf8.count < 4096: stderr += text
                    case .output(.stdout, let text): stdout += text
                    case .exit(let code, _): return (code, stderr, stdout)
                    default: break
                    }
                }
                try Task.checkCancellation()
                throw ActionFailure(message: "The connection to the Box closed before it finished.", kind: .unreachable)
            }
        }
    }

    // MARK: Helpers

    /// Repeats `operation` while the Box answers 429, waiting longer each time; nothing ran, so repeating is safe.
    private func busyRetrying<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        for wait in Self.busyWaits {
            do {
                return try await operation()
            } catch let error as BoxAPIError where error.status == 429 {
                log("The Box answered 429; waiting")
                try await sleep(wait)
            }
        }
        return try await operation()
    }

    /// Runs `operation` to its end even when the caller is cancelled, unless `stopped` is set: the Box is not
    /// running, so the operation could only wait out its deadline.
    private func shielded<T: Sendable>(unless stopped: OSAllocatedUnfairLock<Bool>?,
                                       _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task { try await operation() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: {
            if stopped?.withLock({ $0 }) == true { task.cancel() }
        }
    }

    /// Fails with a timeout when `operation` has not finished within `deadline` or, given `stall`, once its byte
    /// count has not grown for `deadlines.stall`; either way it is cancelled.
    private func withDeadline<T: Sendable>(_ deadline: Duration, stall: Pushed? = nil,
                                           _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: deadline)
                throw URLError(.timedOut)
            }
            if let stall {
                let limit = deadlines.stall
                group.addTask {
                    while case let due = stall.changed + limit, due > .now { try await Task.sleep(until: due, clock: .continuous) }
                    throw URLError(.timedOut)
                }
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func failure(for error: Error, boxID: String, key: String, isPrivate: Bool) async -> ActionFailure {
        var error = error
        if let landed = error as? UploadMayHaveLanded { error = landed.underlying }
        switch error {
        case let failure as ActionFailure:
            return failure
        case let error as BoxAPIError:
            if error.status == 413 {
                log("The Box refused \(error.bytes ?? 0) bytes as too large (413)")
                return ActionFailure(message: "The Box refused an archive of \(error.bytes ?? 0) bytes as too large. XYZ "
                                     + "expects it to accept up to \(SendPlan.archiveLimit) bytes, so that limit needs checking.")
            }
            log("The Box answered \(error.status)")
            if error.status == 401 { return ActionFailure(message: "The Box did not accept its token. Try again in a moment.") }
            if error.status == 429 {
                return ActionFailure(message: "The Box stayed busy with other transfers, so the Send stopped. Try again.", kind: .unreachable)
            }
            return ActionFailure(message: error.message, kind: error.status >= 500 ? .unreachable : .refusal)
        case let error as ZipboxError:
            log("Zipbox answered \(error.status)")
            return ActionFailure(message: error.message, kind: ActionFailure.didNotGetThrough(error) ? .unreachable : .refusal)
        case let error as URLError:
            log("The Send lost the Box: URLError \(error.code.rawValue)")
            if isPrivate { return ActionFailure(message: BoxStore.tailnetMessage, kind: .unreachable) }
            // A Box that paused or stopped mid-Send has no address any more: say that rather than "offline".
            if let access = try? await withDeadline(deadlines.call, { try await client.boxAccess(boxID, key: key) }),
               access.baseUrl == nil {
                return ActionFailure(message: "The Box stopped running during the Send.", kind: .unreachable)
            }
            return ActionFailure(message: error.code == .timedOut ? "The Box did not answer in time, so the Send stopped."
                                 : "XYZ lost the connection to the Box, so the Send stopped.", kind: .unreachable)
        default:
            log("The Send failed: \(String(describing: type(of: error)))")
            return ActionFailure(message: "XYZ could not read the Box's answer, so the Send stopped.")
        }
    }

    static func reason(_ stderr: String) -> String {
        let line = stderr.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        return line.isEmpty ? "." : ": \(line)"
    }

    static func topLevel(_ path: String) -> String { String(path.prefix { $0 != "/" }) }

    /// Query values with everything but unreserved characters escaped, so "+", "&" and "=" in a path survive.
    static func queryEncoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")) ?? value
    }
}

/// An archive stream read from the upload's thread while the Send reads its count.
private final class LockedStream: @unchecked Sendable {
    private let lock = NSLock()
    private let stream: ArchiveStream

    init(_ stream: ArchiveStream) { self.stream = stream }

    var produced: Int64 { lock.withLock { stream.bytesProduced } }

    @Sendable func read(_ maxLength: Int) throws -> Data {
        try lock.withLock { try stream.read(maxLength: maxLength) }
    }
}

/// The most bytes the transport reported sent, and when that last grew.
final class Pushed: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64 = 0
    private var grew = ContinuousClock.now
    var value: Int64 { lock.withLock { bytes } }
    var changed: ContinuousClock.Instant { lock.withLock { grew } }
    func set(_ value: Int64) {
        lock.withLock {
            guard value > bytes else { return }
            bytes = value
            grew = .now
        }
    }
}
