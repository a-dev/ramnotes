import ramnotesDomain
import AppKit
import Synchronization
import XCTest
@testable import ramnotes

@MainActor
final class RecoveryInteractionTests: XCTestCase {
    func testRecoveryNoticeAnnouncesOnceUntilItChanges() async throws {
        let setup = try await makeAccessibilityRecoverySetup()
        defer { setup.window.orderOut(nil) }
        let initialNotice = setup.notice(originalMissing: false)
        setup.controller.setRecoveryNotice(initialNotice)
        XCTAssertEqual(setup.announcements.values.count, 1)
        setup.controller.setRecoveryNotice(initialNotice)
        XCTAssertEqual(setup.announcements.values.count, 1, "A repeated recovery notice must not repeat speech")

        let changedNotice = setup.notice(originalMissing: true)
        setup.controller.setRecoveryNotice(changedNotice)
        let noticeAnnouncement = setup.announcements.values.last
        setup.controller.setRecoveryNotice(changedNotice)
        XCTAssertEqual(setup.announcements.values.last, noticeAnnouncement)
        XCTAssertEqual(setup.announcements.values.count, 2, "Repeated recovery notices must not repeat speech")
    }

    func testNotePreservedInRecoveryKeepsItsListDateWhileTyping() async throws {
        let setup = try await makeAccessibilityRecoverySetup()
        defer { setup.window.orderOut(nil) }
        setup.editor.textView.insertText("a", replacementRange: NSRange(location: 0, length: 0))
        setup.editor.capture()
        XCTAssertNotNil(setup.controller.listedEditTime, "Unsaved edits sort the note as just updated")
        setup.controller.setRecoveryNotice(setup.notice(originalMissing: false))
        setup.editor.textView.insertText("b", replacementRange: NSRange(location: 0, length: 0))
        setup.editor.capture()
        XCTAssertNil(setup.controller.listedEditTime, "The recovery note carries the edits, so the original keeps its file date")
    }

    func testWarningWaitsUntilTypingPausesAndIsSpokenOnce() async throws {
        let announcements = AccessibilityAnnouncements()
        var busy = true
        var checks = 0
        var delivered: [String] = []
        announcements.isBusy = { checks += 1; return busy }
        announcements.quietCheckInterval = .milliseconds(10)
        announcements.deliver = { message, _ in delivered.append(message) }
        announcements.update("Save failed", for: "save", priority: .high)
        try await waitUntil { checks >= 3 }
        XCTAssertEqual(delivered, [], "Key echo would cut the warning off while the user types")
        busy = false
        try await waitUntil { !delivered.isEmpty }
        XCTAssertEqual(delivered, ["Save failed"])
        // A warning that no longer applies when typing pauses is not spoken.
        busy = true
        announcements.update("Cannot close", for: "blocker")
        announcements.update(nil, for: "blocker")
        busy = false
        // A fixed wait, several check intervals long: it shows that nothing more is spoken.
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(delivered, ["Save failed"])
    }

    func testCloseWithoutSavingStaysAvailableRedAndTrailingWhileTextIsUnsaved() async throws {
        let setup = try await makeAccessibilityRecoverySetup()
        defer { setup.window.orderOut(nil) }
        setup.editor.textView.insertText("unsaved", replacementRange: NSRange(location: 0, length: 0))
        setup.controller.showBlocker(NoteOperationError.permissionDenied)
        setup.window.contentView?.layoutSubtreeIfNeeded()
        let discard = try XCTUnwrap(setup.controller.recoveryActionButtons["Close Without Saving…"])
        let export = try XCTUnwrap(setup.controller.recoveryActionButtons["Export"])
        XCTAssertFalse(discard.isHidden, "A blocked close must always offer a way out")
        XCTAssertEqual(setup.controller.recoveryActionButtons["Save a Copy…"]?.isHidden, false, "Unsaved blocked text can be saved as a copy")
        let color = discard.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(color, .systemRed)
        discard.font = .systemFont(ofSize: 20)
        XCTAssertEqual(discard.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemRed, "Interface scaling keeps the red title")
        let container = try XCTUnwrap(discard.superview)
        if abs(discard.frame.minY - export.frame.minY) < 1 {
            XCTAssertEqual(discard.frame.maxX, container.bounds.width, accuracy: 1, "On a shared row the destructive action sits at the trailing edge")
        } else {
            XCTAssertEqual(discard.frame.minX, 0, accuracy: 1, "On its own row the destructive action starts at the leading edge")
        }
        XCTAssertGreaterThanOrEqual(discard.frame.maxX, export.frame.maxX)
    }

    func testWrappedCloseWithoutSavingStartsAtTheLeadingEdge() {
        let view = RecoveryActionsView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        let export = NSButton(title: "Export", target: nil, action: nil)
        let copy = NSButton(title: "Save a Copy…", target: nil, action: nil)
        let discard = DestructiveButton(title: "Close Without Saving…", target: nil, action: nil)
        [export, copy, discard].forEach(view.addSubview)
        view.trailing = discard
        view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(discard.frame.minY, export.frame.maxY, "Too narrow for one row, so it wraps")
        XCTAssertEqual(discard.frame.minX, 0, accuracy: 0.5, "A wrapped destructive action lines up under the other actions")
        view.setFrameSize(NSSize(width: 600, height: 100))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(discard.frame.minY, export.frame.minY, accuracy: 0.5)
        XCTAssertEqual(discard.frame.maxX, 600, accuracy: 0.5, "On a shared row it stays apart at the trailing edge")
    }

    func testSaveFailureAnnouncementsDeduplicateAndResetAfterSave() async throws {
        let setup = try await makeAccessibilityRecoverySetup()
        defer { setup.window.orderOut(nil) }
        let controller = setup.controller
        let window = setup.window
        let editor = setup.editor
        controller.display(.failed(EditRevision(rawValue: 1), .inputOutput("A01 disposable off-focus save failure with a long explanation"), journaled: false))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.firstResponder === editor.textView)
        XCTAssertTrue(controller.status.stringValue.contains("A01 disposable off-focus save failure"))
        XCTAssertEqual(setup.announcements.values.count, 1)
        XCTAssertEqual(setup.announcements.priorities, [.high], "Key echo while typing must not cut off the save warning")
        let actionButtons = controller.recoveryActionButtons
        XCTAssertFalse(actionButtons["Save a Copy…"]?.isHidden ?? true)
        XCTAssertTrue(actionButtons["Save a Copy…"]?.isEnabled ?? false)
        XCTAssertTrue(actionButtons["Locate File…"]?.isHidden ?? false, "A save failure with the file present has nothing to locate")
        XCTAssertTrue(actionButtons["Open Original"]?.isHidden ?? false, "A save failure without a recovery note has no original to open")
        XCTAssertTrue(actionButtons["Open Recovery"]?.isHidden ?? false, "A save failure without a recovery note has no recovery note to open")
        controller.display(.pending(EditRevision(rawValue: 2)))
        controller.display(.failed(EditRevision(rawValue: 1), .inputOutput("A01 disposable off-focus save failure with a long explanation"), journaled: false))
        XCTAssertEqual(setup.announcements.values.count, 1, "A pending retry and repeated failure must not repeat speech")
        controller.display(.failed(EditRevision(rawValue: 2), .inputOutput("A01 changed save failure"), journaled: false))
        XCTAssertEqual(setup.announcements.values.last, controller.status.stringValue)
        XCTAssertEqual(setup.announcements.values.count, 2)
        controller.display(.saved(EditRevision(rawValue: 2)))
        XCTAssertEqual(controller.status.stringValue, "")
        controller.display(.failed(EditRevision(rawValue: 3), .inputOutput("A01 disposable off-focus save failure with a long explanation"), journaled: false))
        XCTAssertEqual(setup.announcements.values.count, 3, "A saved state resets the save announcement so a later recurrence is spoken")
        XCTAssertTrue(window.firstResponder === editor.textView)

        let prepared = setup.prepared
        let exportSequence = RecoveryExportSequence()
        let viewer = RecoveryWindowController(record: RetainedEditSummary(recoveryRecord(prepared)), exporter: exportSequence)
        var exportAnnouncements: [String] = []
        viewer.announcements.deliver = { message, _ in exportAnnouncements.append(message) }
        defer { viewer.window?.orderOut(nil) }
        viewer.window?.makeKeyAndOrderFront(nil)
        viewer.window?.makeFirstResponder(viewer.textView)
        viewer.export(to: prepared.fixture.root.appendingPathComponent("export.txt"))
        for _ in 0..<100 where !viewer.status.stringValue.contains("A01 disposable export failure") {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(viewer.status.stringValue.contains("A01 disposable export failure"))
        XCTAssertEqual(exportAnnouncements.count, 1)
        XCTAssertTrue(exportAnnouncements[0].contains("A01 disposable export failure"))
        XCTAssertTrue(viewer.window?.firstResponder === viewer.textView)
        viewer.export(to: prepared.fixture.root.appendingPathComponent("export.txt"))
        for _ in 0..<100 where viewer.status.stringValue.contains("Exporting…") {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(viewer.status.stringValue.contains("A01 disposable export failure"))
        XCTAssertEqual(exportAnnouncements.count, 1, "A repeated export failure must not repeat speech")
        viewer.export(to: prepared.fixture.root.appendingPathComponent("export.txt"))
        for _ in 0..<100 where viewer.status.stringValue.contains("Exporting…") {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(viewer.status.stringValue.contains("Exported and verified"))
        XCTAssertEqual(exportAnnouncements.count, 1, "A successful export clears the failure without announcing success")
        viewer.export(to: prepared.fixture.root.appendingPathComponent("export.txt"))
        for _ in 0..<100 where viewer.status.stringValue.contains("Exporting…") {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(viewer.status.stringValue.contains("A01 disposable export failure"))
        XCTAssertEqual(exportAnnouncements.count, 2, "A later export failure is announced after success reset")
        XCTAssertTrue(viewer.window?.firstResponder === viewer.textView)
        XCTAssertEqual(viewer.textView.accessibilityLabel(), "Recovery text")
        let recovery = XCTAttachment(string: "Text label: \(viewer.textView.accessibilityLabel() ?? "")\nExport: \(viewer.exportButton.accessibilityLabel() ?? "")\nStatus: \(viewer.status.stringValue)")
        recovery.name = "A01 recovery viewer accessibility properties and export failure"
        recovery.lifetime = .keepAlways
        add(recovery)
    }

    func testBlockerAnnouncesAndKeepsEditorFocus() async throws {
        let setup = try await makeAccessibilityRecoverySetup()
        defer { setup.window.orderOut(nil) }
        setup.controller.showBlocker(NoteOperationError.permissionDenied, operation: .export)
        XCTAssertTrue(setup.controller.status.stringValue.hasPrefix("Cannot export:"))
        XCTAssertEqual(setup.announcements.values.last, setup.controller.status.stringValue)
        XCTAssertEqual(setup.announcements.values.count, 1)
        XCTAssertTrue(setup.window.firstResponder === setup.editor.textView)
    }

    func testTypingKeepsARecoveryNoticeOrBlockerVisible() async throws {
        let setup = try await makeAccessibilityRecoverySetup()
        defer { setup.window.orderOut(nil) }
        let controller = setup.controller
        controller.setRecoveryNotice(setup.notice(originalMissing: false))
        controller.display(.pending(EditRevision(rawValue: 1)))
        XCTAssertFalse(controller.errorBlock.isHidden, "Typing must not hide the recovery warning")
        XCTAssertTrue(controller.errorBlock.dismissVisible)
        controller.showBlocker(NoteOperationError.permissionDenied)
        XCTAssertFalse(controller.errorBlock.dismissVisible, "Dismiss belongs to the earlier notice")
        controller.display(.pending(EditRevision(rawValue: 2)))
        XCTAssertFalse(controller.errorBlock.isHidden, "Typing must not hide the reason a close failed")
        controller.display(.saved(EditRevision(rawValue: 2)))
        XCTAssertTrue(controller.errorBlock.isHidden)
    }

    func testCloseWithoutSavingDoesNotQueueASecondSheet() async throws {
        let setup = try await makeAccessibilityRecoverySetup()
        defer { setup.window.orderOut(nil) }
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        setup.window.beginSheet(sheet) { _ in }
        setup.controller.errorBlock.actionRequested?(.closeWithoutSaving)
        XCTAssertEqual(setup.window.sheets, [sheet])
        for open in setup.window.sheets { setup.window.endSheet(open) }
    }

    func testRecoveryActionsFitAt375PointWidth() async throws {
        let setup = try await makeAccessibilityRecoverySetup()
        defer { setup.window.orderOut(nil) }
        let controller = setup.controller
        let window = setup.window
        let initialNotice = setup.notice(originalMissing: false)
        controller.setRecoveryNotice(initialNotice)
        controller.display(.failed(EditRevision(rawValue: 1), .inputOutput("A01 disposable off-focus save failure with a long explanation"), journaled: false))
        window.contentView?.layoutSubtreeIfNeeded()
        let buttons = controller.recoveryActionButtons.values.filter { !$0.isHidden }
        let content = try XCTUnwrap(window.contentView)
        let viewport = content.convert(window.contentLayoutRect, from: nil)
        let measurements = buttons.map { button in
            let rect = button.convert(button.bounds, to: window.contentView)
            return "\(button.title): frame=\(rect), insideViewport=\(viewport.contains(rect)), enabled=\(button.isEnabled)"
        }.joined(separator: "\n")
        let layout = XCTAttachment(string: "Requested width=375; actual width=\(window.frame.width); viewport=\(viewport); content bounds=\(content.bounds)\n" + measurements)
        layout.name = "A04 375-point recovery action geometry"
        layout.lifetime = .keepAlways
        add(layout)
        for button in buttons {
            let rect = button.convert(button.bounds, to: content)
            XCTAssertTrue(viewport.contains(rect), "\(button.title) should fit in the recovery viewport: \(rect), viewport: \(viewport)")
        }
        XCTAssertFalse(buttons.contains { $0.title == "Retry" })
        XCTAssertTrue(buttons.contains { $0.title == "Export" })
        let actionButtons = controller.recoveryActionButtons
        XCTAssertTrue(actionButtons["Restore File Access…"]?.isHidden ?? false)
        XCTAssertFalse(actionButtons["Open Original"]?.isHidden ?? true)
        XCTAssertFalse(actionButtons["Open Recovery"]?.isHidden ?? true)
        controller.setRecoveryNotice(setup.notice(originalMissing: true))
        XCTAssertTrue(actionButtons["Open Original"]?.isHidden ?? false)
        XCTAssertFalse(actionButtons["Open Recovery"]?.isHidden ?? true)
        controller.setRecoveryNotice(setup.notice(originalMissing: false))
        controller.setRecoveryNotice(initialNotice)
        let exportButton = try XCTUnwrap(buttons.first { $0.title == "Export" })
        XCTAssertTrue(window.makeFirstResponder(setup.editor.textView))
        controller.restoreRecoveryActionFocus(to: "Export")
        XCTAssertTrue(window.firstResponder === exportButton, "A dismissed export panel should return focus to Export")
        controller.restoreRecoveryActionFocus(to: "Open Recovery")
        XCTAssertTrue(window.firstResponder === actionButtons["Open Recovery"])

        window.setFrame(NSRect(x: 180, y: 180, width: 375, height: 260), display: true)
        content.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(setup.editor.scrollView.frame.height, 100, "The editor must remain usable at minimum height")
        let minimumViewport = content.convert(window.contentLayoutRect, from: nil)
        for button in buttons {
            let rect = button.convert(button.bounds, to: content)
            XCTAssertTrue(minimumViewport.contains(rect), "\(button.title) should remain visible at minimum height: \(rect), viewport: \(minimumViewport)")
        }
    }

    func testAccessibilityAnnouncementsTrackIndependentKeysAndReset() {
        let announcements = AccessibilityAnnouncements()
        var delivered: [String] = []
        announcements.deliver = { message, _ in delivered.append(message) }

        announcements.update("Save failed", for: "save")
        announcements.update("Recovery available", for: "recovery")
        announcements.update("Save failed", for: "save")
        XCTAssertEqual(delivered, ["Save failed", "Recovery available"])

        announcements.update(nil, for: "save")
        announcements.update("Save failed", for: "save")
        announcements.update("Recovery available", for: "recovery")
        XCTAssertEqual(delivered, ["Save failed", "Recovery available", "Save failed"],
                       "Resetting one key permits its recurrence without resetting another key")
    }

    func testRecoveryViewerUsesLiveNoteTypographyAndKeepsSelectionOnResize() async throws {
        let prepared = try await makeRecoveryNote()
        let record = recoveryRecord(prepared)
        let viewer = RecoveryWindowController(record: RetainedEditSummary(record))
        defer { viewer.window?.orderOut(nil) }
        viewer.window?.makeKeyAndOrderFront(nil)

        var settings = AppSettings()
        settings.fontSize = 18
        settings.lineHeight = 28
        settings.fontFamily = "System"
        settings.fontWeight = "Bold"
        viewer.apply(settings)
        viewer.textView.setSelectedRange(NSRange(location: 0, length: min(4, (record.text as NSString).length)))
        let selection = viewer.textView.selectedRanges
        XCTAssertFalse(viewer.textView.isEditable)
        XCTAssertTrue(viewer.textView.isSelectable)
        XCTAssertEqual(viewer.textView.defaultParagraphStyle?.minimumLineHeight, 28)
        XCTAssertEqual(viewer.textView.font?.pointSize, 18)
        XCTAssertEqual(viewer.textView.font?.fontDescriptor.symbolicTraits.contains(.bold), true)

        settings.fontSize = 22
        viewer.apply(settings)
        XCTAssertEqual(viewer.textView.font?.pointSize, 22, "Settings changes should update an already open recovery viewer")
        XCTAssertEqual(viewer.textView.selectedRanges.map(\.rangeValue), selection.map(\.rangeValue))
        let minimum = try XCTUnwrap(viewer.window?.minSize)
        viewer.window?.setFrame(NSRect(origin: NSPoint(x: 180, y: 180), size: minimum), display: true)
        viewer.window?.contentView?.layoutSubtreeIfNeeded()
        let content = try XCTUnwrap(viewer.window?.contentView)
        let export = viewer.exportButton.convert(viewer.exportButton.bounds, to: content)
        let status = viewer.status.convert(viewer.status.bounds, to: content)
        XCTAssertTrue(content.bounds.contains(export), "Export should fit at the minimum size")
        XCTAssertEqual(viewer.exportButton.keyEquivalent, "\r", "Export is the default, highlighted button")
        XCTAssertLessThan(abs(export.minX - status.minX), 3, "Export and the explanation share the leading edge")
        XCTAssertEqual(content.isFlipped ? status.minY - export.maxY : export.minY - status.maxY, 12, accuracy: 1, "12 pt between Export and the explanation")
    }

    func testMissingDefaultFolderShowsFooterMessage() throws {
        let list = ListWindowController()
        defer { list.window?.orderOut(nil) }
        list.present(focusing: nil, refresh: {})
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        let views = descendants(try XCTUnwrap(list.window?.contentView))
        let footer = try XCTUnwrap(views.compactMap { $0 as? NSBox }.first)
        list.defaultFolderMissing = true
        XCTAssertFalse(footer.isHidden)
        XCTAssertEqual(footer.borderColor, .systemRed)
        XCTAssertFalse(list.missingFolderLabel.isHidden)
        XCTAssertEqual(list.missingFolderLabel.stringValue, "Default folder is missing. Choose one in Settings.")
        list.defaultFolderMissing = false
        XCTAssertTrue(list.missingFolderLabel.isHidden)
    }

    func testFooterDropsStaleActionResultAndLeavesNoteProblemsToCards() throws {
        let list = ListWindowController()
        defer { list.window?.orderOut(nil) }
        list.present(focusing: nil, refresh: {})
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        let footer = try XCTUnwrap(descendants(try XCTUnwrap(list.window?.contentView)).compactMap { $0 as? NSBox }.first)
        XCTAssertFalse(descendants(footer).contains { ($0 as? NSButton)?.title.hasPrefix("Locate") == true })
        let token = CollectionToken()
        func note(_ id: NoteID, _ name: String, _ availability: NoteAvailability) -> NoteSnapshot {
            NoteSnapshot(id: id, collectionToken: token, fileURL: URL(fileURLWithPath: "/notes/\(name)"), fileRevision: nil,
                         text: name, availability: availability)
        }
        let kept = NoteID(), trashed = NoteID()
        list.discovery.update([note(kept, "disk-2.txt", .available), note(trashed, "old.txt", .available)])

        // The action's own change (a removed note) keeps its result.
        list.showActionResult("Moved 1 note to Trash.")
        list.discovery.update([note(kept, "disk-2.txt", .available)])
        XCTAssertEqual(list.diagnostic.stringValue, "Moved 1 note to Trash.")

        // A later, unrelated availability change ends the old result.
        list.discovery.update([note(kept, "disk-2.txt", .unavailable(reason: "Ejected"))])
        XCTAssertEqual(list.diagnostic.stringValue, "")
        XCTAssertTrue(list.diagnostic.isHidden)
        // An unavailable note is a card problem, not a footer error.
        XCTAssertNotEqual(footer.borderColor, .systemRed)
    }

    func testNoteListFailureAnnouncementPreservesOtherWindowFocusAndDeduplicates() throws {
        let otherWindow = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 200),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        defer { otherWindow.orderOut(nil) }
        let focusedField = NSTextField(string: "Keep focus")
        otherWindow.contentView = focusedField
        otherWindow.makeKeyAndOrderFront(nil)
        XCTAssertTrue(otherWindow.makeFirstResponder(focusedField))
        let focusedResponder = try XCTUnwrap(otherWindow.firstResponder)
        let keyWindowBefore = NSApp.keyWindow

        let list = ListWindowController()
        defer { list.window?.orderOut(nil) }
        var delivered: [String] = []
        list.announcements.deliver = { message, _ in delivered.append(message) }
        var refreshCount = 0
        list.showFailure("Cannot quit: save failed", refresh: { refreshCount += 1 })
        XCTAssertEqual(delivered, ["Cannot quit: save failed"])
        XCTAssertTrue(NSApp.keyWindow === keyWindowBefore)
        XCTAssertTrue(otherWindow.firstResponder === focusedResponder)

        list.showFailure("Cannot quit: save failed", refresh: { refreshCount += 1 })
        XCTAssertEqual(delivered, ["Cannot quit: save failed"])
        list.showFailure("Cannot quit: folder unavailable", refresh: { refreshCount += 1 })
        XCTAssertEqual(delivered, ["Cannot quit: save failed", "Cannot quit: folder unavailable"])
        XCTAssertEqual(refreshCount, 3)
        XCTAssertTrue(NSApp.keyWindow === keyWindowBefore)
        XCTAssertTrue(otherWindow.firstResponder === focusedResponder)
    }

    func testRecoveryOriginalLinkFollowsNoteIDAfterMoveAndIgnoresFormerPathReplacement() async throws {
        let prepared = try await makeRecoveryNote()
        let recovery = try await prepared.store.create(in: prepared.folder, collectionToken: prepared.collectionToken)
        let notice = RecoveryNotice(originalURL: prepared.note.fileURL, recoveryURL: recovery.fileURL, originalMissing: false,
            recoveryNoteID: recovery.id, sourceNoteID: prepared.note.id)
        let target = prepared.folder.appendingPathComponent("Moved original.txt")
        let result = await prepared.store.moveNote(prepared.note.id, to: target, collectionToken: prepared.collectionToken,
            locationRevision: prepared.note.locationRevision, editRevision: prepared.note.editRevision)
        guard case .moved = result.outcome else { return XCTFail("Move failed") }
        let moved = try await prepared.store.read(prepared.note.id, collectionToken: prepared.collectionToken)
        try Data("unrelated replacement".utf8).write(to: prepared.note.fileURL)
        let replacement = try await prepared.store.adopt(prepared.note.fileURL)
        let host = TestRecoveryHost(store: prepared.store)
        host.folderState.replace(with: [moved.id: moved, replacement.id: replacement, recovery.id: recovery])
        let windows = WindowCoordinator(store: prepared.store, folderState: host.folderState)
        host.windows = windows
        defer { windows.perform(.hide) }
        windows.open(recovery, focus: false)
        let controller = try XCTUnwrap(windows.windows[recovery.id])
        let owner = RecoveryController(host: host)
        owner.configureRecovery(controller)
        controller.setRecoveryNotice(notice)
        controller.originalRequested?()
        try await waitUntil { windows.windows[moved.id] != nil }
        XCTAssertEqual(windows.windows[moved.id]?.editor.note.fileURL, target)
        XCTAssertNil(windows.windows[replacement.id])
        owner.recoveryNotices = [recovery.fileURL: notice]
        let movedController = try XCTUnwrap(windows.windows[moved.id])
        owner.configureRecovery(movedController)
        XCTAssertEqual(movedController.recoveryNotice?.sourceNoteID, moved.id)
    }

    func testFlushFailureRetainsDraftUntilVerifiedExportUnblocksIt() async throws {
        let prepared = try await makeRecoveryNote(failJournalAndDestination: true)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        coordinator.open(prepared.note, focus: false)
        let editor = try XCTUnwrap(coordinator.windows[prepared.note.id]?.editor)
        let draft = "未保存 ☕\nsecond line"
        editor.textView.string = draft
        editor.capture()

        do {
            try await coordinator.flush()
            XCTFail("The injected journal and destination failures should block flush")
        } catch { }

        let retained = await prepared.store.retainedBuffer(prepared.note.id)
        let canDisposeBeforeExport = await prepared.store.canDispose(prepared.note.id)
        XCTAssertEqual(editor.textView.string, draft)
        XCTAssertEqual(retained?.text, draft)
        XCTAssertFalse(canDisposeBeforeExport)

        let exportURL = prepared.fixture.root.appendingPathComponent("exported draft.txt")
        try await editor.export(to: exportURL)
        try await coordinator.flush()

        let canDisposeAfterExport = await prepared.store.canDispose(prepared.note.id)
        XCTAssertEqual(try Data(contentsOf: exportURL), Data(draft.utf8))
        XCTAssertTrue(canDisposeAfterExport)
    }

    func testBlankDurableNoteIsStillBlankAfterStoreRestart() async throws {
        let prepared = try await makeRecoveryNote()
        let blank = try await prepared.store.create(in: prepared.folder, collectionToken: prepared.collectionToken)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        coordinator.open(blank, new: true, focus: false)
        let editor = try XCTUnwrap(coordinator.windows[blank.id]?.editor)

        XCTAssertEqual(editor.textView.string, "")
        try await editor.flush()
        XCTAssertEqual(try Data(contentsOf: blank.fileURL), Data())

        let restarted = try NoteStore(support: prepared.fixture.root, clock: prepared.fixture.clock)
        let nextGeneration = CollectionToken()
        let notes = try await restarted.discover(in: prepared.folder, collectionToken: nextGeneration)
        let reopened = try XCTUnwrap(notes.first { $0.id == blank.id })
        XCTAssertEqual(reopened.text, "")
        XCTAssertEqual(try Data(contentsOf: reopened.fileURL), Data())
    }

    func testStartupJournalReplayAppearsInReopenedEditorText() async throws {
        let prepared = try await makeRecoveryNote(failDestination: true)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        coordinator.open(prepared.note, focus: false)
        let editor = try XCTUnwrap(coordinator.windows[prepared.note.id]?.editor)
        let draft = "replayed startup draft"
        editor.textView.string = draft
        editor.capture()

        do {
            try await coordinator.flush()
            XCTFail("The injected destination failure should leave a durable journal")
        } catch { }

        let restarted = try NoteStore(support: prepared.fixture.root, clock: prepared.fixture.clock)
        let collectionToken = CollectionToken()
        _ = try await restarted.discover(in: prepared.folder, collectionToken: collectionToken)
        let replayDiagnostics = await restarted.replayRecovery()
        XCTAssertTrue(replayDiagnostics.isEmpty)
        let recovered = try await restarted.read(prepared.note.id, collectionToken: collectionToken)
        XCTAssertEqual(recovered.text, draft)

        let reopenedCoordinator = WindowCoordinator(store: restarted)
        reopenedCoordinator.open(recovered, focus: false)
        let reopenedEditor = try XCTUnwrap(reopenedCoordinator.windows[prepared.note.id]?.editor)
        XCTAssertEqual(reopenedEditor.textView.string, draft)

        let nextDraft = "\(draft) with a later edit"
        reopenedEditor.textView.string = nextDraft
        reopenedEditor.capture()
        try await reopenedEditor.flush()

        XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), Data(nextDraft.utf8))
    }

    func testFailedStartupReplayRestoresJournalTextIntoEditor() async throws {
        let prepared = try await makeRecoveryNote(failDestination: true)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        coordinator.open(prepared.note, focus: false)
        let editor = try XCTUnwrap(coordinator.windows[prepared.note.id]?.editor)
        let draft = "journal remains after replay failure"
        editor.textView.string = draft
        editor.capture()
        do {
            try await coordinator.flush()
            XCTFail("The injected destination failure should leave a durable journal")
        } catch { }

        let restarted = try NoteStore(support: prepared.fixture.root, clock: prepared.fixture.clock, fault: { stage in
            if case .destination = stage { throw NoteOperationError.permissionDenied }
        })
        let collectionToken = CollectionToken()
        let notes = try await restarted.discover(in: prepared.folder, collectionToken: collectionToken)
        _ = await restarted.replayRecovery()
        let retainedValue = await restarted.retainedBuffer(prepared.note.id)
        let retained = try XCTUnwrap(retainedValue)
        let reopenedCoordinator = WindowCoordinator(store: restarted)
        reopenedCoordinator.adoptRetainedEdits([prepared.note.id: retained])
        reopenedCoordinator.open(try XCTUnwrap(notes.first { $0.id == prepared.note.id }), focus: false)

        let reopenedEditor = try XCTUnwrap(reopenedCoordinator.windows[prepared.note.id]?.editor)
        XCTAssertEqual(reopenedEditor.textView.string, draft)
        XCTAssertTrue(reopenedEditor.state.hasUnsavedEdits)
        XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), Data("original".utf8))
    }

    func testRetainedEditIsNotRestoredAgainAfterSaveCloseAndReopen() async throws {
        let prepared = try await makeRecoveryNote()
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        coordinator.adoptRetainedEdits([prepared.note.id: EditSnapshot(
            id: prepared.note.id, collectionToken: prepared.collectionToken, revision: EditRevision(rawValue: 1),
            baseRevision: prepared.note.fileRevision, text: "A")])
        coordinator.open(prepared.note, focus: false)
        let editor = try XCTUnwrap(coordinator.windows[prepared.note.id]?.editor)
        XCTAssertEqual(editor.textView.string, "A")
        for text in ["AB", "ABC"] {
            editor.textView.string = text
            editor.capture()
        }
        try await editor.flush()
        coordinator.closeNote(prepared.note.id)
        for _ in 0..<1000 where coordinator.windows[prepared.note.id] != nil { await Task.yield() }
        XCTAssertNil(coordinator.windows[prepared.note.id])

        let saved = try await prepared.store.read(prepared.note.id, collectionToken: prepared.collectionToken)
        coordinator.open(saved, focus: false)
        let reopened = try XCTUnwrap(coordinator.windows[prepared.note.id]?.editor)
        XCTAssertEqual(reopened.textView.string, "ABC")
        XCTAssertFalse(reopened.state.hasUnsavedEdits)

        reopened.textView.string = "typed after reopen"
        reopened.capture()
        try await reopened.flush()
        XCTAssertEqual(try String(contentsOf: prepared.note.fileURL, encoding: .utf8), "typed after reopen")
    }

    func testStaleRestoredEditIsIgnoredWhenStoreAlreadySavedALaterRevision() async throws {
        let prepared = try await makeRecoveryNote()
        let savedNote = NoteSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken, fileURL: prepared.note.fileURL,
            fileRevision: prepared.note.fileRevision, text: "ABC", availability: .available, editRevision: EditRevision(rawValue: 3))
        let stale = EditSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken, revision: EditRevision(rawValue: 1),
            baseRevision: prepared.note.fileRevision, text: "A")
        let editor = NoteEditorController(note: savedNote, store: prepared.store, restoredEdit: stale)

        XCTAssertEqual(editor.textView.string, "ABC")
        XCTAssertEqual(editor.state.currentRevision, EditRevision(rawValue: 3))
        XCTAssertFalse(editor.state.hasUnsavedEdits)
    }

    func testDirtyEditorAdoptsExternalRenameWithoutReloadingText() async throws {
        let prepared = try await makeRecoveryNote()
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        editor.textView.string = "dirty draft"
        editor.capture()
        let renamed = NoteSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken,
            fileURL: prepared.folder.appendingPathComponent("Renamed.txt"), fileRevision: prepared.note.fileRevision,
            text: prepared.note.text, availability: .available, editRevision: prepared.note.editRevision)

        XCTAssertFalse(editor.applyExternal(renamed), "Dirty text must not be reloaded")
        XCTAssertEqual(editor.note.fileURL, renamed.fileURL)
        XCTAssertEqual(editor.textView.string, "dirty draft")
        XCTAssertTrue(editor.state.hasUnsavedEdits)
        try await editor.flush()
    }

    func testOpeningHiddenNoteWhoseSaveFailsShowsItsWindowWithTheDraft() async throws {
        let prepared = try await makeRecoveryNote(failDestination: true)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        let id = prepared.note.id
        coordinator.open(prepared.note, focus: false)
        let editor = try XCTUnwrap(coordinator.windows[id]?.editor)
        editor.textView.string = "draft"
        editor.capture()
        do { try await editor.flush(); XCTFail("The save must fail") } catch {}
        coordinator.perform(.escape(transientActive: false))
        XCTAssertEqual(coordinator.windows[id]?.window?.isVisible, false)

        await coordinator.openVerified(prepared.note, focus: false)

        XCTAssertEqual(coordinator.windows[id]?.window?.isVisible, true)
        XCTAssertEqual(coordinator.windows[id]?.editor.textView.string, "draft")
        XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), Data("original".utf8))
    }

    func testCloseWithoutSavingReturnsListSearchAndPositionToTheFile() async throws {
        for changedOnDisk in [false, true] {
            let prepared = try await makeRecoveryNote(failDestination: true)
            let id = prepared.note.id
            let coordinator = WindowCoordinator(store: prepared.store)
            coordinator.open(prepared.note, focus: false)
            coordinator.metadata.notes[id]?.acceptedFileModifiedAt = prepared.note.fileRevision?.modifiedAt
            let controller = try XCTUnwrap(coordinator.windows[id])
            let editor = controller.editor
            editor.contentChanged = { coordinator.folderState.apply(.changed($0)) }
            editor.textView.string = "a much longer secret draft"
            editor.capture()
            editor.textView.setSelectedRange(NSRange(location: 20, length: 3))
            do { try await editor.flush(); XCTFail("The save must fail") } catch {}
            XCTAssertEqual(coordinator.folderState.notes[id]?.text, "a much longer secret draft")
            var listed: [NoteSnapshot] = []
            coordinator.notesChanged = {
                XCTAssertNil(coordinator.windows[id], "A dirty window would still list the draft")
                listed = Array(coordinator.folderState.notes.values)
            }
            let disk = changedOnDisk ? "edited elsewhere" : "original"
            if changedOnDisk {
                try Data(disk.utf8).write(to: prepared.note.fileURL)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_750_000_000)], ofItemAtPath: prepared.note.fileURL.path)
            }

            coordinator.closeWithoutSaving(id)
            try await waitUntil { !listed.isEmpty }

            XCTAssertEqual(listed.map(\.text), [disk])
            let index = SearchIndex()
            let documents = listed.map { NoteListItem(note: $0, capture: nil, sourceAvailability: $0.availability).searchDocument }
            let stale = await index.search(documents, query: SearchQuery(text: "secret", sort: .updated, ascending: false))
            XCTAssertTrue(stale.isEmpty)
            let attributes = try FileManager.default.attributesOfItem(atPath: prepared.note.fileURL.path)
            let position = try XCTUnwrap(coordinator.metadata.notes[id]?.editorPosition)
            XCTAssertNil(position.unsavedRevision)
            XCTAssertEqual(try XCTUnwrap(position.fileModifiedAt).timeIntervalSince1970,
                try XCTUnwrap(attributes[.modificationDate] as? Date).timeIntervalSince1970, accuracy: 0.001)
            XCTAssertTrue(position.selections.allSatisfy { $0.location + $0.length <= disk.utf16.count })
            XCTAssertEqual(coordinator.metadata.notes[id]?.isOpen, false)
            let retained = await prepared.store.retainedEdits()
            XCTAssertTrue(retained.isEmpty)
            XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), Data(disk.utf8))
        }
    }

    func testReopenedRecoveryWindowShowsAndExportsTheNewestJournal() async throws {
        let prepared = try await makeRecoveryNote(failDestination: true)
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        func type(_ text: String) async throws -> RetainedEditSummary {
            editor.textView.string = text
            editor.capture()
            do { try await editor.flush(); XCTFail("The save must fail") } catch {}
            let edits = await prepared.store.retainedRecovery().edits
            return try XCTUnwrap(edits.first)
        }
        let first = try await type("first draft")
        let host = TestRecoveryHost(store: prepared.store)
        let owner = RecoveryController(host: host, exporter: VerifiedRecoveryExporter())
        owner.retainedEdits = [first]
        owner.openRetained(first)
        try await waitUntil { owner.recoveryWindows[first.id] != nil }
        let window = try XCTUnwrap(owner.recoveryWindows[first.id])
        XCTAssertEqual(window.textView.string, "first draft")

        let second = try await type("second draft")
        XCTAssertEqual(second.id, first.id, "The record keeps its identity across edits")
        // The host still holds the earlier record.
        owner.openRetained(first)
        try await waitUntil { window.textView.string == "second draft" }
        XCTAssertTrue(owner.recoveryWindows[first.id] === window)
        let target = prepared.fixture.root.appendingPathComponent("export.txt")
        window.export(to: target)
        try await waitUntil { (try? String(contentsOf: target, encoding: .utf8)) == "second draft" }

        // The journal is gone, and the host still holds the first record.
        try await prepared.store.discardEdits(prepared.note.id, through: editor.state.currentRevision)
        window.window?.orderOut(nil)
        owner.openRetained(first)
        try await waitUntil { window.window?.isVisible == true }
        XCTAssertEqual(window.textView.string, "second draft")

        owner.retainedEdits = []
        XCTAssertNotNil(owner.recoveryWindows[first.id], "An open window keeps its text")
        owner.retainedEdits = [second]
        window.close()
        owner.retainedEdits = []
        XCTAssertNil(owner.recoveryWindows[first.id], "A closed window without a record is released")
    }

    func testNoteWindowDoesNotRetainItsRecoveryOwner() async throws {
        let prepared = try await makeRecoveryNote()
        let controller = NoteWindowController(editor: NoteEditorController(note: prepared.note, store: prepared.store))
        var owner: RecoveryController? = RecoveryController(host: TestRecoveryHost(store: prepared.store))
        weak var weakOwner = owner
        owner?.configureRecovery(controller)
        owner = nil
        XCTAssertNil(weakOwner)
        withExtendedLifetime(controller) {}
    }

    func testRestoredUnsavedEditReopensAtItsSavedCursorPosition() async throws {
        let prepared = try await makeRecoveryNote(failDestination: true)
        let id = prepared.note.id
        let coordinator = WindowCoordinator(store: prepared.store)
        coordinator.open(prepared.note, focus: true)
        let editor = try XCTUnwrap(coordinator.windows[id]?.editor)
        editor.textView.string = "line one\nline two"
        editor.capture()
        editor.textView.setSelectedRange(NSRange(location: 12, length: 0))
        do { try await editor.flush(); XCTFail("The save must fail") } catch {}
        let position = editor.editorPosition
        coordinator.perform(.hide)
        let retainedValue = await prepared.store.retainedBuffer(id)
        let retained = try XCTUnwrap(retainedValue)

        let matching = WindowCoordinator(store: prepared.store)
        defer { matching.perform(.hide) }
        matching.adoptRetainedEdits([id: retained])
        matching.metadata.notes[id] = NoteWindowMetadata(isOpen: true)
        matching.metadata.notes[id]?.editorPosition = position
        matching.open(prepared.note, focus: true)
        XCTAssertEqual(matching.windows[id]?.editor.textView.selectedRange(), NSRange(location: 12, length: 0))

        let stale = WindowCoordinator(store: prepared.store)
        defer { stale.perform(.hide) }
        stale.adoptRetainedEdits([id: retained])
        stale.metadata.notes[id] = NoteWindowMetadata(isOpen: true)
        stale.metadata.notes[id]?.editorPosition = EditorPosition(selections: [.init(location: 12, length: 0)], scrollX: 0, scrollY: 0,
            hasActiveCaret: true, fileModifiedAt: position.fileModifiedAt, unsavedRevision: EditRevision(rawValue: 99))
        stale.open(prepared.note, focus: true)
        XCTAssertEqual(stale.windows[id]?.editor.textView.selectedRange(), NSRange(location: 0, length: 0),
                       "A position from another edit must not be applied to this text")
    }

    func testRepeatedCloseRequestsRunOneFlushAndNotifyOnce() async throws {
        let prepared = try await makeRecoveryNote()
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        let id = prepared.note.id
        coordinator.open(prepared.note, focus: false)
        var openStateChanges = 0
        coordinator.openStateChanged = { openStateChanges += 1 }

        coordinator.closeNote(id)
        coordinator.closeNote(id)
        XCTAssertTrue(coordinator.closing.contains(id))
        for _ in 0..<1000 where !coordinator.closing.isEmpty { await Task.yield() }
        for _ in 0..<100 { await Task.yield() }

        XCTAssertNil(coordinator.windows[id])
        XCTAssertTrue(coordinator.closing.isEmpty)
        XCTAssertEqual(openStateChanges, 1)
    }

    func testExternalConflictKeepsLocalDraftAndReportsOriginalAndRecoveryURLs() async throws {
        let prepared = try await makeRecoveryNote()
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        coordinator.open(prepared.note, focus: false)
        let editor = try XCTUnwrap(coordinator.windows[prepared.note.id]?.editor)
        let localDraft = "local recovery draft"
        editor.textView.string = localDraft
        editor.capture()
        try await waitForPending(prepared.store, id: prepared.note.id)

        let externalText = "external disk version"
        try Data(externalText.utf8).write(to: prepared.note.fileURL, options: .atomic)
        try await prepared.store.reconcile(collectionToken: prepared.collectionToken)

        let notices = await prepared.store.recoveryNotices()
        let notice = try XCTUnwrap(notices.first)
        let original = try await prepared.store.read(prepared.note.id, collectionToken: prepared.collectionToken)

        XCTAssertEqual(editor.textView.string, localDraft)
        XCTAssertEqual(original.text, externalText)
        XCTAssertEqual(notice.originalURL, prepared.note.fileURL)
        XCTAssertFalse(notice.originalMissing)
        XCTAssertEqual(try Data(contentsOf: notice.recoveryURL), Data(localDraft.utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: notice.originalURL.path))
    }

    func testRecoveryViewerShowsSelectableReadOnlyTextAndAccessibleActions() throws {
        let fixture = try TestFixture()
        let originalURL = URL(fileURLWithPath: "/Volumes/Offline Notes/original.txt")
        let recoveryRecord = RecoveryRecord(
            id: UUID(), noteID: NoteID(), collectionToken: CollectionToken(), originalURL: originalURL,
            baseRevision: nil, editRevision: EditRevision(rawValue: 1), text: "recovery https://example.com text",
            createdAt: fixture.clock.now(), reason: .saveFailure
        )
        let viewer = RecoveryWindowController(record: RetainedEditSummary(recoveryRecord))
        let window = try XCTUnwrap(viewer.window)
        let root = try XCTUnwrap(window.contentView as? NSStackView)
        let scrollView = try XCTUnwrap(root.arrangedSubviews.compactMap { $0 as? NSScrollView }.first)

        XCTAssertTrue(scrollView.documentView === viewer.textView)
        XCTAssertEqual(viewer.textView.string, recoveryRecord.text)
        XCTAssertFalse(viewer.textView.isEditable)
        XCTAssertTrue(viewer.textView.isSelectable)
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertFalse(window.isReleasedWhenClosed)
        XCTAssertEqual(viewer.exportButton.title, "Export")
        XCTAssertTrue(viewer.status.stringValue.contains(originalURL.path))
        XCTAssertTrue(viewer.status.stringValue.contains("local recovery journal"))
        var opened: [URL] = []
        viewer.textView.openURL = { opened.append($0) }
        let range = (viewer.textView.string as NSString).range(of: "https://example.com")
        viewer.textView.setSelectedRange(range)
        XCTAssertTrue(window.makeFirstResponder(viewer.textView))
        XCTAssertTrue(try XCTUnwrap(window.firstResponder).tryToPerform(#selector(PlainTextView.openLink(_:)), with: nil))
        XCTAssertEqual(opened.first?.host, "example.com")
        let action = try XCTUnwrap(viewer.textView.accessibilityCustomActions()?.first {
            $0.name == "Open Link: https://example.com"
        })
        XCTAssertTrue(try XCTUnwrap(action.handler)())
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(viewer.textView.string, recoveryRecord.text)
        XCTAssertFalse(viewer.textView.undoManager?.canUndo == true)
    }

}

@MainActor
private final class AnnouncementCapture { var values: [String] = []; var priorities: [NSAccessibilityPriorityLevel] = [] }

private struct AccessibilityRecoverySetup {
    let prepared: RecoveryPreparedNote
    let editor: NoteEditorController
    let controller: NoteWindowController
    let window: NSWindow
    let announcements: AnnouncementCapture

    func notice(originalMissing: Bool) -> RecoveryNotice {
        RecoveryNotice(originalURL: prepared.note.fileURL,
            recoveryURL: prepared.folder.appendingPathComponent("A01 preserved recovery.txt"),
            originalMissing: originalMissing, recoveryNoteID: NoteID())
    }
}

@MainActor
private func makeAccessibilityRecoverySetup() async throws -> AccessibilityRecoverySetup {
    let prepared = try await makeRecoveryNote(filename: "A01 long filename for narrow recovery controls and off-focus save failure.txt")
    let editor = NoteEditorController(note: prepared.note, store: prepared.store)
    let controller = NoteWindowController(editor: editor)
    let announcements = AnnouncementCapture()
    controller.announcements.deliver = { message, priority in announcements.values.append(message); announcements.priorities.append(priority) }
    let window = try XCTUnwrap(controller.window)
    window.setFrame(NSRect(x: 180, y: 180, width: 375, height: 420), display: true)
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(editor.textView)
    return AccessibilityRecoverySetup(prepared: prepared, editor: editor, controller: controller,
        window: window, announcements: announcements)
}

private func waitForPending(_ store: NoteStore, id: NoteID) async throws {
    for _ in 0..<100 {
        if await store.pending[id] != nil { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("Editor did not submit its draft to the store")
}

extension RecoveryInteractionTests {

    func testRecoveryOwnerReusesClosedWindowAndReleasesWithoutCycle() async throws {
        let prepared = try await makeRecoveryNote()
        let record = RetainedEditSummary(recoveryRecord(prepared))
        let host = TestRecoveryHost(store: prepared.store)
        var owner: RecoveryController? = RecoveryController(host: host)
        weak var weakOwner = owner
        owner?.openRetained(record)
        for _ in 0..<1000 where owner?.recoveryWindows[record.id] == nil { await Task.yield() }
        weak var window = owner?.recoveryWindows[record.id]
        XCTAssertNotNil(window)
        window?.close()
        owner?.openRetained(record)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(window === owner?.recoveryWindows[record.id])
        window?.close()
        owner = nil
        XCTAssertNil(weakOwner)
        // AppKit can keep a closed key window through the close notification.
        for _ in 0..<100 where window != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(window)
    }

    func testDelayedRecoveryOpenCoalescesAndExportOutlivesOwner() async throws {
        let prepared = try await makeRecoveryNote()
        let record = RetainedEditSummary(recoveryRecord(prepared))
        var gate: CheckedContinuation<NoteBackgroundTone?, Never>?
        var loads = 0
        let host = TestRecoveryHost(store: prepared.store)
        let owner = RecoveryController(host: host,
            loadTone: { _ in loads += 1; return await withCheckedContinuation { gate = $0 } })
        owner.openRetained(record)
        while gate == nil { await Task.yield() }
        owner.openRetained(record)
        XCTAssertEqual(loads, 1)
        gate?.resume(returning: .purple)
        for _ in 0..<1000 where owner.recoveryWindows[record.id] == nil { await Task.yield() }
        owner.recoveryWindows[record.id]?.close()

        let exporter = SuspendedRecoveryExport()
        var controller: RecoveryWindowController? = RecoveryWindowController(record: record, exporter: exporter)
        weak var retained = controller
        let target = prepared.fixture.root.appendingPathComponent("export.txt")
        controller?.export(to: target)
        await exporter.waitUntilStarted()
        controller?.close()
        controller = nil
        XCTAssertNotNil(retained)
        await exporter.release()
        for _ in 0..<1000 where retained != nil { await Task.yield() }
        XCTAssertNil(retained)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), record.text)
    }

    func testTrashingOriginalRemovesItsNotice() async throws {
        let prepared = try await makeRecoveryNote()
        let host = TestRecoveryHost(store: prepared.store)
        host.folder = FolderSelection(url: prepared.folder, collectionToken: prepared.collectionToken,
            notes: [prepared.note], recoveryDiagnostics: [])
        host.folderState.apply(.changed(prepared.note))
        let owner = RecoveryController(host: host)
        let notice = RecoveryNotice(originalURL: prepared.note.fileURL,
            recoveryURL: prepared.folder.appendingPathComponent("Recovery.txt"), originalMissing: false,
            recoveryNoteID: NoteID(), sourceNoteID: prepared.note.id)
        owner.recoveryNotices[notice.recoveryURL] = notice
        owner.deleteNotes([prepared.note])
        for _ in 0..<300 where host.messages.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(owner.recoveryNotices.isEmpty, host.messages.joined())
        let stack = NSStackView()
        owner.render(in: stack, height: nil)
        XCTAssertTrue(stack.arrangedSubviews.isEmpty)
    }

    func testProjectDropsNoticeTheStoreDroppedAndClearsItsBanner() async throws {
        let prepared = try await makeRecoveryNote()
        let host = TestRecoveryHost(store: prepared.store)
        host.folderState.apply(.changed(prepared.note))
        let coordinator = WindowCoordinator(store: prepared.store, folderState: host.folderState)
        host.windows = coordinator
        let owner = RecoveryController(host: host)
        coordinator.open(prepared.note, focus: false)
        let window = try XCTUnwrap(coordinator.windows[prepared.note.id])
        defer { window.window?.orderOut(nil) }
        let notice = RecoveryNotice(originalURL: prepared.note.fileURL,
            recoveryURL: prepared.folder.appendingPathComponent("A.txt"), originalMissing: false,
            recoveryNoteID: prepared.note.id, sourceNoteID: prepared.note.id)
        owner.project([notice])
        XCTAssertEqual(window.recoveryNotice, notice)
        owner.project([])
        XCTAssertTrue(owner.recoveryNotices.isEmpty)
        XCTAssertNil(window.recoveryNotice, "A dropped notice must clear the window banner")
    }

    func testProjectAnnouncesNewNoticeOnlyOnce() async throws {
        let prepared = try await makeRecoveryNote()
        let host = TestRecoveryHost(store: prepared.store)
        host.folderState.apply(.changed(prepared.note))
        let owner = RecoveryController(host: host)
        var spoken: [String] = []
        owner.announcements.deliver = { message, _ in spoken.append(message) }
        let notice = RecoveryNotice(originalURL: prepared.note.fileURL,
            recoveryURL: prepared.folder.appendingPathComponent("A.txt"), originalMissing: false,
            recoveryNoteID: NoteID(), sourceNoteID: prepared.note.id)
        owner.project([notice])
        XCTAssertEqual(spoken.count, 1, "A new notice is announced")
        owner.project([notice])
        XCTAssertEqual(spoken.count, 1, "An unchanged notice is not announced again")
        let another = RecoveryNotice(originalURL: notice.originalURL,
            recoveryURL: prepared.folder.appendingPathComponent("B.txt"), originalMissing: false,
            recoveryNoteID: NoteID(), sourceNoteID: prepared.note.id)
        owner.project([notice, another])
        XCTAssertEqual(spoken.count, 2, "A new notice is announced")
    }

    func testProjectSubmitsWindowStateOncePerProjection() async throws {
        let prepared = try await makeRecoveryNote()
        let host = TestRecoveryHost(store: prepared.store)
        host.folderState.apply(.changed(prepared.note))
        let owner = RecoveryController(host: host)
        let notices = (0..<3).map { index in
            RecoveryNotice(originalURL: prepared.note.fileURL,
                recoveryURL: prepared.folder.appendingPathComponent("N\(index).txt"), originalMissing: false,
                recoveryNoteID: NoteID(), sourceNoteID: prepared.note.id)
        }
        owner.project(notices)
        XCTAssertEqual(host.persistCount, 1)
        owner.project(Array(notices.prefix(1)))
        XCTAssertEqual(host.persistCount, 2)
    }

    func testPruneDropsNoticesWhoseNotesAreGone() async throws {
        let prepared = try await makeRecoveryNote()
        let host = TestRecoveryHost(store: prepared.store)
        host.folderState.apply(.changed(prepared.note))
        let owner = RecoveryController(host: host)
        let live = RecoveryNotice(originalURL: prepared.note.fileURL, recoveryURL: prepared.folder.appendingPathComponent("A.txt"),
            originalMissing: false, recoveryNoteID: NoteID(), sourceNoteID: prepared.note.id)
        let stale = RecoveryNotice(originalURL: prepared.folder.appendingPathComponent("Gone.txt"),
            recoveryURL: prepared.folder.appendingPathComponent("B.txt"), originalMissing: false,
            recoveryNoteID: NoteID(), sourceNoteID: NoteID())
        owner.recoveryNotices = [live.recoveryURL: live, stale.recoveryURL: stale]
        owner.pruneNotices()
        XCTAssertEqual(Array(owner.recoveryNotices.values), [live])
    }

    func testFooterShowsOneMessagePerNoteAndRevealsItsCard() async throws {
        let prepared = try await makeRecoveryNote()
        let host = TestRecoveryHost(store: prepared.store)
        let owner = RecoveryController(host: host)
        let source = NoteID()
        let original = prepared.folder.appendingPathComponent("Original.txt")
        for name in ["A.txt", "B.txt"] {
            let notice = RecoveryNotice(originalURL: original, recoveryURL: prepared.folder.appendingPathComponent(name),
                originalMissing: false, recoveryNoteID: prepared.note.id, sourceNoteID: source)
            owner.recoveryNotices[notice.recoveryURL] = notice
        }
        let stack = NSStackView()
        owner.render(in: stack, height: nil)
        XCTAssertFalse(stack.arrangedSubviews.contains { $0 is NSButton })
        let messages = stack.arrangedSubviews.compactMap { $0 as? FooterMessage }
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.toolTip, PathIsolation.isolate(original.path))
        messages.first?.press()
        XCTAssertEqual(host.revealed, [source])
    }

    func testFinishedRecoveryShowsNoProblemOnCardOrFooter() async throws {
        let prepared = try await makeRecoveryNote()
        let host = TestRecoveryHost(store: prepared.store)
        host.folderState.apply(.changed(prepared.note))
        let owner = RecoveryController(host: host)
        let notice = RecoveryNotice(originalURL: prepared.folder.appendingPathComponent("Original.txt"),
            recoveryURL: prepared.folder.appendingPathComponent("R.txt"), originalMissing: true,
            recoveryNoteID: NoteID(), sourceNoteID: prepared.note.id)
        owner.recoveryNotices[notice.recoveryURL] = notice
        XCTAssertNil(owner.cardIssue(for: prepared.note.id), "The local text is already its own note")
        let stack = NSStackView()
        owner.render(in: stack, height: nil)
        XCTAssertTrue(stack.arrangedSubviews.isEmpty, "A listed note's recovery is not a footer message")
    }

    func testFooterMessageWithLongFileNameWrapsInsteadOfWideningTheWindow() async throws {
        let prepared = try await makeRecoveryNote()
        let owner = RecoveryController(host: TestRecoveryHost(store: prepared.store))
        let original = prepared.folder.appendingPathComponent(
            "recovery-source-with-a-deliberately-long-filename-for-layout-checks-and-no-spaces-at-all.txt")
        let notice = RecoveryNotice(originalURL: original, recoveryURL: prepared.folder.appendingPathComponent("R.txt"),
            originalMissing: false, recoveryNoteID: prepared.note.id, sourceNoteID: NoteID())
        owner.recoveryNotices[notice.recoveryURL] = notice
        let list = ListWindowController()
        defer { list.window?.orderOut(nil) }
        list.present(focusing: nil, refresh: {})
        let window = try XCTUnwrap(list.window)
        list.render(owner)
        var frame = window.frame
        frame.size.width = window.minSize.width
        window.setFrame(frame, display: true)
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.frame.width, window.minSize.width, accuracy: 0.5, "The footer message must not widen the window")
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        let message = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? FooterMessage }.first)
        let oneLine = message.font.map { NSLayoutManager().defaultLineHeight(for: $0) } ?? 16
        XCTAssertGreaterThan(message.frame.height, oneLine * 1.5, "The long file name should wrap onto more lines")
    }

}

private final class Flag: Sendable {
    private let state: Mutex<Bool>
    init(_ value: Bool) { state = Mutex(value) }
    var value: Bool { state.withLock { $0 } }
    func set(_ value: Bool) { state.withLock { $0 = value } }
}

/// A custom-path note whose draft, at revision 50, waits in the store with no editor.
@MainActor
private final class ClosedDraft {
    let fixture: TestFixture
    let store: NoteStore
    let coordinator: WindowCoordinator
    let file: URL
    let note: NoteSnapshot
    /// The file cannot be written.
    let failing = Flag(true)

    init() async throws {
        let fixture = try TestFixture()
        self.fixture = fixture
        let denied = Flag(false), failing = failing
        let folder = fixture.root.appendingPathComponent("Custom", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Closed.txt")
        self.file = file
        try Data("original".utf8).write(to: file)
        let hooks = FolderAccessHooks(bookmark: { Data($0.path.utf8) }, resolve: { data in
            let url = URL(fileURLWithPath: String(decoding: data, as: UTF8.self))
            if url == file, denied.value { throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError) }
            return (url, false)
        }, start: { _ in true }, stop: { _ in })
        func makeStore() throws -> NoteStore {
            try NoteStore(support: fixture.root, timing: StoreTiming(saveDebounce: .seconds(3600)), fault: {
                if $0 == .destination, failing.value { throw NoteOperationError.permissionDenied }
            }, folderAccessHooks: hooks)
        }
        let first = try makeStore()
        let selection = try await first.openSelectedFolder()
        let registered = try await first.registerFile(file, collectionToken: selection.collectionToken)
        _ = await first.submit(EditSnapshot(id: registered.id, collectionToken: selection.collectionToken, revision: EditRevision(rawValue: 50),
            baseRevision: registered.fileRevision, text: "closed draft", locationRevision: registered.locationRevision))
        denied.set(true)
        store = try makeStore()
        let reopened = try await store.openSelectedFolder()
        note = try XCTUnwrap(reopened.notes.first { $0.id == registered.id })
        coordinator = WindowCoordinator(store: store)
        let snapshot = await store.collectionReadSnapshot()
        coordinator.folderState.replace(with: snapshot.notes)
        coordinator.adoptRetainedEdits(snapshot.retainedEdits)
        denied.set(false)
    }

    func renewAccess() async throws {
        _ = try? await LocationWorkflow(notes: store).renewAccess(note, at: file)
        coordinator.folderState.replace(with: await store.records)
    }

    func open() async throws -> NoteEditorController {
        await coordinator.openVerified(try XCTUnwrap(coordinator.notes[note.id]), focus: false)
        return try XCTUnwrap(coordinator.windows[note.id]?.editor)
    }
}

extension RecoveryInteractionTests {
    func testTypingAfterClosedDraftBecameARecoveryNoteIsSaved() async throws {
        let closed = try await ClosedDraft()
        defer { closed.coordinator.perform(.hide) }
        XCTAssertNotEqual(closed.note.availability, .available)
        try Data("outside edit".utf8).write(to: closed.file)
        closed.failing.set(false)
        try await closed.renewAccess()
        let pending = await closed.store.pending[closed.note.id]
        XCTAssertNil(pending, "The conflict moves the draft to a recovery note")
        XCTAssertEqual(closed.coordinator.notes[closed.note.id]?.editRevision, EditRevision(rawValue: 50))

        let editor = try await closed.open()
        XCTAssertEqual(editor.textView.string, "outside edit")
        editor.textView.string = "typed after the conflict"
        editor.capture()
        try await editor.flush()
        XCTAssertEqual(try String(contentsOf: closed.file, encoding: .utf8), "typed after the conflict")
    }

    func testDraftOpensAfterTheSaveOfARenewalFailed() async throws {
        let closed = try await ClosedDraft()
        defer { closed.coordinator.perform(.hide) }
        try await closed.renewAccess()
        let pending = await closed.store.pending[closed.note.id]
        XCTAssertEqual(pending?.revision, EditRevision(rawValue: 50))

        let editor = try await closed.open()
        XCTAssertEqual(editor.textView.string, "closed draft")
        closed.failing.set(false)
        editor.textView.string = "closed draft and more"
        editor.capture()
        try await editor.flush()
        XCTAssertEqual(try String(contentsOf: closed.file, encoding: .utf8), "closed draft and more")
    }

    func testDraftOpensRightAfterItsMoveWasRetried() async throws {
        let fixture = try TestFixture()
        let failing = Flag(false)
        let hooks = FolderAccessHooks(bookmark: { Data($0.path.utf8) },
            resolve: { (URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)), false) }, start: { _ in true }, stop: { _ in })
        let store = try NoteStore(support: fixture.root, timing: StoreTiming(saveDebounce: .seconds(3600)), fault: {
            if $0 == .moveCatalog, failing.value { throw NoteOperationError.permissionDenied }
        }, folderAccessHooks: hooks)
        let selection = try await store.openSelectedFolder()
        let note = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
        let folder = fixture.root.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent("Moved.txt")
        failing.set(true)
        let interrupted = await store.moveNote(note.id, to: target, collectionToken: note.collectionToken,
            locationRevision: note.locationRevision, editRevision: nil)
        guard case let .interrupted(operation) = interrupted.outcome else { return XCTFail("Expected interruption") }
        _ = await store.submit(EditSnapshot(id: note.id, collectionToken: note.collectionToken, revision: EditRevision(rawValue: 9),
            baseRevision: note.fileRevision, text: "closed draft", locationRevision: note.locationRevision))
        let coordinator = WindowCoordinator(store: store)
        defer { coordinator.perform(.hide) }
        coordinator.adoptRetainedEdits(await store.retainedEdits())
        failing.set(false)
        guard case .moved = try await store.retryLocationOperation(operation).outcome else { return XCTFail("Retry failed") }
        coordinator.folderState.replace(with: await store.records)

        await coordinator.openVerified(try XCTUnwrap(coordinator.notes[note.id]), focus: false)
        let editor = try XCTUnwrap(coordinator.windows[note.id]?.editor)
        XCTAssertEqual(editor.textView.string, "closed draft")
        try await editor.flush()
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "closed draft")
    }

    func testStoreRefusesTextBelowItsRevisionAndTheEditorKeepsIt() async throws {
        let prepared = try await makeRecoveryNote()
        _ = await prepared.store.save(EditSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken,
            revision: EditRevision(rawValue: 5), baseRevision: prepared.note.fileRevision, text: "saved"))
        let editor = NoteEditorController(note: prepared.note, store: prepared.store)
        var failures = 0
        editor.statusChanged = { if case .failed = $0 { failures += 1 } }
        editor.textView.string = "typed below the store's revision"
        editor.capture()
        do { try await editor.flush(); XCTFail("The store does not hold this text, so the note must not close") }
        catch { XCTAssertEqual(error as? NoteOperationError, .conflict) }
        XCTAssertGreaterThan(failures, 0)
        XCTAssertTrue(editor.state.hasUnsavedEdits)
        let status = await prepared.store.submit(EditSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken,
            revision: EditRevision(rawValue: 5), baseRevision: prepared.note.fileRevision, text: "saved"))
        XCTAssertEqual(status, .saved(EditRevision(rawValue: 5)), "A repeated delivery is not an error")
    }

    func testMoveToACoarseDateDiskIsNoExternalChange() async throws {
        for outsideEdit in [false, true] {
            let fixture = try TestFixture()
            let folder = fixture.root.appendingPathComponent("Destination", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent("Moved.txt")
            let hooks = FolderAccessHooks(bookmark: { Data($0.path.utf8) },
                resolve: { (URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)), false) }, start: { _ in true }, stop: { _ in })
            let store = try NoteStore(support: fixture.root, fault: {
                guard $0 == .moveCatalog else { return }
                if outsideEdit { try Data("outside edit".utf8).write(to: target) }
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: target.path)
            }, folderAccessHooks: hooks)
            let selection = try await store.openSelectedFolder()
            try Data("text to keep".utf8).write(to: selection.url.appendingPathComponent("Source.txt"))
            try await store.reconcile(collectionToken: selection.collectionToken)
            let found = await store.records.values.first
            let note = try XCTUnwrap(found)
            let coordinator = WindowCoordinator(store: store)
            coordinator.folderState.apply(.changed(note))
            coordinator.acceptFileObservations([note])
            let position = EditorPosition(selections: [.init(location: 4, length: 0)], scrollX: 0, scrollY: 0,
                hasActiveCaret: true, fileModifiedAt: note.fileRevision?.modifiedAt)
            coordinator.metadata.notes[note.id]?.editorPosition = position
            var events = await store.events().makeAsyncIterator()
            guard case .moved = await store.moveNote(note.id, to: target, collectionToken: note.collectionToken,
                locationRevision: note.locationRevision, editRevision: nil).outcome else { return XCTFail("Move failed") }
            try await store.reconcile(collectionToken: note.collectionToken)
            await store.emit(.failed(nil, .cancelled))
            while let event = await events.next() {
                if case .failed(nil, .cancelled) = event { break }
                if case let .changed(changed) = event {
                    coordinator.folderState.apply(event)
                    coordinator.acceptFileObservations([changed])
                }
            }
            let current = await store.records[note.id]
            coordinator.acceptFileObservations([try XCTUnwrap(current)])
            let metadata = try XCTUnwrap(coordinator.metadata.notes[note.id])
            XCTAssertEqual(metadata.externalChangeNoticeAt != nil, outsideEdit, "outsideEdit=\(outsideEdit)")
            XCTAssertEqual(metadata.editorPosition?.selections, outsideEdit ? [] : position.selections)
            XCTAssertEqual(metadata.editorPosition?.fileModifiedAt, current?.fileRevision?.modifiedAt)
        }
    }

    private func footerMessages(_ owner: RecoveryController) -> [FooterMessage] {
        let stack = NSStackView()
        owner.render(in: stack, height: nil)
        return stack.arrangedSubviews.compactMap { $0 as? FooterMessage }
    }

    func testEveryDetachedDraftIsListedAndOpensItsOwnText() async throws {
        let prepared = try await makeRecoveryNote()
        for (index, text) in ["first draft", "second draft"].enumerated() {
            try await prepared.store.recovery.retain(RecoveryRecord(id: UUID(), noteID: prepared.note.id, collectionToken: prepared.collectionToken,
                originalURL: prepared.note.fileURL, baseRevision: nil, editRevision: EditRevision(rawValue: 1), text: text,
                createdAt: Date(timeIntervalSince1970: Double(index)), reason: .saveFailure))
        }
        // The note is linked to a file again, or its Trash was emptied and it has no row.
        for listed in [true, false] {
            let host = TestRecoveryHost(store: prepared.store)
            if listed { host.folderState.apply(.changed(prepared.note)) }
            let owner = RecoveryController(host: host)
            defer { owner.recoveryWindows.values.forEach { $0.close() } }
            owner.retainedEdits = await prepared.store.retainedRecovery().edits
            let messages = footerMessages(owner)
            XCTAssertEqual(messages.count, 2, "listed=\(listed)")
            messages.forEach { $0.press() }
            try await waitUntil { owner.recoveryWindows.count == 2 }
            XCTAssertEqual(Set(owner.recoveryWindows.values.map(\.textView.string)), ["first draft", "second draft"])
            if listed { XCTAssertNil(owner.cardIssue(for: prepared.note.id), "The original is available") }
        }
    }

    func testDiscardDeletesOnlyTheShownDetachedDraft() async throws {
        let prepared = try await makeRecoveryNote(failDestination: true)
        for text in ["keep", "discard"] {
            try await prepared.store.recovery.retain(RecoveryRecord(id: UUID(), noteID: prepared.note.id, collectionToken: prepared.collectionToken,
                originalURL: prepared.note.fileURL, baseRevision: nil, editRevision: EditRevision(rawValue: 1), text: text,
                createdAt: .distantPast, reason: .saveFailure))
        }
        _ = await prepared.store.save(EditSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken,
            revision: EditRevision(rawValue: 1), baseRevision: prepared.note.fileRevision, text: "live"))
        let host = TestRecoveryHost(store: prepared.store)
        host.folderState.apply(.changed(prepared.note))
        let owner = RecoveryController(host: host)
        owner.retainedEdits = await prepared.store.retainedRecovery().edits
        for record in owner.retainedEdits { owner.openRetained(record) }
        try await waitUntil { owner.recoveryWindows.count == 3 }
        let windows = Array(owner.recoveryWindows.values)
        defer { windows.forEach { $0.close() } }
        let live = try XCTUnwrap(windows.first { $0.textView.string == "live" })
        XCTAssertTrue(live.discardButton.isHidden, "The note itself discards its live draft")
        let edits = owner.retainedEdits
        let record = try XCTUnwrap(edits.first { $0.text == "live" })
        do { try await prepared.store.discardRetainedEdit(record); XCTFail("A live draft must stay") }
        catch { XCTAssertEqual(error as? NoteOperationError, .conflict) }

        let shown = try XCTUnwrap(windows.first { $0.textView.string == "discard" })
        XCTAssertFalse(shown.discardButton.isHidden)
        await shown.discardText(try XCTUnwrap(edits.first { $0.text == "discard" }))
        XCTAssertEqual(shown.window?.isVisible, false)
        XCTAssertEqual(Set(owner.retainedEdits.map(\.text)), ["keep", "live"])
        XCTAssertEqual(footerMessages(owner).count, 1)
        let stored = await prepared.store.recovery.load().records.map(\.text)
        XCTAssertEqual(Set(stored), ["keep", "live"])
    }

    func testRemoveFromListAsksBeforeItDeletesADraftAndKeepsDetachedText() async throws {
        let closed = try await ClosedDraft()
        try await closed.store.recovery.retain(RecoveryRecord(id: UUID(), noteID: closed.note.id, collectionToken: closed.note.collectionToken,
            originalURL: closed.file, baseRevision: nil, editRevision: EditRevision(rawValue: 1), text: "detached",
            createdAt: .distantPast, reason: .saveFailure))
        let host = RemovalHost(store: closed.store, folderState: closed.coordinator.folderState, folder: FolderSelection(url: closed.fixture.root,
            collectionToken: closed.note.collectionToken, notes: [closed.note], recoveryDiagnostics: []))
        let actions = NoteFileActions(discovery: NoteListController())
        actions.host = host
        var asked = 0, answer = false
        actions.confirmRemoval = { asked += 1; return answer }

        actions.removeUnavailable(closed.note)
        try await waitUntil { asked == 1 }
        try await Task.sleep(for: .milliseconds(50))
        let kept = await closed.store.pending[closed.note.id]?.text
        XCTAssertEqual(kept, "closed draft")

        answer = true
        actions.removeUnavailable(closed.note)
        try await waitUntil { host.adopted != nil }
        XCTAssertEqual(asked, 2)
        let removed = await closed.store.records[closed.note.id]
        XCTAssertNil(removed)
        XCTAssertEqual(host.adopted?.map(\.text), ["detached"])
    }

    func testDraftOfAListedNoteStaysOnItsCard() async throws {
        let prepared = try await makeRecoveryNote(failDestination: true)
        _ = await prepared.store.save(EditSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken,
            revision: EditRevision(rawValue: 1), baseRevision: prepared.note.fileRevision, text: "waiting"))
        let host = TestRecoveryHost(store: prepared.store)
        host.folderState.apply(.changed(prepared.note))
        let owner = RecoveryController(host: host)
        owner.retainedEdits = await prepared.store.retainedRecovery().edits
        XCTAssertNotNil(owner.retainedEdit(for: prepared.note.id))
        XCTAssertTrue(footerMessages(owner).isEmpty, "The note itself still saves or discards this text")
    }

    func testTextDetachedByExternalTrashRefreshesTheRecoveryList() async throws {
        let prepared = try await makeRecoveryNote()
        let coordinator = WindowCoordinator(store: prepared.store)
        var refreshed: [String] = []
        coordinator.notesChanged = { Task { refreshed = await prepared.store.retainedRecovery().edits.map(\.text) } }
        coordinator.open(prepared.note, focus: false)
        let editor = try XCTUnwrap(coordinator.windows[prepared.note.id]?.editor)
        editor.textView.string = "typed before Trash"
        editor.capture()
        coordinator.folderState.apply(.changed(NoteSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken,
            fileURL: prepared.note.fileURL, fileRevision: prepared.note.fileRevision, text: "", availability: .trashed)))
        coordinator.acceptFileObservations([try XCTUnwrap(coordinator.notes[prepared.note.id])])
        try await waitUntil { refreshed == ["typed before Trash"] }
        XCTAssertNil(coordinator.windows[prepared.note.id])
    }

    // MARK: Text that the store did not accept

    private func edit(_ prepared: RecoveryPreparedNote, _ revision: UInt64, _ text: String) -> EditSnapshot {
        EditSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken, revision: EditRevision(rawValue: revision),
            baseRevision: prepared.note.fileRevision, text: text, locationRevision: prepared.note.locationRevision)
    }
    /// Types until the editor's revision is `revision`.
    private func type(_ text: String, upTo revision: UInt64, in editor: NoteEditorController) async throws {
        while editor.state.currentRevision.rawValue < revision {
            editor.textView.string = "\(text) \(editor.state.currentRevision.rawValue + 1)"
            editor.capture()
        }
        try await waitUntil { editor.queuedDeliveryCount == 0 }
    }
    private func assertConflict(_ message: String, _ body: () async throws -> Void) async {
        do { try await body(); XCTFail(message) }
        catch { XCTAssertEqual(error as? NoteOperationError, .conflict, message) }
    }

    func testStoreRefusesDifferentTextAtItsRevision() async throws {
        let saved = try await makeRecoveryNote()
        try Data("one\r\ntwo".utf8).write(to: saved.note.fileURL)
        try await saved.store.reconcile(collectionToken: saved.collectionToken)
        let disk = await saved.store.records[saved.note.id]
        let first = EditSnapshot(id: saved.note.id, collectionToken: saved.collectionToken, revision: EditRevision(rawValue: 5),
            baseRevision: disk?.fileRevision, text: "one\nsaved")
        guard case .saved = await saved.store.save(first) else { return XCTFail("Save failed") }
        let repeated = await saved.store.submit(first)
        XCTAssertEqual(repeated, .saved(first.revision), "The file has other line endings, but this text is saved")
        try await saved.store.finishWriting(first)
        let other = await saved.store.submit(edit(saved, 5, "other"))
        XCTAssertEqual(other, .failed(first.revision, .conflict, journaled: false))
        await assertConflict("Only the editor holds this text") { try await saved.store.finishWriting(self.edit(saved, 5, "other")) }

        let failing = try await makeRecoveryNote(failDestination: true)
        _ = await failing.store.submit(edit(failing, 5, "draft"))
        let replaced = await failing.store.submit(edit(failing, 5, "other"))
        XCTAssertEqual(replaced, .failed(first.revision, .conflict, journaled: false))
        await assertConflict("The store holds another draft") { try await failing.store.finishWriting(self.edit(failing, 5, "other")) }
        try await failing.store.finishWriting(edit(failing, 5, "draft"))
        let pending = await failing.store.pending[failing.note.id]?.text
        XCTAssertEqual(pending, "draft")
        let journals = await failing.store.recovery.load().records.map(\.text)
        XCTAssertEqual(journals, ["draft"])
    }

    func testDetachingTextKeepsAnotherDraftWithTheSameRevision() async throws {
        let prepared = try await makeRecoveryNote()
        func record(_ text: String) -> RecoveryRecord {
            RecoveryRecord(id: UUID(), noteID: prepared.note.id, collectionToken: prepared.collectionToken, originalURL: prepared.note.fileURL,
                baseRevision: nil, editRevision: EditRevision(rawValue: 5), text: text, createdAt: Date(), reason: .saveFailure)
        }
        let recovery = await prepared.store.recovery
        try recovery.persist(record("draft"))
        try recovery.detach(record("typed"))
        XCTAssertEqual(Set(recovery.load().records.map(\.text)), ["draft", "typed"])
    }

    func testStoreDoesNotTakeTheDecomposedFormForTheTextThatItHolds() async throws {
        let composed = "caf\u{e9}", decomposed = "cafe\u{301}"
        let saved = try await makeRecoveryNote()
        guard case .saved = await saved.store.save(edit(saved, 5, composed)) else { return XCTFail("Save failed") }
        let other = await saved.store.submit(edit(saved, 5, decomposed))
        XCTAssertEqual(other, .failed(EditRevision(rawValue: 5), .conflict, journaled: false))

        let failing = try await makeRecoveryNote(failDestination: true)
        _ = await failing.store.submit(edit(failing, 5, composed))
        let target = failing.fixture.root.appendingPathComponent("export.txt")
        try await failing.store.exportText(failing.note.id, text: decomposed, to: target)
        XCTAssertEqual(try Data(contentsOf: target), Data(decomposed.utf8))
        let pending = await failing.store.pending[failing.note.id]
        XCTAssertEqual(pending.map { Data($0.text.utf8) }, Data(composed.utf8), "The exported file does not hold the pending text")
        let recovery = await failing.store.recovery
        try recovery.detach(RecoveryRecord(id: UUID(), noteID: failing.note.id, collectionToken: failing.collectionToken,
            originalURL: failing.note.fileURL, baseRevision: nil, editRevision: EditRevision(rawValue: 5), text: decomposed,
            createdAt: Date(), reason: .saveFailure))
        XCTAssertEqual(Set(recovery.load().records.map { Data($0.text.utf8) }), [Data(composed.utf8), Data(decomposed.utf8)])
    }

    func testRefusedTextStaysInTheEditorAtEveryExit() async throws {
        let prepared = try await makeRecoveryNote()
        _ = await prepared.store.save(edit(prepared, 5, "saved"))
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        coordinator.open(prepared.note, focus: false)
        let editor = try XCTUnwrap(coordinator.windows[prepared.note.id]?.editor)
        try await type("typed", upTo: 5, in: editor)

        await assertConflict("Quit") { try await coordinator.flushForQuit() }
        await assertConflict("Close") { try await editor.flush() }
        editor.receive(.saved(EditRevision(rawValue: 5)))
        XCTAssertTrue(editor.state.hasUnsavedEdits, "The store saved other text at this revision")
        let target = prepared.fixture.root.appendingPathComponent("target.txt")
        try Data("another file".utf8).write(to: target)
        try FileManager.default.removeItem(at: prepared.note.fileURL)
        let file = try await prepared.store.acquireFile(target)
        await assertConflict("Locate File") { _ = try await editor.relink(file: file) }
        XCTAssertEqual(editor.textView.string, "typed 5")

        editor.textView.string = "typed 6"
        editor.capture()
        try await coordinator.flushForQuit()
    }

    func testExportAndCloseWithoutSavingActOnTheRefusedText() async throws {
        let prepared = try await makeRecoveryNote(failDestination: true)
        _ = await prepared.store.submit(edit(prepared, 5, "draft"))
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        coordinator.open(prepared.note, focus: false)
        let editor = try XCTUnwrap(coordinator.windows[prepared.note.id]?.editor)
        try await type("typed", upTo: 5, in: editor)
        let target = prepared.fixture.root.appendingPathComponent("export.txt")
        try await editor.export(to: target)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "typed 5", "Export writes the displayed text")
        coordinator.closeWithoutSaving(prepared.note.id)
        try await waitUntil { coordinator.windows[prepared.note.id] == nil }
        let pending = await prepared.store.pending[prepared.note.id]?.text
        XCTAssertEqual(pending, "draft", "The user discarded only the text of the window")
        let journals = await prepared.store.recovery.load().records.map(\.text)
        XCTAssertEqual(journals, ["draft"])
    }

    func testReconcileConflictAfterAcceptedTextDoesNotBlockCloseOrQuit() async throws {
        let changing = Flag(false)
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, timing: StoreTiming(saveDebounce: .seconds(3600)), readBody: { url in
            let data = try Data(contentsOf: url)
            // Another app replaces this file during every scan.
            if changing.value, url.lastPathComponent == "Other.txt" { try data.write(to: url, options: .atomic) }
            return data
        })
        let selection = try await store.openSelectedFolder()
        for name in ["Note.txt", "Other.txt"] { try Data("original".utf8).write(to: selection.url.appendingPathComponent(name)) }
        try await store.reconcile(collectionToken: selection.collectionToken)
        let found = await store.records.values.first { $0.fileURL.lastPathComponent == "Note.txt" }
        let note = try XCTUnwrap(found)
        let editor = NoteEditorController(note: note, store: store)
        var failures: [NoteOperationError] = []
        editor.statusChanged = { if case let .failed(_, error, _) = $0 { failures.append(error) } }
        try await store.setWriting(true, for: note.id)
        changing.set(true)
        try Data("changed".utf8).write(to: selection.url.appendingPathComponent("Other.txt"))
        editor.textView.string = "typed"
        editor.capture()
        try await waitUntil { !failures.isEmpty }
        XCTAssertEqual(failures, [.conflict])
        changing.set(false)
        try await editor.deliverForQuit()
        try await editor.flush()
        XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), "typed")
    }

    func testOpenCleanEditorContinuesAboveAReplayedDraft() async throws {
        for afterSave in [true, false] {
            let prepared = try await makeRecoveryNote()
            let editor = NoteEditorController(note: prepared.note, store: prepared.store)
            _ = await prepared.store.save(edit(prepared, 50, "replayed draft"))
            let current = await prepared.store.records[prepared.note.id]
            let saved = try XCTUnwrap(current)
            if afterSave { editor.adoptSaved(saved) } else { editor.applyExternal(saved) }
            XCTAssertEqual(editor.textView.string, "replayed draft")
            XCTAssertEqual(editor.state.currentRevision, EditRevision(rawValue: 50))
            editor.textView.string = "replayed draft and more"
            editor.capture()
            try await editor.flush()
            XCTAssertEqual(try String(contentsOf: prepared.note.fileURL, encoding: .utf8), "replayed draft and more")
        }
    }

    func testOpenCleanEditorContinuesAReplayedDraftThatIsNotSavedYet() async throws {
        let prepared = try await makeRecoveryNote()
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        coordinator.open(prepared.note, focus: false)
        let editor = try XCTUnwrap(coordinator.windows[prepared.note.id]).editor
        _ = await prepared.store.submit(edit(prepared, 50, "replayed draft"))
        coordinator.adoptRetainedEdits(await prepared.store.retainedEdits())
        XCTAssertEqual(editor.textView.string, "replayed draft")
        XCTAssertTrue(editor.state.hasUnsavedEdits)
        editor.textView.string = "replayed draft and more"
        editor.capture()
        try await editor.flush()
        XCTAssertEqual(try String(contentsOf: prepared.note.fileURL, encoding: .utf8), "replayed draft and more")

        // An editor with its own later text keeps it.
        editor.textView.string = "typed"
        editor.capture()
        coordinator.adoptRetainedEdits([prepared.note.id: edit(prepared, 90, "other")])
        XCTAssertEqual(editor.textView.string, "typed")
    }

    // MARK: Opening without verification

    func testOpenCurrentChecksTheNoteAndTheRequestAfterItsWait() async throws {
        let prepared = try await makeRecoveryNote()
        let other = try await prepared.store.create(in: prepared.folder, collectionToken: prepared.collectionToken)
        let interruptions: [(String, @MainActor (WindowCoordinator) -> Void)] = [
            ("removed", { $0.remove(prepared.note.id) }),
            ("hidden", { $0.perform(.hide) }),
            ("newer navigation", { $0.open(other, focus: false) }),
            ("another collection", { $0.folderState.replace(with: [prepared.note.id: NoteSnapshot(id: prepared.note.id,
                collectionToken: CollectionToken(), fileURL: prepared.note.fileURL, fileRevision: nil, text: "", availability: .available)]) })
        ]
        for (name, interrupt) in interruptions {
            let coordinator = WindowCoordinator(store: prepared.store)
            defer { coordinator.perform(.hide) }
            coordinator.folderState.apply(.changed(prepared.note))
            // Runs up to the store call before `interrupt`.
            let opening = Task.immediate { await coordinator.openCurrent(prepared.note) }
            interrupt(coordinator)
            _ = await opening.value
            XCTAssertNil(coordinator.windows[prepared.note.id], name)
            if name == "removed" { XCTAssertNil(coordinator.notes[prepared.note.id]) }
        }
    }

    func testOpenRecoveryShowsItsUnsavedText() async throws {
        let prepared = try await makeRecoveryNote(failDestination: true)
        let source = try await prepared.store.create(in: prepared.folder, collectionToken: prepared.collectionToken)
        _ = await prepared.store.submit(edit(prepared, 5, "draft of the recovery note"))
        let host = TestRecoveryHost(store: prepared.store)
        host.folder = FolderSelection(url: prepared.folder, collectionToken: prepared.collectionToken, notes: [], recoveryDiagnostics: [])
        let windows = WindowCoordinator(store: prepared.store, folderState: host.folderState)
        defer { windows.perform(.hide) }
        host.windows = windows
        windows.open(source, focus: false)
        let controller = try XCTUnwrap(windows.windows[source.id])
        let owner = RecoveryController(host: host)
        owner.configureRecovery(controller)
        controller.setRecoveryNotice(RecoveryNotice(originalURL: source.fileURL, recoveryURL: prepared.note.fileURL, originalMissing: false,
            recoveryNoteID: prepared.note.id, sourceNoteID: source.id))
        controller.recoveryRequested?()
        try await waitUntil { windows.windows[prepared.note.id] != nil }
        XCTAssertEqual(windows.windows[prepared.note.id]?.editor.textView.string, "draft of the recovery note")
    }

    // MARK: Preserved text list

    func testSaveInProgressIsNoRecoveryWarning() async throws {
        let prepared = try await makeRecoveryNote(failDestination: true)
        _ = await prepared.store.submit(edit(prepared, 1, "being saved"))
        let host = TestRecoveryHost(store: prepared.store)
        host.folderState.apply(.changed(prepared.note))
        let owner = RecoveryController(host: host)
        var announced: [String] = []
        owner.announcements.deliver = { message, _ in announced.append(message) }
        owner.retainedEdits = await prepared.store.retainedRecovery().edits
        XCTAssertEqual(owner.retainedEdits.map(\.custody), [.live])
        XCTAssertNil(owner.cardIssue(for: prepared.note.id))
        XCTAssertEqual(announced, [])

        host.folderState.apply(.changed(NoteSnapshot(id: prepared.note.id, collectionToken: prepared.collectionToken,
            fileURL: prepared.note.fileURL, fileRevision: nil, text: "", availability: .unavailable(reason: "gone"))))
        owner.retainedEdits = await prepared.store.retainedRecovery().edits
        XCTAssertNotNil(owner.cardIssue(for: prepared.note.id))
        XCTAssertEqual(announced.count, 1)
    }

    func testDiscardKeepsTextThatTheWindowDidNotShow() async throws {
        let prepared = try await makeRecoveryNote()
        let id = UUID()
        func record(_ text: String) -> RecoveryRecord {
            RecoveryRecord(id: id, noteID: prepared.note.id, collectionToken: CollectionToken(), originalURL: prepared.note.fileURL,
                baseRevision: nil, editRevision: EditRevision(rawValue: 1), text: text, createdAt: .distantPast, reason: .saveFailure)
        }
        let recovery = await prepared.store.recovery
        try recovery.write(record("shown first"))
        let host = TestRecoveryHost(store: prepared.store)
        host.folderState.apply(.changed(prepared.note))
        let owner = RecoveryController(host: host)
        owner.retainedEdits = await prepared.store.retainedRecovery().edits
        let shown = try XCTUnwrap(owner.retainedEdits.first)
        owner.openRetained(shown)
        try await waitUntil { owner.recoveryWindows[id] != nil }
        let window = try XCTUnwrap(owner.recoveryWindows[id])
        defer { window.close() }

        // The record changes while the confirmation is open.
        try recovery.write(record("newer text"))
        await window.discardText(shown)
        XCTAssertEqual(recovery.load().records.map(\.text), ["newer text"])
        XCTAssertEqual(window.window?.isVisible, true)

        // The detached copy of the same record holds other text.
        try recovery.retain(record("detached text"))
        let edits = await prepared.store.retainedRecovery().edits
        XCTAssertEqual(edits.map(\.text), ["newer text"])
        await window.discardText(try XCTUnwrap(edits.first))
        XCTAssertEqual(owner.retainedEdits.map(\.text), ["detached text"])
        XCTAssertEqual(footerMessages(owner).count, 1)
        await window.discardText(try XCTUnwrap(owner.retainedEdits.first))
        XCTAssertTrue(recovery.load().records.isEmpty)
    }
}

@MainActor
private final class RemovalHost: NoteFileActionsHost {
    let store: NoteStore?
    let folderState: FolderState
    let folder: FolderSelection?
    var windows: WindowCoordinator? { nil }
    var defaultNewFileFormat: NoteFileExtension { .text }
    var locationWorkflow: LocationWorkflow? { store.map { LocationWorkflow(notes: $0) } }
    var noteListWindow: NSWindow? { nil }
    var fileActionsBlocked: Bool { false }
    private(set) var adopted: [RetainedEditSummary]?
    init(store: NoteStore, folderState: FolderState, folder: FolderSelection) {
        (self.store, self.folderState, self.folder) = (store, folderState, folder)
    }
    func refreshList() {}
    func noteTextChanged() {}
    func refreshListNow() {}
    func adoptRetainedRecovery(_ edits: [RetainedEditSummary]) { adopted = edits }
}

private func recoveryRecord(_ prepared: RecoveryPreparedNote) -> RecoveryRecord {
    RecoveryRecord(id: UUID(), noteID: prepared.note.id, collectionToken: prepared.collectionToken,
        originalURL: prepared.note.fileURL, baseRevision: prepared.note.fileRevision,
        editRevision: EditRevision(rawValue: 1), text: "preserved text", createdAt: Date(), reason: .saveFailure)
}

private actor SuspendedRecoveryExport: RecoveryTextExporting {
    func exportRecoveryText(_ data: Data, to url: URL) async throws { try await write(data, to: url) }
    private var gate: CheckedContinuation<Void, Never>?
    func write(_ data: Data, to url: URL) async throws {
        await withCheckedContinuation { gate = $0 }
        try data.write(to: url)
    }
    func waitUntilStarted() async { while gate == nil { await Task.yield() } }
    func release() { gate?.resume(); gate = nil }
}

private actor RecoveryExportSequence: RecoveryTextExporting {
    func exportRecoveryText(_ data: Data, to url: URL) async throws { try next() }
    private(set) var completedCount = 0

    func next() throws {
        completedCount += 1
        if completedCount == 1 || completedCount == 2 || completedCount == 4 {
            throw NoteOperationError.inputOutput("A01 disposable export failure")
        }
    }
}
