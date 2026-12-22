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
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private var detectedLinks: [NSTextCheckingResult]?
    private var detectedLinksSource: String?
    override var string: String {
        didSet {
            clearLinkHover()
            detectedLinks = nil
        }
    }
    /// The text as a native Swift string. `string` wraps AppKit's locked storage, so comparing it is slow,
    /// and a background reader makes typing wait for the lock. An unpaired surrogate becomes U+FFFD, as in the saved file.
    var nativeString: String {
        let source = string as NSString, count = source.length
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: max(1, count)) { buffer in
            source.getCharacters(buffer.baseAddress!, range: NSRange(location: 0, length: count))
            return String(decoding: UnsafeBufferPointer(rebasing: buffer[0..<count]), as: UTF16.self)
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
        detectedLinks = nil
        super.didChangeText()
    }

    /// Pass nil to leave the cursor to the caller.
    private func clearLinkHover(cursor: NSCursor? = .iBeam) {
        if hoveredLinkRange != nil { cursor?.set() }
        if let range = hoveredLinkRange, let layoutManager {
            let length = (string as NSString).length
            let validRange = NSIntersectionRange(range, NSRange(location: 0, length: length))
            layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: validRange)
            layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: validRange)
        }
        hoveredLinkRange = nil
    }

    func updateLinkHover(at point: NSPoint, modifiers: NSEvent.ModifierFlags) {
        guard modifiers.contains(.command), visibleRect.contains(point),
              let match = detectedLink(at: point) else { clearLinkHover(); return }
        clearLinkHover(cursor: nil)
        hoveredLinkRange = match.range
        NSCursor.pointingHand.set()
        layoutManager?.addTemporaryAttributes([
            .foregroundColor: NoteTonePalette.readable(.systemBlue, on: backgroundColor),
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ], forCharacterRange: match.range)
    }

    private func detectedLink(at point: NSPoint) -> NSTextCheckingResult? {
        guard !isComposing, let manager = layoutManager, let container = textContainer else { return nil }
        let adjusted = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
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
        detectedLink(in: text, at: index)?.url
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
        let matches = currentDetectedLinks.filter { NSIntersectionRange(selection, $0.range).length > 0 }
        guard matches.count == 1, let match = matches.first,
              NSIntersectionRange(selection, match.range) == selection ||
                NSIntersectionRange(selection, match.range) == match.range else { return nil }
        return match.url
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
        let actions = currentDetectedLinks.compactMap { match -> NSAccessibilityCustomAction? in
            guard let url = match.url else { return nil }
            return NSAccessibilityCustomAction(name: String(localized: "Open Link: \(url.absoluteString)", comment: "VoiceOver custom action that opens a link found in the note. The value is the link address")) { [weak self] in
                guard let self, self.nativeString.hasSameBytes(as: source),
                      !self.isComposing else { return false }
                self.openURL(url)
                return true
            }
        }
        return (super.accessibilityCustomActions() ?? []) + actions
    }

    /// Links never span paragraphs, so a point query scans only the paragraph at `index`.
    private func detectedLink(at index: Int) -> NSTextCheckingResult? {
        guard let text = textStorage?.mutableString, index >= 0, index <= text.length else { return nil }
        let paragraph = text.paragraphRange(for: NSRange(location: min(index, max(text.length - 1, 0)), length: 0))
        let local = text.substring(with: paragraph)
        return Self.links(in: local)
            .first { NSLocationInRange(index - paragraph.location, $0.range) }?
            .adjustingRanges(offset: paragraph.location)
    }

    private var currentDetectedLinks: [NSTextCheckingResult] {
        // Cache full-note matches for selection checks and accessibility actions. Invalidate
        // after edits or reloads. Compare text because Undo can precede `didChangeText`.
        let text = nativeString
        if detectedLinks == nil || detectedLinksSource?.hasSameBytes(as: text) != true {
            detectedLinks = Self.links(in: text)
            detectedLinksSource = text
        }
        return detectedLinks ?? []
    }

    private static func detectedLink(in text: String, at index: Int) -> NSTextCheckingResult? {
        links(in: text).first { NSLocationInRange(index, $0.range) }
    }

    /// Note text can come from other people. Other schemes can mount servers, open files, or run shortcuts.
    static func canOpen(_ url: URL) -> Bool {
        ["http", "https", "mailto"].contains(url.scheme?.lowercased())
    }

    /// The only source of links for highlighting, menus, clicks, and accessibility.
    private static func links(in text: String) -> [NSTextCheckingResult] {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return linkDetector?.matches(in: text, range: range).filter { $0.url.map(canOpen) == true } ?? []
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
