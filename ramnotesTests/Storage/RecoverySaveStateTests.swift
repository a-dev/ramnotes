import XCTest
import ramnotesDomain
@testable import ramnotes

final class RecoverySaveStateTests: XCTestCase {
    func testRecoveryDoesNotAdvanceOriginalSavedRevision() {
        var state = NoteSaveState()
        let revision = state.edited()
        let record = RecoveryRecord(id: UUID(), noteID: NoteID(), collectionToken: CollectionToken(),
            originalURL: URL(fileURLWithPath: "/original.txt"), folderIdentity: nil,
            originalResourceIdentity: nil, baseRevision: nil, editRevision: revision, text: "draft",
            createdAt: .distantPast, reason: .conflict)
        state.completedSave(.recovered(RetainedEditSummary(record)))
        XCTAssertTrue(state.hasUnsavedEdits)
        XCTAssertEqual(state.savedRevision.rawValue, 0)
        state.completedSave(revision: EditRevision(rawValue: 99))
        XCTAssertTrue(state.hasUnsavedEdits)
    }

    func testRetainedEditSummaryMapsIdentityTextAndReason() throws {
        let noteID = NoteID()
        let promoted = NoteID()
        for (stored, expected) in [(RecoveryRecord.Reason.conflict, RetainedEditSummary.Reason.conflict),
                                   (.missingOriginal, .missingOriginal), (.saveFailure, .saveFailure)] {
            var record = RecoveryRecord(id: UUID(), noteID: noteID, collectionToken: CollectionToken(),
                originalURL: URL(fileURLWithPath: "/notes/original.txt"), folderIdentity: "folder",
                originalResourceIdentity: "resource", baseRevision: nil, editRevision: EditRevision(rawValue: 7),
                text: "retained\ntext", createdAt: Date(timeIntervalSince1970: 42), reason: stored)
            record.promotion = .init(url: URL(fileURLWithPath: "/notes/rn-1.txt"), noteID: promoted)
            let summary = RetainedEditSummary(record)
            XCTAssertEqual(summary.id, record.id)
            XCTAssertEqual(summary.noteID, noteID)
            XCTAssertEqual(summary.originalURL, record.originalURL)
            XCTAssertEqual(summary.text, "retained\ntext")
            XCTAssertEqual(summary.editRevision, EditRevision(rawValue: 7))
            XCTAssertEqual(summary.createdAt, Date(timeIntervalSince1970: 42))
            XCTAssertEqual(summary.reason, expected)
            // The persisted record keeps its schema; mapping doesn't touch the encoded journal.
            let decoded = try JSONDecoder().decode(RecoveryRecord.self, from: JSONEncoder().encode(record))
            XCTAssertEqual(decoded, record)
        }
    }

    private func draft(_ noteID: NoteID, revision: UInt64, text: String, session: CollectionToken) -> RecoveryRecord {
        RecoveryRecord(id: UUID(), noteID: noteID, collectionToken: session,
            originalURL: URL(fileURLWithPath: "/o.txt"), baseRevision: nil, editRevision: EditRevision(rawValue: revision),
            text: text, createdAt: .distantPast, reason: .saveFailure)
    }

    private func makeJournalStore() throws -> (TestFixture, RecoveryStore) {
        let fixture = try TestFixture()
        return (fixture, RecoveryStore(root: fixture.root, fault: { _ in }))
    }

    func testJournalOfNewSessionKeepsEarlierDraftDetached() throws {
        // Lower, equal, and higher revisions: revision numbers of two sessions do not compare.
        for revision: UInt64 in [1, 10, 11] {
            for removed in [false, true] {
                let (fixture, store) = try makeJournalStore()
                let id = NoteID()
                var earlier = draft(id, revision: 10, text: "earlier draft", session: CollectionToken())
                earlier.trackingRemoved = removed
                try store.write(earlier)
                let current = draft(id, revision: revision, text: "new edit", session: CollectionToken())

                var writer = JournalWriter(store: store)
                try writer.persist(current)

                XCTAssertEqual(try RecoveryStore.decode(Data(contentsOf: store.url(id))), current)
                XCTAssertEqual(Set(store.load().records.map(\.text)), ["earlier draft", "new edit"])
                XCTAssertTrue(store.load().diagnostics.isEmpty)
                withExtendedLifetime(fixture) {}
            }
        }
    }

    func testLaterEditOfSameSessionReplacesJournalWithoutDetachedCopy() throws {
        let (fixture, store) = try makeJournalStore()
        let id = NoteID(), session = CollectionToken()
        for reopened in [false, true] {
            var writer = JournalWriter(store: store)
            try writer.persist(draft(id, revision: 1, text: "one", session: session))
            if reopened { writer = JournalWriter(store: store) }
            try writer.persist(draft(id, revision: 2, text: "two", session: session))
            XCTAssertEqual(store.load().records.map(\.text), ["two"])
            try store.forget(id)
        }
        withExtendedLifetime(fixture) {}
    }

    func testJournalWriterRechecksSlotChangedSinceItsLastWrite() throws {
        let (fixture, store) = try makeJournalStore()
        let id = NoteID(), session = CollectionToken()
        let first = draft(id, revision: 1, text: "one", session: session)
        var writer = JournalWriter(store: store)
        try writer.persist(first)

        // An unchanged record is durable only while its file exists.
        try FileManager.default.removeItem(at: store.url(id))
        try writer.persist(first)
        XCTAssertEqual(store.load().records, [first])

        try Data("damaged".utf8).write(to: store.url(id))
        try writer.persist(first)
        XCTAssertEqual(store.load().records, [first])

        // Text from another writer is not ours to replace.
        try store.write(draft(id, revision: 1, text: "other", session: CollectionToken()))
        try writer.persist(draft(id, revision: 2, text: "two", session: session))
        XCTAssertEqual(Set(store.load().records.map(\.text)), ["other", "two"])
        withExtendedLifetime(fixture) {}
    }

    func testJournalOfLaterFormatIsReportedAsUnsupportedAndPreserved() throws {
        let (fixture, store) = try makeJournalStore()
        let record = draft(NoteID(), revision: 1, text: "one", session: CollectionToken())
        let bytes = Data("RAMNOTES-JOURNAL 3\n{}\nchecksum\nbody".utf8)
        XCTAssertNil(try RecoveryStore.decode(bytes))
        try bytes.write(to: store.url(record.noteID))
        XCTAssertThrowsError(try store.persist(record)) { error in
            guard case NoteOperationError.inputOutput = error else { return XCTFail("Unexpected error \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: store.url(record.noteID)), bytes)
        withExtendedLifetime(fixture) {}
    }

    func testJournalsLoadThroughUnstandardizedRoot() throws {
        let fixture = try TestFixture()
        let real = fixture.root.appendingPathComponent("Real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        for root in [real.appendingPathComponent("../Real"), real.appendingPathComponent(".")] {
            let store = RecoveryStore(root: root, fault: { _ in })
            let active = draft(NoteID(), revision: 1, text: "active", session: CollectionToken())
            var detached = draft(NoteID(), revision: 1, text: "detached", session: CollectionToken())
            detached.trackingRemoved = true
            try store.write(active)
            try store.retain(detached)
            XCTAssertEqual(Set(store.load().records.map(\.text)), ["active", "detached"], root.path)
            XCTAssertEqual(store.load().diagnostics, [], root.path)
            try store.forget([active.noteID, detached.noteID])
        }
    }

    func testBatchForgetRemovesOnlyNamedNotes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecoveryStore(root: root, fault: { _ in })
        let ids = [NoteID(), NoteID(), NoteID()]
        for id in ids {
            try store.write(RecoveryRecord(id: UUID(), noteID: id, collectionToken: CollectionToken(),
                originalURL: URL(fileURLWithPath: "/o.txt"), baseRevision: nil, editRevision: EditRevision(rawValue: 1),
                text: "t", createdAt: .distantPast, reason: .saveFailure))
        }
        let failures = try store.forget(Set(ids.prefix(2)))
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(store.load().records.map(\.noteID), [ids[2]])
    }
}
