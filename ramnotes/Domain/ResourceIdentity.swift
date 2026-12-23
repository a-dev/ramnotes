import Foundation

/// The file ID of a note file. Saved as one plain string. Any saved text is valid, also text of an older version.
public struct FileResourceID: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(volumeUUID: String, fileID: UInt64) { rawValue = stableText(volumeUUID, fileID) }
}

/// The key of a folder: its file ID, or its path if the volume gives no ID. Saved like `FileResourceID`.
public struct FolderResourceID: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(volumeUUID: String, fileID: UInt64) { rawValue = stableText(volumeUUID, fileID) }

    public static func path(_ path: String) -> Self { Self(rawValue: "path:\(path)") }
    /// Stands for a folder that cannot be read and was never recorded. It matches no saved folder.
    public static func unavailable(_ path: String) -> Self { Self(rawValue: "unavailable:\(path)") }

    /// The part that names the volume. Nil for a path key and for text of another format.
    public var volume: String? { volumeText(rawValue) }
    public func isOnVolume(_ volume: String) -> Bool { rawValue.hasPrefix(volume) }
}

/// What a record says about the ID of a file. An absent value is different: no ID was recorded.
public enum FileEvidence: Hashable, Sendable {
    case known(FileResourceID)
    /// The file had no file ID, such as an empty file on FAT or ExFAT.
    case noFileID

    /// The evidence that a file gives now.
    public init(_ current: FileResourceID?) { self = current.map(Self.known) ?? .noFileID }

    public var isEmpty: Bool { self == .known(FileResourceID(rawValue: "")) }
    public var volume: String? {
        switch self {
        case let .known(id): volumeText(id.rawValue)
        case .noFileID: nil
        }
    }
}

extension FileEvidence: Codable {
    private static let noFileIDText = "no-file-id"

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        self = text == Self.noFileIDText ? .noFileID : .known(FileResourceID(rawValue: text))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .known(id): try container.encode(id)
        case .noFileID: try container.encode(Self.noFileIDText)
        }
    }
}

/// Comparisons where both IDs can be missing. A volume without file IDs records nothing and gives nothing
/// again later, so two missing IDs match. Other checks, such as the path, must then prove the file.
public enum ResourceMatch {
    public static func sameOrBothMissing<ID: Equatable>(_ lhs: ID?, _ rhs: ID?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (lhs?, rhs?): lhs == rhs
        default: false
        }
    }

    /// `noFileID` in a record matches nothing here. Compare two `FileEvidence` values for that.
    public static func sameOrBothMissing(_ recorded: FileEvidence?, current: FileResourceID?) -> Bool {
        sameOrBothMissing(recorded, current.map(FileEvidence.known))
    }

    /// True only when both IDs exist and are equal. Two missing IDs prove nothing.
    public static func provesSameFile(_ recorded: FileEvidence?, current: FileResourceID?) -> Bool {
        guard let recorded, let current else { return false }
        return recorded == .known(current)
    }
}

private func stableText(_ volumeUUID: String, _ fileID: UInt64) -> String { "vol:\(volumeUUID):\(fileID)" }

private func volumeText(_ text: String) -> String? {
    guard text.hasPrefix("vol:"), let end = text.lastIndex(of: ":") else { return nil }
    return String(text[...end])
}
