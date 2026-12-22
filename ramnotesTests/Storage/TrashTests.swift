import ramnotesDomain
import Foundation
import XCTest
@testable import ramnotes

final class TrashTests: XCTestCase {
    @MainActor
    func testLiveEditorRetainsDeliveryRejectedAfterExternalTrashAcrossRestart() async throws {
        for earlierPending in [false, true] {
            let fixture = try TestFixture()
            let resolved = TrashResultBox()
            let hooks = FolderAccessHooks(bookmark: { Data($0.path.utf8) }, resolve: { data in
                (resolved.value ?? URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), false)
            }, start: { _ in true }, stop: { _ in })
            var service = TrashService()
            service.contains = { $0.deletingLastPathComponent().lastPathComponent == ".Trash" }
            let store = try NoteStore(support: fixture.root, trashService: service, folderAccessHooks: hooks)
            let folder = await store.defaultFolder()
            let source = folder.appendingPathComponent("Live.txt")
            try Data("original".utf8).write(to: source)
            let token = CollectionToken()
            let discovered = try await store.discover(in: folder, collectionToken: token)
            let note = try XCTUnwrap(discovered.first)
            let coordinator = WindowCoordinator(store: store)
            coordinator.open(note, focus: false)
            let editor = try XCTUnwrap(coordinator.windows[note.id]?.editor)
            if earlierPending {
                _ = await store.submit(makeTrashEdit(note, collectionToken: token, text: "earlier pending"))
            }
            let trash = fixture.root.appendingPathComponent(".Trash", isDirectory: true)
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            let destination = trash.appendingPathComponent(source.lastPathComponent)
            try FileManager.default.moveItem(at: source, to: destination)
            resolved.set(destination)
            try await store.reconcile(collectionToken: token)
            let observed = await store.records[note.id]
            let trashed = try XCTUnwrap(observed)
            XCTAssertEqual(trashed.availability, .trashed)
            // Queue the latest delivery without yielding, then deliver the real storage observation.
            editor.textView.string = "latest live buffer"
            editor.capture()
            coordinator.folderState.apply(.changed(trashed))
            coordinator.acceptFileObservations([trashed])
            editor.applyExternal(trashed)
            XCTAssertNotNil(coordinator.windows[note.id])
            for _ in 0..<1000 where coordinator.windows[note.id] != nil { await Task.yield() }
            XCTAssertNil(coordinator.windows[note.id])
            XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "original")
            let restarted = try NoteStore(support: fixture.root, trashService: service, folderAccessHooks: hooks)
            _ = try await restarted.openSelectedFolder()
            let retained = await restarted.retainedRecovery()
            XCTAssertTrue(retained.edits.contains { $0.text == "latest live buffer" })
        }
    }

    func testExternalTrashDisablesNoteAndEmptyTrashRemovesTracking() async throws {
        try await checkExternalTrash()
    }

    func testExternalTrashRecoversPendingTextBeforeDisablingNote() async throws {
        try await checkExternalTrash(retainedText: "unsaved text")
    }

    func testFinderRestorationMakesTrashedNoteAvailableAgain() async throws {
        try await checkExternalTrash(restore: true)
    }

    func testFinderRestorationOfCustomPathNoteKeepsTracking() async throws {
        try await checkExternalTrash(restore: true, custom: true)
    }

    private func checkExternalTrash(retainedText: String? = nil, restore: Bool = false, custom: Bool = false) async throws {
        let fixture = try TestFixture()
        let resolved = TrashResultBox()
        let hooks = FolderAccessHooks(bookmark: { Data($0.path.utf8) },
            resolve: { data in
                (resolved.value ?? URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), false)
            }, start: { _ in true }, stop: { _ in })
        var service = TrashService()
        service.contains = { $0.deletingLastPathComponent().lastPathComponent == ".Trash" }
        let store = try NoteStore(support: fixture.root, trashService: service, folderAccessHooks: hooks)
        let folder = await store.defaultFolder()
        let source = (custom ? fixture.root : folder).appendingPathComponent("ExternalTrash.txt")
        try Data("original".utf8).write(to: source)
        let token = CollectionToken()
        let notes = try await store.discover(in: folder, collectionToken: token)
        let note: NoteSnapshot
        if custom { note = try await store.registerFile(source, collectionToken: token) }
        else { note = try XCTUnwrap(notes.first) }
        if let retainedText {
            _ = await store.submit(makeTrashEdit(note, collectionToken: token, text: retainedText))
        }
        let trash = fixture.root.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let destination = trash.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.moveItem(at: source, to: destination)
        resolved.set(destination)

        try await store.reconcile(collectionToken: token)
        let trashed = await store.records[note.id]
        XCTAssertEqual(trashed?.availability, .trashed)
        let results = await SearchIndex().search(notes: [try XCTUnwrap(trashed)], query: "")
        XCTAssertEqual(results.first?.snippet, "File was moved to Trash")
        if let retainedText {
            let notices = await store.recoveryNotices()
            XCTAssertEqual(notices.count, 1)
            let recovery = try XCTUnwrap(notices.first)
            XCTAssertEqual(try String(contentsOf: recovery.recoveryURL, encoding: .utf8), retainedText)
        }
        if restore {
            try FileManager.default.moveItem(at: destination, to: source)
            resolved.set(source)
            try await store.reconcile(collectionToken: token)
            let restored = await store.records[note.id]
            XCTAssertEqual(restored?.availability, .available)
            XCTAssertEqual(restored?.fileURL, source)
            return
        }
        let current = try XCTUnwrap(trashed)
        let result = await store.save(EditSnapshot(id: note.id, collectionToken: token,
            revision: EditRevision(rawValue: 2), baseRevision: current.fileRevision,
            text: "must not save", locationRevision: current.locationRevision))
        if case .saved = result { XCTFail("Trashed notes must not be editable") }
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "original")

        try FileManager.default.removeItem(at: destination)
        try await store.reconcile(collectionToken: token)
        let removed = await store.records[note.id]
        XCTAssertNil(removed)
        let identity = await store.identities.identity(note.id)
        XCTAssertNil(identity)
        let catalog = try CatalogPersistence.load(at: fixture.root.appendingPathComponent("catalog.json"))
        XCTAssertNil(catalog.notes[note.id])
    }

    func testEmptyTrashKeepsDetachedDraftAndPutBackEditsAreJournaled() async throws {
        for putBack in [false, true] {
            let fixture = try TestFixture()
            let resolved = TrashResultBox()
            let hooks = FolderAccessHooks(bookmark: { Data($0.path.utf8) }, resolve: { data in
                (resolved.value ?? URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), false)
            }, start: { _ in true }, stop: { _ in })
            var service = TrashService()
            service.contains = { $0.deletingLastPathComponent().lastPathComponent == ".Trash" }
            let store = try NoteStore(support: fixture.root, timing: StoreTiming(saveDebounce: .seconds(3600)),
                trashService: service, folderAccessHooks: hooks)
            let folder = await store.defaultFolder()
            let source = folder.appendingPathComponent("Note.txt")
            try Data("original".utf8).write(to: source)
            let selection = try await store.openSelectedFolder()
            let token = selection.collectionToken
            let note = try XCTUnwrap(selection.notes.first)
            let trash = fixture.root.appendingPathComponent(".Trash", isDirectory: true)
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            let destination = trash.appendingPathComponent("Note.txt")
            try FileManager.default.moveItem(at: source, to: destination)
            resolved.set(destination)
            try await store.reconcile(collectionToken: token)
            let trashed = await store.records[note.id]
            let current = try XCTUnwrap(trashed)
            XCTAssertEqual(current.availability, .trashed)
            try await store.retainForExternalTrash(EditSnapshot(id: note.id, collectionToken: token,
                revision: EditRevision(rawValue: 5), baseRevision: note.fileRevision, text: "detached draft",
                locationRevision: current.locationRevision))
            let recovery = await store.recovery
            XCTAssertFalse(StorageFiles.exists(recovery.url(note.id)), "Detached text leaves the active slot.")
            XCTAssertEqual(recovery.load().records.map(\.text), ["detached draft"])

            if putBack {
                try FileManager.default.moveItem(at: destination, to: source)
                resolved.set(source)
                try await store.reconcile(collectionToken: token)
                let returned = await store.records[note.id]
                let available = try XCTUnwrap(returned)
                _ = await store.submit(EditSnapshot(id: note.id, collectionToken: token,
                    revision: EditRevision(rawValue: 1), baseRevision: available.fileRevision, text: "later edit",
                    locationRevision: available.locationRevision))
                XCTAssertEqual(Set(recovery.load().records.map(\.text)), ["detached draft", "later edit"])
                try await store.flush(note.id)
                XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "later edit")
            } else {
                try FileManager.default.removeItem(at: destination)
                try await store.reconcile(collectionToken: token)
                let registered = await store.registeredNoteIDs()
                XCTAssertFalse(registered.contains(note.id))
            }
            XCTAssertEqual(recovery.load().records.map(\.text), ["detached draft"])
            let restarted = try NoteStore(support: fixture.root, trashService: service, folderAccessHooks: hooks)
            _ = try await restarted.openSelectedFolder()
            XCTAssertEqual(recovery.load().records.map(\.text), ["detached draft"])
        }
    }

    func testEmptyTrashKeepsTextWhosePromotionFailed() async throws {
        let fixture = try TestFixture()
        let resolved = TrashResultBox()
        let failing = TrashResultBox()
        failing.set(fixture.root)
        let hooks = FolderAccessHooks(bookmark: { Data($0.path.utf8) }, resolve: { data in
            (resolved.value ?? URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), false)
        }, start: { _ in true }, stop: { _ in })
        var service = TrashService()
        service.contains = { $0.deletingLastPathComponent().lastPathComponent == ".Trash" }
        let store = try NoteStore(support: fixture.root, timing: StoreTiming(saveDebounce: .seconds(3600)),
            fault: { if $0 == .promotion, failing.value != nil { throw NoteOperationError.cancelled } },
            trashService: service, folderAccessHooks: hooks)
        let folder = await store.defaultFolder()
        let source = folder.appendingPathComponent("Note.txt")
        try Data("original".utf8).write(to: source)
        let token = CollectionToken()
        let notes = try await store.discover(in: folder, collectionToken: token)
        let note = try XCTUnwrap(notes.first)
        _ = await store.submit(makeTrashEdit(note, collectionToken: token, text: "unsaved text"))
        let trash = fixture.root.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let destination = trash.appendingPathComponent("Note.txt")
        try FileManager.default.moveItem(at: source, to: destination)
        resolved.set(destination)
        try await store.reconcile(collectionToken: token)
        try FileManager.default.removeItem(at: destination)
        try await store.reconcile(collectionToken: token)
        let recovery = await store.recovery
        XCTAssertEqual(recovery.load().records.map(\.text), ["unsaved text"])

        failing.clear()
        try await store.reconcile(collectionToken: token)
        try await store.reconcile(collectionToken: token)
        XCTAssertTrue(recovery.load().records.isEmpty)
        let records = await store.records
        XCTAssertNil(records[note.id])
        XCTAssertEqual(records.values.map(\.text), ["unsaved text"])
        let registered = await store.registeredNoteIDs()
        XCTAssertEqual(registered, Set(records.keys))
    }

    private struct ExternalTrash {
        let fixture: TestFixture
        let store: NoteStore
        let note: NoteSnapshot
        let token: CollectionToken
        let trashed: URL
        let trash: () throws -> Void
        let restart: () throws -> NoteStore

        func edit(_ revision: UInt64, _ text: String, at location: LocationRevision? = nil) -> EditSnapshot {
            EditSnapshot(id: note.id, collectionToken: token, revision: EditRevision(rawValue: revision),
                         baseRevision: note.fileRevision, text: text, locationRevision: location ?? note.locationRevision)
        }

        func recoveryTexts() throws -> [String] {
            try FileManager.default.contentsOfDirectory(at: note.fileURL.deletingLastPathComponent(), includingPropertiesForKeys: nil)
                .map { try String(contentsOf: $0, encoding: .utf8) }.sorted()
        }
    }

    /// `trash` moves the note file as Finder does, and the file bookmark follows it.
    private static func makeExternalTrash() async throws -> ExternalTrash {
        let fixture = try TestFixture()
        let resolved = TrashResultBox()
        let hooks = FolderAccessHooks(bookmark: { Data($0.path.utf8) }, resolve: { data in
            let url = URL(fileURLWithPath: String(decoding: data, as: UTF8.self))
            return (url.lastPathComponent == "Note.txt" ? resolved.value ?? url : url, false)
        }, start: { _ in true }, stop: { _ in })
        var service = TrashService()
        service.contains = { $0.deletingLastPathComponent().lastPathComponent == ".Trash" }
        let makeStore = { [service] in
            try NoteStore(support: fixture.root, timing: StoreTiming(saveDebounce: .seconds(3600)),
                          trashService: service, folderAccessHooks: hooks)
        }
        let store = try makeStore()
        let source = await store.defaultFolder().appendingPathComponent("Note.txt")
        try Data("original".utf8).write(to: source)
        let selection = try await store.openSelectedFolder()
        let trashed = fixture.root.appendingPathComponent(".Trash/Note.txt")
        return ExternalTrash(fixture: fixture, store: store, note: try XCTUnwrap(selection.notes.first),
            token: selection.collectionToken, trashed: trashed, trash: {
                try FileManager.default.createDirectory(at: trashed.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: source, to: trashed)
                resolved.set(trashed)
            }, restart: makeStore)
    }

    func testTrashDuringCompositionReleasesFlushAfterRetention() async throws {
        let prepared = try await Self.makeExternalTrash()
        let store = prepared.store, id = prepared.note.id
        try await store.setWriting(true, for: id)
        _ = await store.submit(prepared.edit(1, "partial"))
        try prepared.trash()
        try await store.reconcile(collectionToken: prepared.token)
        XCTAssertEqual(try prepared.recoveryTexts(), [], "Recovery waits for the composition.")
        let trashed = await store.records[id]
        let location = try XCTUnwrap(trashed).locationRevision
        try await store.retainForExternalTrash(prepared.edit(2, "composed", at: location))

        try await store.flush()
        try await store.flushForQuit()
        let retained = await store.recovery.load().records
        XCTAssertEqual(retained.map(\.text), ["composed"])
        XCTAssertTrue(retained.allSatisfy(\.trackingRemoved))
        try FileManager.default.removeItem(at: prepared.trashed)
        try await store.reconcile(collectionToken: prepared.token)
        let registered = await store.registeredNoteIDs()
        XCTAssertFalse(registered.contains(id))
    }

    func testCompositionEndingAfterTrashMovesFinalTextToRecovery() async throws {
        for emptied in [false, true] {
            let prepared = try await Self.makeExternalTrash()
            let store = prepared.store, id = prepared.note.id
            try await store.setWriting(true, for: id)
            try prepared.trash()
            try await store.reconcile(collectionToken: prepared.token)
            if emptied {
                try FileManager.default.removeItem(at: prepared.trashed)
                try await store.reconcile(collectionToken: prepared.token)
            }
            try await store.finishWriting(prepared.edit(1, "composed"))
            XCTAssertEqual(try prepared.recoveryTexts(), ["composed"])
            if !emptied { XCTAssertEqual(try String(contentsOf: prepared.trashed, encoding: .utf8), "original") }
            try await store.flush()
            try await store.reconcile(collectionToken: prepared.token)
            let registered = await store.registeredNoteIDs()
            XCTAssertEqual(registered.contains(id), !emptied)
        }
    }

    @MainActor
    func testTrashingOpenNoteWithPendingTextKeepsWindowMetadataAndOneCopy() async throws {
        for (composing, savesFirst) in [(false, false), (false, true), (true, false)] {
            let prepared = try await Self.makeExternalTrash()
            let store = prepared.store, id = prepared.note.id
            let coordinator = WindowCoordinator(store: store)
            coordinator.open(prepared.note, focus: false)
            let editor = try XCTUnwrap(coordinator.windows[id]?.editor)
            if composing {
                editor.textView.setMarkedText("unsaved", selectedRange: NSRange(location: 7, length: 0),
                                              replacementRange: NSRange(location: 0, length: 8))
            } else { editor.textView.string = "unsaved" }
            editor.capture()
            try await waitUntil { await store.retainedBuffer(id)?.text == "unsaved" }
            var events = await store.events().makeAsyncIterator()
            try prepared.trash()
            // Autosave can run before the file event.
            if savesFirst { _ = await store.retry(id) }
            try await store.reconcile(collectionToken: prepared.token)
            while coordinator.windows[id] != nil {
                switch await events.next() {
                case let .removed(removed, _)?:
                    XCTAssertNotEqual(removed, id, "A note in Trash stays registered.")
                    coordinator.noteRemoved(removed)
                case let .discovered(note)?, let .changed(note)?:
                    coordinator.folderState.apply(.changed(note))
                    coordinator.acceptFileObservations([note])
                    coordinator.windows[note.id]?.editor.applyExternal(note)
                    if note.id == id, note.availability == .trashed {
                        try await waitUntil { coordinator.windows[id] == nil }
                    }
                case nil: return XCTFail("The stream ended")
                default: break
                }
            }
            XCTAssertEqual(coordinator.metadata.notes[id]?.isOpen, false)
            let retained = await store.recovery.load().records.map(\.text)
            XCTAssertEqual(try prepared.recoveryTexts() + retained, ["unsaved"])
            try await store.flush()
        }
    }

    func testLaunchMovesJournalOfTrashedNoteToRecovery() async throws {
        let prepared = try await Self.makeExternalTrash()
        _ = await prepared.store.submit(prepared.edit(1, "unsaved"))
        try prepared.trash()
        let restarted = try prepared.restart()
        _ = try await restarted.openSelectedFolder()
        try await restarted.flushForQuit()
        XCTAssertEqual(try prepared.recoveryTexts(), ["unsaved"])
        let note = await restarted.records[prepared.note.id]
        XCTAssertEqual(note?.availability, .trashed)
        let journals = await restarted.recovery.load().records
        XCTAssertTrue(journals.isEmpty)
    }

    func testReadKeepsTrashedState() async throws {
        let prepared = try await Self.makeExternalTrash()
        try prepared.trash()
        try await prepared.store.reconcile(collectionToken: prepared.token)
        let read = try await prepared.store.read(prepared.note.id, collectionToken: prepared.token)
        XCTAssertEqual(read.availability, .trashed)
    }

    func testEmptyTrashKeepsNoticeOfRecoveryNoteAfterRestart() async throws {
        let prepared = try await Self.makeExternalTrash()
        let store = prepared.store
        _ = await store.submit(prepared.edit(1, "unsaved"))
        try prepared.trash()
        try await store.reconcile(collectionToken: prepared.token)
        try FileManager.default.removeItem(at: prepared.trashed)
        try await store.reconcile(collectionToken: prepared.token)
        let notices = await store.recoveryNotices()
        XCTAssertEqual(notices.map(\.sourceNoteID), [prepared.note.id])
        let restarted = await (try prepared.restart()).recoveryNotices()
        XCTAssertEqual(restarted, notices)
    }

    func testTrashingNoteKeepsItsDetachedDraft() async throws {
        let prepared = try await makeTrashNote()
        let recovery = await prepared.store.recovery
        var detached = RecoveryRecord(id: UUID(), noteID: prepared.note.id, collectionToken: prepared.collectionToken,
            originalURL: prepared.note.fileURL, baseRevision: nil, editRevision: .init(rawValue: 1),
            text: "text of an earlier binding", createdAt: .distantPast, reason: .saveFailure)
        detached.trackingRemoved = true
        try recovery.retain(detached)
        try await prepared.store.moveToTrash(prepared.note.id, collectionToken: prepared.collectionToken)
        XCTAssertEqual(recovery.load().records, [detached])
    }

    func testDirtyBufferIsSavedBeforeTrashAndRemovedFromCollection() async throws {
        let prepared = try await makeTrashNote()
        _ = await prepared.store.submit(makeTrashEdit(prepared.note, collectionToken: prepared.collectionToken,
            text: "latest edited text"))

        try await prepared.store.moveToTrash(prepared.note.id, collectionToken: prepared.collectionToken)

        XCTAssertEqual(try Data(contentsOf: prepared.trashURL), Data("latest edited text".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.note.fileURL.path))
        let removed = await prepared.store.records[prepared.note.id]
        XCTAssertNil(removed)
    }

    func testTrashForgetsJournalAndNoticesOfTrashedNote() async throws {
        let prepared = try await makeTrashNote()
        let store = prepared.store
        let id = prepared.note.id
        let recovery = await store.recovery
        try recovery.write(RecoveryRecord(id: UUID(), noteID: id, collectionToken: prepared.collectionToken,
            originalURL: prepared.note.fileURL, baseRevision: nil, editRevision: .init(rawValue: 1),
            text: "journaled", createdAt: .distantPast, reason: .saveFailure))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recovery.url(id).path))

        try await store.moveToTrash(id, collectionToken: prepared.collectionToken)

        XCTAssertFalse(FileManager.default.fileExists(atPath: recovery.url(id).path))
        XCTAssertTrue(recovery.load().records.isEmpty)
        let notices = await store.notices
        XCTAssertFalse(notices.contains { $0.recoveryNoteID == id || $0.sourceNoteID == id })
        let pending = await store.pending[id]
        XCTAssertNil(pending)
    }

    func testTrashClearsSessionStateAfterCompletedConflictRecovery() async throws {
        let prepared = try await makeTrashNote()
        let store = prepared.store
        let id = prepared.note.id
        try Data("external".utf8).write(to: prepared.note.fileURL)
        let edit = makeTrashEdit(prepared.note, collectionToken: prepared.collectionToken, text: "local draft")
        guard case .recovered = await store.save(edit) else { return XCTFail("Expected conflict recovery") }
        let conflicts = await store.session.conflictRecoveries[id]
        let beforeSource = try XCTUnwrap(conflicts)
        let recoveryID = beforeSource.recoveryNoteID

        await store.forget(id)

        let session = await store.session
        XCTAssertNil(session.conflictRecoveries[id])
        XCTAssertNil(session.completions[id])
        XCTAssertNil(session.journalRecords[id])
        XCTAssertNil(session.lastWritten[id])
        XCTAssertNil(session.ownBases[id])
        XCTAssertNil(session.retryCounts[id])
        XCTAssertFalse(session.writing.contains(id))
        let status = await store.statuses[id]
        XCTAssertNil(status)

        var other = session
        other.conflictRecoveries[NoteID()] = beforeSource
        other.forget(recoveryID)
        XCTAssertTrue(other.conflictRecoveries.isEmpty)
    }

    func testJournalDeletionFailureIsReportedAndCleanupContinues() async throws {
        let prepared = try await makeTrashNote()
        let store = prepared.store
        let id = prepared.note.id
        let recovery = await store.recovery
        try recovery.write(RecoveryRecord(id: UUID(), noteID: id, collectionToken: prepared.collectionToken,
            originalURL: prepared.note.fileURL, baseRevision: nil, editRevision: .init(rawValue: 1),
            text: "journaled", createdAt: .distantPast, reason: .saveFailure))
        let root = recovery.url(id).deletingLastPathComponent()
        let stream = await store.events()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }

        await store.forget(id)
        await store.emit(.failed(nil, .cancelled))

        var failed = false, removed = false
        for await event in stream {
            if case .failed(nil, .cancelled) = event { break }
            if case .failed(let noteID, _) = event, noteID == id { failed = true }
            if case .removed(let noteID, _) = event, noteID == id { removed = true }
        }
        XCTAssertTrue(failed)
        XCTAssertTrue(removed)
        let records = await store.records[id]
        XCTAssertNil(records)
    }

    func testTrashFailureKeepsOriginalAndActiveRecord() async throws {
        let prepared = try await makeTrashNote(fault: { stage in
            if case .trash = stage { throw NoteOperationError.permissionDenied }
        })
        _ = await prepared.store.submit(makeTrashEdit(prepared.note,
            collectionToken: prepared.collectionToken, text: "latest recoverable edit"))

        do {
            try await prepared.store.moveToTrash(prepared.note.id, collectionToken: prepared.collectionToken)
            XCTFail("Expected injected Trash failure")
        } catch let error as NoteOperationError {
            XCTAssertEqual(error, .permissionDenied)
        }

        let active = await prepared.store.records[prepared.note.id]
        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.note.fileURL.path))
        XCTAssertEqual(active?.id, prepared.note.id)
        XCTAssertEqual(active?.availability, .available)
        XCTAssertEqual(try Data(contentsOf: prepared.note.fileURL), Data("latest recoverable edit".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.trashURL.path))
    }

    func testPartialTrashFailureKeepsSuccessfulDeletionsAndFailedNote() async throws {
        let fixture = try TestFixture()
        let trashRoot = fixture.root.appendingPathComponent("SyntheticTrash", isDirectory: true)
        let service = TrashService(move: { url in
            if url.lastPathComponent == "Middle.txt" { throw NoteOperationError.permissionDenied }
            try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
            let target = trashRoot.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        })
        let store = try NoteStore(support: fixture.root, trashService: service, folderAccessHooks: trashHooks)
        let folder = await store.defaultFolder()
        let urls = ["First.txt", "Middle.txt", "Last.txt"].map { folder.appendingPathComponent($0) }
        for (index, url) in urls.enumerated() { try Data("note \(index)".utf8).write(to: url) }
        let token = CollectionToken()
        let notes = try await store.discover(in: folder, collectionToken: token)
        let ordered = try urls.map { url in try XCTUnwrap(notes.first { $0.fileURL == url }) }
        var succeeded: [NoteID] = []
        var failed: [NoteID] = []

        for note in ordered {
            do {
                try await store.moveToTrash(note.id, collectionToken: token)
                succeeded.append(note.id)
            } catch let error as NoteOperationError {
                XCTAssertEqual(error, .permissionDenied)
                failed.append(note.id)
            }
        }

        XCTAssertEqual(succeeded, [ordered[0].id, ordered[2].id])
        XCTAssertEqual(failed, [ordered[1].id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[1].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[2].path))
        XCTAssertEqual(try Data(contentsOf: trashRoot.appendingPathComponent("First.txt")), Data("note 0".utf8))
        XCTAssertEqual(try Data(contentsOf: trashRoot.appendingPathComponent("Last.txt")), Data("note 2".utf8))
        let first = await store.records[ordered[0].id]
        let middle = await store.records[ordered[1].id]
        let last = await store.records[ordered[2].id]
        XCTAssertNil(first)
        XCTAssertNotNil(middle)
        XCTAssertNil(last)
    }

    func testExternalReplacementAtTrashBoundaryIsNeverDeleted() async throws {
        let fixture = try TestFixture()
        let target = fixture.root.appendingPathComponent("Notes/Existing.txt")
        let store = try NoteStore(support: fixture.root, fault: { stage in
            if stage == .trash {
                try FileManager.default.removeItem(at: target)
                try Data("external replacement".utf8).write(to: target)
            }
        })
        let folder = await store.defaultFolder()
        let url = folder.appendingPathComponent("Existing.txt")
        try Data("original".utf8).write(to: url)
        let token = CollectionToken()
        let notes = try await store.discover(in: folder, collectionToken: token)
        let note = try XCTUnwrap(notes.first)

        do {
            try await store.moveToTrash(note.id, collectionToken: token)
            XCTFail("A replacement must not be moved to Trash")
        } catch { }

        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "external replacement")
        let active = await store.records[note.id]
        XCTAssertEqual(active?.id, note.id)
    }

    func testCustomFileTrashUsesFileGrantWithoutAcquiringParent() async throws {
        let fixture = try TestFixture()
        let hooks = TrashAccessRecorder()
        let trashRoot = fixture.root.appendingPathComponent("SyntheticTrash", isDirectory: true)
        let service = TrashService(move: { url in
            try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
            let destination = trashRoot.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        })
        let store = try NoteStore(support: fixture.root, clock: fixture.clock,
            trashService: service, folderAccessHooks: hooks.hooks)
        let folder = await store.defaultFolder()
        let token = CollectionToken()
        _ = try await store.discover(in: folder, collectionToken: token)
        let customParent = fixture.root.appendingPathComponent("Picked", isDirectory: true)
        try FileManager.default.createDirectory(at: customParent, withIntermediateDirectories: true)
        let customFile = customParent.appendingPathComponent("Custom.txt")
        try Data("custom content".utf8).write(to: customFile)
        let note = try await store.registerFile(customFile, collectionToken: token)
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        catalog.notes[note.id]?.parentResource = nil
        try CatalogPersistence.save(catalog, at: catalogURL)
        let reopened = try NoteStore(support: fixture.root, clock: fixture.clock,
            trashService: service, folderAccessHooks: hooks.hooks)
        let selection = try await reopened.openSelectedFolder()
        XCTAssertEqual(selection.notes.first(where: { $0.id == note.id })?.fileURL, customFile)
        hooks.reset()

        try await reopened.moveToTrash(note.id, collectionToken: selection.collectionToken)

        XCTAssertEqual(hooks.resolvedURLs, [customFile.standardizedFileURL])
        XCTAssertEqual(hooks.startedURLs, [customFile.standardizedFileURL], "Only the file grant starts, never the parent")
        XCTAssertTrue(hooks.bookmarkedURLs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashRoot.appendingPathComponent("Custom.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: customFile.path))
    }

    func testTrashCatalogCheckpointRetriesAfterCatalogBecomesWritable() async throws {
        let fixture = try TestFixture()
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        let trashRoot = fixture.root.appendingPathComponent("SyntheticTrash", isDirectory: true)
        let service = TrashService(move: { url in
            try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
            let destination = trashRoot.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            try FileManager.default.removeItem(at: catalogURL)
            try FileManager.default.createDirectory(at: catalogURL, withIntermediateDirectories: false)
            return destination
        })
        let store = try NoteStore(support: fixture.root, clock: fixture.clock,
            trashService: service, folderAccessHooks: trashHooks)
        let folder = await store.defaultFolder()
        let source = folder.appendingPathComponent("Checkpoint.txt")
        try Data("checkpoint text".utf8).write(to: source)
        let token = CollectionToken()
        let notes = try await store.discover(in: folder, collectionToken: token)
        let note = try XCTUnwrap(notes.first)
        var linked = try CatalogPersistence.load(at: catalogURL)
        linked.recoveryLinks[UUID()] = RecoveryNotice(originalURL: source, recoveryURL: folder.appendingPathComponent("Recovered.txt"),
            originalMissing: true, recoveryNoteID: NoteID(), sourceNoteID: note.id)
        try CatalogPersistence.save(linked, at: catalogURL)
        let originalCatalog = try Data(contentsOf: catalogURL)

        try await store.moveToTrash(note.id, collectionToken: token)

        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        let removedInMemory = await store.records[note.id]
        XCTAssertNil(removedInMemory)
        try FileManager.default.removeItem(at: catalogURL)
        try originalCatalog.write(to: catalogURL)
        await store.writeIdentitiesIfDirty()

        let durableCatalog = try CatalogPersistence.load(at: catalogURL)
        XCTAssertNil(durableCatalog.notes[note.id])
        XCTAssertTrue(durableCatalog.recoveryLinks.isEmpty, "The user removed the note, so its notice goes too")
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashRoot.appendingPathComponent("Checkpoint.txt").path))
    }

    func testFileManagerTrashMovesDisposableFileWithoutAppRestorationHistory() async throws {
        let fixture = try TestFixture()
        let result = TrashResultBox()
        let service = TrashService(move: { url in
            var returned: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &returned)
            guard let trashed = returned as URL? else {
                throw NoteOperationError.inputOutput("Trash did not return a resulting location")
            }
            result.set(trashed)
            return trashed
        })
        let store = try NoteStore(support: fixture.root, clock: fixture.clock, trashService: service,
            folderAccessHooks: trashHooks)
        let folder = await store.defaultFolder()
        let url = folder.appendingPathComponent("Disposable.txt")
        try Data("disposable content".utf8).write(to: url)
        let token = CollectionToken()
        let notes = try await store.discover(in: folder, collectionToken: token)
        let note = try XCTUnwrap(notes.first)

        try await store.moveToTrash(note.id, collectionToken: token)
        let trashedURL = try XCTUnwrap(result.value)
        addTeardownBlock { try? FileManager.default.removeItem(at: trashedURL) }
        XCTAssertTrue(service.contains(trashedURL))
        XCTAssertFalse(service.contains(fixture.root))

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashedURL.path))
        let removed = await store.records[note.id]
        XCTAssertNil(removed)
    }
}

private struct TrashPreparedNote {
    let fixture: TestFixture
    let store: NoteStore
    let collectionToken: CollectionToken
    let note: NoteSnapshot
    let trashURL: URL
}

private func makeTrashNote(fault: @escaping StorageFault = { _ in }) async throws -> TrashPreparedNote {
    let fixture = try TestFixture()
    let trashRoot = fixture.root.appendingPathComponent("SyntheticTrash", isDirectory: true)
    let service = TrashService(move: { url in
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
        let target = trashRoot.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: target)
        return target
    })
    let store = try NoteStore(support: fixture.root, clock: fixture.clock, fault: fault,
        trashService: service, folderAccessHooks: trashHooks)
    let folder = await store.defaultFolder()
    let url = folder.appendingPathComponent("Existing.txt")
    try Data("original".utf8).write(to: url)
    let token = CollectionToken()
    let notes = try await store.discover(in: folder, collectionToken: token)
    return TrashPreparedNote(fixture: fixture, store: store, collectionToken: token,
        note: try XCTUnwrap(notes.first), trashURL: trashRoot.appendingPathComponent(url.lastPathComponent))
}

private func makeTrashEdit(_ note: NoteSnapshot, collectionToken: CollectionToken, text: String) -> EditSnapshot {
    EditSnapshot(id: note.id, collectionToken: collectionToken, revision: EditRevision(rawValue: 1),
        baseRevision: note.fileRevision, text: text)
}

private var trashHooks: FolderAccessHooks {
    FolderAccessHooks(bookmark: { Data($0.path.utf8) },
        resolve: { (URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)), false) },
        start: { _ in true }, stop: { _ in })
}

private final class TrashAccessRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var bookmarks: [URL] = []
    private var resolutions: [URL] = []
    private var starts: [URL] = []

    var hooks: FolderAccessHooks {
        FolderAccessHooks(bookmark: { [self] url in
            lock.lock(); defer { lock.unlock() }
            bookmarks.append(url.standardizedFileURL)
            return Data(url.path.utf8)
        }, resolve: { [self] data in
            let url = URL(fileURLWithPath: String(decoding: data, as: UTF8.self)).standardizedFileURL
            lock.lock(); defer { lock.unlock() }
            resolutions.append(url)
            return (url, false)
        }, start: { [self] url in
            lock.lock(); defer { lock.unlock() }
            starts.append(url.standardizedFileURL)
            return true
        }, stop: { _ in })
    }

    var bookmarkedURLs: [URL] { lock.lock(); defer { lock.unlock() }; return bookmarks }
    var resolvedURLs: [URL] { lock.lock(); defer { lock.unlock() }; return resolutions }
    var startedURLs: [URL] { lock.lock(); defer { lock.unlock() }; return starts }
    func reset() {
        lock.lock(); defer { lock.unlock() }
        bookmarks.removeAll(); resolutions.removeAll(); starts.removeAll()
    }
}

private final class TrashResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: URL?
    var value: URL? { lock.lock(); defer { lock.unlock() }; return result }
    func set(_ url: URL) { lock.lock(); defer { lock.unlock() }; result = url }
    func clear() { lock.lock(); defer { lock.unlock() }; result = nil }
}
