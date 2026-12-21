import Foundation

/// Parses the font size and line spacing fields. The fields display `.formatted(...)` output without
/// grouping, so parsing accepts decimal digits of any script and one `.`, `,`, or `٫` in every locale.
/// `Double(_:format:)` is unsuitable: it accepts a valid prefix, so "18.5" becomes 18 in `de_DE`.
enum TypographyNumber {
    static func parse(_ text: String, locale: Locale = .current) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var ascii = ""
        var separator: Character?
        for character in trimmed {
            if character.unicodeScalars.first?.properties.numericType == .decimal, let digit = character.wholeNumberValue {
                ascii.append(String(digit))
            } else if separator == nil, ".,٫".contains(character) {
                separator = character
                ascii.append(".")
            } else {
                return nil
            }
        }
        // "10,000" in English is ten thousand, which no field accepts. Do not read it as 10.
        if let separator, String(separator) == locale.groupingSeparator,
           ascii.split(separator: ".", omittingEmptySubsequences: false).last?.count == 3 { return nil }
        return Double(ascii)
    }
}
