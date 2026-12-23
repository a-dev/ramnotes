import Foundation

public struct NoteID: Hashable, Codable, Sendable {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
}

public struct CollectionToken: Hashable, Codable, Sendable {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
}

public struct FileRevision: Hashable, Codable, Sendable {
    public init(fingerprint: String, modifiedAt: Date) {
        self.fingerprint = fingerprint
        self.modifiedAt = modifiedAt
    }

    public let fingerprint: String
    public let modifiedAt: Date
}

public enum RevisionLimit {
    /// The largest revision a saved file may hold. A real session never counts from here to `UInt64.max`.
    public static let maximum = UInt64.max / 2

    fileprivate enum CodingKeys: String, CodingKey { case rawValue }

    fileprivate static func decodeRawValue(from decoder: Decoder) throws -> UInt64 {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let value = try fields.decode(UInt64.self, forKey: .rawValue)
        guard value <= maximum else {
            throw DecodingError.dataCorruptedError(forKey: .rawValue, in: fields, debugDescription: "Revision is out of range.")
        }
        return value
    }
}

public struct EditRevision: Hashable, Comparable, Codable, Sendable {
    public init(rawValue: UInt64) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws { rawValue = try RevisionLimit.decodeRawValue(from: decoder) }

    public static let zero = Self(rawValue: 0)

    public let rawValue: UInt64
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct LocationRevision: Hashable, Comparable, Codable, Sendable {
    public init(rawValue: UInt64 = 0) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws { rawValue = try RevisionLimit.decodeRawValue(from: decoder) }

    public private(set) var rawValue: UInt64 = 0
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public func matches(_ requested: Self) -> Bool { self == requested }
    public func advanced() -> Self { Self(rawValue: rawValue + 1) }
    public mutating func advance() { self = advanced() }
}
