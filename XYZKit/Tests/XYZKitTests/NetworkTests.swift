import Foundation
import ImageIO
import Network
import Testing
@testable import XYZKit

/// A tiny HTTP/1.1 server on the loopback interface, so `HTTPTransport.live` and its real URLSession are tested
/// without the network. Each request's head is recorded; `respond` returns the whole raw answer for a path, or nil
/// to never answer (the connection stays open and nothing more is read). With `readsBody`, the answer waits for the
/// whole Content-Length body, whose size is recorded; without it, the answer goes out as soon as the head is in.
final class LoopbackServer: @unchecked Sendable {
    struct Request: Equatable {
        let path: String
        let headers: [String: String]
        var bodyBytes = 0
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "LoopbackServer")
    private let lock = NSLock()
    private var _requests: [Request] = []
    private let respond: @Sendable (Request, Int) -> Data?
    private let readsBody: Bool
    private var open: [NWConnection] = []
    var requests: [Request] { lock.withLock { _requests } }
    private(set) var port: Int = 0

    init(readsBody: Bool = false, respond: @escaping @Sendable (_ request: Request, _ port: Int) -> Data?) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
        self.respond = respond
        self.readsBody = readsBody
        listener.newConnectionHandler = { [unowned self] connection in
            connection.start(queue: queue)
            receive(on: connection, head: Data())
        }
        let ready = AsyncStream<Void>.makeStream()
        // Ends on any settled state, so a listener that cannot start fails the test instead of hanging it.
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.continuation.finish()
            default: break
            }
        }
        listener.start(queue: queue)
        for await _ in ready.stream {}
        guard let port = listener.port, listener.state == .ready else { throw URLError(.cannotConnectToHost) }
        self.port = Int(port.rawValue)
    }

    deinit {
        listener.cancel()
        lock.withLock { open }.forEach { $0.cancel() }
    }

    static func answer(_ status: String, headers: [String] = [], body: Data = Data()) -> Data {
        let head = (["HTTP/1.1 \(status)", "Content-Length: \(body.count)", "Connection: close"] + headers)
            .joined(separator: "\r\n") + "\r\n\r\n"
        return Data(head.utf8) + body
    }

    private func receive(on connection: NWConnection, head: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, done, _ in
            var head = head
            if let data { head.append(data) }
            guard let end = head.range(of: Data("\r\n\r\n".utf8)) else {
                if done { connection.cancel() } else { receive(on: connection, head: head) }
                return
            }
            let lines = String(decoding: head[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let path = lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? ""
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let request = Request(path: path, headers: headers)
            let length = readsBody ? Int(headers["content-length"] ?? "") ?? 0 : 0
            readBody(on: connection, request: request, have: head.count - end.upperBound, length: length)
        }
    }

    private func readBody(on connection: NWConnection, request: Request, have: Int, length: Int) {
        guard have >= length else {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, done, _ in
                if done && data == nil { connection.cancel(); return }
                readBody(on: connection, request: request, have: have + (data?.count ?? 0), length: length)
            }
            return
        }
        var request = request
        request.bodyBytes = have
        lock.withLock { _requests.append(request) }
        guard let answer = respond(request, port) else {
            lock.withLock { open.append(connection) }
            return
        }
        connection.send(content: answer, completion: .contentProcessed { _ in connection.cancel() })
    }
}

@Suite("Network layer (XYZ-015)", .timeLimit(.minutes(1)))
struct NetworkTests {
    // Unique to each run, so a copy left by an earlier run cannot be mistaken for one written now.
    static let token = "bt_made_up_loopback_\(UUID().uuidString)"
    static let key = "zb_test_loopback_\(UUID().uuidString)"

    func request(_ server: LoopbackServer, host: String = "127.0.0.1", _ path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://\(host):\(server.port)\(path)")!, timeoutInterval: 5)
        request.setValue("Bearer \(Self.key)", forHTTPHeaderField: "Authorization")
        return request
    }

    @Test func theLiveSessionIsEphemeralWithNoCacheCookiesOrCredentials() {
        let configuration = HTTPTransport.session.configuration
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }

    /// Every file under this process's cache folder, read after the moment the shared session takes to write its cache.
    func cachedFiles() async throws -> [(String, Data)] {
        try await Task.sleep(for: .milliseconds(500))
        let folder = URL.cachesDirectory.appending(path: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName)
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return files.map { ($0.lastPathComponent, (try? Data(contentsOf: $0)) ?? Data()) }
    }

    @Test func aCacheableAnswerWithATokenIsNeverKept() async throws {
        let body = Data(#"{"boxToken":"\#(Self.token)"}"#.utf8)
        let server = try await LoopbackServer { _, _ in
            LoopbackServer.answer("200 OK", headers: ["Cache-Control: public, max-age=3600"], body: body)
        }
        for _ in 0..<2 {
            let (data, response) = try await HTTPTransport.live.send(request(server, "/sandbox/sbx_0001"))
            #expect(response.statusCode == 200)
            #expect(data == body)
        }
        // A cached answer would have been served without asking the server again.
        #expect(server.requests.count == 2)
        // Nothing under this process's cache folder holds the key or the token. The shared
        // session writes its cache a moment after the answer, so the check waits for that first.
        for (file, contents) in try await cachedFiles() {
            #expect(contents.range(of: Data(Self.token.utf8)) == nil, "\(file) holds the token")
            #expect(contents.range(of: Data(Self.key.utf8)) == nil, "\(file) holds the key")
        }
    }

    @Test func aRedirectToAnotherHostIsRefusedAndGetsNoAuthorization() async throws {
        let server = try await LoopbackServer { request, port in
            request.path == "/start"
                ? LoopbackServer.answer("302 Found", headers: ["Location: http://localhost:\(port)/landed"])
                : LoopbackServer.answer("200 OK")
        }
        let (_, response) = try await HTTPTransport.live.send(request(server, "/start"))
        #expect(response.statusCode == 302)
        #expect(server.requests.map(\.path) == ["/start"])
    }

    @Test func aRedirectOnTheSameOriginIsFollowed() async throws {
        let server = try await LoopbackServer { request, port in
            request.path == "/start"
                ? LoopbackServer.answer("302 Found", headers: ["Location: http://127.0.0.1:\(port)/landed"])
                : LoopbackServer.answer("200 OK")
        }
        let (_, response) = try await HTTPTransport.live.send(request(server, "/start"))
        #expect(response.statusCode == 200)
        #expect(server.requests.map(\.path) == ["/start", "/landed"])
    }

    @Test(arguments: [
        ("https://api.tribes.xyz/a", "https://api.tribes.xyz/b", true),
        ("https://api.tribes.xyz/a", "https://API.tribes.xyz/b", true),
        ("https://api.tribes.xyz/a", "http://api.tribes.xyz/a", false),
        ("https://api.tribes.xyz/a", "https://evil.example/a", false),
        ("https://box.zbox.sh/a", "https://box.zbox.sh.evil.example/a", false),
        ("https://api.tribes.xyz/a", "https://api.tribes.xyz:8443/a", false),
        ("http://127.0.0.1:80/a", "http://localhost:80/a", false),
    ] as [(String, String, Bool)])
    func redirectRule(from: String, to: String, allowed: Bool) {
        #expect(SameOriginRedirects.allows(from: URL(string: from), to: URL(string: to)) == allowed)
    }

    @Test func aStreamLineOverTheCapEndsTheStreamWithAnError() async throws {
        let long = Data(repeating: UInt8(ascii: "a"), count: HTTPTransport.lineCap + 1)
        let server = try await LoopbackServer { _, _ in
            LoopbackServer.answer("200 OK", body: Data("event: start\r\n".utf8) + long + Data("\n".utf8))
        }
        let (lines, _) = try await HTTPTransport.live.lines(request(server, "/exec"))
        var received: [String] = []
        await #expect(throws: HTTPTransport.LineTooLong.self) {
            for try await line in lines { received.append(line) }
        }
        #expect(received == ["event: start"])
    }

    @Test func streamLinesSplitOnAnyLineBreakAndSkipEmptyOnes() async throws {
        let server = try await LoopbackServer { _, _ in
            LoopbackServer.answer("200 OK", body: Data("id: 1\r\nevent: start\n\ndata: {}\rlast".utf8))
        }
        let (lines, _) = try await HTTPTransport.live.lines(request(server, "/exec"))
        var received: [String] = []
        for try await line in lines { received.append(line) }
        #expect(received == ["id: 1", "event: start", "data: {}", "last"])
    }

    /// The build check for "one session": no source file in XYZKit or App may reach for URLSession.shared.
    @Test func noSourceUsesTheSharedSession() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../..").standardizedFileURL
        var checked = 0
        for folder in ["XYZKit/Sources", "App"] {
            let files = FileManager.default.enumerator(at: root.appending(path: folder), includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
            for file in files {
                checked += 1
                let source = try String(contentsOf: file, encoding: .utf8)
                #expect(!source.contains("URLSession.shared"), "\(file.lastPathComponent) uses URLSession.shared")
                // AsyncImage always loads through the shared session (XYZ-018).
                #expect(!source.contains("AsyncImage("), "\(file.lastPathComponent) uses AsyncImage")
            }
        }
        #expect(checked > 10)
    }

    // MARK: Box images (XYZ-018)

    /// A real 300 x 200 PNG, unique to each run (a text chunk) so a copy an earlier run cached cannot match.
    static let png: Data = {
        let context = CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        let text = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: UUID().uuidString]] as CFDictionary
        CGImageDestinationAddImage(destination, context.makeImage()!, text)
        CGImageDestinationFinalize(destination)
        return out as Data
    }()

    @Test func aBoxImageLoadsThroughTheSessionAndIsNeverCached() async throws {
        let server = try await LoopbackServer { _, _ in
            LoopbackServer.answer("200 OK", headers: ["Content-Type: image/png", "Cache-Control: public, max-age=3600"], body: Self.png)
        }
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/images/box.png"))
        for _ in 0..<2 {
            let image = try #require(await ZipboxImage.load(url))
            // Decoded at tile size, never at the full size Zipbox sends.
            #expect(max(image.width, image.height) == LocalIcons.side)
        }
        #expect(server.requests.count == 2)
        #expect(server.requests.allSatisfy { $0.headers["authorization"] == nil })
        for (file, contents) in try await cachedFiles() {
            #expect(contents.range(of: Self.png) == nil, "\(file) holds the image")
        }
    }

    @Test(arguments: [
        ("not found", LoopbackServer.answer("404 Not Found", body: png)),
        ("not an image", LoopbackServer.answer("200 OK", body: Data("<html>hello</html>".utf8))),
        ("over the cap", LoopbackServer.answer("200 OK", body: png + Data(count: ZipboxImage.maxBytes))),
        // No Content-Length: the body ends when the connection closes, so only the read cap stops it.
        ("over the cap, no length", Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n".utf8) + png + Data(count: ZipboxImage.maxBytes)),
    ])
    func aBoxImageThatFailsGivesNothing(_ label: String, answer: Data) async throws {
        let server = try await LoopbackServer { _, _ in answer }
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/images/box.png"))
        #expect(await ZipboxImage.load(url) == nil, "\(label)")
        #expect(server.requests.count == 1)
    }
}
