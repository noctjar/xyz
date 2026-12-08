import Foundation

/// The four Tiers XYZ knows, from Zipbox's pricing page. Only `s` is confirmed against a live Box.
public struct Tier: Equatable, Sendable {
    public let code: String
    public let name: String
    public let pricePerHour: Decimal
    public let vcpus: Int
    public let memoryGb: Int
    public let diskGb: Int

    public static let table = [
        Tier(code: "xs", name: "Tiny", pricePerHour: Decimal(string: "0.0068")!, vcpus: 1, memoryGb: 2, diskGb: 20),
        Tier(code: "s", name: "Small", pricePerHour: Decimal(string: "0.0137")!, vcpus: 2, memoryGb: 4, diskGb: 80),
        Tier(code: "m", name: "Medium", pricePerHour: Decimal(string: "0.0274")!, vcpus: 4, memoryGb: 8, diskGb: 160),
        Tier(code: "l", name: "Large", pricePerHour: Decimal(string: "0.0548")!, vcpus: 6, memoryGb: 16, diskGb: 320),
    ]

    /// The Tier card's price, such as "$0.0137/hr".
    public var priceLabel: String { "$\(pricePerHour)/hr" }

    /// What VoiceOver reads for the Tier card.
    public var accessibilityLabel: String {
        "\(name), \(vcpus) vCPU, \(memoryGb) GB memory, \(diskGb) GB disk, $\(pricePerHour) an hour"
    }

    public static func named(_ code: String) -> Tier? {
        table.first { $0.code == code }
    }
}

/// The account Credit from `GET /billing/summary`, sent as a string of millionths of a dollar.
public struct Credit: Decodable, Equatable, Sendable {
    public let microUsd: Decimal
    /// When Zipbox's grace hour ends; set only while Credit is at zero and the hour is counting down.
    public let graceUntil: Date?

    private enum CodingKeys: String, CodingKey { case balanceMicroUsd, graceUntilIso }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(String.self, forKey: .balanceMicroUsd)
        guard raw.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "-") }), let value = Decimal(string: raw) else {
            throw DecodingError.dataCorruptedError(forKey: .balanceMicroUsd, in: container, debugDescription: "Not a whole number")
        }
        microUsd = value
        graceUntil = Box.date(try container.decodeIfPresent(String.self, forKey: .graceUntilIso))
    }

    /// The popover's warning while the grace hour runs, such as "Credit is at $0.00. Zipbox pauses your running Boxes in 42 min."
    public func graceWarning(now: Date) -> String? {
        guard let graceUntil else { return nil }
        let seconds = graceUntil.timeIntervalSince(now)
        guard seconds > 0 else { return "Credit is at \(formatted). The grace hour is over; Zipbox is pausing your running Boxes." }
        let minutes = Int((seconds / 60).rounded(.up))
        return "Credit is at \(formatted). Zipbox pauses your running Boxes in \(minutes) min."
    }

    /// Dollars and cents, such as $24.87.
    public var formatted: String {
        (microUsd / 1_000_000).formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
    }
}
