import ramnotesDomain
import XCTest
import Synchronization
@testable import ramnotes

@MainActor
final class DeletionWorkflowTests: XCTestCase {
    func testEditorFlushesBeforeTrashAndReleasesLockAfterSuccess() async throws {
        let note = snapshot()
        let storage = DeletionStorage()
        let workflow = DeletionWorkflow()
        var events: [String] = []
        var deleted: [NoteID] = []

        let result = await workflow.delete([note], in: note.collectionToken, using: storage,
            isCurrent: { true }, canProceed: { true }, editor: { _ in
                DeletionEditor(flush: { events.append("flush") }, release: { events.append("release") })
            }, didDelete: { id in events.append("removed"); deleted.append(id) })

        XCTAssertEqual(result.succeeded, 1)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(events, ["flush", "removed", "release"])
        XCTAssertEqual(deleted, [note.id])
        let actuallyDeleted = await storage.deletedIDs
        XCTAssertEqual(actuallyDeleted, [note.id])
    }

    func testBatchFailureKeepsPriorSuccessAndContinuesLaterNotes() async throws {
        let token = CollectionToken()
        let notes = [snapshot(token), snapshot(token), snapshot(token)]
        let storage = DeletionStorage(failing: [notes[1].id])
        let workflow = DeletionWorkflow()
        var deleted: [NoteID] = []

        let result = await workflow.delete(notes, in: notes[0].collectionToken, using: storage,
            isCurrent: { true }, canProceed: { true }, editor: { _ in nil },
            didDelete: { deleted.append($0) })

        XCTAssertEqual(result.succeeded, 2)
        XCTAssertEqual(result.failures.map { $0.0.id }, [notes[1].id])
        XCTAssertEqual(deleted, [notes[0].id, notes[2].id])
        let actuallyDeleted = await storage.deletedIDs
        XCTAssertEqual(actuallyDeleted, [notes[0].id, notes[2].id])
    }

    func testLifecycleChangeStopsBatchAfterCompletedDeletion() async throws {
        let token = CollectionToken()
        let notes = [snapshot(token), snapshot(token)]
        let storage = DeletionStorage()
        let workflow = DeletionWorkflow()
        var canProceed = true
        var released = false
        var deleted: [NoteID] = []

        let result = await workflow.delete(notes, in: notes[0].collectionToken, using: storage,
            isCurrent: { true }, canProceed: { canProceed }, editor: { _ in
                DeletionEditor(flush: { canProceed = false }, release: { released = true })
            }, didDelete: { deleted.append($0) })

        XCTAssertEqual(result.succeeded, 1)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertTrue(released)
        XCTAssertEqual(deleted, [notes[0].id])
        let actuallyDeleted = await storage.deletedIDs
        XCTAssertEqual(actuallyDeleted, [notes[0].id])
    }

    func testUncommittedCompositionFailureKeepsNoteAndReleasesEditorLock() async throws {
        let note = snapshot()
        let storage = DeletionStorage()
        let workflow = DeletionWorkflow()
        var released = false

        let result = await workflow.delete([note], in: note.collectionToken, using: storage,
            isCurrent: { true }, canProceed: { true }, editor: { _ in
                DeletionEditor(flush: { throw NoteOperationError.unavailable }, release: { released = true })
            }, didDelete: { _ in XCTFail("A note with unfinished composition must not be removed") })

        XCTAssertEqual(result.succeeded, 0)
        XCTAssertEqual(result.failures.map { $0.0.id }, [note.id])
        XCTAssertTrue(released)
        let actuallyDeleted = await storage.deletedIDs
        XCTAssertTrue(actuallyDeleted.isEmpty)
    }

    func testDeletionDoesNotConsumeIndependentTextUndoManager() async throws {
        let note = snapshot()
        let storage = DeletionStorage()
        let workflow = DeletionWorkflow()
        let textUndoManager = UndoManager()
        let probe = TextUndoProbe()
        textUndoManager.registerUndo(withTarget: probe) { $0.count += 1 }

        let result = await workflow.delete([note], in: note.collectionToken, using: storage,
            isCurrent: { true }, canProceed: { true }, editor: { _ in nil }, didDelete: { _ in })

        XCTAssertEqual(result.succeeded, 1)
        XCTAssertTrue(textUndoManager.canUndo)
        XCTAssertEqual(probe.count, 0)
        textUndoManager.undo()
        XCTAssertEqual(probe.count, 1)
    }

    func testConcurrentDuplicateDeletionIsRejectedWhileTrashIsPending() async throws {
        let note = snapshot()
        let storage = SuspendedDeletionStorage()
        let workflow = DeletionWorkflow()
        let first = Task { @MainActor in
            await workflow.delete([note], in: note.collectionToken, using: storage,
                isCurrent: { true }, canProceed: { true }, editor: { _ in nil }, didDelete: { _ in })
        }
        await storage.waitUntilStarted()

        let duplicate = await workflow.delete([note], in: note.collectionToken, using: storage,
            isCurrent: { true }, canProceed: { true }, editor: { _ in nil },
            didDelete: { _ in XCTFail("A pending deletion must not be submitted twice") })

        XCTAssertEqual(duplicate.succeeded, 0)
        XCTAssertTrue(duplicate.failures.isEmpty)
        let callsWhilePending = await storage.callCount
        XCTAssertEqual(callsWhilePending, 1)
        await storage.finish()
        let completed = await first.value
        XCTAssertEqual(completed.succeeded, 1)
        XCTAssertTrue(completed.failures.isEmpty)
        let callsAfterCompletion = await storage.callCount
        XCTAssertEqual(callsAfterCompletion, 1)
    }
}

private actor DeletionStorage: NoteTrashing {
    private let failing: Set<NoteID>
    private(set) var deletedIDs: [NoteID] = []

    init(failing: Set<NoteID> = []) { self.failing = failing }

    func moveToTrash(_ id: NoteID, collectionToken: CollectionToken) async throws {
        if failing.contains(id) { throw NoteOperationError.permissionDenied }
        deletedIDs.append(id)
    }
}

private actor SuspendedDeletionStorage: NoteTrashing {
    private(set) var callCount = 0
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var pending: CheckedContinuation<Void, Never>?

    func moveToTrash(_ id: NoteID, collectionToken: CollectionToken) async throws {
        callCount += 1
        started = true
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
        await withCheckedContinuation { pending = $0 }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func finish() {
        pending?.resume()
        pending = nil
    }
}

private func snapshot(_ token: CollectionToken = CollectionToken()) -> NoteSnapshot {
    NoteSnapshot(id: NoteID(), collectionToken: token,
        fileURL: URL(fileURLWithPath: "/notes/note.txt"), fileRevision: nil,
        text: "text", availability: .available, editRevision: EditRevision(rawValue: 0))
}

@MainActor
private final class TextUndoProbe: NSObject {
    var count = 0
}

@MainActor
final class LocationWorkflowTests: XCTestCase {
    func testMoveLocksEditorFlushesAcceptsLocationAndReleasesLock() async throws {
        let token = CollectionToken()
        let initial = NoteSnapshot(id: NoteID(), collectionToken: token,
            fileURL: URL(fileURLWithPath: "/notes/a.md"), fileRevision: nil,
            text: "draft", availability: .available, editRevision: EditRevision(rawValue: 0))
        let destination = URL(fileURLWithPath: "/notes/b.md")
        let moved = NoteSnapshot(id: initial.id, collectionToken: token, fileURL: destination,
            fileRevision: nil, text: "draft", availability: .available,
            editRevision: EditRevision(rawValue: 2), locationRevision: initial.locationRevision.advanced())
        let storage = StubLocationStorage(readResult: .success(moved),
            moveOutcome: .moved)
        let editor = StubLocationEditor(note: initial, moveRevision: EditRevision(rawValue: 2))
        let workflow = LocationWorkflow(notes: storage)

        let result = try await workflow.move(initial, to: destination, editor: editor)

        guard case .moved = result.outcome else { return XCTFail("Expected .moved outcome") }
        XCTAssertEqual(editor.events, ["lock", "prepareMove", "acceptLocation", "unlock"])
        XCTAssertEqual(editor.acceptedNote?.fileURL, destination)
        let recordedRevision = await storage.lastMoveEditRevision
        XCTAssertEqual(recordedRevision, EditRevision(rawValue: 2))
    }

    private func setup(_ fixture: TestFixture, fault: @escaping StorageFault = { _ in }) async throws -> (NoteStore, NoteSnapshot, URL) {
        let store = try NoteStore(support: fixture.root, fault: fault)
        let selection = try await store.openSelectedFolder()
        let note = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
        let directory = selection.url.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (store, note, directory)
    }

    func testClosedNoteWithUnsavedEditsMovesWithItsLatestText() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture)
        guard case .pending = await store.submit(EditSnapshot(id: note.id, collectionToken: note.collectionToken, revision: EditRevision(rawValue: 7),
            baseRevision: note.fileRevision, text: "unsaved", locationRevision: note.locationRevision)) else { return XCTFail("The edit was not accepted") }
        let target = directory.appendingPathComponent("moved.txt")
        let result = try await LocationWorkflow(notes: store).move(note, to: target)
        guard case .moved = result.outcome else { return XCTFail("Unexpected: \(result)") }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "unsaved")
    }

    func testRetryKeepsLiveEditorTextAndMovesTheEditor() async throws {
        let fixture = try TestFixture()
        let blocked = Mutex(true)
        let (store, note, directory) = try await setup(fixture, fault: {
            if $0 == .moveFilesystem, blocked.withLock({ $0 }) { throw NoteOperationError.permissionDenied }
        })
        let target = directory.appendingPathComponent("moved.txt")
        let editor = NoteEditorController(note: note, store: store)
        let workflow = LocationWorkflow(notes: store)
        guard case let .interrupted(id) = try await workflow.move(note, to: target, editor: editor).outcome else { return XCTFail("Expected interruption") }
        XCTAssertTrue(editor.textView.isEditable)
        editor.textView.string = "typed after the interruption"
        blocked.withLock { $0 = false }
        guard case .moved = try await workflow.move(note, to: target, retry: id, editor: editor).outcome else { return XCTFail("Retry failed") }
        XCTAssertEqual(editor.note.fileURL, target)
        XCTAssertTrue(editor.textView.isEditable)
        XCTAssertEqual(editor.textView.string, "typed after the interruption")
        try await editor.flush()
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "typed after the interruption")
    }

    func testRetryLocksEditorDeliversTextAcceptsLocationAndReleasesLock() async throws {
        let note = NoteSnapshot(id: NoteID(), collectionToken: CollectionToken(),
            fileURL: URL(fileURLWithPath: "/notes/b.md"), fileRevision: nil, text: "draft", availability: .available)
        for (outcome, events) in [(NoteMoveResult.Outcome.moved, ["lock", "prepareRetry", "acceptLocation", "unlock"]),
                                  (.unchanged, ["lock", "prepareRetry", "unlock"])] {
            let editor = StubLocationEditor(note: note, moveRevision: EditRevision(rawValue: 1))
            let workflow = LocationWorkflow(notes: StubLocationStorage(readResult: .success(note), moveOutcome: outcome))
            _ = try? await workflow.move(note, to: note.fileURL, retry: UUID(), editor: editor)
            XCTAssertEqual(editor.events, events)
        }
    }

    func testFailedReadAfterADurableMoveIsNotAFailedMove() async throws {
        let note = NoteSnapshot(id: NoteID(), collectionToken: CollectionToken(),
            fileURL: URL(fileURLWithPath: "/notes/a.md"), fileRevision: nil, text: "draft", availability: .available)
        let editor = StubLocationEditor(note: note, moveRevision: EditRevision(rawValue: 0))
        let workflow = LocationWorkflow(notes: StubLocationStorage(readResult: .failure(NoteOperationError.unavailable), moveOutcome: .moved))
        guard case .moved = try await workflow.move(note, to: URL(fileURLWithPath: "/notes/b.md"), editor: editor).outcome else { return XCTFail("The move was reported as failed") }
        XCTAssertEqual(editor.events, ["lock", "prepareMove", "unlock"])
    }

    func testMoveRejectsStaleLocationRevisionAndReleasesEditorLock() async throws {
        let token = CollectionToken()
        let expected = NoteSnapshot(id: NoteID(), collectionToken: token,
            fileURL: URL(fileURLWithPath: "/notes/a.md"), fileRevision: nil,
            text: "draft", availability: .available, editRevision: EditRevision(rawValue: 0))
        let advanced = NoteSnapshot(id: expected.id, collectionToken: token,
            fileURL: URL(fileURLWithPath: "/notes/moved.md"), fileRevision: nil,
            text: "draft", availability: .available, editRevision: EditRevision(rawValue: 0),
            locationRevision: expected.locationRevision.advanced())
        let storage = StubLocationStorage(readResult: .success(advanced), moveOutcome: .moved)
        let editor = StubLocationEditor(note: advanced, moveRevision: EditRevision(rawValue: 0))
        let workflow = LocationWorkflow(notes: storage)

        do {
            _ = try await workflow.move(expected, to: URL(fileURLWithPath: "/notes/b.md"), editor: editor)
            XCTFail("Expected staleLocation when editor moved ahead of expected snapshot")
        } catch let error as NoteOperationError {
            XCTAssertEqual(error, .staleLocation)
        }
        XCTAssertEqual(editor.events, ["lock", "unlock"])
        let moveCalls = await storage.moveCalls
        XCTAssertEqual(moveCalls, 0)
    }

    func testRenewRelinkAndRemoveTrackingLockEditorAndReleaseOnFailure() async throws {
        let token = CollectionToken()
        let note = NoteSnapshot(id: NoteID(), collectionToken: token,
            fileURL: URL(fileURLWithPath: "/notes/a.md"), fileRevision: nil,
            text: "draft", availability: .missingOriginal, editRevision: EditRevision(rawValue: 0))
        let grant = StubFileGrant(url: URL(fileURLWithPath: "/notes/a.md"))
        let storage = StubLocationStorage(readResult: .success(note), moveOutcome: .unchanged,
            renewError: NoteOperationError.notOriginalFile, relinkError: NoteOperationError.conflict,
            removeError: NoteOperationError.originalNotMissing)
        let editor = StubLocationEditor(note: note, moveRevision: EditRevision(rawValue: 0))
        let workflow = LocationWorkflow(notes: storage)

        do {
            _ = try await workflow.renewAccess(note, file: grant, editor: editor)
            XCTFail("Expected renewAccess failure")
        } catch let error as NoteOperationError { XCTAssertEqual(error, .notOriginalFile) }
        XCTAssertEqual(editor.events, ["lock", "prepareRemoval", "unlock"])

        editor.events.removeAll()
        do {
            _ = try await workflow.relink(note, file: grant, editor: editor)
            XCTFail("Expected relink failure")
        } catch let error as NoteOperationError { XCTAssertEqual(error, .conflict) }
        XCTAssertEqual(editor.events, ["lock", "prepareRemoval", "unlock"])

        editor.events.removeAll()
        do {
            try await workflow.removeTracking(note, editor: editor)
            XCTFail("Expected removeTracking failure")
        } catch let error as NoteOperationError { XCTAssertEqual(error, .originalNotMissing) }
        XCTAssertEqual(editor.events, ["lock", "prepareRemoval", "unlock"])
    }
}

private struct StubFileGrant: FileGrant {
    let url: URL
}

@MainActor
private final class StubLocationEditor: LocationEditor {
    var note: NoteSnapshot
    let moveRevision: EditRevision
    var events: [String] = []
    var acceptedNote: NoteSnapshot?

    init(note: NoteSnapshot, moveRevision: EditRevision) {
        self.note = note
        self.moveRevision = moveRevision
    }

    func beginEditingLock(_ token: UUID) -> UUID { events.append("lock"); return token }
    func endEditingLock(_ token: UUID) { events.append("unlock") }
    func prepareForTrackingRemoval() async throws { events.append("prepareRemoval") }
    func prepareForMove(retrying: Bool) async throws -> EditRevision { events.append(retrying ? "prepareRetry" : "prepareMove"); return moveRevision }
    func acceptLocation(_ note: NoteSnapshot) { events.append("acceptLocation"); acceptedNote = note; self.note = note }
}

private actor StubLocationStorage: NoteLocations {
    let readResult: Result<NoteSnapshot, Error>
    let moveOutcome: NoteMoveResult.Outcome
    let renewError: Error?
    let relinkError: Error?
    let removeError: Error?
    private(set) var moveCalls = 0
    private(set) var lastMoveEditRevision: EditRevision?

    init(readResult: Result<NoteSnapshot, Error>, moveOutcome: NoteMoveResult.Outcome,
         renewError: Error? = nil, relinkError: Error? = nil, removeError: Error? = nil) {
        self.readResult = readResult
        self.moveOutcome = moveOutcome
        self.renewError = renewError
        self.relinkError = relinkError
        self.removeError = removeError
    }

    func retryLocationOperation(_ id: UUID) async throws -> NoteMoveResult {
        guard case .moved = moveOutcome else { throw NoteOperationError.unavailable }
        return NoteMoveResult(noteID: try readResult.get().id, location: NoteLocation(id: try readResult.get().id, revision: LocationRevision()), outcome: moveOutcome)
    }
    func acquireFile(_ url: URL) async throws -> any FileGrant { StubFileGrant(url: url) }
    func acquireDestinationFile(_ url: URL) async throws -> any FileGrant { StubFileGrant(url: url) }
    func createCopy(from source: NoteSnapshot, editRevision: EditRevision, text: String, to destination: any FileGrant) async throws -> NoteSnapshot {
        source
    }
    func read(_ id: NoteID, collectionToken: CollectionToken) async throws -> NoteSnapshot {
        try readResult.get()
    }
    func removeUnavailableNote(_ id: NoteID, collectionToken: CollectionToken, locationRevision: LocationRevision) async throws {
        if let removeError { throw removeError }
    }
    func renewFileAccess(_ id: NoteID, file: any FileGrant, collectionToken: CollectionToken, locationRevision: LocationRevision) async throws -> NoteSnapshot {
        if let renewError { throw renewError }
        return try readResult.get()
    }
    func relinkNote(_ id: NoteID, file: any FileGrant, collectionToken: CollectionToken, locationRevision: LocationRevision) async throws -> NoteSnapshot {
        if let relinkError { throw relinkError }
        return try readResult.get()
    }
    func moveNote(_ id: NoteID, to url: URL, collectionToken: CollectionToken, locationRevision: LocationRevision, editRevision: EditRevision?) async -> NoteMoveResult {
        moveCalls += 1
        lastMoveEditRevision = editRevision
        return NoteMoveResult(noteID: id, location: NoteLocation(id: id, revision: locationRevision.advanced()), outcome: moveOutcome)
    }
}
