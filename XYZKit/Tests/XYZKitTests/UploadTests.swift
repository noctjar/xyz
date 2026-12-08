import Foundation
import Testing
@testable import XYZKit

/// The streamed upload through the real URLSession (XYZ-029.03), against the loopback server.
@Suite("Streamed upload (XYZ-029.03)", .timeLimit(.minutes(1)))
struct UploadTests {
    /// A body of `length` bytes in a pattern, pulled in reader-sized chunks; throws after `failAfter` bytes.
    final class Body: @unchecked Sendable {
        struct Broken: Error {}
        private let lock = NSLock()
        private var producedSoFar = 0
        let length: Int
        let failAfter: Int?

        init(length: Int, failAfter: Int? = nil) {
            self.length = length
            self.failAfter = failAfter
        }

        var produced: Int { lock.withLock { producedSoFar } }

        var reader: HTTPTransport.BodyReader {
            { maxLength in try self.read(maxLength) }
        }

        func read(_ maxLength: Int) throws -> Data {
            try lock.withLock {
                if let failAfter, producedSoFar >= failAfter { throw Broken() }
                let count = min(maxLength, length - producedSoFar)
                defer { producedSoFar += count }
                return Data((0..<count).map { UInt8(truncatingIfNeeded: producedSoFar + $0) })
            }
        }
    }

    final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var _values: [Int64] = []
        var values: [Int64] { lock.withLock { _values } }
        func record(_ value: Int64) { lock.withLock { _values.append(value) } }
    }

    func request(_ server: LoopbackServer, timeout: TimeInterval = 10) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/files/write?dir=/d&name=a")!,
                                 timeoutInterval: timeout)
        request.httpMethod = "POST"
        return request
    }

    @Test func theBodyIsStreamedWithItsContentLengthAndProgress() async throws {
        let server = try await LoopbackServer(readsBody: true) { _, _ in
            LoopbackServer.answer("200 OK", body: Data(#"{"path":"/d/a"}"#.utf8))
        }
        let length = 3 * 1024 * 1024 + 17
        let progress = Progress()
        let (data, response) = try await HTTPTransport.live.upload(request(server), Int64(length), Body(length: length).reader,
                                                                   progress.record)
        #expect(response.statusCode == 200)
        #expect(data == Data(#"{"path":"/d/a"}"#.utf8))
        let seen = try #require(server.requests.first)
        #expect(seen.headers["content-length"] == String(length))
        #expect(seen.headers["transfer-encoding"] == nil)
        #expect(seen.bodyBytes == length)
        #expect(progress.values.last == Int64(length))
        #expect(progress.values == progress.values.sorted())
        #expect(progress.values.count > 1)
    }

    @Test func aReaderThatThrowsCancelsTheUploadWithItsError() async throws {
        let server = try await LoopbackServer(readsBody: true) { _, _ in LoopbackServer.answer("200 OK") }
        let length = 4 * 1024 * 1024
        await #expect(throws: Body.Broken.self) {
            _ = try await HTTPTransport.live.upload(request(server), Int64(length),
                                                    Body(length: length, failAfter: 1024 * 1024).reader) { _ in }
        }
        // The whole body never reached the server, so it never answered.
        #expect(server.requests.isEmpty)
    }

    @Test func cancellingMidBodyEndsTheUpload() async throws {
        // The server takes the head and then reads nothing more, so the body stops part-way.
        let server = try await LoopbackServer { _, _ in nil }
        let length = 64 * 1024 * 1024
        let progress = Progress()
        let body = Body(length: length)
        let upload = Task {
            try await HTTPTransport.live.upload(request(server), Int64(length), body.reader, progress.record)
        }
        for _ in 0..<500 where progress.values.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!progress.values.isEmpty)
        let start = ContinuousClock.now
        upload.cancel()
        let result = await upload.result
        #expect(throws: (any Error).self) { try result.get() }
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect((progress.values.last ?? 0) < Int64(length))
        // The body thread stopped pulling: nothing more is read from the archive.
        try await Task.sleep(for: .milliseconds(200))
        let pulled = body.produced
        try await Task.sleep(for: .milliseconds(200))
        #expect(body.produced == pulled)
        #expect(pulled < length)
    }

    @Test func anUploadCancelledBeforeItStartsSendsNothing() async throws {
        let server = try await LoopbackServer(readsBody: true) { _, _ in LoopbackServer.answer("200 OK") }
        var body: Body? = Body(length: 8 * 1024 * 1024)
        weak let watched = body
        let upload = Task { [reader = body!.reader] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await HTTPTransport.live.upload(request(server), 8 * 1024 * 1024, reader) { _ in }
        }
        let result = await upload.result
        #expect(throws: (any Error).self) { try result.get() }
        #expect(try #require(watched).produced < 8 * 1024 * 1024)
        body = nil
        // The body thread ended and let go of the reader, so nothing is left blocked holding the archive open.
        for _ in 0..<200 where watched != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(watched == nil)
        #expect(server.requests.isEmpty)
    }

    @Test func aServerThatNeverAnswersEndsInATimeout() async throws {
        let server = try await LoopbackServer(readsBody: true) { _, _ in nil }
        let length = 256 * 1024
        let start = ContinuousClock.now
        await #expect(throws: URLError.self) {
            _ = try await HTTPTransport.live.upload(request(server, timeout: 1), Int64(length), Body(length: length).reader) { _ in }
        }
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(server.requests.first?.bodyBytes == length)
    }

    @Test func aRefusalBeforeTheBodyIsFinishedIsReported() async throws {
        // Answers 413 and closes as soon as the head is in, as the Box does for a declared length over its limit.
        let server = try await LoopbackServer { _, _ in
            LoopbackServer.answer("413 Payload Too Large")
        }
        // URLSession reads the answer once the server closes, and reports it rather than a broken connection.
        let length = 32 * 1024 * 1024
        let (_, response) = try await HTTPTransport.live.upload(request(server), Int64(length), Body(length: length).reader) { _ in }
        #expect(response.statusCode == 413)
        #expect(server.requests.first?.headers["content-length"] == String(length))
    }
}
