import AppKit

/// Keeps the web addresses that formatted text hides under its words.
@MainActor
enum PastedLinks {
    /// Any web page can fill the clipboard, and Apple's importers block the main thread. They get no larger data.
    static let maximumDataSize = 1_000_000
    /// Text with more links than this pastes without them.
    static let maximumLinks = 2_000

    /// Returns the pasteboard text with each hidden link as `[words](address)`, or nil if the plain text loses no link.
    static func text(from pasteboard: NSPasteboard) -> String? {
        guard let (rich, links) = linkedText(from: pasteboard) else { return nil }
        let richText = rich.string as NSString
        let plain = pasteboard.string(forType: .string)
        guard links.count <= maximumLinks else { return plain ?? insert([], into: richText) }
        let covered = links.filter { !isVisible($0, in: richText) }
        guard let plain else { return insert(covered, into: richText) }
        let plainText = plain as NSString
        // Some apps already write the address in their plain text.
        let addresses = WordSearch(covered.map { Array(shortAddress($0.url).utf16) })
        let inPlain = addresses.areFound(in: Array(plain.utf16)), inRich = addresses.areFound(in: Array(rich.string.utf16))
        let hidden = covered.indices.filter { !inPlain[$0] || inRich[$0] }.map { covered[$0] }
        guard !hidden.isEmpty else { return nil }
        if let placed = place(hidden, from: richText, in: plainText) { return insert(placed, into: plainText) }
        // The two versions differ too much to match. Keep the links and accept the layout of the rich version.
        return insert(hidden, into: richText)
    }

    static func isTooLarge(_ type: NSPasteboard.PasteboardType, on pasteboard: NSPasteboard) -> Bool {
        [.rtf, .html].contains(type) && (pasteboard.data(forType: type)?.count ?? 0) > maximumDataSize
    }

    private struct Link {
        let url: URL
        var range: NSRange
    }

    /// RTF comes first because the HTML importer has to start WebKit. The marker check skips that work for text without links.
    private static func linkedText(from pasteboard: NSPasteboard) -> (text: NSAttributedString, links: [Link])? {
        if !isTooLarge(.rtf, on: pasteboard),
           let data = pasteboard.data(forType: .rtf), data.range(of: Data("HYPERLINK".utf8)) != nil,
           let text = NSAttributedString(rtf: data, documentAttributes: nil) {
            let links = links(in: text)
            if !links.isEmpty { return (text, links) }
        }
        if !isTooLarge(.html, on: pasteboard),
           let html = pasteboard.string(forType: .html), html.range(of: "href", options: .caseInsensitive) != nil,
           let text = try? NSAttributedString(data: Data(html.utf8), options: [
               .documentType: NSAttributedString.DocumentType.html,
               .characterEncoding: String.Encoding.utf8.rawValue
           ], documentAttributes: nil) {
            let links = links(in: text)
            if !links.isEmpty { return (text, links) }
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
        let words = links.map { Compact(rich.substring(with: $0.range) as NSString).units }
        let search = WordSearch(words)
        guard let sourceMatches = search.locations(in: source.units),
              let targetMatches = search.locations(in: target.units) else { return nil }
        var placed: [Link] = []
        for (index, link) in links.enumerated() {
            let sources = sourceMatches[index], targets = targetMatches[index]
            guard sources.count == targets.count,
                  let ordinal = ordinal(of: link.range.location, among: sources, offsets: source.offsets) else { return nil }
            let first = targets[ordinal]
            let start = target.offsets[first], end = target.offsets[first + words[index].count - 1] + 1
            if let previous = placed.last, NSMaxRange(previous.range) > start { return nil }
            placed.append(Link(url: link.url, range: NSRange(location: start, length: end - start)))
        }
        return placed
    }

    /// A binary search, because many links can share the same words.
    private static func ordinal(of location: Int, among matches: [Int], offsets: [Int]) -> Int? {
        var low = 0, high = matches.count
        while low < high {
            let middle = (low + high) / 2
            if offsets[matches[middle]] < location { low = middle + 1 } else { high = middle }
        }
        return low < matches.count && offsets[matches[low]] == location ? low : nil
    }

    private static func insert(_ links: [Link], into text: NSString) -> String {
        var result = ""
        var end = 0
        for link in links {
            // A parenthesis in the address would end the Markdown link early.
            let address = link.url.absoluteString
                .replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
            // A bracket in the words could end them early and add a second destination. The backslash goes first.
            var words = text.substring(with: link.range)
            for mark in [#"\"#, "[", "]"] { words = words.replacingOccurrences(of: mark, with: #"\"# + mark) }
            result += text.substring(with: NSRange(location: end, length: link.range.location - end))
            result += "[\(words)](\(address))"
            end = NSMaxRange(link.range)
        }
        result += text.substring(from: end)
        return result
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
    }

    /// White space, and the placeholder that attributed text has for an image.
    private nonisolated static let ignored = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}"))

    /// Text without ignored characters, with the UTF-16 offset of each remaining unit in the original.
    private struct Compact {
        private(set) var units: [UInt16] = []
        private(set) var offsets: [Int] = []

        init(_ original: NSString) {
            for (offset, unit) in (original as String).utf16.enumerated()
            where Unicode.Scalar(unit).map(PastedLinks.ignored.contains) != true {
                units.append(unit)
                offsets.append(offset)
            }
        }
    }

    /// Finds many words in one forward pass through a text (Aho-Corasick), so more links do not mean more passes.
    /// Results have the order of the words.
    private struct WordSearch {
        /// Words such as "a", "aa", and "aaa" can match everywhere. More matches than this are not worth the memory.
        private static let maximumMatches = 1_000_000

        /// A node stands for the start of one or more words. Node 0 is the empty start.
        private struct Node {
            let depth: Int
            var isWord = false
            /// The longest other start that ends the same way.
            var suffix = 0
            /// The longest word that ends the same way, or 0.
            var shorterWord = 0
        }
        private var nodes = [Node(depth: 0)]
        private var children: [Int: Int] = [:]
        private var wordNodes: [Int] = []

        init(_ words: [[UInt16]]) {
            var edges: [(parent: Int, unit: UInt16, child: Int)] = []
            for word in words {
                var node = 0
                for unit in word {
                    if let child = children[Self.key(node, unit)] { node = child; continue }
                    let child = nodes.count
                    nodes.append(Node(depth: nodes[node].depth + 1))
                    children[Self.key(node, unit)] = child
                    edges.append((node, unit, child))
                    node = child
                }
                if node != 0 { nodes[node].isWord = true }
                wordNodes.append(node)
            }
            // A suffix is always shorter, so its own links must be ready first.
            edges.sort { nodes[$0.child].depth < nodes[$1.child].depth }
            for edge in edges where edge.parent != 0 {
                let suffix = advance(from: nodes[edge.parent].suffix, by: edge.unit)
                nodes[edge.child].suffix = suffix
                nodes[edge.child].shorterWord = nodes[suffix].isWord ? suffix : nodes[suffix].shorterWord
            }
        }

        func areFound(in text: [UInt16]) -> [Bool] {
            var found = Set<Int>()
            var node = 0
            for unit in text {
                node = advance(from: node, by: unit)
                var word = nodes[node].isWord ? node : nodes[node].shorterWord
                // The shorter words of a known word are known too.
                while word != 0, found.insert(word).inserted { word = nodes[word].shorterWord }
            }
            return wordNodes.map(found.contains)
        }

        /// Returns nil if there are too many matches.
        func locations(in text: [UInt16]) -> [[Int]]? {
            var locations: [Int: [Int]] = [:]
            var count = 0
            var node = 0
            for (index, unit) in text.enumerated() {
                node = advance(from: node, by: unit)
                var word = nodes[node].isWord ? node : nodes[node].shorterWord
                while word != 0 {
                    count += 1
                    guard count <= Self.maximumMatches else { return nil }
                    locations[word, default: []].append(index + 1 - nodes[word].depth)
                    word = nodes[word].shorterWord
                }
            }
            return wordNodes.map { locations[$0] ?? [] }
        }

        private func advance(from start: Int, by unit: UInt16) -> Int {
            var node = start
            while true {
                if let child = children[Self.key(node, unit)] { return child }
                if node == 0 { return 0 }
                node = nodes[node].suffix
            }
        }

        private static func key(_ node: Int, _ unit: UInt16) -> Int { node << 16 | Int(unit) }
    }
}
