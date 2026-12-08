import Foundation
import os

extension Box {
    /// The Fork making a Box, as its row carries it while the Fork runs.
    public struct ForkProgress: Decodable, Equatable, Sendable {
        /// `preparing_identity`, `queued`, `capturing`, `copying`, `starting`, `complete`, `cancelling`, `cancelled` or `failed`.
        public let phase: String
        public let error: Problem?

        public struct Problem: Decodable, Equatable, Sendable {
            public let message: String
        }
    }

    /// How far the Fork making this Box has got, such as "Fork: copying"; nil when no Fork is running.
    public var forkText: String? {
        guard let phase = fork?.phase, phase != "complete" else { return nil }
        let words = ["preparing_identity": "preparing", "capturing": "capturing source"][phase]
        return "Fork: \(words ?? phase.replacingOccurrences(of: "_", with: " "))"
    }
}

extension ActionFailure {
    /// A clear message for each refusal of a Fork request. Anything else keeps Zipbox's own message.
    static func fork(_ error: Error) -> Error {
        guard let error = error as? ZipboxError else {
            log.error("Fork failed: \(String(describing: error), privacy: .public)")
            guard didNotGetThrough(error) else {
                return ActionFailure(message: "XYZ could not read Zipbox's answer. Fork again to retry; it will not create a second Box.")
            }
            return ActionFailure(message: "XYZ could not reach Zipbox. Fork again to retry; it will not create a second Box.", kind: .unreachable)
        }
        log.error("Fork failed: \(error.status) \(error.code, privacy: .public)")
        switch error.code {
        case "name_taken": return NewBox.taken
        case "source_busy": return ActionFailure(message: "Zipbox is busy with this Box. Try the Fork again in a minute.")
        case "insufficient_credits": return ActionFailure(message: "Zipbox needs Credit to Fork a Box.", needsCredit: true)
        default: return error
        }
    }

    /// The Fork was accepted but did not finish; shown on the source Box.
    static func forkDidNotFinish(_ name: String, _ reason: String?) -> ActionFailure {
        ActionFailure(message: "The Fork \(name) failed: \(reason ?? "Zipbox removed the new Box.") Fork again to retry.")
    }

    private static let log = Logger(subsystem: bundleIdentifier, category: "Fork")
}

extension ZipboxClient {
    /// `POST /sandbox/{id}/fork` answers 202 with the new Box, which is null once a failed Fork removed it.
    /// The source pauses for the copy and resumes after; a paused source stays paused.
    func fork(_ id: String, name: String, idempotencyKey: String, key: String) async throws -> Box? {
        struct Body: Encodable {
            let name: String
            let sourcePolicy = "pause_and_resume"
        }
        struct Accepted: Decodable { let sandbox: Box? }
        let accepted: Accepted = try await post("sandbox/\(id)/fork", key: key, body: try JSONEncoder().encode(Body(name: name)),
                                                idempotencyKey: idempotencyKey)
        return accepted.sandbox
    }
}
