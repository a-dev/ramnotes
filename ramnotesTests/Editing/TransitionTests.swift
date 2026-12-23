import Synchronization
import ramnotesDomain
import AppKit
import XCTest
@testable import ramnotes

@MainActor
final class TransitionTests: XCTestCase {
    func testFailedTransactionDoesNotEnableUnavailableEditorAndResetInheritsLocks() async throws {
        let prepared = try await makeTransitionNotes(count: 2)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        let note = prepared.notes[0]
        coordinator.open(note, focus: false)
        let editor = try XCTUnwrap(coordinator.windows[note.id]?.editor)
        editor.applyExternal(NoteSnapshot(id: note.id, collectionToken: note.collectionToken,
            fileURL: note.fileURL, fileRevision: note.fileRevision, text: "", availability: .missingOriginal))
        let transaction = coordinator.beginEditingLock()
        do {
            _ = try await prepared.store.switchFolder(to: prepared.folder,
                from: CollectionToken())
            XCTFail("A stale collectionToken must fail")
        } catch { }
        coordinator.endEditingLock(transaction)
        XCTAssertFalse(editor.textView.isEditable)

        let first = coordinator.beginEditingLock()
        let second = coordinator.beginEditingLock()
        coordinator.remove(note.id)
        coordinator.reset()
        coordinator.open(prepared.notes[1], focus: false)
        let opened = try XCTUnwrap(coordinator.windows[prepared.notes[1].id]?.editor)
        XCTAssertFalse(opened.textView.isEditable)
        coordinator.endEditingLock(first)
        XCTAssertFalse(opened.textView.isEditable)
        coordinator.endEditingLock(second)
        XCTAssertTrue(opened.textView.isEditable)
    }

    func testGroupHideKeepsOpenNotesAndHidesList() async throws {
        let prepared = try await makeTransitionNotes()
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        var listIsVisible = true
        var hideListCalled = false
        coordinator.listVisible = { listIsVisible }
        coordinator.hideList = {
            hideListCalled = true
            listIsVisible = false
        }
        for note in prepared.notes {
            coordinator.metadata.notes[note.id] = NoteWindowMetadata(isOpen: true)
            coordinator.open(note, focus: false)
        }

        coordinator.perform(.hide)

        XCTAssertTrue(hideListCalled)
        XCTAssertFalse(coordinator.anyGroupVisible)
        XCTAssertTrue(coordinator.windows.values.allSatisfy { $0.window?.isVisible == false })
        XCTAssertEqual(coordinator.metadata.notes[prepared.notes[0].id]?.isOpen, true)
        XCTAssertEqual(coordinator.metadata.notes[prepared.notes[1].id]?.isOpen, true)
    }

    func testRevealKeepsOpenNotesAndFocusesMostRecentlyUsedEligibleNote() async throws {
        let prepared = try await makeTransitionNotes()
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        let eligibleOlder = prepared.notes[0]
        let eligibleMRU = prepared.notes[1]
        let openedNote = prepared.notes[2]
        coordinator.folderState.replace(with: Dictionary(uniqueKeysWithValues: prepared.notes.map { ($0.id, $0) }))
        coordinator.metadata.notes[eligibleOlder.id] = NoteWindowMetadata(isOpen: true, focusOrder: 4)
        coordinator.metadata.notes[eligibleMRU.id] = NoteWindowMetadata(isOpen: true, focusOrder: 12)
        coordinator.metadata.notes[openedNote.id] = NoteWindowMetadata(isOpen: false, focusOrder: 99)
        for note in prepared.notes { coordinator.open(note, focus: false) }
        coordinator.metadata.notes[eligibleOlder.id]?.focusOrder = 4
        coordinator.metadata.notes[eligibleMRU.id]?.focusOrder = 120

        coordinator.perform(.reveal)

        let olderController = try XCTUnwrap(coordinator.windows[eligibleOlder.id])
        let mruController = try XCTUnwrap(coordinator.windows[eligibleMRU.id])
        let openedController = try XCTUnwrap(coordinator.windows[openedNote.id])
        XCTAssertEqual(coordinator.requestedFocus, eligibleMRU.id)
        XCTAssertTrue(mruController.window?.isVisible == true)
        XCTAssertTrue(olderController.window?.isVisible == true)
        XCTAssertTrue(openedController.window?.isVisible == true)
        XCTAssertGreaterThan(coordinator.metadata.notes[eligibleMRU.id]?.focusOrder ?? 0, 99)
        // A background XCTest host cannot force macOS to transfer foreground ownership.
        try XCTSkipUnless(NSApp.isActive, "Key window not checked: the test host is not the active app")
        XCTAssertTrue(mruController.window?.isKeyWindow == true)
    }

    func testDamagedFocusOrderDoesNotOverflow() async throws {
        let prepared = try await makeTransitionNotes(count: 2)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        let damaged = prepared.notes[0], opened = prepared.notes[1]
        coordinator.folderState.replace(with: Dictionary(uniqueKeysWithValues: prepared.notes.map { ($0.id, $0) }))
        coordinator.metadata.notes[damaged.id] = NoteWindowMetadata(isOpen: true, focusOrder: .max, fontSize: 23)
        coordinator.metadata.notes[opened.id] = NoteWindowMetadata(isOpen: true, focusOrder: 4)

        coordinator.open(opened)

        let state = try XCTUnwrap(coordinator.metadata.notes[damaged.id])
        XCTAssertEqual(state.fontSize, 23, "Only the focus order is reset")
        XCTAssertLessThan(state.focusOrder, try XCTUnwrap(coordinator.metadata.notes[opened.id]).focusOrder)
        XCTAssertGreaterThan(try XCTUnwrap(coordinator.metadata.notes[opened.id]).focusOrder, 4)
    }

    func testDeletedLastEligibleNoteFallsBackToList() async throws {
        let prepared = try await makeTransitionNotes(count: 1)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        let note = prepared.notes[0]
        coordinator.folderState.apply(.changed(note))
        coordinator.metadata.notes[note.id] = NoteWindowMetadata(isOpen: true)
        coordinator.open(note, focus: false)
        var listWasShown = false
        coordinator.showList = { listWasShown = true }

        coordinator.remove(note.id)
        coordinator.perform(.reveal)

        XCTAssertTrue(listWasShown)
        XCTAssertNil(coordinator.windows[note.id])
        XCTAssertNil(coordinator.metadata.notes[note.id])
        XCTAssertNil(coordinator.notes[note.id])
    }

    func testRevealWithoutEligibleNotesRoutesToList() async throws {
        let prepared = try await makeTransitionNotes(count: 2)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        coordinator.folderState.replace(with: Dictionary(uniqueKeysWithValues: prepared.notes.map { ($0.id, $0) }))
        for note in prepared.notes {
            coordinator.metadata.notes[note.id] = NoteWindowMetadata(isOpen: false)
        }
        var listWasShown = false
        coordinator.showList = { listWasShown = true }

        coordinator.perform(.reveal)

        XCTAssertTrue(listWasShown)
        XCTAssertTrue(coordinator.windows.isEmpty)
    }

    func testSettingsVisibilityDoesNotCountAsGroupVisibility() async throws {
        let prepared = try await makeTransitionNotes(count: 1)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        let note = prepared.notes[0]
        coordinator.folderState.apply(.changed(note))
        coordinator.metadata.notes[note.id] = NoteWindowMetadata(isOpen: true)
        var settingsIsVisible = true
        coordinator.listVisible = { false }
        coordinator.showSettings = { settingsIsVisible = true }

        XCTAssertFalse(coordinator.anyGroupVisible)
        coordinator.perform(.toggle)

        XCTAssertTrue(settingsIsVisible)
        XCTAssertTrue(coordinator.windows[note.id]?.window?.isVisible == true,
                      "With no note group visible, toggle should reveal eligible notes even if Settings is open")
    }

    func testRepeatedTogglesAlternateBetweenGroupHideAndReveal() async throws {
        let prepared = try await makeTransitionNotes(count: 1)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        let note = prepared.notes[0]
        coordinator.folderState.apply(.changed(note))
        coordinator.metadata.notes[note.id] = NoteWindowMetadata(isOpen: true)
        coordinator.open(note, focus: false)
        let window = try XCTUnwrap(coordinator.windows[note.id]?.window)

        coordinator.perform(.toggle)
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(coordinator.metadata.notes[note.id]?.isOpen == true)

        coordinator.perform(.toggle)
        XCTAssertTrue(window.isVisible)

        coordinator.perform(.toggle)
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(coordinator.metadata.notes[note.id]?.isOpen == true)
    }

    func testOpeningNoteAndTransitionTablePreserveOpenState() async throws {
        let prepared = try await makeTransitionNotes(count: 1)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        let note = prepared.notes[0]
        coordinator.folderState.apply(.changed(note))
        coordinator.metadata.notes[note.id] = NoteWindowMetadata(isOpen: false)
        coordinator.open(note, focus: false)
        XCTAssertEqual(coordinator.metadata.notes[note.id]?.isOpen, true)
        let cases: [(WindowCoordinator.Action, Bool)] = [
            (.reveal, true), (.hide, false), (.hide, false), (.reveal, true),
            (.reveal, true), (.escape(transientActive: true), true),
            (.escape(transientActive: false), false), (.toggle, true), (.toggle, false)
        ]
        for (action, visible) in cases {
            coordinator.perform(action)
            try await waitUntil { coordinator.windows[note.id]?.window?.isVisible == visible }
            XCTAssertEqual(coordinator.windows[note.id]?.window?.isVisible, visible)
            XCTAssertEqual(coordinator.metadata.notes[note.id]?.isOpen, true)
        }
        coordinator.perform(.reveal)
        coordinator.closeNote(note.id)
        try await waitUntil {
            coordinator.metadata.notes[note.id]?.isOpen == false && coordinator.windows[note.id]?.window?.isVisible != true
        }
        XCTAssertEqual(coordinator.metadata.notes[note.id]?.isOpen, false)
        XCTAssertNil(coordinator.windows[note.id])
    }

    func testDeletedLastActiveNoteFallsBackToEarlierEligibleNote() async throws {
        let prepared = try await makeTransitionNotes(count: 2)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        for (index, note) in prepared.notes.enumerated() {
            coordinator.folderState.apply(.changed(note))
            coordinator.metadata.notes[note.id] = NoteWindowMetadata(isOpen: true, focusOrder: UInt64(index + 1))
        }
        coordinator.remove(prepared.notes[1].id)
        coordinator.perform(.reveal)
        XCTAssertEqual(coordinator.requestedFocus, prepared.notes[0].id)
        XCTAssertTrue(coordinator.windows[prepared.notes[0].id]?.window?.isVisible == true)
        XCTAssertNil(coordinator.windows[prepared.notes[1].id])
        try XCTSkipUnless(NSApp.isActive, "Key window not checked: the test host is not the active app")
        XCTAssertTrue(coordinator.windows[prepared.notes[0].id]?.window?.isKeyWindow == true)
    }

    func testEscapeWhileTransientUIIsActiveLeavesWindowsVisible() async throws {
        let prepared = try await makeTransitionNotes(count: 1)
        let coordinator = WindowCoordinator(store: prepared.store)
        defer { coordinator.perform(.hide) }
        let note = prepared.notes[0]
        coordinator.metadata.notes[note.id] = NoteWindowMetadata(isOpen: true)
        coordinator.open(note, focus: false)
        let window = try XCTUnwrap(coordinator.windows[note.id]?.window)

        coordinator.perform(.escape(transientActive: true))

        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(coordinator.metadata.notes[note.id]?.isOpen == true)
    }
}

private struct TransitionPreparedNotes {
    let fixture: TestFixture
    let store: NoteStore
    let folder: URL
    let collectionToken: CollectionToken
    let notes: [NoteSnapshot]
}

private func makeTransitionNotes(count: Int = 3) async throws -> TransitionPreparedNotes {
    let fixture = try TestFixture()
    let store = try NoteStore(support: fixture.root, clock: fixture.clock)
    let folder = await store.defaultFolder()
    for number in 0..<count {
        try Data("note \(number)".utf8).write(to: folder.appendingPathComponent("Transition note \(number).txt"))
    }
    let collectionToken = CollectionToken()
    let notes = try await store.discover(in: folder, collectionToken: collectionToken)
    return TransitionPreparedNotes(fixture: fixture, store: store, folder: folder,
                                   collectionToken: collectionToken, notes: notes)
}

private actor SuspendedMetadataWriter {
    var values: [MetadataSnapshot] = []
    var gate: CheckedContinuation<Void, Never>?
    var shouldFail = false
    func write(_ value: MetadataSnapshot) async throws {
        values.append(value)
        await withCheckedContinuation { gate = $0 }
        if shouldFail { throw MetadataDiagnostic(message: "Injected metadata failure") }
    }
    func release(failing: Bool = false) {
        shouldFail = failing
        gate?.resume()
        gate = nil
    }
    var count: Int { values.count }
}

extension TransitionTests {
    private func waitForWrites(_ count: Int, writer: SuspendedMetadataWriter) async {
        for _ in 0..<10_000 {
            if await writer.count >= count { return }
            await Task.yield()
        }
        XCTFail("Writer did not reach the expected suspension")
    }

    func testLatestEditorPositionSurvivesMetadataWriteFailure() async throws {
        let writer = SuspendedMetadataWriter()
        let persistence = MetadataPersistence { try await writer.write($0) }
        let id = NoteID()
        var metadata = CollectionMetadata(notes: [id: NoteWindowMetadata(isOpen: true)])
        metadata.notes[id]?.editorPosition = EditorPosition(selections: [.init(location: 1, length: 0)],
            scrollX: 0, scrollY: 20, hasActiveCaret: true, fileModifiedAt: nil)
        persistence.submit(.collection(metadata))
        await waitForWrites(1, writer: writer)
        metadata.notes[id]?.editorPosition = EditorPosition(selections: [.init(location: 4, length: 2)],
            scrollX: 0, scrollY: 90, hasActiveCaret: false, fileModifiedAt: nil)
        persistence.submit(.collection(metadata))
        await writer.release(failing: true)
        await waitForWrites(2, writer: writer)
        await writer.release(failing: true)
        for _ in 0..<10_000 where persistence.pendingCount == 0 { await Task.yield() }
        let retry = Task { try await persistence.flush() }
        await waitForWrites(3, writer: writer)
        await writer.release()
        try await retry.value
        let values = await writer.values
        guard case let .collection(saved) = values.last else { return XCTFail("Missing position retry") }
        XCTAssertEqual(saved, metadata)
        XCTAssertEqual(persistence.pendingCount, 0)
    }

    func testSupersedingMetadataRunsAfterInFlightFailure() async throws {
        let writer = SuspendedMetadataWriter()
        let persistence = MetadataPersistence { try await writer.write($0) }
        var errors = 0
        persistence.failed = { _, _ in errors += 1 }
        persistence.submit(.settings(AppSettings()))
        await waitForWrites(1, writer: writer)
        var enteredBarrier = false
        let barrier = Task { enteredBarrier = true; try await persistence.flush() }
        while !enteredBarrier { await Task.yield() }
        var latest = AppSettings()
        latest.fontSize = 42
        persistence.submit(.settings(latest))
        await writer.release(failing: true)
        await waitForWrites(2, writer: writer)
        guard await writer.count == 2 else { _ = try? await barrier.value; return }
        await writer.release()
        try await barrier.value
        let values = await writer.values
        guard case let .settings(saved) = values[1] else { return XCTFail("Missing newer settings") }
        XCTAssertEqual(saved.fontSize, 42)
        XCTAssertEqual(errors, 0, "An obsolete failure must not be attributed to the newer value")
    }

    func testNewSubmissionRetriesFailedDestinationWithoutFlush() async throws {
        let writer = SuspendedMetadataWriter()
        let persistence = MetadataPersistence { try await writer.write($0) }
        persistence.submit(.settings(AppSettings()))
        await waitForWrites(1, writer: writer)
        await writer.release(failing: true)
        for _ in 0..<10_000 where persistence.pendingCount == 0 { await Task.yield() }
        XCTAssertEqual(persistence.pendingCount, 1, "The failed snapshot stays retryable")

        var latest = AppSettings()
        latest.fontSize = 22
        persistence.submit(.settings(latest))
        await waitForWrites(2, writer: writer)
        await writer.release()
        try await persistence.flush()
        let values = await writer.values
        guard case let .settings(saved) = values.last else { return XCTFail("Missing retried write") }
        XCTAssertEqual(saved.fontSize, 22)
        XCTAssertEqual(persistence.pendingCount, 0)
    }

    func testMetadataBurstCoalescesCollectionAlongsideOtherDestinations() async throws {
        let writer = SuspendedMetadataWriter()
        let persistence = MetadataPersistence { try await writer.write($0) }
        persistence.submit(.collection(CollectionMetadata()))
        await waitForWrites(1, writer: writer)
        for size in 1...1000 {
            var settings = AppSettings()
            settings.fontSize = Double(size)
            persistence.submit(.settings(settings))
        }
        persistence.submit(.collection(CollectionMetadata()))
        XCTAssertEqual(persistence.pendingCount, 2)
        let barrier = Task { try await persistence.flush() }
        await writer.release()
        await waitForWrites(2, writer: writer)
        await writer.release()
        await waitForWrites(3, writer: writer)
        await writer.release()
        try await barrier.value
        let values = await writer.values
        guard case let .settings(saved) = values[1] else { return XCTFail("Missing settings") }
        XCTAssertEqual(saved.fontSize, 1000)
        guard case .collection = values[2] else { return XCTFail("Missing collection") }
        XCTAssertEqual(persistence.pendingCount, 0)
    }

    private func focusValue(_ order: UInt64) -> MetadataSnapshot {
        .collection(CollectionMetadata(notes: [NoteID(UUID(uuidString: "11111111-2222-3333-4444-555555555555")!): NoteWindowMetadata(isOpen: true, focusOrder: order)]))
    }

    private func focusOrders(_ values: [MetadataSnapshot]) -> [UInt64] {
        values.compactMap { if case let .collection(value) = $0 { value.notes.values.first?.focusOrder } else { nil } }
    }

    func testDelayedMetadataWritesOnlyTheLastValueOfABurst() async throws {
        let written = Mutex<[MetadataSnapshot]>([])
        let persistence = MetadataPersistence(delay: { $0 == .collection ? .milliseconds(50) : .zero }) { value in written.withLock { $0.append(value) } }
        for order in 1...20 { persistence.submit(focusValue(UInt64(order))) }
        persistence.submit(.settings(AppSettings()))
        try await waitUntil { written.withLock { $0.count } == 2 }
        // The last value arrives without a flush, and other destinations do not wait or end the wait.
        let values = written.withLock { $0 }
        guard case .settings = values[0] else { return XCTFail("Settings must not wait") }
        XCTAssertEqual(focusOrders(values), [20])
        XCTAssertEqual(persistence.pendingCount, 0)
    }

    func testFlushAndWriteNowEndTheMetadataDelay() async throws {
        let written = Mutex<[MetadataSnapshot]>([])
        let persistence = MetadataPersistence(delay: { _ in .seconds(60) }) { value in written.withLock { $0.append(value) } }
        persistence.submit(focusValue(1))
        persistence.submit(focusValue(2))
        try await persistence.flush()
        XCTAssertEqual(focusOrders(written.withLock { $0 }), [2])
        persistence.submit(focusValue(3))
        persistence.writeNow()
        try await waitUntil { written.withLock { $0.count } == 2 }
        XCTAssertEqual(focusOrders(written.withLock { $0 }), [2, 3])
    }

    func testMetadataBarrierDoesNotRequireLaterSubmissions() async throws {
        let writer = SuspendedMetadataWriter()
        let persistence = MetadataPersistence { try await writer.write($0) }
        persistence.submit(.settings(AppSettings()))
        await waitForWrites(1, writer: writer)
        var enteredBarrier = false
        let returned = expectation(description: "The barrier returns while the later write is suspended")
        let barrier = Task { enteredBarrier = true; try await persistence.flush(); returned.fulfill() }
        while !enteredBarrier { await Task.yield() }
        persistence.submit(.collection(CollectionMetadata()))
        await writer.release()
        await waitForWrites(2, writer: writer)
        // A timeout here fails the test; the release below still lets a barrier that waits too long finish.
        await fulfillment(of: [returned], timeout: 2)
        await writer.release()
        try await barrier.value
        try await persistence.flush()
        XCTAssertEqual(persistence.pendingCount, 0)
        let count = await writer.count
        XCTAssertEqual(count, 2)
    }

    func testMetadataFailureIsVisibleAndLatestSnapshotCanBeRetried() async throws {
        let writer = SuspendedMetadataWriter()
        let persistence = MetadataPersistence { try await writer.write($0) }
        var latest = AppSettings()
        latest.fontSize = 25
        persistence.submit(.settings(latest))
        await waitForWrites(1, writer: writer)
        var enteredBarrier = false
        let barrier = Task { enteredBarrier = true; try await persistence.flush() }
        while !enteredBarrier { await Task.yield() }
        await writer.release(failing: true)
        do { try await barrier.value; XCTFail("Failure must reach lifecycle callers") } catch { }
        XCTAssertEqual(persistence.pendingCount, 1)
        let retry = Task { try await persistence.flush() }
        await waitForWrites(2, writer: writer)
        await writer.release()
        try await retry.value
        let values = await writer.values
        guard case let .settings(saved) = values[1] else { return XCTFail("Missing retry") }
        XCTAssertEqual(saved.fontSize, 25)
        XCTAssertEqual(persistence.pendingCount, 0)
    }

    func testCancelledMetadataBarrierDoesNotCancelPersistence() async throws {
        let writer = SuspendedMetadataWriter()
        let persistence = MetadataPersistence { try await writer.write($0) }
        persistence.submit(.settings(AppSettings()))
        await waitForWrites(1, writer: writer)
        var enteredBarrier = false
        let barrier = Task { enteredBarrier = true; try await persistence.flush() }
        while !enteredBarrier { await Task.yield() }
        barrier.cancel()
        await writer.release()
        do { try await barrier.value; XCTFail("Expected cancellation") } catch is CancellationError { }
        try await persistence.flush()
        XCTAssertEqual(persistence.pendingCount, 0)
    }
}

extension TransitionTests {
    func testMetadataBarrierPersistsSupersedingSnapshotAndIndependentDestinationAfterFailure() async throws {
        let writer = SuspendedMetadataWriter()
        let persistence = MetadataPersistence { try await writer.write($0) }
        persistence.submit(.collection(CollectionMetadata()))
        await waitForWrites(1, writer: writer)
        persistence.submit(.settings(AppSettings()))
        var enteredBarrier = false
        let barrier = Task { enteredBarrier = true; try await persistence.flush() }
        while !enteredBarrier { await Task.yield() }
        var latest = AppSettings()
        latest.fontSize = 31
        persistence.submit(.settings(latest))
        await writer.release(failing: true)
        await waitForWrites(2, writer: writer)
        await writer.release()
        do { try await barrier.value; XCTFail("Old folder failure must block the transition") } catch { }
        let values = await writer.values
        guard case let .settings(saved) = values[1] else { return XCTFail("Independent settings were lost") }
        XCTAssertEqual(saved.fontSize, 31)
        let retry = Task { try await persistence.flush() }
        await waitForWrites(3, writer: writer)
        await writer.release()
        try await retry.value
    }

    func testMetadataFlushRoundTripsCollectionAndSettings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MetadataStore(root: root)
        let persistence = MetadataPersistence(store: store)
        var settings = AppSettings()
        settings.fontSize = 27
        persistence.submit(.settings(settings))
        persistence.submit(.collection(CollectionMetadata()))
        persistence.submit(.collection(CollectionMetadata()))
        try await persistence.flush()
        let loadedSettings = await store.loadSettings()
        XCTAssertEqual(loadedSettings.value, settings)
        let loaded = await store.loadCollection()
        XCTAssertNil(loaded.diagnostic)
        XCTAssertEqual(loaded.value, CollectionMetadata())
    }
}

extension TransitionTests {
    func testLifecycleInitializationJoinsAndDefersReveal() async {
        let lifecycle = LifecycleController()
        var gate: CheckedContinuation<Void, Never>?
        var loads = 0
        var reveals = 0
        lifecycle.reveal = { reveals += 1 }
        let first = Task {
            await lifecycle.initialize { _ in
                loads += 1
                await withCheckedContinuation { gate = $0 }
                return true
            }
        }
        while gate == nil { await Task.yield() }
        lifecycle.requestReveal()
        let second = Task { await lifecycle.initialize { _ in loads += 1; return false } }
        await Task.yield()
        XCTAssertEqual(loads, 1)
        XCTAssertEqual(reveals, 0)
        gate?.resume()
        await first.value
        await second.value
        XCTAssertEqual(lifecycle.state, .ready)
        XCTAssertEqual(reveals, 1)
    }

    func testLifecycleFailedTransitionRetainsStateAndQuitWaitsForSwitch() async throws {
        let lifecycle = LifecycleController()
        await lifecycle.initialize { _ in true }
        do {
            try await lifecycle.transact(.switching, editors: { nil }, flushMetadata: {
                throw MetadataDiagnostic(message: "Injected failure")
            }, commit: { XCTFail("Failed flush must not commit") })
            XCTFail("Expected failure")
        } catch { }
        XCTAssertEqual(lifecycle.state, .ready)
        var gate: CheckedContinuation<Void, Never>?
        let switching = Task {
            try await lifecycle.transact(.switching, editors: { nil }, flushMetadata: {}) {
                await withCheckedContinuation { gate = $0 }
            }
        }
        while gate == nil { await Task.yield() }
        var quitCommitted = false
        let quit = Task {
            try await lifecycle.transact(.quitting, editors: { nil }, flushMetadata: {}) { quitCommitted = true }
        }
        await Task.yield()
        XCTAssertFalse(quitCommitted)
        gate?.resume()
        try await switching.value
        try await quit.value
        XCTAssertTrue(quitCommitted)
        XCTAssertEqual(lifecycle.state, .running(.quitting))
    }
}

extension TransitionTests {
    func testQuitDuringStartupWaitsAndFailedStartupCanRetryWithNewToken() async throws {
        let lifecycle = LifecycleController()
        var gate: CheckedContinuation<Void, Never>?
        var oldToken: UUID?
        let startup = Task {
            await lifecycle.initialize { token in
                oldToken = token
                await withCheckedContinuation { gate = $0 }
                return false
            }
        }
        while gate == nil { await Task.yield() }
        var quit = false
        let quitting = Task {
            try await lifecycle.transact(.quitting, editors: { nil }, flushMetadata: {}) { quit = true }
        }
        await Task.yield()
        XCTAssertFalse(quit)
        gate?.resume()
        await startup.value
        try await quitting.value
        XCTAssertTrue(quit)
        XCTAssertFalse(lifecycle.isCurrent(try XCTUnwrap(oldToken)))

        let retry = LifecycleController()
        var failedToken: UUID?
        await retry.initialize { failedToken = $0; return false }
        XCTAssertEqual(retry.state, .failed)
        await retry.initialize { _ in true }
        XCTAssertEqual(retry.state, .ready)
        XCTAssertFalse(retry.isCurrent(try XCTUnwrap(failedToken)))
    }

    func testCancelledTransitionReleasesLockAndDoesNotCommit() async throws {
        let prepared = try await makeTransitionNotes(count: 1)
        let windows = WindowCoordinator(store: prepared.store)
        defer { windows.perform(.hide) }
        windows.open(prepared.notes[0], focus: false)
        let editor = try XCTUnwrap(windows.windows[prepared.notes[0].id]?.editor)
        let lifecycle = LifecycleController()
        await lifecycle.initialize { _ in true }
        var gate: CheckedContinuation<Void, Never>?
        let task = Task {
            try await lifecycle.transact(.switching, editors: { windows }, captureGeometry: { windows.captureAllGeometry() }, flushMetadata: {
                await withCheckedContinuation { gate = $0 }
            }) { XCTFail("Cancellation must prevent commit") }
        }
        while gate == nil { await Task.yield() }
        XCTAssertFalse(editor.textView.isEditable)
        task.cancel()
        gate?.resume()
        do { try await task.value; XCTFail("Expected cancellation") } catch is CancellationError { }
        XCTAssertTrue(editor.textView.isEditable)
        XCTAssertEqual(lifecycle.state, .ready)
    }

    func testDelayedLoginHintDoesNotOverridePendingManualReopen() async {
        let lifecycle = LifecycleController()
        var origin = LaunchOrigin()
        var gate: CheckedContinuation<Void, Never>?
        var revealed = 0
        lifecycle.reveal = { revealed += 1 }
        let startup = Task {
            await lifecycle.initialize { _ in
                await withCheckedContinuation { gate = $0 }
                return true
            }
        }
        while gate == nil { await Task.yield() }
        origin.manualReopen()
        lifecycle.requestReveal()
        origin.receive([LaunchOrigin.loginURL])
        XCTAssertFalse(origin.hidden)
        XCTAssertEqual(revealed, 0)
        gate?.resume()
        await startup.value
        XCTAssertEqual(revealed, 1)
    }
}

extension TransitionTests {
    func testConversionExcludesOtherTransactionsRevealAndQuit() async throws {
        let lifecycle = LifecycleController()
        await lifecycle.initialize { _ in true }
        var reveals = 0
        lifecycle.reveal = { reveals += 1 }
        var gate: CheckedContinuation<Void, Never>?
        let conversion = Task {
            try await lifecycle.withFlushedEditors(nil) { await withCheckedContinuation { gate = $0 } }
        }
        while gate == nil { await Task.yield() }
        XCTAssertTrue(lifecycle.busy)
        lifecycle.requestReveal()
        XCTAssertEqual(reveals, 0)
        do {
            try await lifecycle.transact(.switching, editors: { nil }, flushMetadata: {}) { XCTFail("Overlapping transaction admitted") }
            XCTFail("Folder change admitted during conversion")
        } catch is CancellationError { }
        gate?.resume()
        try await conversion.value
        XCTAssertEqual(lifecycle.state, .ready)
        XCTAssertEqual(reveals, 1)

        gate = nil
        var converted = false
        let second = Task {
            try await lifecycle.withFlushedEditors(nil) {
                await withCheckedContinuation { gate = $0 }
                converted = true
            }
        }
        while gate == nil { await Task.yield() }
        var requested = false
        let quit = Task {
            requested = true
            try await lifecycle.transact(.quitting, editors: { nil }, flushMetadata: {}) { XCTAssertTrue(converted) }
        }
        while !requested { await Task.yield() }
        gate?.resume()
        try await second.value
        try await quit.value
        XCTAssertEqual(lifecycle.state, .running(.quitting))
    }

    func testHideDuringConversionCancelsTheQueuedRevealAndTheListStaysAvailable() async throws {
        let lifecycle = LifecycleController()
        XCTAssertFalse(lifecycle.canPresentList, "Nothing is loaded yet")
        await lifecycle.initialize { _ in true }
        var reveals = 0
        lifecycle.reveal = { reveals += 1 }
        var gate: CheckedContinuation<Void, Never>?
        let conversion = Task {
            try await lifecycle.withFlushedEditors(nil) { await withCheckedContinuation { gate = $0 } }
        }
        while gate == nil { await Task.yield() }
        XCTAssertTrue(lifecycle.canPresentList, "A recovery notice from the flush must bring up the note list")
        lifecycle.requestReveal()
        lifecycle.cancelPendingReveal()
        gate?.resume()
        try await conversion.value
        XCTAssertEqual(reveals, 0)
        try await lifecycle.transact(.quitting, editors: { nil }, flushMetadata: {}) { }
        XCTAssertFalse(lifecycle.canPresentList)
    }

    func testFailedConversionReleasesTheLifecycleAndKeepsAFailedLoad() async throws {
        let lifecycle = LifecycleController()
        await lifecycle.initialize { _ in false }
        do {
            try await lifecycle.withFlushedEditors(nil) { throw NoteOperationError.conflict }
            XCTFail("Expected failure")
        } catch { XCTAssertEqual(error as? NoteOperationError, .conflict) }
        XCTAssertFalse(lifecycle.busy)
        try await lifecycle.withFlushedEditors(nil) { }
        XCTAssertEqual(lifecycle.state, .failed)
    }

    func testQuitWaitsForWorkThatStartsBeforeItResumesAndRetriesAfterFailure() async throws {
        let lifecycle = LifecycleController()
        var gates: [CheckedContinuation<Void, Never>] = []
        let load: (UUID) async -> Bool = { _ in
            await withCheckedContinuation { gates.append($0) }
            return false
        }
        let first = Task { await lifecycle.initialize(load) }
        while gates.count < 1 { await Task.yield() }
        var requested = false
        let quit = Task {
            requested = true
            try await lifecycle.transact(.quitting, editors: { nil }, flushMetadata: { throw NoteOperationError.permissionDenied }) { }
        }
        while !requested { await Task.yield() }
        // Joins the first load, then starts another one, usually before the waiting Quit resumes.
        var retried = false
        let second = Task {
            await lifecycle.initialize(load)
            await lifecycle.initialize(load)
            retried = true
        }
        await Task.yield()
        gates[0].resume()
        while gates.count < 2, !retried { await Task.yield() }
        if gates.count == 2 { gates[1].resume() }
        await first.value
        await second.value
        do { try await quit.value; XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? NoteOperationError, .permissionDenied) }

        var reveals = 0
        lifecycle.reveal = { reveals += 1 }
        lifecycle.requestReveal()
        XCTAssertEqual(reveals, 1, "A failed Quit must not suppress later reveals.")
        try await lifecycle.transact(.quitting, editors: { nil }, flushMetadata: {}) { }
        XCTAssertEqual(lifecycle.state, .running(.quitting))
        do { try await lifecycle.transact(.quitting, editors: { nil }, flushMetadata: {}) { }; XCTFail("Quit admitted twice") }
        catch is CancellationError { }
    }

    func testDefaultFolderPreparationBelongsToTheTransaction() async throws {
        let prepared = try await makeTransitionNotes(count: 1)
        let storage = SuspendedPreparation(store: prepared.store)
        let lifecycle = LifecycleController()
        await lifecycle.initialize { _ in true }
        let change = Task {
            try await lifecycle.changeDefaultFolder(to: URL(fileURLWithPath: "/missing"), moveExisting: false, using: storage,
                editors: { nil }, captureGeometry: {}, flushMetadata: {}, willCommit: { XCTFail("Failed preparation committed") }, didCommit: { _ in })
        }
        while await !storage.isPreparing { await Task.yield() }
        XCTAssertEqual(lifecycle.state, .running(.switching))
        do {
            try await lifecycle.withFlushedEditors(nil) { XCTFail("Conversion admitted during preparation") }
            XCTFail("Conversion admitted during preparation")
        } catch is CancellationError { }
        await storage.fail()
        do { try await change.value; XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? NoteOperationError, .permissionDenied) }
        XCTAssertEqual(lifecycle.state, .ready)
    }

    func testLaterObservationWinsWhenAnEarlierSubscriptionFinishesLast() async throws {
        let notifications = GatedNotifications()
        let lifecycle = LifecycleController()
        var received = 0
        await notifications.holdNext()
        let first = Task { await lifecycle.observe(notifications) { _ in received += 1 } }
        while await !notifications.isHolding { await Task.yield() }
        await lifecycle.observe(notifications) { _ in received += 1 }
        await notifications.emit()
        await notifications.release()
        await first.value
        await notifications.emit()
        var delivered = false
        let barrier = Task { await lifecycle.awaitPublishedEvents(); delivered = true }
        defer { lifecycle.stopObservation() }
        try await waitUntil { delivered }
        await barrier.value
        XCTAssertEqual(received, 2, "Each event arrives once.")
    }

    func testEndedEventStreamReleasesTheDeliveryBarrier() async throws {
        let notifications = GatedNotifications()
        let lifecycle = LifecycleController()
        await lifecycle.observe(notifications) { _ in }
        await notifications.finish()
        await notifications.emit()
        var released = false
        let barrier = Task { await lifecycle.awaitPublishedEvents(); released = true }
        defer { lifecycle.stopObservation() }
        try await waitUntil { released }
        await barrier.value
    }
}

private actor SuspendedPreparation: DefaultFolderChanging {
    private let store: NoteStore
    private var gate: CheckedContinuation<Void, Never>?
    var isPreparing: Bool { gate != nil }
    init(store: NoteStore) { self.store = store }
    func fail() { gate?.resume(); gate = nil }
    var collectionToken: CollectionToken { get async { await store.collectionToken } }
    func prepareDefaultFolder(to url: URL, moveExisting: Bool, from token: CollectionToken) async throws -> PreparedDefaultFolderChange {
        await withCheckedContinuation { gate = $0 }
        throw NoteOperationError.permissionDenied
    }
    func commitDefaultFolder(_ prepared: PreparedDefaultFolderChange) async throws -> DefaultFolderChangeResult {
        try await store.commitDefaultFolder(prepared)
    }
    func retryDefaultFolderChange(_ id: UUID, from token: CollectionToken) async throws -> DefaultFolderChangeResult {
        try await store.retryDefaultFolderChange(id, from: token)
    }
}

/// Can hold one subscription after it is registered, as an actor hop can.
private actor GatedNotifications: NoteNotifications {
    private var continuations: [AsyncStream<NoteEvent>.Continuation] = []
    private var published = 0
    private var holds = false
    private var gate: CheckedContinuation<Void, Never>?
    var isHolding: Bool { gate != nil }
    func holdNext() { holds = true }
    func release() { gate?.resume(); gate = nil }
    func emit() {
        published += 1
        for continuation in continuations { continuation.yield(.failed(nil, .cancelled)) }
    }
    func finish() { for continuation in continuations { continuation.finish() } }
    func events() -> AsyncStream<NoteEvent> {
        let pair = AsyncStream<NoteEvent>.makeStream()
        continuations.append(pair.continuation)
        return pair.stream
    }
    func subscribe() async -> (events: AsyncStream<NoteEvent>, published: Int) {
        let subscription = (events(), published)
        if holds { holds = false; await withCheckedContinuation { gate = $0 } }
        return subscription
    }
    func publishedEventCount() -> Int { published }
}

extension TransitionTests {
    func testStoreReplacementCancelsOldSubscription() async throws {
        let old = try await makeTransitionNotes(count: 1)
        let new = try await makeTransitionNotes(count: 1)
        let lifecycle = LifecycleController()
        var received: [NoteID] = []
        await lifecycle.observe(old.store) { event in
            if case let .changed(note) = event { received.append(note.id) }
        }
        await lifecycle.observe(new.store) { event in
            if case let .changed(note) = event { received.append(note.id) }
        }
        await old.store.emit(.changed(old.notes[0]))
        await new.store.emit(.changed(new.notes[0]))
        for _ in 0..<1000 where received.isEmpty { await Task.yield() }
        XCTAssertEqual(received, [new.notes[0].id])
        lifecycle.stopObservation()
    }
}

extension TransitionTests {
    func testFormatConversionFinishesCompositionAndMovesUnsubmittedEditorText() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root)
        let selection = try await store.openSelectedFolder()
        let note = try await store.create(in: selection.url, collectionToken: selection.collectionToken, fileExtension: .text)
        let windows = WindowCoordinator(store: store)
        defer { windows.perform(.hide) }
        windows.open(note, focus: false)
        let editor = try XCTUnwrap(windows.windows[note.id]?.editor)
        let preparedOptional = try await store.prepareFormatConversion(to: .markdown, collectionToken: selection.collectionToken)
        let prepared = try XCTUnwrap(preparedOptional)
        XCTAssertEqual(prepared.candidates.map(\.id), [note.id])
        // Typed but not captured, then an open IME composition: neither reached the store.
        editor.textView.insertText("first", replacementRange: NSRange(location: 0, length: 0))
        editor.textView.setMarkedText(" composed", selectedRange: NSRange(location: 9, length: 0), replacementRange: NSRange(location: 5, length: 0))
        XCTAssertTrue(editor.textView.hasMarkedText())
        let lifecycle = LifecycleController()
        await lifecycle.initialize { _ in true }
        let result = try await lifecycle.withFlushedEditors(windows) {
            XCTAssertFalse(editor.textView.isEditable)
            return try await store.convertFormat(prepared)
        }
        XCTAssertEqual(result.entries.count, 1)
        if case .converted = result.entries[0].outcome {} else { XCTFail("Editor text must not block conversion: \(result.entries[0].outcome)") }
        XCTAssertFalse(editor.textView.hasMarkedText())
        XCTAssertTrue(editor.textView.isEditable)
        let converted = try await store.read(note.id, collectionToken: note.collectionToken)
        XCTAssertEqual(converted.fileURL.pathExtension, "md")
        XCTAssertEqual(try String(contentsOf: converted.fileURL, encoding: .utf8), "first composed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.fileURL.path))
        let hasPending = await store.hasPendingEdits()
        XCTAssertFalse(hasPending)
    }

    func testDefaultChangeFinishesCompositionKeepsEditorsUndoAndWaitsForMetadataAndQuit() async throws {
        let fixture = try TestFixture()
        let hooks = FolderAccessHooks(bookmark: { Data($0.path.utf8) }, resolve: { (URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)), false) }, start: { _ in true }, stop: { _ in })
        let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selection = try await store.openSelectedFolder()
        let note = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
        let destination = fixture.root.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let windows = WindowCoordinator(store: store)
        defer { windows.perform(.hide) }
        windows.open(note, focus: false)
        let editor = try XCTUnwrap(windows.windows[note.id]?.editor)
        editor.textView.insertText("first", replacementRange: NSRange(location: 0, length: 0))
        editor.capture()
        editor.textView.setMarkedText(" composed", selectedRange: NSRange(location: 9, length: 0), replacementRange: NSRange(location: 5, length: 0))
        editor.capture()
        XCTAssertTrue(editor.textView.hasMarkedText())
        let customRoot = fixture.root.appendingPathComponent("Custom", isDirectory: true)
        try FileManager.default.createDirectory(at: customRoot, withIntermediateDirectories: true)
        let customURL = customRoot.appendingPathComponent("custom.txt")
        try Data("custom".utf8).write(to: customURL)
        let custom = try await store.registerCustomFile(customURL, parent: FolderAccess(support: fixture.root, hooks: hooks).acquire(customRoot))
        windows.open(custom, focus: false)
        let customEditor = try XCTUnwrap(windows.windows[custom.id]?.editor)
        customEditor.textView.insertText(" edited", replacementRange: NSRange(location: 6, length: 0))
        customEditor.capture()
        customEditor.textView.setSelectedRange(NSRange(location: 1, length: 2))
        windows.metadata.notes[custom.id]?.backgroundTone = .purple
        let prepared = try await store.prepareDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken)
        let lifecycle = LifecycleController()
        await lifecycle.initialize { _ in true }
        var barrier: CheckedContinuation<Void, Never>?
        var committed = false
        let switching = Task {
            try await lifecycle.transact(.switching, editors: { windows }, captureGeometry: { windows.captureAllGeometry() }, flushMetadata: {
                XCTAssertFalse(editor.textView.hasMarkedText())
                XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), "first composed")
                await withCheckedContinuation { barrier = $0 }
            }) {
                let result = try await store.commitDefaultFolder(prepared)
                XCTAssertEqual(result.collectionToken, note.collectionToken)
                let moved = try await store.read(note.id, collectionToken: note.collectionToken)
                editor.applyExternal(moved)
                committed = true
            }
        }
        while barrier == nil { await Task.yield() }
        XCTAssertFalse(editor.textView.isEditable)
        XCTAssertFalse(committed)
        var quitCommitted = false
        let quit = Task {
            try await lifecycle.transact(.quitting, editors: { windows }, captureGeometry: { windows.captureAllGeometry() }, flushMetadata: {}) {
                XCTAssertTrue(committed)
                let batches = await store.defaultFolderBatches()
                XCTAssertEqual(batches.first?.state, .settled)
                quitCommitted = true
            }
        }
        await Task.yield()
        XCTAssertFalse(quitCommitted)
        do {
            try await lifecycle.transact(.switching, editors: { windows }, captureGeometry: { windows.captureAllGeometry() }, flushMetadata: {}) { XCTFail("Overlapping transaction admitted") }
            XCTFail("Repeated default change admitted")
        } catch { }
        barrier?.resume()
        try await switching.value
        try await quit.value
        XCTAssertTrue(quitCommitted)
        XCTAssertTrue(windows.windows[custom.id]?.editor === customEditor)
        XCTAssertEqual(customEditor.note.fileURL, customURL)
        XCTAssertEqual(customEditor.textView.string, "custom edited")
        XCTAssertEqual(customEditor.textView.selectedRange(), NSRange(location: 1, length: 2))
        XCTAssertEqual(windows.metadata.notes[custom.id]?.backgroundTone, .purple)
        XCTAssertEqual(try String(contentsOf: customURL, encoding: .utf8), "custom edited")
        XCTAssertTrue(windows.windows[note.id]?.editor === editor)
        XCTAssertEqual(editor.textView.string, "first composed")
        XCTAssertEqual(editor.note.fileURL.deletingLastPathComponent(), destination)
        XCTAssertFalse(editor.textView.isEditable, "Successful Quit retains its own lock")
        for view in [customEditor.textView, editor.textView] {
            XCTAssertFalse(view.undoManager?.canUndo == true, "Undo changed locked text")
            view.isEditable = true
            XCTAssertTrue(view.undoManager?.canUndo == true, "The transaction lost the Undo history")
        }
    }

    func testDefaultChangeMetadataFailureLeavesCollectionAndEditorIntact() async throws {
        let fixture = try TestFixture()
        let hooks = FolderAccessHooks(bookmark: { Data($0.path.utf8) }, resolve: { (URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)), false) }, start: { _ in true }, stop: { _ in })
        let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selection = try await store.openSelectedFolder()
        let note = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
        let destination = fixture.root.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let windows = WindowCoordinator(store: store)
        defer { windows.perform(.hide) }
        windows.open(note, focus: false)
        let editor = try XCTUnwrap(windows.windows[note.id]?.editor)
        editor.textView.insertText("dirty text", replacementRange: NSRange(location: 0, length: 0))
        editor.capture()
        let prepared = try await store.prepareDefaultFolder(to: destination, moveExisting: true, from: note.collectionToken)
        let lifecycle = LifecycleController()
        await lifecycle.initialize { _ in true }
        do {
            try await lifecycle.transact(.switching, editors: { windows }, captureGeometry: { windows.captureAllGeometry() }, flushMetadata: { throw NoteOperationError.permissionDenied }) {
                _ = try await store.commitDefaultFolder(prepared)
                XCTFail("Metadata failure committed")
            }
            XCTFail("Metadata failure ignored")
        } catch { }
        XCTAssertTrue(windows.windows[note.id]?.editor === editor)
        XCTAssertEqual(editor.textView.string, "dirty text")
        XCTAssertTrue(editor.textView.isEditable)
        XCTAssertTrue(editor.textView.undoManager?.canUndo == true)
        let current = await store.currentFolder()
        XCTAssertEqual(current.url, selection.url)
        XCTAssertEqual(current.collectionToken, selection.collectionToken)
        XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), "dirty text")
        let batches = await store.defaultFolderBatches()
        XCTAssertTrue(batches.isEmpty)
    }
}
