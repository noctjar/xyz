import Foundation

extension Box {
    /// One of Zipbox's `allowedActions`, kept as the raw string so an action XYZ does not know still decodes.
    public struct Action: RawRepresentable, Decodable, Hashable, Sendable {
        public let rawValue: String

        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        public static let pause = Action(rawValue: "pause")
        public static let resume = Action(rawValue: "resume")
        public static let cancelTransition = Action(rawValue: "cancel_transition")
        public static let restart = Action(rawValue: "restart")
        public static let delete = Action(rawValue: "delete")
        public static let fork = Action(rawValue: "fork")
    }

    public func allows(_ action: Action) -> Bool {
        allowedActions?.contains(action) ?? false
    }
}

/// Why an action on one Box failed, shown on that Box.
public struct ActionFailure: Error, Equatable, Sendable {
    public let message: String
    /// Zipbox refused for lack of Credit; the row links to billing.
    public let needsCredit: Bool
    let kind: Kind

    public static let billing = URL(string: "https://zipbox.ai/billing")!

    /// XYZ-028: whether the line can go by itself at the next good refresh.
    enum Kind: Sendable {
        /// Zipbox refused, or XYZ found the action did not take effect: stays until dismissed or the next action.
        case refusal
        /// The request did not get through (see `didNotGetThrough`): the next good refresh shows where the Box is.
        case unreachable
    }

    init(message: String, needsCredit: Bool = false, kind: Kind = .refusal) {
        self.message = message
        self.needsCredit = needsCredit
        self.kind = kind
    }

    /// Transport errors (offline, timeout, connection lost), and 5xx and 429, where Zipbox answered without refusing
    /// the action. A redirect the session refused arrives as a 3xx ZipboxError and a decoding failure as a
    /// DecodingError: neither is a connection problem, so neither counts.
    static func didNotGetThrough(_ error: Error) -> Bool {
        if let error = error as? ZipboxError { return error.status >= 500 || error.status == 429 }
        return error is URLError
    }
}

extension ActionFailure {
    /// A Pause, Resume or Cancel that Zipbox accepted, after which a poll showed the Box in `phase`.
    static func didNotTakeEffect(_ action: Box.Action, name: String, phase: Phase) -> ActionFailure {
        let message = switch (action, phase) {
        case (.pause, .running): "\(name) is still running and still billing. The Pause did not take effect. Try again."
        case (.resume, .paused): "\(name) is still paused. The Resume did not take effect. Try again."
        case (_, .paused): "\(name) finished pausing, so the Cancel did not take effect. It is paused and not billing."
        case (_, .running): "\(name) finished resuming, so the Cancel did not take effect. It is running and billing."
        default: "\(name) shows \(phase.rawValue.replacingOccurrences(of: "_", with: " ")) and may still be billing. "
            + (action == .pause ? "The Pause did not take effect. Try again."
                : action == .resume ? "The Resume did not take effect. Try again." : "The Cancel did not take effect.")
        }
        return ActionFailure(message: message)
    }

    /// A Pause that did not get through, after which the first good refresh showed the Box still running.
    static func pauseDidNotReach(_ name: String) -> ActionFailure {
        ActionFailure(message: "\(name) is still running and still billing. The Pause did not reach Zipbox. Try again.")
    }

    /// An accepted Pause whose Box is still on its way down after `seconds`.
    static func pauseNotFinished(_ name: String, after seconds: TimeInterval) -> ActionFailure {
        ActionFailure(message: "\(name) is still stopping after \(Int(seconds / 60)) minutes and may still be billing. The Pause has not finished yet.")
    }
}

/// Posts the one macOS notification for a Pause that did not take effect, or for a Send that ended. The app wires it to
/// UNUserNotificationCenter; tests pass a fake, so no test asks for permission or posts a real notification.
public struct PauseNotifier: Sendable {
    /// Asked once, on the first Pause or Send press. False or a throw means no notifications; the in-app line still shows.
    public var requestPermission: @Sendable () async throws -> Bool
    /// The Box Name and the same message the Box shows, nothing else.
    public var post: @Sendable (_ boxName: String, _ message: String) async throws -> Void

    public init(requestPermission: @escaping @Sendable () async throws -> Bool,
                post: @escaping @Sendable (_ boxName: String, _ message: String) async throws -> Void) {
        self.requestPermission = requestPermission
        self.post = post
    }
}

struct CancelResult: Decodable, Sendable {
    /// `cleared`, `cancelling`, `none` or `refused`.
    let outcome: String
    let reason: String?
}

extension ZipboxClient {
    /// 200 means paused, 202 means the Pause is landing; both return the Box.
    public func pause(_ id: String, key: String) async throws -> Box {
        try await post("sandbox/\(id)/pause", key: key)
    }

    /// 200 means ready, 202 means coming up; both return the Box.
    public func resume(_ id: String, key: String) async throws -> Box {
        try await post("sandbox/\(id)/resume", key: key)
    }

    func cancelTransition(_ id: String, key: String) async throws -> CancelResult {
        try await post("sandbox/\(id)/transition/cancel", key: key)
    }

    /// Hard restart; files survive. Usually 202, since a restart is a boot. Returns the Box.
    public func restart(_ id: String, key: String) async throws -> Box {
        try await post("sandbox/\(id)/reset", key: key)
    }

    /// Zipbox answers 200 `{success: true}`; the Box then moves through `deleting` to `gone`.
    func delete(_ id: String, keepBackup: Bool, key: String) async throws {
        struct Body: Encodable { let archiveBeforeDestroy: Bool }
        struct Done: Decodable {}
        let _: Done = try await post("sandbox/\(id)", method: "DELETE", key: key,
                                     body: try JSONEncoder().encode(Body(archiveBeforeDestroy: keepBackup)))
    }

    func post<T: Decodable>(_ path: String, method: String = "POST", key: String, body: Data? = nil, idempotencyKey: String? = nil) async throws -> T {
        var request = URLRequest(url: Self.controlPlane.appending(path: path))
        request.httpMethod = method
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let idempotencyKey { request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key") }
        let (data, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw ZipboxError(status: response.statusCode, body: data)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
