import Foundation
import os

/// What the New Box form sends. Equal requests share one idempotency key (see `BoxStore.createBox`).
public struct NewBox: Equatable, Sendable {
    public var name: String
    public var tier: String
    public var mailbox: Bool

    public init(name: String = "", tier: String = "s", mailbox: Bool = true) {
        self.name = name
        self.tier = tier
        self.mailbox = mailbox
    }

    /// Every Name lives under this domain: `<name>.zbox.sh` and `<name>@zbox.sh`.
    public static let domain = "zbox.sh"

    /// The first of Zipbox's Name rules that `name` breaks, or nil when Zipbox will accept it.
    /// Mirrors openapi.json: minLength 4 and `^(?!.*--)[a-z](?:[a-z0-9-]{0,53}[a-z0-9])?$`.
    public static func nameProblem(_ name: String) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        if name.isEmpty { return "Enter a Name." }
        if !name.allSatisfy(allowed.contains) { return "Use only lowercase letters, digits and hyphens." }
        if !name.first!.isLetter { return "Start with a letter." }
        if name.count < 4 { return "Use at least 4 characters." }
        if name.count > 55 { return "Use at most 55 characters." }
        if name.last == "-" { return "End with a letter or digit." }
        if name.contains("--") { return "Use single hyphens, not two in a row." }
        return nil
    }

    static let taken = ActionFailure(message: "This Name is taken. Choose another.")

    /// A clear message for each refusal the form can fix; anything else shows Zipbox's own message.
    static func failure(for error: Error) -> ActionFailure {
        switch error {
        case let error as ZipboxError:
            log.error("Create failed: \(error.status) \(error.code, privacy: .public)")
            switch error.code {
            case "name_taken": return taken
            case "machine_limit_reached":
                return ActionFailure(message: "Your account holds 250 Names, Zipbox's limit. Reuse the Name of a deleted Box.")
            case "insufficient_credits":
                return ActionFailure(message: "Zipbox needs Credit to boot a Box.", needsCredit: true)
            default:
                return ActionFailure(message: error.message, needsCredit: error.status == 402)
            }
        default:
            log.error("Create failed: \(String(describing: error), privacy: .public)")
            return ActionFailure(message: "XYZ could not reach Zipbox. Boot Box again to retry; it will not create a second Box.")
        }
    }

    /// True when Zipbox may have created the Box anyway, so a retry must replay the same idempotency key.
    static func outcomeUnknown(_ error: Error) -> Bool {
        guard let error = error as? ZipboxError else { return true }
        return error.retryable || error.status >= 500 || error.status == 429
    }

    private static let log = Logger(subsystem: bundleIdentifier, category: "NewBox")
}

extension BoxStore {
    /// The Name check the form shows as it is typed: Zipbox's rules, then the Names already in the list.
    public func nameProblem(_ name: String) -> String? {
        NewBox.nameProblem(name) ?? (boxes.contains { $0.name == name } ? "You already have a Box with this Name." : nil)
    }
}

struct CreatedBox: Sendable {
    let box: Box
    /// False when Zipbox handed back a Box that already had this Name instead of creating one.
    let created: Bool
}

extension ZipboxClient {
    /// `POST /sandbox/identity/claim`. The answer carries a boxToken, which is never logged.
    func createBox(_ request: NewBox, timeZone: String, idempotencyKey: String, key: String) async throws -> CreatedBox {
        struct Body: Encodable {
            let name: String
            let tier: String
            let mailbox: Bool
            let timeZone: String
        }
        struct Claim: Decodable { let created: Bool }

        var http = URLRequest(url: Self.controlPlane.appending(path: "sandbox/identity/claim"))
        http.httpMethod = "POST"
        http.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        http.setValue("application/json", forHTTPHeaderField: "Accept")
        http.setValue("application/json", forHTTPHeaderField: "Content-Type")
        http.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        http.httpBody = try JSONEncoder().encode(Body(name: request.name, tier: request.tier, mailbox: request.mailbox, timeZone: timeZone))
        let (data, response) = try await transport.send(http)
        guard (200..<300).contains(response.statusCode) else {
            throw ZipboxError(status: response.statusCode, body: data)
        }
        // The answer names the Box `sandboxId`; read it as the list's `id`.
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .custom { path in
            let key = path.last!
            return key.stringValue == "sandboxId" ? AnyKey("id") : key
        }
        return CreatedBox(box: try decoder.decode(Box.self, from: data), created: try JSONDecoder().decode(Claim.self, from: data).created)
    }
}

private struct AnyKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
