import Foundation
import os

/// The last Quick Exec run on one Box: its command, output and how it ended. Held in memory only.
public struct ExecRun: Equatable, Sendable {
    public enum Stream: Sendable { case stdout, stderr, notice }

    public struct Chunk: Equatable, Sendable {
        public let stream: Stream
        public let text: String
    }

    public enum State: Equatable, Sendable {
        /// Fetching the Box token, or waiting for the Box to accept it after a Resume.
        case connecting
        case running
        case exited(code: Int?, signal: String?)
        case stopped
        case failed(String)
    }

    public static let workingDirectory = "/root/workspace"
    /// Only the newest output is kept, about this many UTF-8 bytes.
    public static let outputCap = 64 * 1024

    public let command: String
    public internal(set) var state: State = .connecting
    public private(set) var chunks: [Chunk] = []
    /// True once older output was dropped to stay under the cap.
    public private(set) var droppedOutput = false
    private var bytes = 0

    public var isInFlight: Bool { state == .connecting || state == .running }

    /// A non-zero exit, a signal, or a failure to run at all.
    public var isError: Bool {
        switch state {
        case .exited(let code, let signal): code != 0 || signal != nil
        case .failed: true
        default: false
        }
    }

    init(command: String) {
        self.command = command
    }

    mutating func apply(_ event: ExecEvent) {
        switch event {
        case .start: state = .running
        case .output(let stream, let text): append(text, to: stream)
        case .gap(let message): append("\n\(message)\n", to: .notice)
        case .exit(let code, let signal): state = .exited(code: code, signal: signal)
        }
    }

    mutating func append(_ text: String, to stream: Stream) {
        var text = text
        if text.utf8.count > Self.outputCap {
            text = String(decoding: text.utf8.suffix(Self.outputCap), as: UTF8.self)
            droppedOutput = true
        }
        chunks.append(Chunk(stream: stream, text: text))
        bytes += text.utf8.count
        while bytes > Self.outputCap, chunks.count > 1 {
            bytes -= chunks.removeFirst().text.utf8.count
            droppedOutput = true
        }
    }
}

enum ExecEvent: Equatable {
    case start
    case output(ExecRun.Stream, String)
    case gap(String)
    case exit(code: Int?, signal: String?)
}

/// Reads Zipbox's exec event stream line by line. Zipbox sends each event as an `event:` line and one `data:`
/// line of JSON, so an event is complete at its data line (the line reader drops the blank separator lines).
struct ExecEventParser {
    private var name: String?

    mutating func feed(_ line: String) throws -> ExecEvent? {
        if line.hasPrefix("event:") {
            name = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            return nil
        }
        guard line.hasPrefix("data:") else { return nil }
        defer { name = nil }
        let data = Data(line.dropFirst(5).utf8)
        struct Output: Decodable { let data: String }
        struct Gap: Decodable { let message: String }
        struct Exit: Decodable { let exitCode: Int?; let signal: String? }
        switch name {
        case "start": return .start
        case "stdout": return .output(.stdout, try JSONDecoder().decode(Output.self, from: data).data)
        case "stderr": return .output(.stderr, try JSONDecoder().decode(Output.self, from: data).data)
        case "gap": return .gap(try JSONDecoder().decode(Gap.self, from: data).message)
        case "exit":
            let exit = try JSONDecoder().decode(Exit.self, from: data)
            return .exit(code: exit.exitCode, signal: exit.signal)
        default: return nil
        }
    }
}

/// Where and how to reach one Box's own API, from `GET /sandbox/{id}`. The token never leaves memory.
struct BoxAccess: Decodable, Sendable {
    let baseUrl: String?
    let boxToken: String?
    let privateMode: Bool?
}

/// A non-2xx answer from a Box's own API, which answers errors as `{"error": "<message>"}`.
struct BoxAPIError: Error {
    let status: Int
    let message: String
    /// The size of the body that was refused, for an upload (a 413 must show it).
    let bytes: Int64?

    init(status: Int, body: String, bytes: Int64? = nil) {
        struct Envelope: Decodable { let error: String }
        self.status = status
        self.bytes = bytes
        self.message = (try? JSONDecoder().decode(Envelope.self, from: Data(body.utf8)).error) ?? "The Box answered with HTTP \(status)."
    }
}

extension ZipboxClient {
    func boxAccess(_ id: String, key: String) async throws -> BoxAccess {
        try await get("sandbox/\(id)", key: key)
    }

    /// A private Box answers only on the tailnet. Zipbox's SDKs probe `/challenge` with a 5 second deadline
    /// so a Mac off the tailnet fails fast instead of hanging; any HTTP answer means the Box is reachable.
    func canReach(_ base: URL) async -> Bool {
        do {
            _ = try await transport.send(URLRequest(url: base.appending(path: "challenge"), timeoutInterval: 5))
            return true
        } catch {
            return false
        }
    }

    /// Starts `command` through the Box's `bash -lc` and returns its event stream. Ending the stream closes
    /// the connection, and the Box kills a command whose connection closes.
    func exec(_ command: String, base: URL, token: String) async throws -> AsyncThrowingStream<String, Error> {
        // A command may stay quiet for long and Zipbox sets no deadline, so the idle timeout is the session's week.
        try await exec(["cmd": command, "cwd": ExecRun.workingDirectory], base: base, token: token, timeout: 7 * 24 * 3600)
    }

    /// Starts the command described by `body` (Zipbox's exec request) and returns its event stream.
    func exec(_ body: some Encodable, base: URL, token: String, timeout: TimeInterval) async throws -> AsyncThrowingStream<String, Error> {
        var request = URLRequest(url: base.appending(path: "exec"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (lines, response) = try await transport.lines(request)
        guard response.statusCode == 200 else {
            var body = ""
            // Only the start of an error body is read, so a Box cannot hold the request open by sending more.
            for try await line in lines {
                body += line
                if body.utf8.count >= 4096 { break }
            }
            throw BoxAPIError(status: response.statusCode, body: body)
        }
        return lines
    }
}

// MARK: Quick Exec (XYZ-001.06)

extension BoxStore {
    /// How long a 401 from the Box is retried after a Resume, before the command starts.
    public nonisolated static let execRetryWindow: Duration = .seconds(20)

    public func isExecuting(_ id: String) -> Bool { execTasks[id] != nil }

    /// Runs one command on a running Box. Ignored while that Box has a run in flight. The run belongs to the
    /// store, so it outlives the popover; only its last output is kept.
    public func runCommand(_ command: String, on id: String) {
        guard let key, execTasks[id] == nil, boxes.first(where: { $0.id == id })?.phase == .running,
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        execRuns[id] = ExecRun(command: command)
        execTasks[id] = Task { [weak self] in
            await self?.execute(command, on: id, key: key)
            self?.execTasks[id] = nil
        }
    }

    /// Closes the stream, which makes the Box kill the command.
    public func stopCommand(on id: String) {
        execTasks[id]?.cancel()
    }

    private func execute(_ command: String, on id: String, key: String) async {
        var waited = Duration.zero
        var delay = Duration.milliseconds(500)
        var isPrivate = false
        do {
            while true {
                let access = try await client.boxAccess(id, key: key)
                isPrivate = access.privateMode == true
                guard let base = access.baseUrl.flatMap(URL.init(string:)), let token = access.boxToken else {
                    throw ActionFailure(message: "The Box is not ready yet. Try again in a moment.")
                }
                guard base.scheme?.lowercased() == "https" else {
                    throw ActionFailure(message: Self.notHttpsMessage)
                }
                if isPrivate, await !client.canReach(base) {
                    try Task.checkCancellation()
                    throw ActionFailure(message: Self.tailnetMessage)
                }
                let lines: AsyncThrowingStream<String, Error>
                // The key may have been removed while the Box was asked for its token; then the token is never sent.
                try Task.checkCancellation()
                do {
                    lines = try await client.exec(command, base: base, token: token)
                } catch let error as BoxAPIError where error.status == 401 && waited + delay <= Self.execRetryWindow {
                    // Just after a Resume the Box may not have its token yet. Nothing ran, so asking again is safe.
                    try await sleep(delay)
                    waited += delay
                    delay = min(delay * 2, .seconds(4))
                    continue
                }
                // From here the command may be running, so nothing is retried.
                var parser = ExecEventParser()
                for try await line in lines {
                    guard let event = try parser.feed(line) else { continue }
                    execRuns[id]?.apply(event)
                    if case .exit = event { return }
                }
                try Task.checkCancellation()
                throw ActionFailure(message: "The connection to the Box closed before the command finished.")
            }
        } catch {
            if Task.isCancelled {
                execRuns[id]?.state = .stopped
                return
            }
            execRuns[id]?.state = .failed(execMessage(for: error, isPrivate: isPrivate))
        }
    }

    nonisolated static let tailnetMessage = "XYZ cannot reach this private Box. This Mac must be on your tailnet."
    nonisolated static let notHttpsMessage = "Zipbox gave this Box an address that is not https, so XYZ did not send it the Box token."

    private func execMessage(for error: Error, isPrivate: Bool) -> String {
        let log = Logger(subsystem: bundleIdentifier, category: "QuickExec")
        switch error {
        case let failure as ActionFailure:
            return failure.message
        case let error as BoxAPIError:
            log.error("Quick Exec failed: Box answered \(error.status)")
            return error.status == 401 ? "The Box did not accept its token. Try again in a moment." : error.message
        case let error as ZipboxError:
            log.error("Quick Exec failed: Zipbox answered \(error.status) \(error.code, privacy: .public)")
            return error.message
        case is HTTPTransport.LineTooLong:
            log.error("Quick Exec failed: the Box sent a line over the cap")
            return "The Box sent more in one line than XYZ reads, so the run was ended."
        case is DecodingError:
            log.error("Quick Exec failed: unreadable answer")
            return "XYZ could not read the Box's answer."
        default:
            log.error("Quick Exec failed: \(String(describing: type(of: error)), privacy: .public)")
            return isPrivate ? Self.tailnetMessage : "XYZ could not reach the Box. Try again."
        }
    }
}
