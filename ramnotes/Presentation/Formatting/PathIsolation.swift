import Foundation

/// Wraps a path or filename in Unicode first-strong isolates so it keeps its
/// own direction inside a localized sentence (for example in Arabic).
enum PathIsolation {
    /// Drops embedding, override, and isolate controls from `text`. One of them could end the
    /// isolate early or reorder the characters of a name. Replaces each control character and
    /// line or paragraph separator with a space, so a name cannot add a line to a message.
    static func isolate(_ text: String) -> String {
        let safe = text.unicodeScalars.filter { !("\u{202A}"..."\u{202E}" ~= $0 || "\u{2066}"..."\u{2069}" ~= $0) }
            .map { $0.properties.generalCategory == .control || $0 == "\u{2028}" || $0 == "\u{2029}" ? " " : $0 }
        return "\u{2068}" + String(String.UnicodeScalarView(safe)) + "\u{2069}"
    }
}
