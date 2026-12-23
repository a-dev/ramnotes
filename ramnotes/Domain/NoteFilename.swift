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

    public init(randomIndex: @escaping @Sendable (Range<Int>) -> Int = { Int.random(in: $0) }) {
        self.randomIndex = randomIndex
    }

    public func next(fileExtension: NoteFileExtension) -> String {
        let words = (0..<3).map { _ in Self.words[randomIndex(Self.words.indices)] }
        return "rn-" + words.joined(separator: "-") + fileExtension.suffix
    }
}

/// A plain-text filename. Creation and collision handling are I/O.
/// A file on disk can have a name that the user may not type: Finder shows a POSIX ":" as "/".
public struct NoteFilename: Equatable, Sendable {
    public let rawValue: String
    public let fileExtension: NoteFileExtension

    /// The longest name, with the extension, in the UTF-16 units of the decomposed form. APFS and HFS+ count
    /// this way. A volume with a lower limit refuses the name, and the move ends.
    public static let maximumLength = 255

    static func length(of name: String) -> Int { name.decomposedStringWithCanonicalMapping.utf16.count }

    /// A name that the user types.
    public init?(_ name: String) {
        self.init(existing: name)
        guard Self.canCreate(name),
              !name.dropLast(fileExtension.suffix.count).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.unicodeScalars.contains(where: { $0 == ":" || $0.properties.generalCategory == .control }) else { return nil }
    }

    /// The name of a file on disk. Checks scalars, because "/" with a combining mark is one `Character`.
    public init?(existing name: String) {
        guard let fileExtension = Self.fileExtension(of: name), name.count > fileExtension.suffix.count,
              !name.unicodeScalars.contains(where: { $0 == "/" || $0 == "\0" }) else { return nil }
        rawValue = name
        self.fileExtension = fileExtension
    }

    /// True if a file can get this name. macOS hides names that start with "._" from folder listings.
    public static func canCreate(_ name: String) -> Bool {
        NoteFilename(existing: name) != nil && length(of: name) <= maximumLength
            && !name.utf8.starts(with: "._".utf8)
    }

    /// A new name must be one that the user may type, unless the note already has a name that breaks that rule.
    public static func permits(_ name: String, renaming source: String) -> Bool {
        NoteFilename(name) != nil || NoteFilename(source) == nil && canCreate(name)
    }

    public static func fileExtension(of filename: String) -> NoteFileExtension? {
        guard let dot = filename.lastIndex(of: ".") else { return nil }
        return NoteFileExtension(urlPathExtension: String(filename[filename.index(after: dot)...]))
    }
}

/// The original name, then names with a number: "Note.md", "Note (2).md". Shortens the stem of a numbered name
/// to fit the limit.
public struct NumberedNoteFilenames: Sendable {
    private let stem: String
    private let ext: String
    private var number = 1

    public init(original: String) {
        let suffixLength = NoteFilename.fileExtension(of: original)?.suffix.count ?? 0
        stem = String(original.dropLast(suffixLength))
        ext = String(original.suffix(suffixLength))
    }

    public mutating func next() -> String {
        defer { number += 1 }
        guard number > 1 else { return stem + ext }
        let ending = " (\(number))" + ext
        var stem = stem
        while !stem.isEmpty, NoteFilename.length(of: stem + ending) > NoteFilename.maximumLength { stem.removeLast() }
        return stem + ending
    }
}
