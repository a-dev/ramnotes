import Foundation

/// A supported plain-text note extension, without the leading period.
public enum NoteFileExtension: String, CaseIterable, Codable, Sendable {
    case markdown = "md"
    case text = "txt"

    public init?(urlPathExtension: String) {
        guard let match = Self.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(urlPathExtension) == .orderedSame }) else {
            return nil
        }
        self = match
    }

    public var suffix: String { ".\(rawValue)" }

    public static let defaultForNewNotes: NoteFileExtension = .markdown
}

public struct NoteFilenameGenerator: Sendable {
    private let randomIndex: @Sendable (Range<Int>) -> Int
    private let fileExtension: NoteFileExtension

    public init(fileExtension: NoteFileExtension = .defaultForNewNotes, randomIndex: @escaping @Sendable (Range<Int>) -> Int = { Int.random(in: $0) }) {
        self.fileExtension = fileExtension
        self.randomIndex = randomIndex
    }

    public func next() -> String {
        next(fileExtension: fileExtension)
    }

    public func next(fileExtension: NoteFileExtension) -> String {
        let words = (0..<3).map { _ in Self.words[randomIndex(Self.words.indices)] }
        return "rn-" + words.joined(separator: "-") + fileExtension.suffix
    }
}

/// A user-supplied plain-text filename. Creation and collision handling are I/O.
public struct NoteFilename: Equatable, Sendable {
    public let rawValue: String
    public let fileExtension: NoteFileExtension

    public init?(_ name: String) {
        guard let fileExtension = Self.fileExtension(of: name),
              name.count > fileExtension.rawValue.count + 1,
              !name.dropLast(fileExtension.rawValue.count + 1).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.contains("/"), !name.contains(":"), !name.contains("\0") else { return nil }
        rawValue = name
        self.fileExtension = fileExtension
    }

    public static func fileExtension(of filename: String) -> NoteFileExtension? {
        guard let dot = filename.lastIndex(of: ".") else { return nil }
        return NoteFileExtension(urlPathExtension: String(filename[filename.index(after: dot)...]))
    }
}
