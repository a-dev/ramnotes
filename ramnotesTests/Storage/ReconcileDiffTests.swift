import ramnotesDomain
import XCTest
@testable import ramnotes

/// Pure reconcile decisions. No disk, no store, no sleeps.
final class ReconcileDiffTests: XCTestCase {
    private let token = CollectionToken()
    private let id = NoteID()
    private let url = URL(fileURLWithPath: "/notes/a.txt")
    private let movedURL = URL(fileURLWithPath: "/notes/b.txt")

    private func rev(_ f: String) -> FileRevision { FileRevision(fingerprint: f, modifiedAt: Date(timeIntervalSince1970: 0)) }

    private func note(_ url: URL? = nil, _ f: String = "1", _ availability: NoteAvailability = .available) -> NoteSnapshot {
        NoteSnapshot(id: id, collectionToken: token, fileURL: url ?? self.url, fileRevision: rev(f), text: "t", availability: availability)
    }

    private func edit(base: String = "1") -> EditSnapshot {
        EditSnapshot(id: id, collectionToken: token, revision: EditRevision(rawValue: 2), baseRevision: rev(base), text: "local")
    }

    private func diff(previous: [NoteSnapshot], scanned: [NoteSnapshot], pending: [EditSnapshot] = [],
                      session: CollectionSession = CollectionSession(), missing: Set<NoteID> = []) -> ReconcileDiff {
        var edits = EditState()
        for e in pending { edits.pending[e.id] = e }
        return ReconcileDiff(previous: Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) }), scanned: scanned,
                             edits: edits, session: session, missingFiles: missing)
    }

    func testNewNoteIsDiscoveredAndUnchangedNoteHasNoEffect() {
        XCTAssertTrue(diff(previous: [note()], scanned: [note()]).effects.isEmpty)
        guard case .discovered(let n)? = diff(previous: [], scanned: [note()]).effects.first else { return XCTFail() }
        XCTAssertEqual(n.fileObservation, .disk)
    }

    func testChangedAndRemovedNotes() {
        guard case .changed(let n)? = diff(previous: [note()], scanned: [note(nil, "2")]).effects.first else { return XCTFail() }
        XCTAssertEqual(n.fileRevision, rev("2"))
        guard case .removed(let removed)? = diff(previous: [note()], scanned: []).effects.first else { return XCTFail() }
        XCTAssertEqual(removed, id)
    }

    func testRepeatedScanEntryKeepsOneNoteWithTheReadableFile() {
        let unreadable = note(movedURL, "1", .unavailable(reason: "review"))
        for scanned in [[note(), unreadable], [unreadable, note()]] {
            let result = diff(previous: [note()], scanned: scanned)
            XCTAssertEqual(result.current.map(\.fileURL), [url])
            XCTAssertEqual(result.records[id]?.availability, .available)
            XCTAssertTrue(result.effects.isEmpty)
            XCTAssertEqual(diff(previous: [], scanned: scanned).effects.count, 1)
        }
    }

    func testOwnWriteIsObserved() {
        var session = CollectionSession()
        session.lastWritten[id] = rev("2")
        XCTAssertEqual(diff(previous: [], scanned: [note(nil, "2")], session: session).current.first?.fileObservation, .ownWrite)
    }

    func testTrashedNoteWithEditIsRetained() {
        let effects = diff(previous: [note()], scanned: [note(nil, "1", .trashed)], pending: [edit()]).effects
        guard case .retainTrashed(_, let old, let disk)? = effects.first else { return XCTFail() }
        XCTAssertEqual(old.availability, .available)
        XCTAssertEqual(disk.availability, .trashed)
        guard case .publish? = diff(previous: [note()], scanned: [note(nil, "1", .trashed)]).effects.first else { return XCTFail() }
    }

    func testWritingNoteKeepsOldTextAndPublishesMove() {
        var session = CollectionSession()
        session.writing = [id]
        guard case .keep? = diff(previous: [note()], scanned: [note(nil, "2")], session: session).effects.first else { return XCTFail() }
        guard case .publish(let moved)? = diff(previous: [note()], scanned: [note(movedURL, "2")], session: session).effects.first
        else { return XCTFail() }
        XCTAssertEqual(moved.fileURL, movedURL)
        XCTAssertEqual(moved.fileRevision, rev("1"))
    }

    func testWritingNoteThatMovesAndBecomesUnavailableKeepsAccessFailure() {
        let failure = NoteAccessFailure(reason: .folderAuthorization, domain: NSCocoaErrorDomain, code: 257, message: "denied")
        var session = CollectionSession()
        session.writing = [id]
        var disk = note(movedURL, "2", .unavailable(reason: "denied"))
        disk.accessFailure = failure
        disk.locationRevision = LocationRevision(rawValue: 1)
        disk.createdAt = Date(timeIntervalSince1970: 9)
        var old = note()
        old.fileObservation = .disk
        old.editRevision = EditRevision(rawValue: 3)
        guard case .publish(let moved)? = diff(previous: [old], scanned: [disk], session: session).effects.first else { return XCTFail() }
        XCTAssertEqual(moved.accessFailure, failure)
        XCTAssertEqual(moved.availability, disk.availability)
        XCTAssertEqual(moved.fileURL, movedURL)
        XCTAssertEqual(moved.locationRevision, disk.locationRevision)
        XCTAssertEqual(moved.createdAt, disk.createdAt)
        XCTAssertEqual(moved.text, old.text)
        XCTAssertEqual(moved.fileRevision, old.fileRevision)
        XCTAssertEqual(moved.editRevision, old.editRevision)
        XCTAssertNil(moved.fileObservation)
    }

    func testEditOnChangedFileIsPromoted() {
        guard case .reconcileEdit(let plan)? = diff(previous: [note()], scanned: [note(nil, "2")], pending: [edit()]).effects.first,
              case .promoteChanged(let target) = plan.action else { return XCTFail() }
        XCTAssertEqual(target, url)
        XCTAssertNil(plan.rebound)
    }

    func testEditOnMissingFileIsPromotedOnlyWhenMissing() {
        guard case .reconcileEdit(let gone)? = diff(previous: [note()], scanned: [], pending: [edit()], missing: [id]).effects.first,
              case .promoteMissing = gone.action else { return XCTFail() }
        guard case .reconcileEdit(let unreadable)? = diff(previous: [note()], scanned: [], pending: [edit()]).effects.first
        else { return XCTFail() }
        XCTAssertEqual(unreadable.action, ReconcileDiff.Action.none)
    }

    func testMovedEditIsReboundWithoutPromotion() {
        guard case .reconcileEdit(let plan)? = diff(previous: [note()], scanned: [note(movedURL)], pending: [edit()]).effects.first
        else { return XCTFail() }
        XCTAssertNotNil(plan.rebound)
        XCTAssertEqual(plan.action, ReconcileDiff.Action.none)
    }

    func testOwnWriteUnderEditRefreshesJournal() {
        var session = CollectionSession()
        session.lastWritten[id] = rev("2")
        session.journalRecords[id] = nil
        guard case .reconcileEdit(let noJournal)? = diff(previous: [note()], scanned: [note(nil, "2")], pending: [edit()],
                                                         session: session).effects.first else { return XCTFail() }
        XCTAssertEqual(noJournal.action, ReconcileDiff.Action.none)
        guard case .reconcileEdit(let moved)? = diff(previous: [note()], scanned: [note(movedURL, "2")], pending: [edit()],
                                                     session: session).effects.first else { return XCTFail() }
        XCTAssertEqual(moved.action, .refreshJournal)
    }
}
