import ramnotesDomain
import AppKit
import XCTest
@testable import ramnotes

@MainActor
final class EditorTests: XCTestCase {
    func testRelinkReplacesLiveDirtySessionWithoutReplayingDraft() async throws {
        for targetText in ["original", "different target"] {
            let prepared = try await makeEditorNote()
            let editor = NoteEditorController(note: prepared.note, store: prepared.store)
            let lifecycle = LifecycleController()
            await lifecycle.observe(prepared.store) { event in
                switch event {
                case let .changed(note): editor.applyExternal(note)
                case let .rebound(note): editor.applyRebinding(note)
                default: break
                }
            }
            try FileManager.default.removeItem(at: prepared.note.fileURL)
            editor.textView.string = "retained draft"
            editor.capture()
            try await editor.prepareForTrackingRemoval()
            let oldRevision = editor.state.currentRevision
            let target = prepared.fixture.root.appendingPathComponent("target.txt")
            try Data(targetText.utf8).write(to: target)
            let linked = try await editor.relink(file: try await prepared.store.acquireFile(target))
            for _ in 0..<1000 where editor.note.locationRevision != linked.locationRevision { await Task.yield() }
            // A fixed wait, twice the save debounce: it shows that no late save follows.
            try await Task.sleep(for: .seconds(1))
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), targetText)
            XCTAssertEqual(editor.textView.string, targetText)
            XCTAssertFalse(editor.state.hasUnsavedEdits)
            XCTAssertGreaterThanOrEqual(editor.state.currentRevision, oldRevision)
            XCTAssertFalse(editor.applyExternal(prepared.note))
            let stale = EditSnapshot(id: prepared.note.id, collectionToken: prepared.note.collectionToken,
                revision: oldRevision, baseRevision: prepared.note.fileRevision,
                text: "retained draft", locationRevision: prepared.note.locationRevision)
            guard case .failed(.staleLocation) = await prepared.store.save(stale) else {
                return XCTFail("A delayed old-binding edit reached the new resource")
            }
            let reopenedEditor = NoteEditorController(note: linked, store: prepared.store, restoredEdit: stale)
            XCTAssertEqual(reopenedEditor.textView.string, targetText)
            XCTAssertFalse(reopenedEditor.state.hasUnsavedEdits)
            XCTAssertFalse(editor.applyRebinding(linked), "Duplicate events must not reset a session")
            let retained = await prepared.store.retainedRecovery()
            XCTAssertTrue(retained.edits.contains { $0.text == "retained draft" })
            lifecycle.stopObservation()
            let restarted = try NoteStore(support: prepared.fixture.root)
            let restored = try await restarted.openSelectedFolder()
            XCTAssertEqual(restored.notes.first { $0.id == linked.id }?.text, targetText)
            let recovery = await restarted.retainedRecovery()
            XCTAssertTrue(recovery.edits.contains { $0.text == "retained draft" })
            editor.textView.string = "intentional new edit"
            editor.capture()
            try await editor.flush()
            XCTAssertGreaterThan(editor.state.currentRevision, oldRevision)
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "intentional new edit")
        }
    }

    func testLocationMoveFinishesMarkedTextBeforeFlushing() async throws {
        let prepared = try await makeEditorNote()
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        editor.textView.setMarkedText("composed", selectedRange: NSRange(location: 8, length: 0), replacementRange: NSRange(location: 0, length: 8))
        XCTAssertTrue(editor.textView.hasMarkedText())
        let target = prepared.folder.appendingPathComponent("Composed.txt")
        let result = try await editor.move(to: target)
        guard case .moved = result.outcome else { return XCTFail("Move failed") }
        XCTAssertFalse(editor.textView.hasMarkedText())
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), editor.textView.string)
        XCTAssertEqual(editor.note.id, prepared.note.id)
    }

    func testExplicitMoveFlushesDirtyEditorAndRetainsSelectionUndoAndRevision() async throws {
        let prepared = try await makeEditorNote()
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        editor.textView.insertText(" changed", replacementRange: NSRange(location: editor.textView.string.utf16.count, length: 0))
        editor.capture()
        editor.textView.setSelectedRange(NSRange(location: 2, length: 3))
        let target = prepared.folder.appendingPathComponent("Renamed editor.txt")
        let result = try await editor.move(to: target)
        guard case .moved = result.outcome else { return XCTFail("Move failed: \(result.outcome)") }
        XCTAssertEqual(editor.note.id, prepared.note.id)
        XCTAssertEqual(editor.note.collectionToken, prepared.note.collectionToken)
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 2, length: 3))
        XCTAssertEqual(editor.textView.string, "original changed")
        XCTAssertTrue(editor.textView.undoManager?.canUndo == true)
        XCTAssertTrue(editor.textView.isEditable)
        editor.textView.undoManager?.undo()
        editor.capture()
        try await editor.flush()
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "original")
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.note.fileURL.path))
    }

    func testOnlyVerifiedFileSaveClearsDirtyRevision() async throws {
        let prepared = try await makeEditorNote(text: "original")
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        editor.textView.string = "draft"
        editor.capture()
        let revision = editor.state.currentRevision

        editor.receive(.pending(revision))
        XCTAssertTrue(editor.state.hasUnsavedEdits)
        editor.receive(.failed(revision, .unavailable, journaled: true))
        XCTAssertTrue(editor.state.hasUnsavedEdits, "A journal is not a save of the represented file")
        editor.receive(.recoverable(revision, prepared.fixture.root.appendingPathComponent("recovery.txt")))
        XCTAssertTrue(editor.state.hasUnsavedEdits)
        editor.receive(.saved(revision))
        XCTAssertFalse(editor.state.hasUnsavedEdits)
    }

    func testLocationChangeRequeuesLatestBufferAndRejectsDelayedSnapshot() async throws {
        let prepared = try await makeEditorNote()
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        editor.textView.string = "latest local buffer"
        editor.capture()
        let moved = prepared.note.fileURL.deletingLastPathComponent().appendingPathComponent("moved.txt")
        try FileManager.default.moveItem(at: prepared.note.fileURL, to: moved)
        try await prepared.store.reconcile(collectionToken: prepared.collectionToken)
        let records = await prepared.store.records
        let updated = try XCTUnwrap(records[prepared.note.id])
        editor.applyExternal(updated)
        XCTAssertEqual(editor.note.fileURL, moved)
        XCTAssertEqual(editor.textView.string, "latest local buffer")
        XCTAssertFalse(editor.applyExternal(prepared.note))
        XCTAssertEqual(editor.note.fileURL, moved)
        try await editor.flush()
        XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "latest local buffer")
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.note.fileURL.path))
    }

    func testAvailabilityChangesDuringSuspendedFlushAndCancellationReleasesLock() async throws {
        let prepared = try await makeEditorNote()
        var resume: CheckedContinuation<Void, Never>?
        let editor = NoteEditorController(note: prepared.note, store: prepared.store, flushNote: {
            await withCheckedContinuation { resume = $0 }
        })
        let task = Task { try await editor.flush() }
        while resume == nil { await Task.yield() }
        XCTAssertFalse(editor.textView.isEditable)
        let unavailable = NoteSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken,
            fileURL: prepared.note.fileURL, fileRevision: prepared.note.fileRevision,
            text: "", availability: .missingOriginal)
        editor.applyExternal(unavailable)
        task.cancel()
        resume?.resume()
        do { try await task.value; XCTFail("Expected cancellation") } catch is CancellationError { }
        XCTAssertFalse(editor.textView.isEditable)
        XCTAssertEqual(editor.textView.string, prepared.note.text)
        editor.applyExternal(prepared.note)
        XCTAssertTrue(editor.textView.isEditable)
    }

    func testReturningNoteClearsUnavailableWarning() async throws {
        let prepared = try await makeEditorNote()
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        var statuses: [StorageSaveStatus] = []
        editor.statusChanged = { statuses.append($0) }
        let placeholder = NoteSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken,
            fileURL: prepared.note.fileURL, fileRevision: prepared.note.fileRevision, text: "",
            availability: .unavailable(reason: "placeholder"), accessFailure: NoteAccessFailure(reason: .cloudPlaceholder, domain: NSCocoaErrorDomain, code: 0, message: "iCloud download requested"))
        editor.applyExternal(placeholder)
        guard case .failed = statuses.last else { return XCTFail("Expected the unavailable warning") }
        XCTAssertEqual(editor.textView.string, prepared.note.text)
        XCTAssertTrue(editor.applyExternal(prepared.note))
        guard case .saved = statuses.last else { return XCTFail("Expected the warning to clear") }
    }

    func testRapidTypingCoalescesToLatestEditAndKeepsWritingOrder() async throws {
        let prepared = try await makeEditorNote()
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        // The main actor never yields here, so the drain cannot run between keystrokes.
        for index in 1...50 {
            editor.textView.string = "draft \(index)"
            editor.capture()
        }
        XCTAssertEqual(editor.queuedDeliveryCount, 1, "Keystrokes must not queue one store call each.")
        editor.textViewWritingToolsWillBegin(editor.textView)
        editor.textView.string = "after tools"
        editor.capture()
        XCTAssertEqual(editor.queuedDeliveryCount, 3, "Edits never coalesce across a writing-state change.")

        try await editor.flush()
        XCTAssertEqual(editor.queuedDeliveryCount, 0)
        XCTAssertFalse(editor.state.hasUnsavedEdits)
        XCTAssertEqual(try String(contentsOf: prepared.note.fileURL, encoding: .utf8), "after tools")
    }

    func testOverlappingLocksRespectRestoredAvailabilityAndFailedFlush() async throws {
        let prepared = try await makeEditorNote()
        let editor = NoteEditorController(note: prepared.note, store: prepared.store,
            flushNote: { throw NoteOperationError.unavailable })
        let first = editor.beginEditingLock()
        let second = editor.beginEditingLock()
        let unavailable = NoteSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken,
            fileURL: prepared.note.fileURL, fileRevision: prepared.note.fileRevision,
            text: "", availability: .missingOriginal)
        editor.applyExternal(unavailable)
        editor.endEditingLock(first)
        editor.applyExternal(prepared.note)
        XCTAssertFalse(editor.textView.isEditable)
        editor.endEditingLock(second)
        XCTAssertTrue(editor.textView.isEditable)
        editor.applyExternal(unavailable)
        do { try await editor.flush(); XCTFail("Expected failure") } catch { }
        XCTAssertFalse(editor.textView.isEditable)
        XCTAssertEqual(editor.textView.string, prepared.note.text)
    }

    func testUnavailableDirtyBufferRemainsEditableWithoutReplacingText() async throws {
        let prepared = try await makeEditorNote()
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        editor.textView.string = "local text"
        editor.capture()
        let unavailable = NoteSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken,
            fileURL: prepared.note.fileURL, fileRevision: prepared.note.fileRevision,
            text: "", availability: .missingOriginal)
        editor.applyExternal(unavailable)
        let lock = editor.beginEditingLock()
        XCTAssertFalse(editor.textView.isEditable)
        editor.endEditingLock(lock)
        XCTAssertTrue(editor.textView.isEditable)
        XCTAssertEqual(editor.textView.string, "local text")
        try await editor.flush()
    }

    func testNativeFindBarOpensAndEscapeKeepsTheNoteOpen() async throws {
        let prepared = try await makeEditorNote(text: "first match, second match")
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        let controller = NoteWindowController(editor: editor)
        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(window.makeFirstResponder(editor.textView))
        var escaped = false
        editor.textView.escape = { escaped = true }
        let action = NSMenuItem()
        action.tag = NSTextFinder.Action.showFindInterface.rawValue

        editor.textView.performTextFinderAction(action)

        XCTAssertTrue(editor.textView.usesFindBar)
        XCTAssertTrue(editor.textView.isIncrementalSearchingEnabled)
        XCTAssertTrue(editor.scrollView.isFindBarVisible)
        XCTAssertEqual(editor.scrollView.findBarPosition, .aboveContent)
        editor.textView.cancelOperation(nil)
        XCTAssertFalse(editor.scrollView.isFindBarVisible)
        XCTAssertFalse(escaped)
        XCTAssertEqual(editor.textView.string, prepared.note.text)
        editor.textView.cancelOperation(nil)
        XCTAssertTrue(escaped)
    }

    func testUndoRedoActionsReachTheFocusedEditorsHistory() async throws {
        let prepared = try await makeEditorNote(text: "abc")
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        let controller = NoteWindowController(editor: editor)
        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(window.makeFirstResponder(editor.textView))
        let view = editor.textView
        view.setSelectedRange(NSRange(location: 3, length: 0))
        view.insertText("X", replacementRange: view.selectedRange())
        view.breakUndoCoalescing()

        XCTAssertTrue(view.tryToPerform(Selector(("undo:")), with: nil))
        XCTAssertEqual(view.string, "abc")
        XCTAssertTrue(view.tryToPerform(Selector(("redo:")), with: nil))
        XCTAssertEqual(view.string, "abcX")
        try await editor.flush()
    }

    func testEditFlushAndReopenPreservesExactUTF8Bytes() async throws {
        let prepared = try await makeEditorNote()
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        let editedText = "Café ☕️\nSecond line\n終わり"

        controller.textView.string = editedText
        controller.capture()
        try await controller.flush()

        let expected = Data(editedText.utf8)
        XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), expected)

        let reopenedStore = try NoteStore(support: prepared.fixture.root, clock: prepared.fixture.clock)
        let reopened = try await reopenedStore.discover(in: prepared.folder, collectionToken: prepared.collectionToken)
        XCTAssertEqual(try XCTUnwrap(reopened.first { $0.fileURL == prepared.note.fileURL }).text, editedText)
        XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), expected)
    }

    func testTypingAnywhereInALargeMixedScriptNoteSavesTheExactText() async throws {
        let line = "Plain words, Обычные слова, 終わり, cafe\u{301} and 👩‍👩‍👧.\n"
        let prepared = try await makeEditorNote(text: String(repeating: line, count: 2_000))
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        let view = controller.textView
        let expected = NSMutableString(string: prepared.note.text)
        for location in [0, (line as NSString).length * 1_000, expected.length] {
            view.insertText("é👍", replacementRange: NSRange(location: location, length: 0))
            expected.insert("é👍", at: location)
            XCTAssertTrue(controller.capturedText.utf8.elementsEqual((expected as String).utf8), "Typed at \(location)")
        }
        try await controller.flush()
        XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), Data((expected as String).utf8))
    }

    func testReplacingACharacterWithItsDecomposedFormIsAnEdit() async throws {
        let prepared = try await makeEditorNote(text: "caf\u{e9} end")
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        controller.textView.insertText("e\u{301}", replacementRange: NSRange(location: 3, length: 1))
        try await controller.flush()
        let saved = try Data(contentsOf: prepared.note.fileURL)
        XCTAssertEqual(saved, Data("cafe\u{301} end".utf8))
    }

    func testDecomposedTextFromDiskReplacesTheComposedTextAndIsNoEdit() async throws {
        let prepared = try await makeEditorNote(text: "caf\u{e9} end")
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        XCTAssertTrue(controller.applyExternal(snapshot(prepared.note, text: "cafe\u{301} end")))
        XCTAssertEqual(Data(controller.textView.string.utf8), Data("cafe\u{301} end".utf8))
        controller.capture()
        XCTAssertFalse(controller.state.hasUnsavedEdits)
    }

    func testAnUnpairedSurrogateIsSavedOnceAsTheReplacementCharacter() async throws {
        let prepared = try await makeEditorNote(text: "ab")
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        let surrogate = NSString(characters: [0xD83D], length: 1)
        controller.textView.insertText(surrogate, replacementRange: NSRange(location: 1, length: 0))
        let revision = controller.state.currentRevision
        try await controller.flush()
        XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), Data("a\u{FFFD}b".utf8))

        let known = await prepared.store.knownNote(prepared.note.id)
        let saved = try XCTUnwrap(known)
        controller.adoptSaved(saved)
        XCTAssertTrue(controller.applyExternal(saved))
        XCTAssertEqual((controller.textView.string as NSString).character(at: 1), 0xD83D, "An own save does not replace the text")
        controller.capture()
        XCTAssertEqual(controller.state.currentRevision, revision)
        XCTAssertFalse(controller.state.hasUnsavedEdits)
        XCTAssertEqual(controller.queuedDeliveryCount, 0)
    }

    func testOpeningTextWithAnyLineEndingsIsNoEdit() async throws {
        let text = "one\r\ntwo\rthree\n"
        let prepared = try await makeEditorNote(text: text)
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        let revision = controller.state.currentRevision
        controller.capture()
        try await controller.flush()
        XCTAssertEqual(controller.state.currentRevision, revision)
        XCTAssertFalse(controller.state.hasUnsavedEdits)
        XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), Data(text.utf8))
    }

    func testExternalReloadClampsSelectionAndDirtyEditorKeepsLocalText() async throws {
        let prepared = try await makeEditorNote(text: "0123456789")
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        controller.textView.setSelectedRange(NSRange(location: 8, length: 5))
        let shorter = snapshot(prepared.note, text: "abcde")

        XCTAssertTrue(controller.applyExternal(shorter))
        XCTAssertEqual(controller.textView.string, "abcde")
        XCTAssertEqual(controller.textView.selectedRange(), NSRange(location: 5, length: 0))

        controller.textView.string = "local dirty draft"
        controller.capture()
        let newerExternal = snapshot(prepared.note, text: "remote update")

        XCTAssertFalse(controller.applyExternal(newerExternal))
        XCTAssertEqual(controller.textView.string, "local dirty draft")
        XCTAssertEqual(controller.note.text, "abcde")
        try await controller.flush()
    }

    func testExternalTimestampOnlyChangeResetsPositionAndRemovesEditorResponder() async throws {
        let prepared = try await makeEditorNote(text: "same text")
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = editor.scrollView
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor.textView)
        editor.textView.setSelectedRange(NSRange(location: 4, length: 0))

        let original = try XCTUnwrap(prepared.note.fileRevision)
        let changedTimestamp = original.modifiedAt.addingTimeInterval(-30)
        let external = NoteSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken,
            fileURL: prepared.note.fileURL,
            fileRevision: FileRevision(fingerprint: original.fingerprint, modifiedAt: changedTimestamp),
            text: prepared.note.text, availability: .available, fileObservation: .disk)

        XCTAssertTrue(editor.applyExternal(external))
        XCTAssertEqual(editor.textView.string, prepared.note.text)
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertFalse(window.firstResponder === editor.textView)
        window.makeFirstResponder(editor.textView)
        XCTAssertFalse(window.firstResponder === editor.textView)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
        window.sendEvent(key)
        XCTAssertEqual(editor.textView.string, prepared.note.text)
        XCTAssertFalse(editor.textView.undoManager?.canUndo ?? false)

        // The same external timestamp is a duplicate observation. It must not erase a
        // position established by a later explicit click.
        editor.textView.preventAutomaticFocus = false // models a direct user activation
        window.makeFirstResponder(editor.textView)
        editor.textView.setSelectedRange(NSRange(location: 2, length: 0))
        XCTAssertTrue(editor.applyExternal(external))
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 2, length: 0))
        window.orderOut(nil)
    }

    func testRestorePositionClampsUTF16SelectionsAndDoesNotStealFocusWhenInactive() async throws {
        let prepared = try await makeEditorNote(text: "A😀BC")
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = editor.scrollView
        window.makeKeyAndOrderFront(nil)
        let otherResponder = NSButton(title: "Other", target: nil, action: nil)
        window.contentView?.addSubview(otherResponder)
        window.makeFirstResponder(otherResponder)

        let position = EditorPosition(selections: [.init(location: 3, length: 50)],
            scrollX: 0, scrollY: 120, hasActiveCaret: false, fileModifiedAt: prepared.note.fileRevision?.modifiedAt)
        editor.restorePosition(position)

        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 3, length: 2),
                       "Selection offsets use UTF-16 units, including the emoji's surrogate pair")
        XCTAssertFalse(window.firstResponder === editor.textView)
        window.orderOut(nil)
    }

    func testRestorePositionRevealsADeepSelectionAfterApplyingSavedViewport() async throws {
        let text = (0..<300).map { "Paragraph \($0)" }.joined(separator: "\n")
        let prepared = try await makeEditorNote(text: text)
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = editor.scrollView
        window.makeKeyAndOrderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        let end = (text as NSString).length
        let position = EditorPosition(selections: [.init(location: end, length: 0)],
            scrollX: 0, scrollY: 0, hasActiveCaret: true, fileModifiedAt: prepared.note.fileRevision?.modifiedAt)

        editor.restorePosition(position)

        XCTAssertGreaterThan(editor.scrollView.contentView.bounds.origin.y, 0)
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: end, length: 0))
        XCTAssertTrue(window.firstResponder === editor.textView)
        window.orderOut(nil)
    }

    func testExternalResetAllowsExplicitMouseActivationAndTyping() async throws {
        let prepared = try await makeEditorNote(text: "external text")
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = editor.scrollView
        defer { window.orderOut(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await waitUntil { NSApp.keyWindow === window }
        window.contentView?.layoutSubtreeIfNeeded()
        editor.restorePosition(EditorPosition(selections: [.init(location: 0, length: 0)],
            scrollX: 0, scrollY: 0, hasActiveCaret: false, fileModifiedAt: prepared.note.fileRevision?.modifiedAt))
        XCTAssertFalse(window.firstResponder === editor.textView)
        let point = editor.textView.convert(NSPoint(x: 30, y: 15), to: nil)
        let content = try XCTUnwrap(window.contentView)
        XCTAssertTrue(content.hitTest(content.convert(point, from: nil)) === editor.textView)
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: point,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 2, clickCount: 1, pressure: 0))
        NSApp.postEvent(up, atStart: true)

        window.sendEvent(down)

        XCTAssertTrue(window.firstResponder === editor.textView)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
        window.sendEvent(key)
        XCTAssertEqual((editor.textView.string as NSString).length, (prepared.note.text as NSString).length + 1)
    }

    func testRestorePositionPreservesSavedViewportWhenSelectionIsAlreadyVisible() async throws {
        let text = (0..<300).map { "Paragraph \($0) 😀" }.joined(separator: "\n")
        let prepared = try await makeEditorNote(text: text)
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = editor.scrollView
        defer { window.orderOut(nil) }
        window.makeKeyAndOrderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        let container = try XCTUnwrap(editor.textView.textContainer)
        editor.textView.layoutManager?.ensureLayout(for: container)
        let selection = (text as NSString).range(of: "Paragraph 190")
        editor.textView.setSelectedRange(selection)
        editor.textView.scrollRangeToVisible(selection)
        let clip = editor.scrollView.contentView
        let savedY = clip.bounds.origin.y + 20
        clip.scroll(to: NSPoint(x: 0, y: savedY))
        let saved = editor.editorPosition
        XCTAssertGreaterThan(saved.scrollY, 0)
        clip.scroll(to: .zero)

        editor.restorePosition(saved)

        XCTAssertEqual(clip.bounds.origin.y, saved.scrollY, accuracy: 0.5,
            "Restoration must use the saved viewport when revealing the selection needs no extra scroll")
        XCTAssertEqual(editor.textView.selectedRange(), selection)
    }

    func testExternalReloadRejectsDifferentNoteOrCollectionToken() async throws {
        let prepared = try await makeEditorNote(text: "current")
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        let wrongID = NoteSnapshot(
            id: NoteID(), collectionToken: prepared.collectionToken, fileURL: prepared.note.fileURL,
            fileRevision: prepared.note.fileRevision, text: "wrong note", availability: .available
        )
        let wrongGeneration = NoteSnapshot(
            id: prepared.note.id, collectionToken: CollectionToken(), fileURL: prepared.note.fileURL,
            fileRevision: prepared.note.fileRevision, text: "stale folder", availability: .available
        )

        XCTAssertFalse(controller.applyExternal(wrongID))
        XCTAssertFalse(controller.applyExternal(wrongGeneration))
        XCTAssertEqual(controller.textView.string, "current")
    }

    func testEditorUsesPlainTextSettingsAndSupportsUndo() async throws {
        let prepared = try await makeEditorNote(text: "abc")
        var settings = AppSettings()
        settings.fontFamily = "System"
        settings.fontWeight = "Bold"
        settings.fontSize = 17
        settings.lineHeight = 29
        let controller = NoteEditorController(note: prepared.note, store: prepared.store, settings: settings)
        let view = controller.textView

        XCTAssertFalse(view.isRichText)
        XCTAssertFalse(view.importsGraphics)
        XCTAssertFalse(view.isAutomaticLinkDetectionEnabled)
        XCTAssertEqual(view.font?.pointSize, 17)
        XCTAssertEqual(view.defaultParagraphStyle?.minimumLineHeight, 29)
        XCTAssertEqual(view.typingAttributes[.font] as? NSFont, view.font)

        view.setSelectedRange(NSRange(location: 1, length: 0))
        view.insertText("X", replacementRange: view.selectedRange())
        XCTAssertEqual(view.string, "aXbc")
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "abc")
        view.undoManager?.redo()
        XCTAssertEqual(view.string, "aXbc")
    }

    func testReadingRTFPasteboardIntoPlainTextViewDropsRichFormatting() throws {
        let view = PlainTextView()
        view.isRichText = false
        view.font = .systemFont(ofSize: 20)
        let formatted = NSAttributedString(
            string: "formatted text",
            attributes: [.font: NSFont.systemFont(ofSize: 42, weight: .bold)]
        )
        let rtf = try formatted.data(from: NSRange(location: 0, length: formatted.length),
                                     documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ramnotes-editor-test-\(UUID().uuidString)"))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setData(rtf, forType: .rtf))

        XCTAssertTrue(view.readSelection(from: pasteboard, type: .rtf))
        XCTAssertEqual(view.string, "formatted text")
        let pastedFont = try XCTUnwrap(view.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(pastedFont.pointSize, view.font?.pointSize)
        XCTAssertFalse(pastedFont.fontDescriptor.symbolicTraits.contains(.bold))
    }

    private func pasted(html: String? = nil, rtf: NSAttributedString? = nil, plain: String?) throws -> String {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        if let html { pasteboard.setString(html, forType: .html) }
        if let rtf {
            pasteboard.setData(try rtf.data(from: NSRange(location: 0, length: rtf.length),
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]), forType: .rtf)
        }
        if let plain { pasteboard.setString(plain, forType: .string) }
        let view = PlainTextView()
        view.isRichText = false
        XCTAssertTrue(view.readSelection(from: pasteboard, type: plain == nil ? (html == nil ? .rtf : .html) : .string))
        return view.string
    }

    func testPasteKeepsHiddenLinksAndThePlainTextLayout() throws {
        XCTAssertEqual(try pasted(
            html: #"<p>Ça 😀 docs, read the <a href="https://example.com/a?x=1&amp;y=2">the <b>docs</b></a>.</p><ul><li><a href="https://example.com/1">One</a></li><li>Two</li></ul>"#,
            plain: "Ça 😀 docs, read the the docs.\n\n- One\n- Two"),
            "Ça 😀 docs, read the [the docs](https://example.com/a?x=1&y=2).\n\n- [One](https://example.com/1)\n- Two")
    }

    func testPasteLinksOnlyTheLinkedOccurrenceOfRepeatedWords() throws {
        XCTAssertEqual(try pasted(
            html: #"<p>here, <a href="https://example.com/1">here</a>, here and <a href="https://example.com/2">here</a></p>"#,
            plain: "here, here, here and here"),
            "here, [here](https://example.com/1), here and [here](https://example.com/2)")
    }

    func testPasteDoesNotRepeatAnAddressThatIsVisible() throws {
        XCTAssertEqual(try pasted(html: #"<a href="https://example.com/">https://example.com</a>"#, plain: "https://example.com"),
                       "https://example.com")
        XCTAssertEqual(try pasted(html: #"<a href="https://example.com/a">docs</a>"#, plain: "[docs](https://example.com/a)"),
                       "[docs](https://example.com/a)")
        XCTAssertEqual(try pasted(
            html: #"<a href="https://example.com/a">https://example.com/a</a> or <a href="https://example.com/a">docs</a>"#,
            plain: "https://example.com/a or docs"),
            "https://example.com/a or [docs](https://example.com/a)")
    }

    func testPasteEncodesParenthesesAndSkipsAddressesTheEditorCannotOpen() throws {
        XCTAssertEqual(try pasted(
            html: #"<a href="https://example.com/a_(b)">wiki</a> <a href="javascript:void(0)">menu</a> <a href="file:///etc">file</a>"#,
            plain: "wiki menu file"),
            "[wiki](https://example.com/a_%28b%29) menu file")
    }

    func testPasteShowsTheRealAddressBehindWordsThatLookLikeAnotherAddress() throws {
        XCTAssertEqual(try pasted(html: #"<a href="https://evil.example/a">https://bank.example</a>"#, plain: "https://bank.example"),
                       "[https://bank.example](https://evil.example/a)")
    }

    func testPastedLinkWordsCannotAddAnotherDestination() throws {
        let text = try pasted(html: #"<a href="https://example.com/a">x](https://evil.example) [y</a>"#,
                              plain: "x](https://evil.example) [y")
        // Each unescaped "](" starts a Markdown destination.
        let destinations = text.matches(of: /(?:^|[^\\])\]\(/).count
        XCTAssertEqual(destinations, 1, text)
    }

    func testPasteEscapesBracketsAndBackslashesOnlyInLinkWords() throws {
        XCTAssertEqual(try pasted(
            html: #"<p>a[0] \ <a href="https://example.com/a">array[0] \ n</a></p>"#, plain: #"a[0] \ array[0] \ n"#),
            #"a[0] \ [array\[0\] \\ n](https://example.com/a)"#)
    }

    func testPasteLinksTheFirstLineOfALinkedBlock() throws {
        XCTAssertEqual(try pasted(
            html: #"<a href="https://example.com/a"><h3>Title</h3><p>Summary</p></a>"#, plain: "Title\nSummary"),
            "[Title](https://example.com/a)\nSummary")
    }

    func testPasteKeepsLinksWhenThePlainTextDoesNotMatchOrIsMissing() throws {
        let html = #"<p><a href="https://example.com/a">docs</a> end</p>"#
        for plain in ["unrelated", nil] {
            XCTAssertEqual(try pasted(html: html, plain: plain).trimmingCharacters(in: .newlines),
                           "[docs](https://example.com/a) end")
        }
    }

    func testPasteCommandKeepsLinksReplacesTheSelectionAndSupportsUndo() async throws {
        let general = NSPasteboard.general
        let saved = (general.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
        defer { general.clearContents(); general.writeObjects(saved) }
        general.clearContents()
        general.setString(#"<a href="https://example.com/a">docs</a>"#, forType: .html)
        general.setString("docs", forType: .string)
        let prepared = try await makeEditorNote(text: "a-b")
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        let view = controller.textView
        view.setSelectedRange(NSRange(location: 1, length: 1))

        view.paste(nil)
        XCTAssertEqual(view.string, "a[docs](https://example.com/a)b")
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "a-b")
    }

    /// Reads the text as each type that paste or drop can ask for. Returns nil if the view refuses it.
    private func readings(html: String, plain: String?) -> [String?] {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString(html, forType: .html)
        if let plain { pasteboard.setString(plain, forType: .string) }
        let types: [NSPasteboard.PasteboardType] = plain == nil ? [.html] : [.string, .html]
        return types.map { type in
            let view = PlainTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
            view.isRichText = false
            return view.readSelection(from: pasteboard, type: type) ? view.string : nil
        }
    }

    private func linkList(_ count: Int) -> (html: String, plain: String, linked: String) {
        let numbers = 1...count
        return (numbers.map { "<p>\($0 % 7) <a href=\"https://example.com/\($0)\">item \($0)</a> here <a href=\"https://example.com/h\($0)\">here</a></p>" }.joined(),
                numbers.map { "- \($0 % 7)  item \($0) here here" }.joined(separator: "\n"),
                numbers.map { "- \($0 % 7)  [item \($0)](https://example.com/\($0)) here [here](https://example.com/h\($0))" }.joined(separator: "\n"))
    }

    func testPasteOfTooMuchFormattedDataUsesThePlainText() {
        let html = #"<a href="https://example.com/a">docs</a><!--"# + String(repeating: "x", count: PastedLinks.maximumDataSize) + "-->"
        XCTAssertEqual(readings(html: html, plain: "docs"), ["docs", "docs"])
        XCTAssertEqual(readings(html: html, plain: nil), [nil])
    }

    func testPasteOfTooManyLinksUsesThePlainText() throws {
        let list = linkList(PastedLinks.maximumLinks / 2)
        let html = list.html + #"<p><a href="https://example.com/last">last</a></p>"#, plain = list.plain + "\nlast"
        XCTAssertEqual(readings(html: html, plain: plain), [plain, plain])
        let withoutPlain = try XCTUnwrap(readings(html: html, plain: nil)[0])
        XCTAssertTrue(withoutPlain.contains("item 1000 here here"))
        XCTAssertFalse(withoutPlain.contains("https://"))
    }

    func testPastePlacesTheMaximumNumberOfLinks() {
        let list = linkList(PastedLinks.maximumLinks / 2)
        XCTAssertEqual(readings(html: list.html, plain: list.plain), [list.linked, list.linked])
    }

    func testPasteKeepsLinksFromRTF() throws {
        let text = NSMutableAttributedString(string: "See docs now")
        text.addAttribute(.link, value: URL(string: "https://example.com/a")!, range: NSRange(location: 4, length: 4))
        XCTAssertEqual(try pasted(rtf: text, plain: "See docs now"), "See [docs](https://example.com/a) now")
    }

    func testAutosavePreservesCRLFConventionWithoutClearingTextUndo() async throws {
        let prepared = try await makeEditorNote(text: "first\r\n")
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        let view = controller.textView
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        view.insertText("second\n", replacementRange: view.selectedRange())
        controller.capture()
        try await controller.flush()
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), Data("first\r\nsecond\r\n".utf8))
        XCTAssertTrue(view.undoManager?.canUndo == true)
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "first\r\n")
    }

    func testRevertingToOriginalImmediatelyAfterSaveIsStillAnEdit() async throws {
        let prepared = try await makeEditorNote(text: "original")
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        controller.textView.string = "draft"
        controller.capture()
        try await controller.flush()
        controller.textView.string = "original"
        controller.capture()
        try await controller.flush()
        XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), Data("original".utf8))
    }

    func testMarkedTextBlocksReloadAndCloseUntilCompositionEnds() async throws {
        let prepared = try await makeEditorNote(text: "original")
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        controller.textView.setMarkedText("composition", selectedRange: NSRange(location: 11, length: 0), replacementRange: NSRange(location: 0, length: 8))
        controller.capture()
        XCTAssertTrue(controller.textView.hasMarkedText())
        XCTAssertFalse(controller.applyExternal(snapshot(prepared.note, text: "external")))
        do { try await controller.flush(); XCTFail("Composition must block close") } catch { }
        controller.textView.unmarkText()
        try await controller.flush()
        XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), Data("composition".utf8))
    }

    func testAcceptingAutosavedMarkedTextReleasesCloseBarrier() async throws {
        let prepared = try await makeEditorNote()
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        controller.textView.setMarkedText("composition", selectedRange: NSRange(location: 11, length: 0), replacementRange: NSRange(location: 0, length: 8))
        controller.capture()
        try await waitUntil { await prepared.store.status(prepared.note.id) == .saved(EditRevision(rawValue: 1)) }
        controller.receive(.saved(EditRevision(rawValue: 1)))
        controller.textView.unmarkText()
        try await controller.flush()
        try await prepared.store.flush()
        XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), Data("composition".utf8))
    }

    func testWritingToolsSessionWithoutEditsReleasesCloseBarrier() async throws {
        let prepared = try await makeEditorNote()
        let controller = NoteEditorController(note: prepared.note, store: prepared.store)
        controller.textViewWritingToolsWillBegin(controller.textView)
        controller.textViewWritingToolsDidEnd(controller.textView)
        try await controller.flush()
        let disposable = await prepared.store.canDispose(prepared.note.id)
        XCTAssertTrue(disposable)
    }

    func testCommandHoverStylesOnlyTheLinkAndClearsOnReleaseOrExit() throws {
        let view = PlainTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        view.isRichText = false
        view.font = .systemFont(ofSize: 14)
        view.string = "See https://example.com now"
        let manager = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        manager.ensureLayout(for: container)
        let range = (view.string as NSString).range(of: "https://example.com")
        let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: range.location + 2, length: 1), actualCharacterRange: nil)
        let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
        let point = NSPoint(x: rect.midX + view.textContainerOrigin.x, y: rect.midY + view.textContainerOrigin.y)

        view.updateLinkHover(at: point, modifiers: .command)
        for index in range.location..<NSMaxRange(range) {
            XCTAssertNotNil(manager.temporaryAttribute(.foregroundColor, atCharacterIndex: index, effectiveRange: nil) as? NSColor)
            XCTAssertEqual(manager.temporaryAttribute(.underlineStyle, atCharacterIndex: index, effectiveRange: nil) as? Int, NSUnderlineStyle.single.rawValue)
        }
        XCTAssertNil(manager.temporaryAttribute(.underlineStyle, atCharacterIndex: 0, effectiveRange: nil))
        XCTAssertNil(manager.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil))
        XCTAssertNil(view.textStorage?.attribute(.underlineStyle, at: range.location, effectiveRange: nil))
        XCTAssertFalse(view.undoManager?.canUndo == true)

        view.updateLinkHover(at: point, modifiers: [])
        XCTAssertNil(manager.temporaryAttribute(.underlineStyle, atCharacterIndex: range.location, effectiveRange: nil))
        XCTAssertNil(manager.temporaryAttribute(.foregroundColor, atCharacterIndex: range.location, effectiveRange: nil))
        view.updateLinkHover(at: point, modifiers: .command)
        view.updateLinkHover(at: NSPoint(x: 590, y: 190), modifiers: .command)
        XCTAssertNil(manager.temporaryAttribute(.underlineStyle, atCharacterIndex: range.location, effectiveRange: nil))
        XCTAssertEqual(view.string, "See https://example.com now")
    }

    func testCommandHoverShowsThePointingHandOnlyOverTheLink() throws {
        let view = PlainTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        view.isRichText = false
        view.string = "See https://example.com now"
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close(); NSCursor.arrow.set() }
        let link = try linkPoint("https://example.com", in: view)
        func move(to point: NSPoint, _ modifiers: NSEvent.ModifierFlags) throws {
            view.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: view.convert(point, to: nil),
                modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0)))
        }

        try move(to: link, .command)
        XCTAssertEqual(NSCursor.current, .pointingHand)
        try move(to: link, [])
        XCTAssertEqual(NSCursor.current, .iBeam)
        try move(to: link, .command)
        try move(to: NSPoint(x: 590, y: 100), .command)
        XCTAssertEqual(NSCursor.current, .iBeam)
        try move(to: link, .command)
        view.didChangeText()
        XCTAssertEqual(NSCursor.current, .iBeam)
    }

    func testOpenLinkSelectionEligibilityAndDispatch() throws {
        let view = PlainTextView()
        view.string = "😀 See https://example.com/path then https://example.org end"
        let first = (view.string as NSString).range(of: "https://example.com/path")
        let second = (view.string as NSString).range(of: "https://example.org")
        var opened: [URL] = []
        view.openURL = { opened.append($0) }
        let item = NSMenuItem(title: "Open Link", action: #selector(PlainTextView.openLink(_:)), keyEquivalent: "")
        for range in [NSRange(location: first.location, length: 0),
                      NSRange(location: first.location + 8, length: 3), first,
                      NSRange(location: first.location - 1, length: first.length + 2)] {
            view.setSelectedRange(range)
            XCTAssertTrue(view.validateUserInterfaceItem(item))
            view.openLink(nil)
        }
        XCTAssertEqual(opened.map(\.host), Array(repeating: "example.com", count: 4))
        for range in [NSRange(location: 0, length: 0),
                      NSRange(location: NSMaxRange(first), length: 0),
                      NSRange(location: first.location - 1, length: 5),
                      NSRange(location: first.location, length: NSMaxRange(second) - first.location)] {
            view.setSelectedRange(range)
            XCTAssertFalse(view.validateUserInterfaceItem(item))
            view.openLink(nil)
        }
        XCTAssertEqual(opened.count, 4)
        view.selectedRanges = [NSValue(range: first), NSValue(range: second)]
        XCTAssertNil(view.selectedLinkURL)
        view.setMarkedText("composing", selectedRange: NSRange(location: 0, length: 0), replacementRange: first)
        XCTAssertNil(view.selectedLinkURL)
    }

    func testLinkAccessibilityActionsDispatchAndRejectStaleTargets() throws {
        let view = PlainTextView()
        view.isRichText = false
        view.string = "https://example.com and https://example.org"
        var opened: [URL] = []
        view.openURL = { opened.append($0) }
        let actions = try XCTUnwrap(view.accessibilityCustomActions())
        let action = try XCTUnwrap(actions.first { $0.name == "Open Link: https://example.com" })
        let typing = view.typingAttributes
        let selection = view.selectedRange()
        XCTAssertTrue(try XCTUnwrap(action.handler)())
        XCTAssertEqual(opened.first?.host, "example.com")
        XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertTrue(NSDictionary(dictionary: view.typingAttributes).isEqual(to: typing))
        XCTAssertNil(view.textStorage?.attribute(.link, at: 0, effectiveRange: nil))
        XCTAssertFalse(view.undoManager?.canUndo == true)
        view.string = "https://example.net"
        XCTAssertFalse(try XCTUnwrap(action.handler)())
        view.setSelectedRange(NSRange(location: 3, length: 0))
        view.openLink(nil)
        XCTAssertEqual(opened.last?.host, "example.net")
        XCTAssertEqual(opened.count, 2)
    }

    func testLinkDetectionFindsURLAtCharacterIndex() {
        let text = "See https://example.com/path?q=1 and then stop."
        let location = (text as NSString).range(of: "example").location

        XCTAssertEqual(PlainTextView.detectedURL(in: text, at: location)?.absoluteString,
                       "https://example.com/path?q=1")
        XCTAssertNil(PlainTextView.detectedURL(in: text, at: 0))
    }

    func testCachedLinksFollowExternalReloadsNativeEditsAndUndo() async throws {
        let prepared = try await makeEditorNote()
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        let controller = NoteWindowController(editor: editor)
        let window = try XCTUnwrap(controller.window)
        let view = editor.textView
        XCTAssertTrue(window.makeFirstResponder(view))
        view.string = "https://example.com"
        XCTAssertEqual(view.detectedURL(at: 4)?.host, "example.com")
        XCTAssertEqual(view.detectedURL(at: 8)?.host, "example.com")

        view.string = "https://example.org"
        XCTAssertEqual(view.detectedURL(at: 4)?.host, "example.org")
        view.insertText("plain text", replacementRange: NSRange(location: 0, length: (view.string as NSString).length))
        view.breakUndoCoalescing()
        XCTAssertNil(view.detectedURL(at: 4))
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "https://example.org")
        XCTAssertEqual(view.detectedURL(at: 4)?.host, "example.org")
        view.setSelectedRange(NSRange(location: 4, length: 0))
        var opened: URL?
        view.openURL = { opened = $0 }
        view.openLink(nil)
        XCTAssertEqual(opened?.host, "example.org")
        try await editor.flush()
    }
}

private struct EditorPreparedNote {
    let fixture: TestFixture
    let store: NoteStore
    let folder: URL
    let collectionToken: CollectionToken
    let note: NoteSnapshot
}

private func makeEditorNote(text: String = "original") async throws -> EditorPreparedNote {
    let fixture = try TestFixture()
    let store = try NoteStore(support: fixture.root, clock: fixture.clock)
    let folder = await store.defaultFolder()
    let url = folder.appendingPathComponent("Editor note.txt")
    try Data(text.utf8).write(to: url)
    let collectionToken = CollectionToken()
    let notes = try await store.discover(in: folder, collectionToken: collectionToken)
    return EditorPreparedNote(fixture: fixture, store: store, folder: folder, collectionToken: collectionToken,
                              note: try XCTUnwrap(notes.first))
}

private func snapshot(_ note: NoteSnapshot, text: String) -> NoteSnapshot {
    NoteSnapshot(id: note.id, collectionToken: note.collectionToken, fileURL: note.fileURL,
                 fileRevision: note.fileRevision, text: text, availability: .available)
}

extension EditorTests {
    func testFolderRepairCapturesLiveTextAndKeepsSelectionAndUndo() async throws {
        let prepared = try await makeEditorNote()
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        editor.textView.insertText(" local", replacementRange: NSRange(location: editor.textView.string.utf16.count, length: 0))
        editor.textView.setSelectedRange(NSRange(location: 2, length: 2))
        let file = try await prepared.store.acquireFile(prepared.note.fileURL)
        let repaired = try await editor.renewFileAccess(file: file, expected: prepared.note)
        XCTAssertEqual(repaired.id, prepared.note.id)
        XCTAssertEqual(editor.textView.string, "original local")
        XCTAssertEqual(try String(contentsOf: repaired.fileURL, encoding: .utf8), "original local")
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 2, length: 2))
        XCTAssertTrue(editor.textView.undoManager?.canUndo == true)
        XCTAssertTrue(editor.textView.isEditable)
    }
}

/// Mouse, menu, focus, position, and composition rules of the editor and its window.
extension EditorTests {
    private func linkPoint(_ link: String, in view: PlainTextView) throws -> NSPoint {
        let manager = try XCTUnwrap(view.layoutManager), container = try XCTUnwrap(view.textContainer)
        manager.ensureLayout(for: container)
        let range = (view.string as NSString).range(of: link)
        let rect = manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: NSRange(location: range.location + 2, length: 1),
            actualCharacterRange: nil), in: container)
        return NSPoint(x: rect.midX + view.textContainerOrigin.x, y: rect.midY + view.textContainerOrigin.y)
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, in view: NSView,
                       modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: modifiers,
            timestamp: 0, windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    }

    private func tab(in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
            isARepeat: false, keyCode: 48))
    }

    private func external(_ note: NoteSnapshot, text: String) -> NoteSnapshot {
        NoteSnapshot(id: note.id, collectionToken: note.collectionToken, fileURL: note.fileURL,
            fileRevision: FileRevision(fingerprint: "external", modifiedAt: Date(timeIntervalSince1970: 1_793_370_900)),
            text: text, availability: .available, fileObservation: .disk)
    }

    func testOnlyWebAndMailLinksCanOpen() throws {
        let view = PlainTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        view.isRichText = false
        var opened: [URL] = []
        view.openURL = { opened.append($0) }
        for link in ["file:///etc/passwd", "smb://server/share", "ssh://host.example.com", "shortcuts://run-shortcut?name=x",
                     "ramnotes-login://enable", "ftp://example.com/a"] {
            view.string = "See \(link) now"
            let point = try linkPoint(link, in: view)
            view.updateLinkHover(at: point, modifiers: .command)
            XCTAssertNil(view.layoutManager?.temporaryAttribute(.underlineStyle, atCharacterIndex: 6, effectiveRange: nil), link)
            view.setSelectedRange((view.string as NSString).range(of: link))
            XCTAssertNil(view.selectedLinkURL, link)
            view.openLink(nil)
            XCTAssertFalse((view.accessibilityCustomActions() ?? []).contains { $0.name.hasPrefix("Open Link") }, link)
            XCTAssertNil(PlainTextView.detectedURL(in: view.string, at: 6), link)
            if let url = URL(string: link) { view.clicked(onLink: url, at: 6) }
        }
        XCTAssertEqual(opened, [])
        for link in ["http://example.com", "HTTPS://example.com", "mailto:me@example.com"] {
            view.string = "See \(link) now"
            view.setSelectedRange(NSRange(location: 6, length: 0))
            view.openLink(nil)
        }
        XCTAssertEqual(opened.map { $0.scheme?.lowercased() }, ["http", "https", "mailto"])
    }

    func testContextMenuOpensTheClickedLinkAndCompositionBlocksPointerLinks() async throws {
        let prepared = try await makeEditorNote(text: "https://example.com and https://example.org")
        let controller = NoteWindowController(editor: NoteEditorController(note: prepared.note, store: prepared.store))
        let window = try XCTUnwrap(controller.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let view = controller.editor.textView
        var opened: [URL] = []
        view.openURL = { opened.append($0) }
        // The selection covers both links, so it names no single one.
        view.selectAll(nil)
        let point = try linkPoint("https://example.org", in: view)
        let menu = try XCTUnwrap(view.menu(for: try mouse(.rightMouseDown, at: point, in: view)))
        let item = try XCTUnwrap(menu.items.first { $0.action == #selector(PlainTextView.openLink(_:)) })
        XCTAssertTrue(view.validateUserInterfaceItem(item))
        view.openLink(item)
        XCTAssertEqual(opened.map(\.host), ["example.org"])

        view.setMarkedText("x", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: view.string.utf16.count, length: 0))
        XCTAssertFalse(view.validateUserInterfaceItem(item))
        view.openLink(item)
        view.updateLinkHover(at: point, modifiers: .command)
        let link = (view.string as NSString).range(of: "https://example.org")
        XCTAssertNil(view.layoutManager?.temporaryAttribute(.underlineStyle, atCharacterIndex: link.location, effectiveRange: nil))
        XCTAssertEqual(opened.count, 1)
    }

    private func detectedLinks(in text: String) throws -> [NSTextCheckingResult] {
        let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        return detector.matches(in: text, range: NSRange(location: 0, length: text.utf16.count))
            .filter { ["http", "https", "mailto"].contains($0.url?.scheme) }
    }

    private func linkNames(_ view: PlainTextView) -> [String] {
        (view.accessibilityCustomActions() ?? []).map(\.name).filter { $0.hasPrefix("Open Link: ") }
    }

    func testSelectionChecksAgreeWithAScanOfTheWholeText() throws {
        let view = PlainTextView()
        view.isRichText = false
        let short = "https://a.com\nb.com\r\n\n😀 c.com/x, me@d.com\u{2029}ftp://e.com\rf.com\n"
        let long = String(repeating: "long line ", count: 3_000) + "https://g.com" + String(repeating: " more", count: 3_000)
        view.string = short + long
        let links = try detectedLinks(in: view.string)
        XCTAssertEqual(links.compactMap { $0.url?.absoluteString }, ["https://a.com", "https://b.com",
            "https://c.com/x", "mailto:me@d.com", "https://f.com", "https://g.com"])
        XCTAssertEqual(linkNames(view), links.compactMap { $0.url.map { "Open Link: \($0.absoluteString)" } })

        let last = try XCTUnwrap(links.last).range, length = view.string.utf16.count
        var selections = (0..<short.utf16.count).flatMap { start in
            (0...short.utf16.count - start).map { NSRange(location: start, length: $0) }
        }
        for start in [short.utf16.count, last.location - 1, last.location, last.location + 3] {
            selections += [start + 1, last.location + 5, NSMaxRange(last), NSMaxRange(last) + 1, length]
                .filter { $0 > start }.map { NSRange(location: start, length: $0 - start) }
        }
        selections.append(NSRange(location: 0, length: length))
        for requested in selections {
            view.setSelectedRange(requested)
            // AppKit extends a selection to whole characters.
            let selection = view.selectedRange()
            let expected: URL?
            if selection.length == 0 {
                expected = links.first { NSLocationInRange(selection.location, $0.range) }?.url
            } else {
                let touched = links.filter { NSIntersectionRange(selection, $0.range).length > 0 }
                let shared = touched.first.map { NSIntersectionRange(selection, $0.range) }
                expected = touched.count == 1 && (shared == selection || shared == touched[0].range) ? touched[0].url : nil
            }
            XCTAssertEqual(view.selectedLinkURL, expected, "\(selection)")
        }
    }

    func testAccessibilityActionsFollowEditsAtParagraphEdges() throws {
        let view = PlainTextView()
        view.isRichText = false
        view.allowsUndo = true
        view.string = "one a.com\nxb.com\r\nc.com"
        XCTAssertEqual(linkNames(view), ["a.com", "xb.com", "c.com"].map { "Open Link: https://\($0)" })
        // Splits a paragraph inside a link. The part after the new line break did not change.
        view.insertText("\n", replacementRange: NSRange(location: 11, length: 0))
        XCTAssertEqual(linkNames(view), ["a.com", "b.com", "c.com"].map { "Open Link: https://\($0)" })
        view.insertText("", replacementRange: NSRange(location: 11, length: 1))
        XCTAssertEqual(linkNames(view), ["a.com", "xb.com", "c.com"].map { "Open Link: https://\($0)" })

        var seed: UInt64 = 7
        func random(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 33) % bound
        }
        let pieces = ["\n", "\r", "\r\n", "\u{2029}", " ", "x", ".", "😀", "e\u{301}", "", "", "d.com", "\nhttps://e.com\n"]
        for step in 0..<400 {
            let length = view.string.utf16.count, start = random(length + 1)
            view.insertText(pieces[random(pieces.count)],
                            replacementRange: NSRange(location: start, length: min(random(6), length - start)))
            let fresh = PlainTextView()
            fresh.isRichText = false
            fresh.string = view.string
            XCTAssertEqual(linkNames(view), linkNames(fresh), "step \(step): \(view.string.debugDescription)")
        }
    }

    func testAccessibilityActionsOfALargeNoteArriveLaterAndThenFollowEditsAtOnce() async throws {
        let view = PlainTextView()
        view.isRichText = false
        view.string = "https://first.example\n" + String(repeating: "Some ordinary text.\n", count: 10_000) + "https://last.example"
        XCTAssertEqual(linkNames(view), [], "The first scan of a large note must not block the main thread")
        // This edit happens during the scan, so the result belongs to older text.
        view.insertText("https://zero.example\n", replacementRange: NSRange(location: 0, length: 0))
        let expected = ["zero", "first", "last"].map { "Open Link: https://\($0).example" }
        for _ in 0..<500 where linkNames(view) != expected { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(linkNames(view), expected)
        view.insertText("\nhttps://new.example\n", replacementRange: NSRange(location: 100_000, length: 0))
        XCTAssertEqual(linkNames(view), ["zero", "first", "new", "last"].map { "Open Link: https://\($0).example" })
    }

    func testCommandHoverFindsLinksWithoutLeavingTextKit2() async throws {
        let text = "See https://a.example/path\n\nhttps://b.example/" + String(repeating: "long/", count: 40)
            + " tail\n👩‍👩‍👧 https://c.example/👩‍👩‍👧/x 😀\nمرحبا https://d.example/a بالعالم\nhttps://e.example"
        let prepared = try await makeEditorNote(text: text)
        let controller = NoteWindowController(editor: NoteEditorController(note: prepared.note, store: prepared.store))
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(NSSize(width: 420, height: 500))
        window.contentView?.layoutSubtreeIfNeeded()
        let view = controller.editor.textView
        let manager = try XCTUnwrap(view.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)

        func clickedHost(_ point: NSPoint) throws -> String? {
            let menu = try XCTUnwrap(view.menu(for: try mouse(.rightMouseDown, at: point, in: view)))
            let item = try XCTUnwrap(menu.items.first { $0.action == #selector(PlainTextView.openLink(_:)) })
            return (item.representedObject as? URL)?.host
        }
        func underlined() -> [NSRange] {
            var ranges: [NSRange] = []
            manager.enumerateRenderingAttributes(from: manager.documentRange.location, reverse: false) { manager, attributes, range in
                if attributes[.underlineStyle] != nil {
                    ranges.append(NSRange(location: manager.offset(from: manager.documentRange.location, to: range.location),
                                          length: manager.offset(from: range.location, to: range.endLocation)))
                }
                return true
            }
            return ranges
        }
        var lineEnds: [NSPoint] = []
        for link in try detectedLinks(in: view.string) {
            let host = link.url?.host
            let start = try XCTUnwrap(manager.location(manager.documentRange.location, offsetBy: link.range.location))
            let range = try XCTUnwrap(NSTextRange(location: start, end: manager.location(start, offsetBy: link.range.length)))
            var frames: [NSRect] = []
            manager.enumerateTextSegments(in: range, type: .standard, options: []) { _, frame, _, _ in
                frames.append(frame.offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y))
                return true
            }
            XCTAssertFalse(frames.isEmpty)
            for frame in frames {
                for x in [frame.minX + 1, frame.midX, frame.maxX - 1] {
                    let point = NSPoint(x: x, y: frame.midY)
                    XCTAssertEqual(try clickedHost(point), host, "\(point)")
                    view.updateLinkHover(at: point, modifiers: .command)
                    XCTAssertEqual(underlined(), [link.range], "\(point)")
                }
                XCTAssertNil(try clickedHost(NSPoint(x: frame.minX - 1, y: frame.midY)))
                XCTAssertNil(try clickedHost(NSPoint(x: frame.maxX + 1, y: frame.midY)))
            }
            if let last = frames.last { lineEnds.append(NSPoint(x: last.maxX + 40, y: last.midY)) }
        }
        XCTAssertEqual(lineEnds.count, 5)
        for point in lineEnds + [NSPoint(x: 1, y: view.textContainerOrigin.y + 4), NSPoint(x: 40, y: view.bounds.maxY - 1)] {
            XCTAssertNil(try clickedHost(point), "\(point)")
            view.updateLinkHover(at: point, modifiers: .command)
            XCTAssertEqual(underlined(), [])
        }
        view.string = ""
        view.updateLinkHover(at: NSPoint(x: 20, y: 20), modifiers: .command)
        XCTAssertNotNil(view.textLayoutManager, "Hovering must not switch the view to TextKit 1")

        view.string = "See https://a.example/path"
        let point = try linkPoint("https://a.example/path", in: view)
        XCTAssertNil(view.textLayoutManager)
        view.updateLinkHover(at: point, modifiers: .command)
        XCTAssertNotNil(view.layoutManager?.temporaryAttribute(.underlineStyle, atCharacterIndex: 6, effectiveRange: nil),
                        "A view that already uses TextKit 1 still finds links")
    }

    func testKeyboardAccessibilityAndMenusFocusAnEditorThatRefusesAutomaticFocus() async throws {
        let prepared = try await makeEditorNote()
        let controller = NoteWindowController(editor: NoteEditorController(note: prepared.note, store: prepared.store))
        let window = try XCTUnwrap(controller.window)
        defer { window.orderOut(nil) }
        window.orderFront(nil)
        let view = controller.editor.textView
        func refuseAutomaticFocus() {
            window.makeFirstResponder(nil)
            view.preventAutomaticFocus = true
            window.makeFirstResponder(view)
            XCTAssertFalse(window.firstResponder === view, "Focus that nobody asked for stays refused")
        }

        refuseAutomaticFocus()
        window.sendEvent(try tab(in: window))
        XCTAssertTrue(window.firstResponder === view, "Tab")
        XCTAssertEqual(view.string, "original")

        refuseAutomaticFocus()
        view.setAccessibilityFocused(true)
        XCTAssertTrue(window.firstResponder === view, "VoiceOver")

        refuseAutomaticFocus()
        controller.setRecoveryNotice(RecoveryNotice(originalURL: prepared.note.fileURL, recoveryURL: prepared.note.fileURL,
            originalMissing: false, recoveryNoteID: NoteID()))
        controller.dismissRecoveryWarning()
        XCTAssertTrue(window.firstResponder === view, "Dismiss")

        refuseAutomaticFocus()
        let find = NSMenuItem(title: "Find", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "")
        find.tag = NSTextFinder.Action.showFindInterface.rawValue
        XCTAssertTrue(controller.validateUserInterfaceItem(find))
        XCTAssertTrue(window.tryToPerform(try XCTUnwrap(find.action), with: find))
        XCTAssertTrue(controller.editor.scrollView.isFindBarVisible)
    }

    func testEscapeFromAnotherControlClosesTheFindBarBeforeTheGroup() async throws {
        let prepared = try await makeEditorNote()
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        coordinator.open(prepared.note, focus: false)
        let controller = try XCTUnwrap(coordinator.windows[prepared.note.id])
        let window = try XCTUnwrap(controller.window)
        let find = NSMenuItem()
        find.tag = NSTextFinder.Action.showFindInterface.rawValue
        controller.editor.textView.performTextFinderAction(find)
        window.makeFirstResponder(nil)
        window.cancelOperation(nil)
        XCTAssertFalse(controller.editor.scrollView.isFindBarVisible)
        XCTAssertTrue(window.isVisible)
        window.makeFirstResponder(nil)
        window.cancelOperation(nil)
        XCTAssertFalse(window.isVisible)
    }

    func testRebindingDropsAnOpenCompositionAndLateResultsOfTheOldFile() async throws {
        let prepared = try await makeEditorNote()
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        try FileManager.default.removeItem(at: prepared.note.fileURL)
        let target = prepared.fixture.root.appendingPathComponent("target.txt")
        try Data("target".utf8).write(to: target)
        let linked = try await prepared.store.relinkNote(prepared.note.id, file: try await prepared.store.acquireFile(target),
            collectionToken: prepared.collectionToken, locationRevision: prepared.note.locationRevision)
        editor.textView.string = "old draft"
        editor.capture()
        // Wait until the old edit is on its way to the store.
        while editor.queuedDeliveryCount > 0 { await Task.yield() }
        editor.textView.setMarkedText("composed", selectedRange: NSRange(location: 8, length: 0),
                                      replacementRange: NSRange(location: 0, length: 0))
        var edits = 0
        var failures = 0
        editor.localTextEdited = { _ in edits += 1 }
        editor.statusChanged = { if case .failed = $0 { failures += 1 } }

        XCTAssertTrue(editor.applyRebinding(linked))
        XCTAssertFalse(editor.textView.hasMarkedText())
        XCTAssertEqual(editor.textView.string, "target")
        XCTAssertFalse(editor.state.hasUnsavedEdits)
        try await editor.flush()
        XCTAssertEqual(edits, 0, "The old text is not an edit of the new file")
        XCTAssertEqual(failures, 0, "A late result of the old file must not warn about the new one")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "target")
    }

    func testRestorePositionKeepsAViewportScrolledAwayFromTheCaret() async throws {
        let text = (0..<300).map { "Paragraph \($0)" }.joined(separator: "\n")
        let prepared = try await makeEditorNote(text: text)
        let controller = NoteWindowController(editor: NoteEditorController(note: prepared.note, store: prepared.store))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let editor = controller.editor
        let clip = editor.scrollView.contentView
        editor.textView.layoutManager?.ensureLayout(for: try XCTUnwrap(editor.textView.textContainer))
        editor.textView.setSelectedRange(NSRange(location: 3, length: 0))
        clip.scroll(to: NSPoint(x: 0, y: 2000))
        let saved = try JSONDecoder().decode(EditorPosition.self, from: JSONEncoder().encode(editor.editorPosition))
        clip.scroll(to: .zero)

        editor.restorePosition(saved)

        XCTAssertEqual(clip.bounds.origin.y, 2000, accuracy: 0.5)
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 3, length: 0))
    }

    func testReadingThePositionKeepsTextKit2AndSeesAScrolledAwayCaret() async throws {
        let text = (0..<300).map { "Paragraph \($0)" }.joined(separator: "\n")
        let prepared = try await makeEditorNote(text: text)
        let controller = NoteWindowController(editor: NoteEditorController(note: prepared.note, store: prepared.store))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let editor = controller.editor
        XCTAssertNotNil(editor.textView.textLayoutManager)
        editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: -editor.scrollView.contentInsets.top))
        XCTAssertNil(editor.editorPosition.scrolledAwayTextHeight, "The caret is at the visible top")
        let manager = try XCTUnwrap(editor.textView.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
        editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 2000))
        let saved = editor.editorPosition
        XCTAssertNotNil(saved.scrolledAwayTextHeight)
        XCTAssertNotNil(editor.textView.textLayoutManager, "Reading the position must not switch the view to TextKit 1")

        editor.scrollView.contentView.scroll(to: .zero)
        editor.restorePosition(saved)
        XCTAssertEqual(editor.scrollView.contentView.bounds.origin.y, 2000, accuracy: 0.5)
        editor.textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        editor.textView.scrollRangeToVisible(editor.textView.selectedRange())
        XCTAssertNil(editor.editorPosition.scrolledAwayTextHeight, "The caret is at the visible end")
    }

    private func reopen(_ note: NoteSnapshot, store: NoteStore, at position: EditorPosition, contentSize: NSSize? = nil, fontSize: Double? = nil,
                        scrollerStyle: NSScroller.Style = .overlay) throws -> NoteWindowController {
        let controller = NoteWindowController(editor: NoteEditorController(note: note, store: store))
        controller.editor.scrollView.scrollerStyle = scrollerStyle
        controller.editor.setFontSize(fontSize)
        if let contentSize { controller.window?.setContentSize(contentSize) }
        controller.editor.restorePosition(try JSONDecoder().decode(EditorPosition.self, from: JSONEncoder().encode(position)))
        controller.window?.layoutIfNeeded()
        controller.window?.displayIfNeeded()
        return controller
    }

    /// The paragraph below the header. Reading it lays out only visible text.
    private func firstVisibleParagraph(_ editor: NoteEditorController) -> String {
        let view = editor.textView, visible = editor.scrollView.contentView.bounds
        // In the margin above the text, AppKit returns the end of the text.
        let y = max(visible.minY + editor.scrollView.contentInsets.top, view.textContainerOrigin.y) + 1
        let index = view.characterIndexForInsertion(at: NSPoint(x: visible.midX, y: y))
        let text = view.string as NSString
        return text.substring(with: text.paragraphRange(for: NSRange(location: index, length: 0)))
    }

    private func laidOutParagraphs(_ editor: NoteEditorController) throws -> Int {
        let manager = try XCTUnwrap(editor.textView.textLayoutManager)
        var count = 0
        manager.enumerateTextLayoutFragments(from: manager.documentRange.location, options: []) {
            if $0.state == .layoutAvailable { count += 1 }
            return true
        }
        return count
    }

    private static let largeText = (0..<3000).map { "Paragraph \($0) " + String(repeating: "with some words ", count: $0 % 9) }.joined(separator: "\n")

    func testALargeNoteKeepsItsFirstVisibleTextOverRepeatedReopening() async throws {
        let rightToLeft = (0..<3000).map { "פסקה \($0) " + String(repeating: "עם כמה מילים ", count: $0 % 9) }.joined(separator: "\n")
        for (text, scrollerStyle) in [(Self.largeText, NSScroller.Style.overlay), (Self.largeText, .legacy), (rightToLeft, .overlay)] {
            let prepared = try await makeEditorNote(text: text)
            for (target, caretScrolledAway) in [(1500, true), (1500, false), (2999, true), (2999, false)] {
                var controller = NoteWindowController(editor: NoteEditorController(note: prepared.note, store: prepared.store))
                controller.editor.scrollView.scrollerStyle = scrollerStyle
                controller.window?.contentView?.layoutSubtreeIfNeeded()
                let lines = text.components(separatedBy: "\n")
                let selection = NSRange(location: lines[..<target].reduce(0) { $0 + $1.utf16.count + 1 }, length: 0)
                controller.editor.textView.setSelectedRange(selection)
                controller.editor.textView.scrollRangeToVisible(selection)
                if caretScrolledAway { controller.editor.textView.setSelectedRange(NSRange(location: 3, length: 0)) }
                controller.window?.displayIfNeeded()
                let expected = firstVisibleParagraph(controller.editor), offset = try XCTUnwrap(controller.editor.editorPosition.firstLine?.offset)
                let shown = try XCTUnwrap(lines.firstIndex { expected.hasPrefix($0) && !$0.isEmpty })
                XCTAssertTrue((target - 20...target).contains(shown), "The test must start near paragraph \(target)")

                for cycle in 1...5 {
                    controller = try reopen(prepared.note, store: prepared.store, at: controller.editor.editorPosition, scrollerStyle: scrollerStyle)
                    XCTAssertEqual(firstVisibleParagraph(controller.editor), expected, "paragraph \(target), cycle \(cycle)")
                    XCTAssertEqual(try XCTUnwrap(controller.editor.editorPosition.firstLine?.offset), offset, accuracy: 1, "paragraph \(target), cycle \(cycle)")
                }
                XCTAssertLessThan(try laidOutParagraphs(controller.editor), 300, "Reopening must not lay out the whole note")
            }
        }
    }

    func testAPositionWithoutAFirstLineStillRestoresTheSameText() async throws {
        let prepared = try await makeEditorNote(text: Self.largeText)
        let original = NoteWindowController(editor: NoteEditorController(note: prepared.note, store: prepared.store))
        original.window?.contentView?.layoutSubtreeIfNeeded()
        let manager = try XCTUnwrap(original.editor.textView.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
        original.editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 60_000))
        let expected = firstVisibleParagraph(original.editor)
        original.editor.textView.setSelectedRange(NSRange(location: original.editor.textView.characterIndexForInsertion(at: NSPoint(x: 100, y: 60_200)), length: 0))
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original.editor.editorPosition)) as? [String: Any])
        XCTAssertNotNil(fields.removeValue(forKey: "firstLine"))
        XCTAssertNil(fields["scrolledAwayTextHeight"])
        let old = try JSONDecoder().decode(EditorPosition.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertNil(old.firstLine)

        let restored = try reopen(prepared.note, store: prepared.store, at: old)

        XCTAssertEqual(restored.editor.scrollView.contentView.bounds.origin.y, 60_000, accuracy: 0.5)
        XCTAssertEqual(firstVisibleParagraph(restored.editor), expected)
        let again = try reopen(prepared.note, store: prepared.store, at: restored.editor.editorPosition)
        XCTAssertEqual(firstVisibleParagraph(again.editor), expected, "The next opening uses the newly saved first line")
    }

    func testAFirstLineSurvivesNewWidthAndTypeAndRevealsAHiddenCaret() async throws {
        let prepared = try await makeEditorNote(text: Self.largeText)
        let original = NoteWindowController(editor: NoteEditorController(note: prepared.note, store: prepared.store))
        original.window?.contentView?.layoutSubtreeIfNeeded()
        let view = original.editor.textView, clip = original.editor.scrollView.contentView
        let selection = (Self.largeText as NSString).range(of: "Paragraph 2003 ")
        view.setSelectedRange(selection)
        view.scrollRangeToVisible(selection)
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY + 150))
        original.window?.displayIfNeeded()
        let visible = original.editor.editorPosition, expected = firstVisibleParagraph(original.editor)
        XCTAssertNil(visible.scrolledAwayTextHeight)
        for (width, fontSize) in [(900.0, 18.0), (420, 18), (560, 10)] {
            let restored = try reopen(prepared.note, store: prepared.store, at: visible, contentSize: NSSize(width: width, height: 460), fontSize: fontSize)
            XCTAssertEqual(firstVisibleParagraph(restored.editor), expected, "width \(width), size \(fontSize)")
        }

        view.setSelectedRange(NSRange(location: 3, length: 0))
        let away = original.editor.editorPosition
        XCTAssertNotNil(away.scrolledAwayTextHeight)
        XCTAssertEqual(firstVisibleParagraph(try reopen(prepared.note, store: prepared.store, at: away).editor), expected)
        for (width, fontSize) in [(900.0, 18.0), (560, 24)] {
            let restored = try reopen(prepared.note, store: prepared.store, at: away, contentSize: NSSize(width: width, height: 460), fontSize: fontSize)
            XCTAssertEqual(firstVisibleParagraph(restored.editor), "Paragraph 0 \n", "width \(width), size \(fontSize)")
        }
    }

    func testAnExternalChangeOfALargeNoteShowsTheTopWithoutLayingOutAllText() async throws {
        let prepared = try await makeEditorNote(text: "before\n" + Self.largeText)
        let controller = NoteWindowController(editor: NoteEditorController(note: prepared.note, store: prepared.store))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let end = NSRange(location: (prepared.note.text as NSString).length, length: 0)
        controller.editor.textView.setSelectedRange(end)
        controller.editor.textView.scrollRangeToVisible(end)
        let changed = NoteSnapshot(id: prepared.note.id, collectionToken: prepared.note.collectionToken, fileURL: prepared.note.fileURL,
            fileRevision: FileRevision(fingerprint: "changed", modifiedAt: .distantFuture), text: Self.largeText,
            availability: .available, fileObservation: .disk)

        let manager = try XCTUnwrap(controller.editor.textView.textLayoutManager), layouts = ParagraphLayoutCounter()
        XCTAssertNil(manager.delegate)
        manager.delegate = layouts

        XCTAssertTrue(controller.editor.applyExternal(changed))

        XCTAssertEqual(firstVisibleParagraph(controller.editor), "Paragraph 0 \n")
        XCTAssertEqual(controller.editor.scrollView.contentView.bounds.minY, -controller.editor.scrollView.contentInsets.top, accuracy: 0.5)
        XCTAssertEqual(controller.editor.textView.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertLessThan(layouts.count, 300)
    }

    func testAPositionReadInTextKit1ReopensAtTheSameText() async throws {
        let prepared = try await makeEditorNote(text: Self.largeText)
        let original = NoteWindowController(editor: NoteEditorController(note: prepared.note, store: prepared.store))
        original.window?.contentView?.layoutSubtreeIfNeeded()
        let view = original.editor.textView
        view.layoutManager?.ensureLayout(for: try XCTUnwrap(view.textContainer))
        XCTAssertNil(view.textLayoutManager)
        original.editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 60_000))
        let expected = firstVisibleParagraph(original.editor)

        let restored = try reopen(prepared.note, store: prepared.store, at: original.editor.editorPosition)

        XCTAssertNotNil(restored.editor.textView.textLayoutManager)
        XCTAssertEqual(firstVisibleParagraph(restored.editor), expected)
        XCTAssertLessThan(try laidOutParagraphs(restored.editor), 300)
    }

    func testACaretInAShortNoteIsNeverScrolledAway() async throws {
        for text in ["", "one", "one\ntwo", "one\ntwo\n"] {
            let prepared = try await makeEditorNote(text: text)
            let controller = NoteWindowController(editor: NoteEditorController(note: prepared.note, store: prepared.store))
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            let editor = controller.editor
            editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: -editor.scrollView.contentInsets.top))
            for location in 0...(text as NSString).length {
                editor.textView.setSelectedRange(NSRange(location: location, length: 0))
                XCTAssertNil(editor.editorPosition.scrolledAwayTextHeight, "\(text.debugDescription) at \(location)")
            }
            XCTAssertNotNil(editor.textView.textLayoutManager)
        }
    }

    func testRestorePositionKeepsAShortNoteBelowTheHeader() async throws {
        let prepared = try await makeEditorNote(text: "short")
        let controller = NoteWindowController(editor: NoteEditorController(note: prepared.note, store: prepared.store))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        for selections in [[EditorPosition.Selection(location: 0, length: 0)], []] {
            controller.editor.restorePosition(EditorPosition(selections: selections, scrollX: 0, scrollY: 400,
                hasActiveCaret: true, fileModifiedAt: prepared.note.fileRevision?.modifiedAt))
            let scrollView = controller.editor.scrollView
            XCTAssertGreaterThanOrEqual(scrollView.contentInsets.top, HeaderMetrics.height)
            XCTAssertEqual(scrollView.contentView.bounds.origin.y, -scrollView.contentInsets.top, accuracy: 0.5)
        }
    }

    func testRestoredSelectionsAreWholeCharactersAndSeparateRanges() async throws {
        let cases: [(String, [(Int, Int)], [NSRange])] = [
            ("A😀BC", [(2, 0)], [NSRange(location: 1, length: 0)]),
            ("A😀BC", [(2, 1)], [NSRange(location: 1, length: 2)]),
            ("e\u{301}x", [(1, 1)], [NSRange(location: 0, length: 2)]),
            ("0123456789", [(12, 3), (20, 3)], [NSRange(location: 10, length: 0)]),
            ("0123456789", [(2, 3), (12, 3), (20, 3)], [NSRange(location: 2, length: 3)]),
            ("0123456789", [(6, 2), (0, 3), (2, 2)], [NSRange(location: 0, length: 4), NSRange(location: 6, length: 2)])
        ]
        for (text, saved, expected) in cases {
            let prepared = try await makeEditorNote(text: text)
            let editor = NoteEditorController(note: prepared.note, store: prepared.store)
            editor.restorePosition(EditorPosition(selections: saved.map { .init(location: $0.0, length: $0.1) }, scrollX: 0, scrollY: 0,
                hasActiveCaret: true, fileModifiedAt: prepared.note.fileRevision?.modifiedAt))
            XCTAssertEqual(editor.textView.selectedRanges.map(\.rangeValue), expected, "\(text) \(saved)")
        }
        let prepared = try await makeEditorNote(text: "0123456789")
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        editor.textView.setSelectedRange(NSRange(location: 2, length: 1))
        XCTAssertTrue(editor.applyExternal(snapshot(prepared.note, text: "A😀😀")))
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 1, length: 2), "A reload must not split an emoji")
    }

    func testSettingsAndTintWaitForTheEndOfAComposition() async throws {
        let prepared = try await makeEditorNote()
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        let view = editor.textView
        view.setMarkedText("abc", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 8, length: 0))
        let before = NSAttributedString(attributedString: try XCTUnwrap(view.textStorage))
        editor.setFontSize(40)
        editor.backgroundTone = .purple
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(view.selectedRange(), NSRange(location: 9, length: 0))
        XCTAssertTrue(before.isEqual(to: try XCTUnwrap(view.textStorage)), "Marked text keeps its attributes")
        view.insertText("abc", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(view.string, "originalabc")
        XCTAssertEqual(view.font?.pointSize, 40)
        try await editor.flush()
    }

    func testCancelledCompositionShowsTheExternalChangeWithoutAConflict() async throws {
        let prepared = try await makeEditorNote()
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        coordinator.open(prepared.note, focus: false)
        var baseline = prepared.note
        baseline.fileObservation = .disk
        coordinator.acceptFileObservations([baseline])
        let controller = try XCTUnwrap(coordinator.windows[prepared.note.id])
        let view = controller.editor.textView
        view.setMarkedText("abc", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: 8, length: 0))
        let change = external(prepared.note, text: "external")
        coordinator.acceptFileObservations([change])
        XCTAssertFalse(controller.editor.applyExternal(change))
        XCTAssertTrue(controller.externalChangeFooter.superview?.isHidden == true, "The editor still shows the earlier text")

        view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))

        XCTAssertEqual(view.string, "external")
        XCTAssertFalse(controller.editor.state.hasUnsavedEdits)
        XCTAssertTrue(controller.externalChangeFooter.superview?.isHidden == false)
        let pending = await prepared.store.hasPendingEdits()
        XCTAssertFalse(pending)
    }

    func testCommittedCompositionIsNotInsertedIntoAnExternalChange() async throws {
        let prepared = try await makeEditorNote()
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        coordinator.open(prepared.note, focus: false)
        let controller = try XCTUnwrap(coordinator.windows[prepared.note.id])
        let view = controller.editor.textView
        let end = (view.string as NSString).length
        let committed = view.string + "abc"
        view.setMarkedText("abc", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: end, length: 0))
        XCTAssertFalse(controller.editor.applyExternal(external(prepared.note, text: "external")))

        view.unmarkText()

        XCTAssertEqual(view.string, committed)
        XCTAssertTrue(controller.editor.state.hasUnsavedEdits)
    }
}

/// TextKit 2 asks its delegate for each paragraph it lays out, so this also counts layout it discards later.
private final class ParagraphLayoutCounter: NSObject, NSTextLayoutManagerDelegate {
    var count = 0
    func textLayoutManager(_ manager: NSTextLayoutManager, textLayoutFragmentFor location: any NSTextLocation, in element: NSTextElement) -> NSTextLayoutFragment {
        count += 1
        return NSTextLayoutFragment(textElement: element, range: element.elementRange)
    }
}
