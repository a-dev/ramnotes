import Foundation

/// Wraps a path or filename in Unicode first-strong isolates so it keeps its
/// own direction inside a localized sentence (for example in Arabic).
enum PathIsolation {
    /// Drops embedding, override, and isolate controls from `text`. One of them could end the
    /// isolate early or reorder the characters of a name.
    static func isolate(_ text: String) -> String {
        let safe = text.unicodeScalars.filter { !("\u{202A}"..."\u{202E}" ~= $0 || "\u{2066}"..."\u{2069}" ~= $0) }
        return "\u{2068}" + String(String.UnicodeScalarView(safe)) + "\u{2069}"
    }
}
