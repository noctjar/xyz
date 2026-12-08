import Foundation
import os

/// The single test seam: everything XYZ sends to Zipbox goes through `send`.
public struct HTTPTransport: Sendable {
    public var send: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    /// The response body as it arrives, one line at a time (Quick Exec's event stream). Empty lines are not delivered.
    public var lines: @Sendable (URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse)

    /// The next bytes of an upload body, at most `maxLength`; empty at the end. Called from one thread at a time.
    public typealias BodyReader = @Sendable (_ maxLength: Int) throws -> Data

    /// Sends a body of `length` bytes pulled from the reader (a Send's archive), calling `progress` with the bytes
    /// sent so far. A reader that throws cancels the request and the error is rethrown; so does cancelling the task.
    public var upload: @Sendable (_ request: URLRequest, _ length: Int64, _ body: @escaping BodyReader,
                                  _ progress: @escaping @Sendable (Int64) -> Void) async throws -> (Data, HTTPURLResponse)

    /// Streams by reading the whole body through `send`.
    public init(send: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.init(send: send) { request in
            let (data, response) = try await send(request)
            let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
            return (AsyncThrowingStream { continuation in
                lines.forEach { continuation.yield($0) }
                continuation.finish()
            }, response)
        }
    }

    public init(send: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse),
                lines: @escaping @Sendable (URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse)) {
        self.send = send
        self.lines = lines
        // ponytail: holds the whole body in memory, which only test transports use; `live` streams.
        self.upload = { request, _, body, progress in
            var request = request
            var data = Data()
            while case let chunk = try body(1 << 16), !chunk.isEmpty {
                data.append(chunk)
                progress(Int64(data.count))
            }
            request.httpBody = data
            return try await send(request)
        }
    }

    /// The longest line `lines` delivers; a longer one ends the stream with `LineTooLong`, so a Box cannot exhaust memory.
    public static let lineCap = 1 << 20

    public struct LineTooLong: Error {}

    public static let live: HTTPTransport = {
        var live = HTTPTransport(send: liveSend, lines: liveLines)
        live.upload = { try await StreamedUpload.run($0, length: $1, body: $2, progress: $3) }
        return live
    }()

    private static let liveSend: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse) = { request in
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    private static let liveLines: @Sendable (URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) = { request in
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        // Ending the stream (the reader stops or is cancelled) cancels the request, which closes the connection.
        return (AsyncThrowingStream { continuation in
            let reader = Task {
                do {
                    var line: [UInt8] = []
                    for try await byte in bytes {
                        if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
                            if !line.isEmpty { continuation.yield(String(decoding: line, as: UTF8.self)) }
                            line.removeAll(keepingCapacity: true)
                        } else {
                            guard line.count < lineCap else { throw LineTooLong() }
                            line.append(byte)
                        }
                    }
                    if !line.isEmpty { continuation.yield(String(decoding: line, as: UTF8.self)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }, http)
    }

    /// Every request XYZ makes goes through this one session. Ephemeral keeps caches, cookies and credentials in
    /// memory only, so neither the API key nor a Box token reaches ~/Library/Caches; the cache is turned off as well.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: SameOriginRedirects(), delegateQueue: nil)
    }()
}

/// Foundation copies a request's headers, Authorization included, onto the redirected request. A redirect is
/// followed only when it keeps the scheme, host and port; any other answers the caller with the redirect itself.
final class SameOriginRedirects: NSObject, URLSessionTaskDelegate {
    static func allows(from old: URL?, to new: URL?) -> Bool {
        guard let old, let new else { return false }
        return old.scheme?.lowercased() == new.scheme?.lowercased()
            && old.host()?.lowercased() == new.host()?.lowercased()
            && old.port == new.port
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard Self.allows(from: task.originalRequest?.url, to: request.url) else {
            Logger(subsystem: bundleIdentifier, category: "HTTP").error("Refused a redirect to another origin")
            return nil
        }
        return request
    }
}

/// `HTTPTransport.live.upload`: an upload task on the one session whose body is a bound stream pair, fed from a
/// thread of its own by the body reader, so memory stays at one chunk. Content-Length is set from the known length,
/// so the body is not sent chunked. The task's own delegate reports progress and collects the answer.
///
/// URLSession reads the answer only once it has sent the body or the connection fails, so an early refusal (413)
/// arrives either as that answer or as a connection error; nothing here tries to read an answer early.
final class StreamedUpload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// The most of an answer kept; a Box answers a write with a short JSON object.
    static let answerCap = 64 * 1024
    static let chunk = 1 << 16

    private let lock = NSLock()
    private let output: OutputStream
    private var input: InputStream?
    private var answer = Data()
    private var bodyError: Error?
    private var finished = false
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private let progress: @Sendable (Int64) -> Void

    private init(input: InputStream, output: OutputStream, progress: @escaping @Sendable (Int64) -> Void) {
        self.output = output
        self.input = input
        self.progress = progress
    }

    static func run(_ request: URLRequest, length: Int64, body: @escaping HTTPTransport.BodyReader,
                    progress: @escaping @Sendable (Int64) -> Void) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.setValue(String(length), forHTTPHeaderField: "Content-Length")
        var maybeInput: InputStream?
        var maybeOutput: OutputStream?
        Stream.getBoundStreams(withBufferSize: chunk, inputStream: &maybeInput, outputStream: &maybeOutput)
        guard let input = maybeInput, let output = maybeOutput else { throw URLError(.cannotCreateFile) }
        let upload = StreamedUpload(input: input, output: output, progress: progress)
        let task = HTTPTransport.session.uploadTask(withStreamedRequest: request)
        task.delegate = upload
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                upload.lock.withLock { upload.continuation = continuation }
                let writer = Thread { upload.feed(from: body, task: task) }
                writer.name = "XYZ upload body"
                writer.start()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Writes only when the bound stream has room, so the thread never blocks inside a write and stops as soon as
    /// the task has ended, even when URLSession never opened the reading end (cancelled before it started).
    private func feed(from body: HTTPTransport.BodyReader, task: URLSessionTask) {
        output.open()
        defer { output.close() }
        do {
            while case let chunk = try body(Self.chunk), !chunk.isEmpty {
                var offset = 0
                while offset < chunk.count {
                    if lock.withLock({ finished }) || output.streamStatus == .error || output.streamStatus == .closed { return }
                    guard output.hasSpaceAvailable else {
                        // ponytail: polls every millisecond while the network drains the 64 KiB buffer.
                        usleep(1000)
                        continue
                    }
                    let count = chunk.withUnsafeBytes { raw in
                        output.write(raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self), maxLength: raw.count - offset)
                    }
                    guard count > 0 else { return }
                    offset += count
                }
            }
        } catch {
            lock.withLock { bodyError = error }
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void) {
        // Given once: a body that was already sent cannot be read again, so a retransmission fails the task.
        completionHandler(lock.withLock {
            defer { input = nil }
            return input
        })
    }

    /// A redirect would need the body again, so it is never followed: the redirect itself is the answer.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        progress(totalBytesSent)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock {
            if answer.count < Self.answerCap { answer.append(data.prefix(Self.answerCap - answer.count)) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.withLock { finished = true }
        let (continuation, answer, bodyError) = lock.withLock {
            defer { self.continuation = nil }
            return (self.continuation, self.answer, self.bodyError)
        }
        if let bodyError {
            continuation?.resume(throwing: bodyError)
        } else if let error {
            continuation?.resume(throwing: error)
        } else if let http = task.response as? HTTPURLResponse {
            continuation?.resume(returning: (answer, http))
        } else {
            continuation?.resume(throwing: URLError(.badServerResponse))
        }
    }
}

/// A non-2xx answer from Zipbox, mapped from its error envelope when it sends one.
public struct ZipboxError: Error, Equatable, Sendable {
    public let status: Int
    public let code: String
    public let message: String
    public let retryable: Bool
    public let retryAfterMs: Int?

    init(status: Int, body: Data) {
        struct Envelope: Decodable {
            struct Body: Decodable {
                let code: String
                let message: String
                let retryable: Bool?
                let retryAfterMs: Int?
            }
            let error: Body
        }
        let envelope = try? JSONDecoder().decode(Envelope.self, from: body).error
        self.status = status
        self.code = envelope?.code ?? "http_\(status)"
        self.message = envelope?.message ?? "Zipbox answered with HTTP \(status)."
        self.retryable = envelope?.retryable ?? false
        self.retryAfterMs = envelope?.retryAfterMs
    }
}

/// The only code that knows Zipbox's wire format.
public struct ZipboxClient: Sendable {
    public static let controlPlane = URL(string: "https://api.tribes.xyz")!

    let transport: HTTPTransport

    public init(transport: HTTPTransport = .live) {
        self.transport = transport
    }

    public func whoami(key: String) async throws -> Account {
        try await get("account/whoami", key: key)
    }

    public func credit(key: String) async throws -> Credit {
        try await get("billing/summary", key: key)
    }

    public func listBoxes(key: String) async throws -> [Box] {
        try await get("sandbox", key: key)
    }

    func get<T: Decodable>(_ path: String, key: String) async throws -> T {
        var request = URLRequest(url: Self.controlPlane.appending(path: path))
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw ZipboxError(status: response.statusCode, body: data)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

public struct Account: Decodable, Equatable, Sendable {
    public let userId: String
    public let username: String?
}
