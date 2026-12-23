import ramnotesDomain
import AppKit
import CoreFoundation

/// The outbox sends edits to the store in order. Consecutive edits merge, and the latest
/// edit wins. Writing-state changes remain ordered between edits.
@MainActor
final class NoteEditorController: NSObject, NSTextViewDelegate, LocationEditor {
    private enum Delivery {
        case edit(EditSnapshot, composing: Bool)
        case writing(Bool)
    }

    let textView = PlainTextView()
    let scrollView = NSScrollView()
    private(set) var note: NoteSnapshot
    private(set) var state = NoteSaveState()
    private var sourceAvailable: Bool
    private var hasRecoverableBuffer: Bool
    private var editingLocks: Set<UUID> = []
    private let flushNote: @MainActor () async throws -> Void
    private let store: any EditorNotes
    /// Sends `outbox` to the store one call at a time. Await it to wait for a flush.
    private var delivery: Task<Void, Never>?
    private var outbox: [Delivery] = []
    /// The last delivery started or continued a composition, so the store still waits for its end.
    private var composing = false
    /// The store refused this revision, so the text is only in this editor.
    private var refusedRevision: EditRevision?
    /// Store calls not sent yet. Holds at most one edit between writing-state changes.
    var queuedDeliveryCount: Int { outbox.count }
    private var lastCapturedText: String
    private var deferredReload: NoteSnapshot?
    private var settings = AppSettings()
    private(set) var fontSizeOverride: Double?
    var backgroundTone: NoteBackgroundTone? { didSet { applyBackground() } }
    var positionChanged: (() -> Void)?
    var localTextEdited: ((EditRevision) -> Void)?
    var fontSizeChanged: ((Double?) -> Void)?
    var contentChanged: ((NoteSnapshot) -> Void)?
    var titleChanged: ((String) -> Void)?
    private(set) var lastEditedAt: Date?
    /// The text as of the latest capture. `textDidChange` captures synchronously, so this
    /// matches the view without the copy that `nativeString` makes.
    var capturedText: String { lastCapturedText }
    private var hasUncapturedText: Bool { !textView.nativeString.hasSameBytes(as: lastCapturedText) }
    var statusChanged: ((StorageSaveStatus) -> Void)?
    var documentStateChanged: (() -> Void)?
    /// Composition or Writing Tools ended, and the work that waited for it is done.
    var compositionEnded: (() -> Void)?
    /// Settings arrived during a composition. Changing text attributes then would disturb it.
    private var typographyDeferred = false
    private var rebinding = false

    init(note: NoteSnapshot, store: any EditorNotes, settings: AppSettings = AppSettings(), restoredEdit: EditSnapshot? = nil, flushNote: (@MainActor () async throws -> Void)? = nil) {
        // Drop a buffer the store already saved. Restoring it would reuse old revision numbers.
        let restoredEdit = restoredEdit.flatMap { $0.continues(note) ? $0 : nil }
        self.note = restoredEdit.map { NoteSnapshot(id: note.id, collectionToken: note.collectionToken, fileURL: note.fileURL,
            fileRevision: $0.baseRevision, text: note.text, availability: note.availability, accessFailure: note.accessFailure, editRevision: note.editRevision, locationRevision: note.locationRevision, createdAt: note.createdAt) } ?? note
        self.state = NoteSaveState(savedRevision: note.editRevision, currentRevision: restoredEdit?.revision)
        self.sourceAvailable = note.availability == .available
        self.hasRecoverableBuffer = restoredEdit != nil
        self.flushNote = flushNote ?? { try await store.flush(note.id) }
        self.store = store
        self.lastCapturedText = restoredEdit?.text ?? note.text
        super.init()
        updateEditability()
        textView.isRichText = false
        // The text controls writing direction independently of the interface language.
        textView.baseWritingDirection = .natural
        textView.alignment = .natural
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = true
        textView.isGrammarCheckingEnabled = true
        textView.isAutomaticTextReplacementEnabled = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 20, height: 10)
        textView.textContainer?.lineFragmentPadding = 0
        textView.string = restoredEdit?.text ?? note.text
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.setAccessibilityLabel(String(localized: "Note text", comment: "Accessibility label of the note's text editor"))
        textView.delegate = self
        textView.compositionChanged = { [weak self] in self?.finishInteraction() }
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.findBarPosition = .aboveContent
        scrollView.documentView = textView
        apply(settings)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    private var installingPresentation = false
    private(set) var positionRevision: UInt64 = 0
    @objc private func viewportChanged(_ notification: Notification) {
        if !installingPresentation { positionRevision &+= 1 }
        positionChanged?()
    }
    func textViewDidChangeSelection(_ notification: Notification) {
        if !installingPresentation { positionRevision &+= 1 }
        positionChanged?()
    }

    var editorPosition: EditorPosition {
        let origin = scrollView.contentView.bounds.origin
        return EditorPosition(selections: textView.selectedRanges.map {
            .init(location: $0.rangeValue.location, length: $0.rangeValue.length)
        }, scrollX: origin.x, scrollY: origin.y,
        hasActiveCaret: textView.window?.firstResponder === textView,
        fileModifiedAt: note.fileRevision?.modifiedAt,
        unsavedRevision: state.hasUnsavedEdits ? state.currentRevision : nil,
        scrolledAwayTextHeight: selectionScrolledAway ? textView.frame.height : nil,
        firstLine: firstVisibleLine)
    }

    /// Identifies what decides the line breaks of a text. It uses the scroll view's width because
    /// a scroller that appears during restoration narrows the text.
    private var layoutIdentity: String {
        let font = textView.font
        return "\(scrollView.frame.width) \(font?.fontName ?? "") \(font?.pointSize ?? 0) \(textView.defaultParagraphStyle?.minimumLineHeight ?? 0)"
    }

    private var firstVisibleLine: EditorPosition.Line? {
        // The translucent header covers the top inset.
        let top = scrollView.contentView.bounds.minY + scrollView.contentInsets.top - textView.textContainerOrigin.y
        let point = NSPoint(x: 0, y: max(0, top))
        let line: (location: Int, frame: NSRect)
        if let manager = textView.textLayoutManager {
            guard let fragment = manager.textLayoutFragment(for: point) else { return nil }
            let lines = Self.lines(of: fragment, in: manager)
            guard let found = lines.last(where: { $0.frame.minY <= point.y }) ?? lines.first else { return nil }
            line = found
        } else {
            guard let manager = textView.layoutManager, let container = textView.textContainer, manager.numberOfGlyphs > 0 else { return nil }
            var glyphs = NSRange()
            let frame = manager.lineFragmentRect(forGlyphAt: manager.glyphIndex(for: point, in: container), effectiveRange: &glyphs)
            line = (manager.characterIndexForGlyph(at: glyphs.location), frame)
        }
        return EditorPosition.Line(location: line.location, offset: top - line.frame.minY, layout: layoutIdentity)
    }

    /// The lines of one paragraph, with frames in text container coordinates.
    private static func lines(of fragment: NSTextLayoutFragment, in manager: NSTextLayoutManager) -> [(location: Int, frame: NSRect)] {
        let start = manager.offset(from: manager.documentRange.location, to: fragment.rangeInElement.location)
        let origin = fragment.layoutFragmentFrame.origin
        return fragment.textLineFragments.map {
            (start + $0.characterRange.location, $0.typographicBounds.offsetBy(dx: origin.x, dy: origin.y))
        }
    }

    /// The frame of the line that contains a character. TextKit 2 lays out only that paragraph.
    private func lineFrame(at location: Int) -> NSRect? {
        let location = min(location, (textView.textStorage?.length ?? 0) - 1)
        guard location >= 0 else { return nil }
        guard let manager = textView.textLayoutManager else {
            return textView.layoutManager.map { $0.lineFragmentRect(forGlyphAt: $0.glyphIndexForCharacter(at: location), effectiveRange: nil) }
        }
        guard let start = manager.location(manager.documentRange.location, offsetBy: location) else { return nil }
        manager.ensureLayout(for: NSTextRange(location: start))
        return manager.textLayoutFragment(for: start).flatMap { fragment in
            Self.lines(of: fragment, in: manager).last { $0.location <= location }?.frame
        }
    }

    /// Windows ask for this often, so it must not read `layoutManager` of a TextKit 2 view.
    /// That read alone switches the view to TextKit 1 for good.
    private var selectionScrolledAway: Bool {
        var visible = scrollView.contentView.bounds
        // The translucent header covers the top inset.
        visible.origin.y += scrollView.contentInsets.top
        visible.size.height -= scrollView.contentInsets.top
        guard visible.height > 0 else { return false }
        let characters: NSRange
        if textView.textLayoutManager != nil {
            // In the margins above and below the text, AppKit returns the end of the text.
            let top = textView.textContainerOrigin.y + 1
            let bottom = max(top, textView.frame.height - textView.textContainerInset.height - 1)
            func index(_ x: CGFloat, _ y: CGFloat) -> Int {
                textView.characterIndexForInsertion(at: NSPoint(x: x, y: min(max(top, y), bottom)))
            }
            let first = index(visible.minX, visible.minY), last = index(visible.maxX, visible.maxY)
            // Include the line break, as the glyph range below does.
            let text = textView.string as NSString
            let end = last < text.length ? NSMaxRange(text.rangeOfComposedCharacterSequence(at: last)) : last
            characters = NSRange(location: first, length: max(0, end - first))
        } else {
            guard let manager = textView.layoutManager, let container = textView.textContainer else { return false }
            visible.origin.y -= textView.textContainerOrigin.y
            characters = manager.characterRange(forGlyphRange: manager.glyphRange(forBoundingRect: visible, in: container), actualGlyphRange: nil)
        }
        let selection = textView.selectedRange()
        // A caret at the end of the visible characters is on the next, hidden line, except at the end of the text.
        if selection.length == 0, selection.location == NSMaxRange(characters) {
            return selection.location < (textView.textStorage?.length ?? 0)
        }
        return selection.location < characters.location || NSMaxRange(selection) > NSMaxRange(characters)
    }

    /// Fits saved ranges to the current text. AppKit requires whole characters and sorted, separate ranges.
    private static func validSelections(_ ranges: [NSRange], in text: String) -> [NSValue] {
        let text = text as NSString
        let fitted = ranges.map { range -> NSRange in
            let location = min(range.location, text.length)
            let length = min(range.length, text.length - location)
            guard location < text.length else { return NSRange(location: location, length: 0) }
            guard length > 0 else {
                return NSRange(location: text.rangeOfComposedCharacterSequence(at: location).location, length: 0)
            }
            return text.rangeOfComposedCharacterSequences(for: NSRange(location: location, length: length))
        }
        var result: [NSRange] = []
        for range in fitted.filter({ $0.length > 0 }).sorted(by: { $0.location < $1.location }) {
            if let last = result.last, NSMaxRange(last) > range.location { result[result.count - 1] = NSUnionRange(last, range) }
            else { result.append(range) }
        }
        // Several insertion points are not a valid selection.
        if result.isEmpty { result = [fitted.first ?? NSRange(location: 0, length: 0)] }
        return result.map { NSValue(range: $0) }
    }

    /// Makes the text height exact. The cost grows with the length of the note.
    private func layOutAllText() {
        if let manager = textView.textLayoutManager { manager.ensureLayout(for: manager.documentRange) }
        else if let container = textView.textContainer { textView.layoutManager?.ensureLayout(for: container) }
    }

    /// Scrolls to the nearest position that the current text height allows. The top of the text sits below the header.
    private func scroll(to origin: NSPoint) {
        let clip = scrollView.contentView
        let top = -clip.contentInsets.top
        let bottom = max(top, textView.frame.height + clip.contentInsets.bottom - clip.bounds.height)
        clip.scroll(to: NSPoint(x: min(max(0, origin.x), max(0, textView.bounds.width - clip.bounds.width)),
                                y: min(max(top, origin.y), bottom)))
        scrollView.reflectScrolledClipView(clip)
    }

    /// Shows the same first line without laying out the text before it. Returns false if there is no such line.
    private func scroll(to line: EditorPosition.Line, x: CGFloat) -> Bool {
        if textView.textLayoutManager == nil { layOutAllText() }
        let clip = scrollView.contentView
        // An offset inside a line means nothing at another line height. Above the text it is the margin.
        let offset = line.layout == layoutIdentity ? line.offset : min(line.offset, 0)
        // Laying out the viewport replaces estimated heights, which can move the line. The second pass normally settles.
        for _ in 0..<4 {
            guard let frame = lineFrame(at: line.location) else { return false }
            let previous = clip.bounds.origin
            let y = textView.textContainerOrigin.y + frame.minY + offset - scrollView.contentInsets.top
            scroll(to: NSPoint(x: x, y: y))
            textView.textLayoutManager?.textViewportLayoutController.layoutViewport()
            if clip.bounds.origin == previous { break }
        }
        return true
    }

    /// Called synchronously after the window has its final frame; no delayed work can
    /// overwrite a selection made after presentation.
    func restorePosition(_ position: EditorPosition) {
        let wasInstalling = installingPresentation
        installingPresentation = true
        defer { installingPresentation = wasInstalling }
        // Restore only onto the text the position was captured for: the file, or the same unsaved edit.
        let unsaved: EditRevision? = state.hasUnsavedEdits ? state.currentRevision : nil
        guard position.fileModifiedAt == note.fileRevision?.modifiedAt, position.unsavedRevision == unsaved,
              !textView.isComposing else { return }
        scrollView.superview?.layoutSubtreeIfNeeded()
        textView.selectedRanges = Self.validSelections(position.selections.map {
            NSRange(location: $0.location, length: $0.length)
        }, in: textView.string)
        let keepsViewport: Bool
        if let line = position.firstLine, scroll(to: line, x: position.scrollX) {
            keepsViewport = position.scrolledAwayTextHeight != nil && line.layout == layoutIdentity
        } else {
            // Only the exact text height gives a position without a first line its meaning. The top needs no height.
            if position.scrollY > 0 || position.scrolledAwayTextHeight != nil { layOutAllText() }
            // A saved zero means the top of the text, below the header.
            scroll(to: NSPoint(x: position.scrollX, y: position.scrollY <= 0 ? -scrollView.contentInsets.top : position.scrollY))
            keepsViewport = position.scrolledAwayTextHeight.map { abs($0 - textView.frame.height) < 1 } ?? false
        }
        textView.preventAutomaticFocus = !position.hasActiveCaret
        if !position.selections.isEmpty, !keepsViewport { textView.scrollRangeToVisible(textView.selectedRange()) }
        if !position.hasActiveCaret, textView.window?.firstResponder === textView {
            textView.window?.makeFirstResponder(nil)
        }
    }

    /// Availability and lock ownership can change at any `await`, independently.
    @discardableResult
    func beginEditingLock(_ token: UUID = UUID()) -> UUID {
        editingLocks.insert(token)
        updateEditability()
        return token
    }

    func endEditingLock(_ token: UUID) {
        editingLocks.remove(token)
        updateEditability()
    }

    private func updateEditability() {
        textView.isEditable = (sourceAvailable || hasRecoverableBuffer) && editingLocks.isEmpty
    }

    func apply(_ settings: AppSettings) {
        self.settings = EditorTypography.normalized(settings)
        guard !textView.isComposing else {
            typographyDeferred = true
            return
        }
        typographyDeferred = false
        var settings = self.settings
        if let fontSizeOverride {
            settings.fontSize = fontSizeOverride
            settings.lineHeight = self.settings.lineHeight * fontSizeOverride / self.settings.fontSize
        }
        let scrollOrigin = scrollView.contentView.bounds.origin
        let selected = textView.selectedRanges
        let font = EditorTypography.font(for: settings)
        textView.font = font
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = max(settings.lineHeight, font.pointSize)
        textView.defaultParagraphStyle = paragraph
        textView.textStorage?.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: (textView.string as NSString).length))
        textView.typingAttributes = [.font: font, .paragraphStyle: paragraph, .foregroundColor: NSColor.textColor]
        textView.textColor = .textColor
        applyBackground()
        textView.selectedRanges = selected
        scrollView.contentView.scroll(to: scrollOrigin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func applyBackground() {
        let color = NoteTonePalette.surface(backgroundTone)
        textView.backgroundColor = color
        if textView.isComposing { typographyDeferred = true }
        else { textView.textColor = NoteTonePalette.readable(.textColor, on: color) }
        textView.insertionPointColor = NoteTonePalette.readable(.textColor, on: color)
        scrollView.backgroundColor = color
        scrollView.contentView.backgroundColor = color
    }

    func setFontSize(_ size: Double?) {
        fontSizeOverride = size.flatMap { $0.isFinite ? min(192, max(8, $0)) : nil }
        apply(settings)
        fontSizeChanged?(fontSizeOverride)
    }

    func adjustFontSize(by delta: Double) {
        setFontSize((fontSizeOverride ?? settings.fontSize) + delta)
    }

    func textDidChange(_ notification: Notification) { capture() }
    func textViewWritingToolsWillBegin(_ textView: NSTextView) { enqueue(.writing(true)) }
    func textViewWritingToolsDidEnd(_ textView: NSTextView) {
        if state.hasUnsavedEdits || hasUncapturedText { capture() }
        else {
            enqueue(.writing(false))
            if let reload = deferredReload { applyExternal(reload) }
        }
        endComposition()
    }
    private func endComposition() {
        guard !textView.isComposing else { return }
        if typographyDeferred { apply(settings) }
        compositionEnded?()
    }

    private func enqueue(_ item: Delivery) {
        switch item {
        case let .edit(_, active), let .writing(active): composing = active
        }
        if case .edit = item, case .edit = outbox.last {
            outbox[outbox.count - 1] = item
        }
        else { outbox.append(item) }
        guard delivery == nil else { return }
        delivery = Task { [weak self] in await self?.drain() }
    }

    private func drain() async {
        while !outbox.isEmpty {
            await deliver(outbox.removeFirst())
        }
        // No `await` since the empty check, so the next enqueue starts a new drain.
        delivery = nil
    }

    private func deliver(_ item: Delivery) async {
        switch item {
        case let .writing(active):
            try? await store.setWriting(active, for: note.id)
        case let .edit(edit, composing: true):
            try? await store.setWriting(true, for: edit.id)
            let status = await store.submit(edit)
            var failure: NoteOperationError?
            if case let .failed(_, error, _) = status { failure = error }
            await noteAcceptance(of: edit, failure: failure)
            // A result for an earlier binding says nothing about the file shown now.
            if edit.locationRevision == note.locationRevision { statusChanged?(status) }
        case let .edit(edit, composing: false):
            do {
                try await store.finishWriting(edit)
                await noteAcceptance(of: edit, failure: nil)
            }
            catch where edit.locationRevision != note.locationRevision {}
            catch {
                let failure = NoteFailureMapping.operationError(error)
                await noteAcceptance(of: edit, failure: failure)
                statusChanged?(.failed(edit.revision, failure, journaled: false))
            }
        }
    }

    /// A conflict can also come from the reconcile after the store took the text. That is no refusal.
    private func noteAcceptance(of edit: EditSnapshot, failure: NoteOperationError?) async {
        if failure == nil { refusedRevision = nil }
        else if failure == .conflict { refusedRevision = await store.holds(edit) ? nil : edit.revision }
    }
    private var holdsRefusedText: Bool { state.hasUnsavedEdits && refusedRevision == state.currentRevision }
    /// The store cannot save or journal text that it refused, so its flush says nothing about it.
    private func requireAcceptedText() throws {
        guard !holdsRefusedText else { throw NoteOperationError.conflict }
    }

    private func finishInteraction() {
        guard !rebinding else { return }
        capture()
        if !state.hasUnsavedEdits, let reload = deferredReload { applyExternal(reload) }
        endComposition()
    }
    func capture() {
        guard !rebinding else { return }
        let text = textView.nativeString
        let changed = !text.hasSameBytes(as: lastCapturedText)
        let active = textView.hasMarkedText() || textView.isWritingToolsActive
        guard changed || state.hasUnsavedEdits else {
            // Autosave can store the marked text. Accepting it then changes nothing, but still ends the composition.
            if composing, !active { enqueue(.writing(false)) }
            return
        }
        let revision = changed ? state.edited() : state.currentRevision
        lastCapturedText = text
        if changed {
            lastEditedAt = Date()
            localTextEdited?(revision)
            let current = NoteSnapshot(id: note.id, collectionToken: note.collectionToken,
                fileURL: note.fileURL, fileRevision: note.fileRevision, text: text,
                availability: note.availability, accessFailure: note.accessFailure, editRevision: revision, locationRevision: note.locationRevision, createdAt: note.createdAt)
            contentChanged?(current)
            titleChanged?(current.title)
            documentStateChanged?()
        }
        let edit = EditSnapshot(id: note.id, collectionToken: note.collectionToken,
            revision: revision, baseRevision: note.fileRevision, text: text, locationRevision: note.locationRevision)
        enqueue(.edit(edit, composing: active))
    }

    func receive(_ status: StorageSaveStatus) {
        let completed: EditRevision?
        switch status {
        case let .saved(revision): completed = revision
        default: completed = nil
        }
        // At a refused revision, the store saved other text.
        if let completed, completed != refusedRevision {
            state.completedSave(.saved(revision: completed, fileRevision: note.fileRevision ?? FileRevision(fingerprint: "", modifiedAt: .distantPast)))
        }
        statusChanged?(status)
        documentStateChanged?()
    }

    /// Adopts the store's verified snapshot after a save. Later external changes arrive
    /// through reconcile, so no re-read is needed.
    func adoptSaved(_ saved: NoteSnapshot) {
        guard saved.id == note.id, saved.collectionToken == note.collectionToken,
              saved.locationRevision.rawValue >= note.locationRevision.rawValue,
              !state.hasUnsavedEdits, saved.editRevision >= note.editRevision else { return }
        guard saved.editRevision <= state.currentRevision else {
            // Not this editor's save: the store replayed a journal. Show its text.
            applyExternal(saved)
            return
        }
        // Leave the text view alone, so newline or BOM fixes on disk don't clear Undo.
        note = saved
        documentStateChanged?()
    }

    /// The store replayed a journal and could not save it yet. Continue that text, because an edit of
    /// the text shown before would replace the draft.
    func adoptReplayedEdit(_ edit: EditSnapshot) {
        guard edit.id == note.id, edit.collectionToken == note.collectionToken, edit.continues(note),
              !state.hasUnsavedEdits, !hasUncapturedText, !textView.isComposing,
              edit.revision > state.currentRevision else { return }
        note = NoteSnapshot(id: note.id, collectionToken: note.collectionToken, fileURL: note.fileURL,
            fileRevision: edit.baseRevision, text: note.text, availability: note.availability, accessFailure: note.accessFailure, editRevision: note.editRevision, locationRevision: note.locationRevision, createdAt: note.createdAt)
        state = NoteSaveState(savedRevision: state.savedRevision, currentRevision: edit.revision)
        textView.string = edit.text
        textView.undoManager?.removeAllActions()
        lastCapturedText = edit.text
        hasRecoverableBuffer = true
        updateEditability()
        contentChanged?(NoteSnapshot(id: note.id, collectionToken: note.collectionToken, fileURL: note.fileURL,
            fileRevision: note.fileRevision, text: edit.text, availability: note.availability, accessFailure: note.accessFailure, editRevision: edit.revision, locationRevision: note.locationRevision, createdAt: note.createdAt))
        documentStateChanged?()
    }

    /// The application has durably detached the old draft before publishing this binding.
    @discardableResult
    func applyRebinding(_ updated: NoteSnapshot) -> Bool {
        guard updated.id == note.id, updated.collectionToken == note.collectionToken,
              updated.locationRevision.rawValue > note.locationRevision.rawValue else { return false }
        // Ending the composition and replacing the text both report changes. None is an edit of the new file.
        rebinding = true
        if textView.hasMarkedText() { textView.inputContext?.discardMarkedText() }
        textView.unmarkText()
        textView.string = updated.text
        rebinding = false
        let revision = max(state.currentRevision, updated.editRevision)
        state = NoteSaveState(savedRevision: revision)
        // A dropped or running delivery can leave the composition open in the store.
        if composing || !outbox.isEmpty {
            outbox = []
            enqueue(.writing(false))
        }
        deferredReload = nil
        textView.undoManager?.removeAllActions()
        lastCapturedText = updated.text
        note = updated
        hasRecoverableBuffer = false
        sourceAvailable = updated.availability == .available
        updateEditability()
        titleChanged?(updated.title)
        documentStateChanged?()
        endComposition()
        return true
    }

    /// The editor keeps unsaved or composing text. Storage resolves conflicts on its own.
    @discardableResult
    func applyExternal(_ updated: NoteSnapshot) -> Bool {
        installingPresentation = true
        defer { installingPresentation = false }
        guard updated.id == note.id, updated.collectionToken == note.collectionToken,
              updated.locationRevision.rawValue >= note.locationRevision.rawValue,
              updated.editRevision >= state.savedRevision else { return false }
        let locationChanged = updated.fileURL != note.fileURL || updated.locationRevision != note.locationRevision
        if locationChanged {
            // A rename changes only the location, so adopt it even with unsaved text.
            note = NoteSnapshot(id: note.id, collectionToken: note.collectionToken, fileURL: updated.fileURL,
                fileRevision: note.fileRevision, text: note.text, availability: updated.availability, accessFailure: updated.accessFailure, editRevision: note.editRevision, locationRevision: updated.locationRevision, createdAt: updated.createdAt)
            titleChanged?(NoteSnapshot(id: note.id, collectionToken: note.collectionToken, fileURL: note.fileURL,
                fileRevision: nil, text: textView.nativeString, availability: .available).title)
            documentStateChanged?()
        }
        if note.availability != updated.availability || note.accessFailure != updated.accessFailure {
            note = NoteSnapshot(id: note.id, collectionToken: note.collectionToken, fileURL: note.fileURL,
                fileRevision: note.fileRevision, text: note.text, availability: updated.availability,
                accessFailure: updated.accessFailure, editRevision: note.editRevision, locationRevision: note.locationRevision, createdAt: updated.createdAt)
            documentStateChanged?()
        }
        let becameAvailable = !sourceAvailable && updated.availability == .available
        sourceAvailable = updated.availability == .available
        hasRecoverableBuffer = hasRecoverableBuffer || state.hasUnsavedEdits || hasUncapturedText
        updateEditability()
        // A capture sent earlier may have failed at the old location. Resend the text now.
        if locationChanged && state.hasUnsavedEdits { capture() }
        guard sourceAvailable else {
            deferredReload = nil
            statusChanged?(.failed(state.currentRevision, updated.accessFailure.map(NoteOperationError.accessFailure) ?? .unavailable, journaled: false))
            return false
        }
        guard !state.hasUnsavedEdits, !textView.hasMarkedText(), !textView.isWritingToolsActive else {
            deferredReload = updated
            return false
        }
        let resetsPosition = updated.fileObservation == .disk && note.fileRevision?.modifiedAt != nil
            && updated.fileRevision?.modifiedAt != note.fileRevision?.modifiedAt
        let selection = textView.selectedRanges
        let origin = scrollView.contentView.bounds.origin
        if !textView.nativeString.hasSameBytes(as: updated.text) {
            textView.string = updated.text
            textView.undoManager?.removeAllActions()
            textView.selectedRanges = Self.validSelections(selection.map(\.rangeValue), in: updated.text)
            if !resetsPosition {
                layOutAllText()
                scroll(to: origin)
            }
        }
        hasRecoverableBuffer = false
        updateEditability()
        lastCapturedText = updated.text
        note = updated
        // The next edit must be above what the store finished, or the store refuses it.
        state = NoteSaveState(savedRevision: max(state.currentRevision, updated.editRevision))
        deferredReload = nil
        // The unavailable warning came from this editor, not from a save, so clear it here.
        if becameAvailable { statusChanged?(.saved(state.savedRevision)) }
        if resetsPosition {
            textView.undoManager?.removeAllActions()
            restorePosition(EditorPosition(selections: [], scrollX: 0, scrollY: 0,
                hasActiveCaret: false, fileModifiedAt: updated.fileRevision?.modifiedAt))
            positionChanged?()
        }
        documentStateChanged?()
        return true
    }

    private var locations: LocationWorkflow {
        LocationWorkflow(notes: store)
    }
    func removeTracking() async throws { try await locations.removeTracking(note, editor: self) }
    func renewFileAccess(file: any FileGrant, expected: NoteSnapshot) async throws -> NoteSnapshot {
        try await locations.renewAccess(expected, file: file, editor: self)
    }
    func relink(file: any FileGrant) async throws -> NoteSnapshot {
        try await locations.relink(note, file: file, editor: self)
    }
    func prepareForTrackingRemoval() async throws {
        guard !textView.isWritingToolsActive else { throw NoteOperationError.inputOutput(LocalizedStringResource("Finish Writing Tools before removing tracking.", comment: "Error when Writing Tools is active and the user stops tracking a note")) }
        textView.unmarkText()
        if hasUncapturedText { capture() }
        await delivery?.value
        // The new binding replaces the text here, and the store has no copy to detach.
        try requireAcceptedText()
    }

    func move(to url: URL) async throws -> NoteMoveResult {
        try await locations.move(note, to: url, editor: self)
    }
    func prepareForMove(retrying: Bool) async throws -> EditRevision {
        guard !textView.isWritingToolsActive else {
            throw NoteOperationError.inputOutput(LocalizedStringResource("Finish Writing Tools before moving the note.", comment: "Error when Writing Tools is active and the user moves a note"))
        }
        textView.unmarkText()
        if hasUncapturedText { capture() }
        await delivery?.value
        try Task.checkCancellation()
        guard !retrying else { return state.currentRevision }
        try await flushNote()
        if let status = await store.status(note.id) { receive(status) }
        return state.savedRevision
    }
    func acceptLocation(_ note: NoteSnapshot) { _ = applyExternal(note) }

    func saveCopy(to url: URL) async throws -> NoteSnapshot {
        guard !textView.isWritingToolsActive else {
            throw NoteOperationError.inputOutput(LocalizedStringResource("Finish Writing Tools before saving a copy.", comment: "Error when Writing Tools is active and the user saves a copy"))
        }
        if textView.hasMarkedText() { textView.unmarkText() }
        if hasUncapturedText { capture() }
        let lock = beginEditingLock()
        defer { endEditingLock(lock) }
        await delivery?.value
        try Task.checkCancellation()
        let destination = try await store.acquireDestinationFile(url)
        let copy = try await store.createCopy(from: note, editRevision: state.currentRevision, text: textView.nativeString, to: destination)
        // A copy that holds the unsaved text releases this note, as Export does.
        if let status = await store.status(note.id) { receive(status) }
        return copy
    }

    /// Drops the text that could not be saved, after the user confirmed it, and shows the
    /// file's text again. Returns the note as read from the file, or as last saved if the read fails.
    func discardUnsavedEdits() async throws -> NoteSnapshot {
        guard !textView.hasMarkedText(), !textView.isWritingToolsActive else { throw NoteOperationError.inputOutput(LocalizedStringResource("Finish text composition or Writing Tools before closing.", comment: "Error when text composition or Writing Tools is active and the user closes the note")) }
        let lock = beginEditingLock()
        defer { endEditingLock(lock) }
        if hasUncapturedText { capture() }
        await delivery?.value
        try Task.checkCancellation()
        // The store has no part of refused text. Its pending draft is another text that the user did not see.
        if !holdsRefusedText { try await store.discardEdits(note.id, through: state.currentRevision) }
        var saved = note
        if let current = try? await store.read(note.id, collectionToken: note.collectionToken) {
            saved = current
            saved.fileObservation = .disk
        }
        state = NoteSaveState(savedRevision: saved.editRevision)
        deferredReload = nil
        applyExternal(saved)
        return saved
    }

    func export(to url: URL) async throws {
        guard !textView.hasMarkedText(), !textView.isWritingToolsActive else { throw NoteOperationError.inputOutput(LocalizedStringResource("Finish text composition before exporting.", comment: "Error when text composition is in progress and the user exports")) }
        let lock = beginEditingLock()
        defer { endEditingLock(lock) }
        await delivery?.value
        try Task.checkCancellation()
        try await store.exportText(note.id, text: textView.nativeString, to: url)
        if let status = await store.status(note.id) { receive(status) }
    }

    /// Commits marked text before a default-folder change. Writing Tools must end its
    /// session before any move can commit.
    func flushForDefaultFolderChange() async throws {
        guard !textView.isWritingToolsActive else {
            throw NoteOperationError.inputOutput(LocalizedStringResource("Finish Writing Tools before changing the default folder.", comment: "Error when Writing Tools is active and the user changes the default folder"))
        }
        if textView.hasMarkedText() { textView.unmarkText() }
        if hasUncapturedText { capture() }
        try await flush()
    }

    func flushForDeletion() async throws {
        guard !textView.isWritingToolsActive else {
            throw NoteOperationError.inputOutput(LocalizedStringResource("Finish Writing Tools before deleting the note.", comment: "Error when Writing Tools is active and the user deletes a note"))
        }
        textView.unmarkText()
        if hasUncapturedText { capture() }
        try await flush()
    }

    func retainForExternalTrash() async throws {
        let lock = beginEditingLock()
        defer { endEditingLock(lock) }
        // Composition can own text that has never produced a delivery. Capture it
        // directly; neither saving nor ending composition is required for retention.
        repeat {
            // Retention ends the composition in the store, so no earlier delivery may land after it.
            while let delivery { await delivery.value }
            let text = textView.nativeString
            if !text.hasSameBytes(as: lastCapturedText) {
                _ = state.edited()
                lastCapturedText = text
            }
            let edit = EditSnapshot(id: note.id, collectionToken: note.collectionToken,
                revision: state.currentRevision, baseRevision: note.fileRevision,
                text: text, locationRevision: note.locationRevision)
            try await store.retainForExternalTrash(edit)
            if textView.nativeString.hasSameBytes(as: text), delivery == nil { return }
        } while true
    }

    /// Sends the buffer to the store without requiring a verified save.
    func deliverForQuit() async throws {
        guard !textView.hasMarkedText(), !textView.isWritingToolsActive else { throw NoteOperationError.inputOutput(LocalizedStringResource("Finish text composition or Writing Tools before closing.", comment: "Error when text composition or Writing Tools is active and the user closes the note")) }
        let lock = beginEditingLock()
        defer { endEditingLock(lock) }
        await delivery?.value
        try Task.checkCancellation()
        try requireAcceptedText()
    }

    func flush() async throws {
        guard !textView.hasMarkedText(), !textView.isWritingToolsActive else { throw NoteOperationError.inputOutput(LocalizedStringResource("Finish text composition or Writing Tools before closing.", comment: "Error when text composition or Writing Tools is active and the user closes the note")) }
        let lock = beginEditingLock()
        defer { endEditingLock(lock) }
        await delivery?.value
        try Task.checkCancellation()
        try requireAcceptedText()
        try await flushNote()
        try Task.checkCancellation()
        guard await store.canDispose(note.id) else { throw NoteOperationError.unavailable }
        if let status = await store.status(note.id) { receive(status) }
    }
}
