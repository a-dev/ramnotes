import ramnotesDomain
import AppKit

@MainActor
final class PlainTextView: NSTextView {
    var preventAutomaticFocus = false
    private var focusAllowed: Bool { !preventAutomaticFocus || (window as? GroupWindow)?.isHandlingTab == true }
    override var acceptsFirstResponder: Bool { focusAllowed && super.acceptsFirstResponder }
    override func becomeFirstResponder() -> Bool {
        guard focusAllowed, super.becomeFirstResponder() else { return false }
        preventAutomaticFocus = false
        return true
    }
    /// Takes focus for a direct user action. `preventAutomaticFocus` blocks only focus that nobody asked for.
    func focusForUser() {
        preventAutomaticFocus = false
        window?.makeFirstResponder(self)
    }
    /// VoiceOver and other assistive apps move the focus here.
    override func setAccessibilityFocused(_ accessibilityFocused: Bool) {
        if accessibilityFocused { preventAutomaticFocus = false }
        super.setAccessibilityFocused(accessibilityFocused)
    }
    override func performTextFinderAction(_ sender: Any?) {
        // The find bar returns the focus to this view when it closes.
        preventAutomaticFocus = false
        super.performTextFinderAction(sender)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NSWorkspace.shared.notificationCenter
        center.removeObserver(self, name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        if window != nil {
            center.addObserver(self, selector: #selector(refreshDisplayColors), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        }
    }

    deinit { NSWorkspace.shared.notificationCenter.removeObserver(self) }

    @objc private func refreshDisplayColors() {
        clearLinkHover()
        needsDisplay = true
        enclosingScrollView?.needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshDisplayColors()
    }

    private lazy var documentUndo = EditableUndoManager(self)
    /// The last paragraph that a pointer or caret check scanned. A long line is slow to scan again for each pointer move.
    private var paragraphLinks: (text: String, links: [TextLink])?
    private var selectionCheck: (selection: NSRange, text: String, url: URL?)?
    private var linkScan = LinkScan()
    private var isScanningLinks = false
    override var string: String {
        didSet { clearLinkHover() }
    }
    /// The text as a native Swift string. `string` wraps AppKit's locked storage, so comparing it is slow,
    /// and a background reader makes typing wait for the lock. An unpaired surrogate becomes U+FFFD, as in the saved file.
    var nativeString: String {
        let source = string as NSString
        return Self.nativeString(source, in: NSRange(location: 0, length: source.length))
    }
    private static func nativeString(_ source: NSString, in range: NSRange) -> String {
        withUnsafeTemporaryAllocation(of: UInt16.self, capacity: max(1, range.length)) { buffer in
            source.getCharacters(buffer.baseAddress!, range: range)
            return String(decoding: UnsafeBufferPointer(rebasing: buffer[0..<range.length]), as: UTF16.self)
        }
    }
    override var undoManager: UndoManager? { documentUndo }
    /// An input method or Writing Tools owns the text. Nothing else may change it or open its links.
    var isComposing: Bool { hasMarkedText() || isWritingToolsActive }
    /// Reports the end of marked text, also when the input method cancels it. AppKit sends no
    /// text change for a cancelled composition.
    var compositionChanged: (() -> Void)?
    var escape: (() -> Void)?
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    override func paste(_ sender: Any?) { pasteAsPlainText(sender) }
    /// AppKit still passes this old name for plain text when it pastes.
    private static let legacyString = NSPasteboard.PasteboardType("NSStringPboardType")
    /// Paste, drop, and Services all read text here.
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard [.string, Self.legacyString, .rtf, .html].contains(type) else {
            return super.readSelection(from: pboard, type: type)
        }
        var replacement = PastedLinks.text(from: pboard)
        if replacement == nil, PastedLinks.isTooLarge(type, on: pboard) {
            // AppKit would import this data without a limit.
            replacement = pboard.string(forType: .string)
            if replacement == nil {
                NSSound.beep()
                return false
            }
        }
        guard let text = replacement else { return super.readSelection(from: pboard, type: type) }
        let linked = NSPasteboard.withUniqueName()
        defer { linked.releaseGlobally() }
        linked.clearContents()
        linked.setString(text, forType: .string)
        return super.readSelection(from: linked, type: .string)
    }
    /// AppKit's `unmarkText` clears the marked text and inserts it again through the two methods below.
    /// Only the outermost call reports, so nobody sees the text between those steps.
    private var compositionCalls = 0
    private func trackComposition(alwaysReport: Bool = false, _ change: () -> Void) {
        let wasMarked = hasMarkedText()
        compositionCalls += 1
        change()
        compositionCalls -= 1
        if compositionCalls == 0, alwaysReport || (wasMarked && !hasMarkedText()) { compositionChanged?() }
    }
    override func unmarkText() {
        trackComposition(alwaysReport: true) { super.unmarkText() }
    }
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        trackComposition { super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange) }
    }
    override func insertText(_ string: Any, replacementRange: NSRange) {
        trackComposition { super.insertText(string, replacementRange: replacementRange) }
    }
    override func cancelOperation(_ sender: Any?) {
        if isComposing { super.cancelOperation(sender) }
        else if !closeFindBar() { escape?() }
    }
    /// Returns false if no Find bar is open.
    func closeFindBar() -> Bool {
        guard enclosingScrollView?.isFindBarVisible == true else { return false }
        let action = NSMenuItem()
        action.tag = NSTextFinder.Action.hideFindInterface.rawValue
        performTextFinderAction(action)
        focusForUser()
        return true
    }
    private var linkTrackingArea: NSTrackingArea?
    private var hoveredLinkRange: NSRange?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let linkTrackingArea { removeTrackingArea(linkTrackingArea) }
        let area = NSTrackingArea(rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        linkTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updateLinkHover(at: convert(event.locationInWindow, from: nil), modifiers: event.modifierFlags)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        updateLinkHover(at: convert(event.locationInWindow, from: nil), modifiers: event.modifierFlags)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        clearLinkHover(cursor: .arrow)
    }

    /// AppKit restores the text cursor here, also while the pointer stays on a link.
    override func cursorUpdate(with event: NSEvent) {
        if hoveredLinkRange != nil { NSCursor.pointingHand.set() } else { super.cursorUpdate(with: event) }
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        guard let window else { clearLinkHover(); return }
        updateLinkHover(at: convert(window.mouseLocationOutsideOfEventStream, from: nil), modifiers: event.modifierFlags)
    }

    override func didChangeText() {
        clearLinkHover()
        super.didChangeText()
    }

    /// Pass nil to leave the cursor to the caller.
    private func clearLinkHover(cursor: NSCursor? = .iBeam) {
        if hoveredLinkRange != nil { cursor?.set() }
        if let range = hoveredLinkRange {
            let length = (string as NSString).length
            let validRange = NSIntersectionRange(range, NSRange(location: 0, length: length))
            if let manager = textLayoutManager {
                if let range = manager.textRange(for: validRange) {
                    manager.removeRenderingAttribute(.foregroundColor, for: range)
                    manager.removeRenderingAttribute(.underlineStyle, for: range)
                }
            } else if let layoutManager {
                layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: validRange)
                layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: validRange)
            }
        }
        hoveredLinkRange = nil
    }

    func updateLinkHover(at point: NSPoint, modifiers: NSEvent.ModifierFlags) {
        guard modifiers.contains(.command), visibleRect.contains(point),
              let link = detectedLink(at: point) else { clearLinkHover(); return }
        clearLinkHover(cursor: nil)
        hoveredLinkRange = link.range
        NSCursor.pointingHand.set()
        let color = NoteTonePalette.readable(.systemBlue, on: backgroundColor), underline = NSUnderlineStyle.single.rawValue
        if let manager = textLayoutManager {
            guard let range = manager.textRange(for: link.range) else { return }
            manager.addRenderingAttribute(.foregroundColor, value: color, for: range)
            manager.addRenderingAttribute(.underlineStyle, value: underline, for: range)
        } else {
            layoutManager?.addTemporaryAttributes([.foregroundColor: color, .underlineStyle: underline], forCharacterRange: link.range)
        }
    }

    /// Reading `layoutManager` switches a TextKit 2 view to TextKit 1 for good, so use it only if the view already did that.
    private func detectedLink(at point: NSPoint) -> TextLink? {
        guard !isComposing else { return nil }
        let adjusted = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        if let manager = textLayoutManager { return manager.characterIndex(at: adjusted).flatMap(detectedLink(at:)) }
        guard let manager = layoutManager, let container = textContainer else { return nil }
        let index = manager.characterIndex(for: adjusted, in: container, fractionOfDistanceBetweenInsertionPoints: nil)
        guard index < (string as NSString).length else { return nil }
        let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
        guard manager.boundingRect(forGlyphRange: glyphs, in: container).contains(adjusted) else { return nil }
        return detectedLink(at: index)
    }

    override func mouseDown(with event: NSEvent) {
        let needsExplicitFocus = preventAutomaticFocus
        preventAutomaticFocus = false
        if needsExplicitFocus { window?.makeFirstResponder(self) }
        if event.modifierFlags.contains(.command),
           let url = detectedLink(at: convert(event.locationInWindow, from: nil))?.url {
            openURL(url)
            return
        }
        super.mouseDown(with: event)
    }

    static func detectedURL(in text: String, at index: Int) -> URL? {
        TextLink.links(in: text).first { NSLocationInRange(index, $0.range) }?.url
    }

    func detectedURL(at index: Int) -> URL? { detectedLink(at: index)?.url }

    // A caret must be inside the URL. A nonempty selection must be contained in
    // one URL or contain that whole URL, with no second URL intersecting it.
    var selectedLinkURL: URL? {
        guard !isComposing else { return nil }
        let ranges = selectedRanges.map(\.rangeValue)
        guard ranges.count == 1, let selection = ranges.first,
              selection.location != NSNotFound,
              NSMaxRange(selection) <= (string as NSString).length else { return nil }
        if selection.length == 0 { return detectedLink(at: selection.location)?.url }
        let text = string as NSString, paragraphs = text.paragraphRange(for: selection)
        let local = Self.nativeString(text, in: paragraphs)
        if let last = selectionCheck, last.selection == selection, last.text.hasSameBytes(as: local) { return last.url }
        // Two links decide the answer, so a selection of a large note seldom needs a full scan.
        let localSelection = NSRange(location: selection.location - paragraphs.location, length: selection.length)
        let links = TextLink.links(in: local, touching: localSelection, limit: 2)
        var url: URL?
        if links.count == 1, let link = links.first {
            let shared = NSIntersectionRange(localSelection, link.range)
            if shared == localSelection || shared == link.range { url = link.url }
        }
        selectionCheck = (selection, local, url)
        return url
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        // Future release: restore Font controls after per-note typography and text color
        // are persisted and restored. AppKit currently applies these changes only in memory.
        for item in menu.items where item.submenu?.items.contains(where: {
            $0.action == #selector(NSFontManager.orderFrontFontPanel(_:)) ||
            $0.action == #selector(NSApplication.orderFrontColorPanel(_:))
        }) == true {
            menu.removeItem(item)
        }
        let item: NSMenuItem
        if let existing = menu.items.first(where: { $0.action.map { NSStringFromSelector($0).contains("openLink") } ?? false }) {
            item = existing
            item.action = #selector(openLink(_:))
            item.target = nil
        } else {
            menu.addItem(.separator())
            item = menu.addItem(withTitle: String(localized: "Open Link", comment: "Text context menu item that opens the link under the cursor. Use Apple's own term, because the system adds the same item and the app matches it by title"), action: #selector(openLink(_:)), keyEquivalent: "")
        }
        // The clicked link wins over the link at the selection. AppKit can reuse the menu, so always set it.
        let clicked = [.rightMouseDown, .leftMouseDown, .otherMouseDown].contains(event.type)
        item.representedObject = clicked ? detectedLink(at: convert(event.locationInWindow, from: nil))?.url : nil
        return menu
    }

    private func linkURL(for sender: Any?) -> URL? {
        guard !isComposing else { return nil }
        return (sender as? NSMenuItem)?.representedObject as? URL ?? selectedLinkURL
    }

    @objc func openLink(_ sender: Any?) {
        guard let url = linkURL(for: sender) else { return }
        openURL(url)
    }

    /// Smart Links can add link attributes, which AppKit opens without asking the detector.
    override func clicked(onLink link: Any, at charIndex: Int) {
        guard !isComposing, let url = link as? URL ?? (link as? String).flatMap(URL.init(string:)),
              Self.canOpen(url) else { return }
        openURL(url)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(openLink(_:)) { return linkURL(for: item) != nil }
        return super.validateUserInterfaceItem(item)
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let source = nativeString
        let actions = accessibilityLinks(in: source).map { link in
            NSAccessibilityCustomAction(name: String(localized: "Open Link: \(link.url.absoluteString)", comment: "VoiceOver custom action that opens a link found in the note. The value is the link address")) { [weak self] in
                guard let self, self.nativeString.hasSameBytes(as: source),
                      !self.isComposing else { return false }
                self.openURL(link.url)
                return true
            }
        }
        return (super.accessibilityCustomActions() ?? []) + actions
    }

    /// Scans up to this many UTF-16 units at once. That takes less than about 50 ms.
    private static let immediateScanLimit = 100_000

    /// Only the paragraphs that changed since the last scan are scanned. If they are too long, a background scan
    /// starts and the list stays empty until it ends. A scan of older text is still a valid base for the next call.
    private func accessibilityLinks(in text: String) -> [TextLink] {
        let change = linkScan.change(to: text)
        if change.length <= Self.immediateScanLimit {
            linkScan = linkScan.applying(change, text: text)
            return linkScan.links
        }
        guard !isScanningLinks else { return [] }
        isScanningLinks = true
        Task { [weak self, linkScan] in
            let scan = await Task.detached(priority: .userInitiated) { linkScan.applying(change, text: text) }.value
            guard let self else { return }
            self.linkScan = scan
            isScanningLinks = false
            // AppKit sends nothing when custom actions change.
            NSAccessibility.post(element: self, notification: .layoutChanged, userInfo: [.uiElements: [self]])
        }
        return []
    }

    private func detectedLink(at index: Int) -> TextLink? {
        guard let text = textStorage?.mutableString, index >= 0, index <= text.length else { return nil }
        let paragraph = text.paragraphRange(for: NSRange(location: min(index, max(text.length - 1, 0)), length: 0))
        let local = Self.nativeString(text, in: paragraph)
        if paragraphLinks?.text.hasSameBytes(as: local) != true { paragraphLinks = (local, TextLink.links(in: local)) }
        return paragraphLinks?.links.first { NSLocationInRange(index - paragraph.location, $0.range) }?.moved(by: paragraph.location)
    }

    /// Note text can come from other people. Other schemes can mount servers, open files, or run shortcuts.
    nonisolated static func canOpen(_ url: URL) -> Bool {
        ["http", "https", "mailto"].contains(url.scheme?.lowercased())
    }
}

/// The only source of links for highlighting, menus, clicks, and accessibility.
private struct TextLink {
    var range: NSRange
    let url: URL

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    func moved(by offset: Int) -> TextLink {
        TextLink(range: NSRange(location: range.location + offset, length: range.length), url: url)
    }

    /// Scans each paragraph alone, because a malformed address such as `http://'` hides all links after it in the same scan.
    /// Returns at most `limit` links that share characters with `selection`. Pass nil for all of the text.
    static func links(in text: String, touching selection: NSRange? = nil, limit: Int = .max) -> [TextLink] {
        let text = text as NSString
        var links: [TextLink] = [], location = 0
        while location < text.length, links.count < limit {
            var next = 0, contentsEnd = 0
            text.getParagraphStart(nil, end: &next, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
            let contents = NSRange(location: location, length: contentsEnd - location)
            location = next
            guard contents.length > 0 else { continue }
            detector?.enumerateMatches(in: text.substring(with: contents), range: NSRange(location: 0, length: contents.length)) { match, _, stop in
                guard let match, let url = match.url, PlainTextView.canOpen(url) else { return }
                let link = TextLink(range: match.range, url: url).moved(by: contents.location)
                if let selection, NSIntersectionRange(selection, link.range).length == 0 { return }
                links.append(link)
                if links.count == limit { stop.pointee = true }
            }
        }
        return links
    }
}

/// The links of a full text. A new text needs a scan of only the paragraphs that differ.
private struct LinkScan {
    private var text = ""
    private(set) var links: [TextLink] = []

    /// The new range of the changed paragraphs in UTF-16 units, and the length difference between the texts.
    struct Change {
        let start: Int, end: Int, delta: Int
        var length: Int { end - start }
    }

    func change(to new: String) -> Change {
        var old = text, new = new
        let (start, end) = old.withUTF8 { old in
            new.withUTF8 { new in
                let newline = UInt8(ascii: "\n"), shorter = min(old.count, new.count)
                var start = 0
                while start < shorter, old[start] == new[start] { start += 1 }
                if start == old.count, start == new.count { return (start, start) }
                // A paragraph starts after each newline. Other separators only make the range longer.
                while start > 0, new[start - 1] != newline { start -= 1 }
                var tail = 0
                while tail < shorter - start, old[old.count - tail - 1] == new[new.count - tail - 1] { tail += 1 }
                // The newline must be in the common tail. A paragraph that starts only in the new text needs a scan.
                var end = new.count - tail
                while end < new.count {
                    end += 1
                    if new[end - 1] == newline { break }
                }
                return (start, end)
            }
        }
        func offset(_ byte: Int) -> Int { new.utf8.index(new.startIndex, offsetBy: byte).utf16Offset(in: new) }
        return Change(start: offset(start), end: offset(end), delta: new.utf16.count - text.utf16.count)
    }

    func applying(_ change: Change, text new: String) -> LinkScan {
        let changed = (new as NSString).substring(with: NSRange(location: change.start, length: change.length))
        var scan = LinkScan()
        scan.text = new
        scan.links = links.filter { NSMaxRange($0.range) <= change.start }
            + TextLink.links(in: changed).map { $0.moved(by: change.start) }
            + links.filter { $0.range.location >= change.end - change.delta }.map { $0.moved(by: change.delta) }
        return scan
    }
}

private extension NSTextLayoutManager {
    func textRange(for range: NSRange) -> NSTextRange? {
        guard let start = location(documentRange.location, offsetBy: range.location) else { return nil }
        return NSTextRange(location: start, end: location(start, offsetBy: range.length))
    }

    /// The character drawn at a point in the text container, or nil next to the text.
    func characterIndex(at point: NSPoint) -> Int? {
        guard let fragment = textLayoutFragment(for: point) else { return nil }
        let local = NSPoint(x: point.x - fragment.layoutFragmentFrame.minX, y: point.y - fragment.layoutFragmentFrame.minY)
        guard let line = fragment.textLineFragments.first(where: { $0.typographicBounds.contains(local) }) else { return nil }
        let index = line.characterIndex(for: NSPoint(x: local.x - line.typographicBounds.minX, y: local.y - line.typographicBounds.minY))
        guard NSLocationInRange(index, line.characterRange) else { return nil }
        return offset(from: documentRange.location, to: fragment.rangeInElement.location) + index
    }
}

/// AppKit applies an undo also to a view that is not editable, and Undo reaches the window when a button has the focus.
/// The history stays, so Undo works again when editing resumes.
private final class EditableUndoManager: UndoManager {
    private weak var view: NSTextView?
    init(_ view: NSTextView) { self.view = view; super.init() }
    private var locked: Bool { view?.isEditable != true }
    override var canUndo: Bool { !locked && super.canUndo }
    override var canRedo: Bool { !locked && super.canRedo }
    override func undo() { if !locked { super.undo() } }
    override func redo() { if !locked { super.redo() } }
}
