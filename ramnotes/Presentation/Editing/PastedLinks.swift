import AppKit

/// Keeps the web addresses that formatted text hides under its words.
@MainActor
enum PastedLinks {
    /// Returns the pasteboard text with each hidden link as `[words](address)`, or nil if the plain text loses no link.
    static func text(from pasteboard: NSPasteboard) -> String? {
        guard let rich = linkedText(from: pasteboard) else { return nil }
        let links = links(in: rich)
        let richText = rich.string as NSString
        guard let plain = pasteboard.string(forType: .string) else {
            return insert(links.filter { !isVisible($0, in: richText) }, into: richText)
        }
        let plainText = plain as NSString
        // Most text shows no address at all. Checking the host first avoids a full search for each link.
        var visibleSites: [String: Bool] = [:]
        let hidden = links.filter { link in
            if isVisible(link, in: richText) { return false }
            let site = link.url.host() ?? "@"
            let siteIsVisible = visibleSites[site] ?? contains(site, in: plainText)
            visibleSites[site] = siteIsVisible
            // Some apps already write the address in their plain text.
            let address = shortAddress(link.url)
            return !siteIsVisible || !contains(address, in: plainText) || contains(address, in: richText)
        }
        guard !hidden.isEmpty else { return nil }
        if let placed = place(hidden, from: richText, in: plainText) { return insert(placed, into: plainText) }
        // The two versions differ too much to match. Keep the links and accept the layout of the rich version.
        return insert(hidden, into: richText)
    }

    private struct Link {
        let url: URL
        var range: NSRange
    }

    /// RTF comes first because the HTML importer has to start WebKit. The marker check skips that work for text without links.
    private static func linkedText(from pasteboard: NSPasteboard) -> NSAttributedString? {
        if let data = pasteboard.data(forType: .rtf), data.range(of: Data("HYPERLINK".utf8)) != nil,
           let text = NSAttributedString(rtf: data, documentAttributes: nil), !links(in: text).isEmpty {
            return text
        }
        if let html = pasteboard.string(forType: .html), html.range(of: "href", options: .caseInsensitive) != nil,
           let text = try? NSAttributedString(data: Data(html.utf8), options: [
               .documentType: NSAttributedString.DocumentType.html,
               .characterEncoding: String.Encoding.utf8.rawValue
           ], documentAttributes: nil), !links(in: text).isEmpty {
            return text
        }
        return nil
    }

    private static func links(in rich: NSAttributedString) -> [Link] {
        let text = rich.string as NSString
        var links: [Link] = []
        rich.enumerateAttribute(.link, in: NSRange(location: 0, length: rich.length)) { value, range, _ in
            guard let url = value as? URL ?? (value as? String).flatMap(URL.init(string:)),
                  PlainTextView.canOpen(url),
                  let words = firstLine(of: range, in: text) else { return }
            links.append(Link(url: url, range: words))
        }
        return links
    }

    /// A link can cover a whole block, such as a card with a title and a summary. Its first line names it.
    private static func firstLine(of range: NSRange, in text: NSString) -> NSRange? {
        let start = text.rangeOfCharacter(from: ignored.inverted, range: range)
        guard start.location != NSNotFound else { return nil }
        let rest = NSRange(location: start.location, length: NSMaxRange(range) - start.location)
        let newline = text.rangeOfCharacter(from: .newlines, range: rest)
        let line = newline.location == NSNotFound ? rest
            : NSRange(location: rest.location, length: newline.location - rest.location)
        let end = text.rangeOfCharacter(from: ignored.inverted, options: .backwards, range: line)
        return NSRange(location: line.location, length: NSMaxRange(end) - line.location)
    }

    private static func isVisible(_ link: Link, in text: NSString) -> Bool {
        contains(shortAddress(link.url), in: text.substring(with: link.range) as NSString)
    }

    /// People and apps often write an address without its scheme or its last slash.
    private static func shortAddress(_ url: URL) -> String {
        var address = url.absoluteString
        if address.hasSuffix("/") { address.removeLast() }
        for prefix in ["https://", "http://", "mailto:"] where address.hasPrefix(prefix) {
            address.removeFirst(prefix.count)
        }
        return address
    }

    private static func contains(_ words: String, in text: NSString) -> Bool {
        text.range(of: words, options: .literal).location != NSNotFound
    }

    /// Finds the words of each link in the plain text. The versions differ in spaces, line breaks, and list markers,
    /// so the match ignores white space and uses the ordinal of the words. Returns nil if a match is not certain.
    private static func place(_ links: [Link], from rich: NSString, in plain: NSString) -> [Link]? {
        let source = Compact(rich), target = Compact(plain)
        var known: [String: (source: [Int], target: [Int])] = [:]
        var placed: [Link] = []
        for link in links {
            let words = Compact(rich.substring(with: link.range) as NSString).text
            let found = known[words as String] ?? (source.locations(of: words), target.locations(of: words))
            known[words as String] = found
            guard found.source.count == found.target.count,
                  let ordinal = found.source.firstIndex(where: { source.offsets[$0] == link.range.location }) else { return nil }
            let first = found.target[ordinal]
            let start = target.offsets[first], end = target.offsets[first + words.length - 1] + 1
            if let previous = placed.last, NSMaxRange(previous.range) > start { return nil }
            placed.append(Link(url: link.url, range: NSRange(location: start, length: end - start)))
        }
        return placed
    }

    private static func insert(_ links: [Link], into text: NSString) -> String {
        let result = NSMutableString(string: text as String)
        for link in links.reversed() {
            // A parenthesis in the address would end the Markdown link early.
            let address = link.url.absoluteString
                .replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
            // A bracket in the words could end them early and add a second destination. The backslash goes first.
            var words = result.substring(with: link.range)
            for mark in [#"\"#, "[", "]"] { words = words.replacingOccurrences(of: mark, with: #"\"# + mark) }
            result.replaceCharacters(in: link.range, with: "[\(words)](\(address))")
        }
        return (result as String)
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
    }

    /// White space, and the placeholder that attributed text has for an image.
    private nonisolated static let ignored = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}"))

    /// Text without ignored characters, with the UTF-16 offset of each remaining unit in the original.
    private struct Compact {
        let text: NSString
        let offsets: [Int]

        init(_ original: NSString) {
            var units: [UInt16] = []
            var offsets: [Int] = []
            for (offset, unit) in (original as String).utf16.enumerated()
            where Unicode.Scalar(unit).map(PastedLinks.ignored.contains) != true {
                units.append(unit)
                offsets.append(offset)
            }
            text = NSString(characters: units, length: units.count)
            self.offsets = offsets
        }

        func locations(of words: NSString) -> [Int] {
            var locations: [Int] = []
            var start = 0
            while start < text.length {
                let match = text.range(of: words as String, options: .literal,
                                       range: NSRange(location: start, length: text.length - start))
                guard match.location != NSNotFound else { break }
                locations.append(match.location)
                start = match.location + 1
            }
            return locations
        }
    }
}
