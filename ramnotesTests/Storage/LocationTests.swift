import ramnotesDomain
import XCTest
import Synchronization
import Darwin
@testable import ramnotes

final class LocationTests: XCTestCase {
    func testFolderSetupCancellationAndRelaunch() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        do {
            _ = try await store.setUpNotesFolder(nil)
            XCTFail("Cancelled setup opened a folder")
        } catch NoteOperationError.cancelled {}
        let pending = await store.needsFolderSetup
        XCTAssertTrue(pending)
        let destination = fixture.root.appendingPathComponent("Chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let selection = try await store.setUpNotesFolder(destination)
        let note = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
        XCTAssertEqual(note.fileURL.deletingLastPathComponent().path, destination.path)
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let needsSetup = await restarted.needsFolderSetup
        XCTAssertFalse(needsSetup)
        let reopened = try await restarted.openSelectedFolder()
        XCTAssertEqual(reopened.notes.first?.id, note.id)
    }

    func testFolderSetupMigratesLegacyNotesWithoutOverwritingFiles() async throws {
        let fixture = try TestFixture()
        let (_, note, destination) = try await setup(fixture)
        let existing = destination.appendingPathComponent(note.fileURL.lastPathComponent)
        try Data("existing".utf8).write(to: existing)
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selected = try await restarted.setUpNotesFolder(destination)
        let moved = try XCTUnwrap(selected.notes.first { $0.id == note.id })
        XCTAssertEqual(moved.fileURL.deletingLastPathComponent().path, destination.path)
        XCTAssertEqual(try Data(contentsOf: moved.fileURL), Data("retained content".utf8))
        XCTAssertEqual(try Data(contentsOf: existing), Data("existing".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.fileURL.path))
    }

    func testRegisterFilePreservesOriginalAndIdentityAcrossRestart() async throws {
        let fixture = try TestFixture()
        let external = fixture.root.appendingPathComponent("external.txt")
        try Data("original text".utf8).write(to: external)
        var fileOnlyHooks = hooks
        fileOnlyHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileOnlyHooks)
        let selection = try await store.openSelectedFolder()
        let first = try await store.registerFile(external, collectionToken: selection.collectionToken)
        let again = try await store.registerFile(external, collectionToken: selection.collectionToken)
        XCTAssertEqual(first.id, again.id)
        XCTAssertEqual(first.fileURL, external)
        XCTAssertEqual(first.text, "original text")
        XCTAssertEqual(try String(contentsOf: external, encoding: .utf8), "original text")
        let edit = EditSnapshot(id: first.id, collectionToken: first.collectionToken,
            revision: EditRevision(rawValue: 1), baseRevision: first.fileRevision, text: "edited original")
        guard case .saved = await store.save(edit) else { return XCTFail("Dropped note could not be saved") }
        XCTAssertEqual(try String(contentsOf: external, encoding: .utf8), "edited original")
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: fileOnlyHooks)
        let reopened = try await restarted.openSelectedFolder()
        XCTAssertEqual(reopened.notes.map(\.id), [first.id])
        XCTAssertEqual(reopened.notes.first?.text, "edited original")
    }

    func testRegisterHardLinkDeduplicatesByVerifiedIdentity() async throws {
        let fixture = try TestFixture()
        let original = fixture.root.appendingPathComponent("original.txt")
        let hardLink = fixture.root.appendingPathComponent("hard-link.txt")
        try Data("same file".utf8).write(to: original)
        try FileManager.default.linkItem(at: original, to: hardLink)
        var fileOnlyHooks = hooks
        fileOnlyHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileOnlyHooks)
        let selection = try await store.openSelectedFolder()

        let first = try await store.registerFile(original, collectionToken: selection.collectionToken)
        let second = try await store.registerFile(hardLink, collectionToken: selection.collectionToken)

        XCTAssertEqual(second.id, first.id)
        let records = await store.records
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(try Data(contentsOf: original), Data("same file".utf8))
        XCTAssertEqual(try Data(contentsOf: hardLink), Data("same file".utf8))
    }

    func testRegisterFilesKeepsSuccessfulBatchEntriesWhenAnotherFileFails() async throws {
        let fixture = try TestFixture()
        let valid = fixture.root.appendingPathComponent("valid.txt")
        let invalid = fixture.root.appendingPathComponent("invalid.txt")
        try Data("valid text".utf8).write(to: valid)
        try Data([0xff, 0xfe]).write(to: invalid)
        var fileOnlyHooks = hooks
        fileOnlyHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileOnlyHooks)
        let selection = try await store.openSelectedFolder()

        let results = await store.registerFiles([valid, invalid], collectionToken: selection.collectionToken)

        XCTAssertEqual(results.map(\.url), [valid, invalid])
        guard case let .added(registered) = results[0].outcome else { return XCTFail("Valid file was not registered") }
        XCTAssertEqual(registered.fileURL, valid)
        guard case .failed = results[1].outcome else { return XCTFail("Invalid UTF-8 file was accepted") }
        let records = await store.records
        XCTAssertEqual(records.values.map(\.id), [registered.id])
        XCTAssertEqual(try Data(contentsOf: invalid), Data([0xff, 0xfe]))
    }

    func testFileOnlyRepeatedSavesAndRestartPreserveBytesAndMetadata() async throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("external.txt")
        try Data([0xef, 0xbb, 0xbf] + Array("original\r\n".utf8)).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
        var fileHooks = hooks
        fileHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileHooks)
        let selection = try await store.openSelectedFolder()
        var note = try await store.registerFile(url, collectionToken: selection.collectionToken)
        let id = note.id
        for revision in 1...3 {
            let edit = EditSnapshot(id: id, collectionToken: note.collectionToken,
                revision: EditRevision(rawValue: UInt64(revision)), baseRevision: note.fileRevision,
                text: "save \(revision) 🌍\nnext\n", locationRevision: note.locationRevision)
            guard case .saved = await store.save(edit) else { return XCTFail("Repeated file save failed") }
            note = try await store.read(id, collectionToken: note.collectionToken)
            XCTAssertEqual(try Data(contentsOf: url), Data([0xef, 0xbb, 0xbf] + Array("save \(revision) 🌍\r\nnext\r\n".utf8)))
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o640)
        }
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: fileHooks)
        let reopened = try await restarted.openSelectedFolder()
        let restored = try XCTUnwrap(reopened.notes.first { $0.id == id })
        let edit = EditSnapshot(id: id, collectionToken: restored.collectionToken,
            revision: EditRevision(rawValue: 4), baseRevision: restored.fileRevision,
            text: "after restart\n", locationRevision: restored.locationRevision)
        guard case .saved = await restarted.save(edit) else { return XCTFail("Restarted file save failed") }
        XCTAssertEqual(try Data(contentsOf: url), Data([0xef, 0xbb, 0xbf] + Array("after restart\r\n".utf8)))
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(StorageFiles.temporaryPrefix) })
    }

    func testFileSaveCheckpointFailuresKeepJournalAndAllowRetry() async throws {
        for failBookmark in [true, false] {
            let fixture = try TestFixture()
            let url = fixture.root.appendingPathComponent("external.txt")
            try Data("original".utf8).write(to: url)
            let fail = Mutex(false)
            var fileHooks = hooks
            fileHooks.bookmark = { url in
                if failBookmark && fail.withLock({ $0 }) { throw NoteOperationError.inputOutput("bookmark failed") }
                return Data(url.path.utf8)
            }
            let catalog = fixture.root.appendingPathComponent("collection.json")
            let store = try NoteStore(support: fixture.root, fault: { stage in
                if case .destination = stage, fail.withLock({ $0 }), !failBookmark {
                    try FileManager.default.removeItem(at: catalog)
                    try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: false)
                }
            }, folderAccessHooks: fileHooks)
            let selection = try await store.openSelectedFolder()
            let note = try await store.registerFile(url, collectionToken: selection.collectionToken)
            let catalogBytes = try Data(contentsOf: catalog)
            fail.withLock { $0 = true }
            let edit = EditSnapshot(id: note.id, collectionToken: note.collectionToken,
                revision: EditRevision(rawValue: 1), baseRevision: note.fileRevision, text: "retained")
            guard case .failed = await store.save(edit) else { return XCTFail("Checkpoint failure was ignored") }
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "retained")
            let retained = await store.retainedBuffer(note.id)
            XCTAssertEqual(retained?.text, edit.text)
            let recovery = await store.retainedRecovery()
            XCTAssertTrue(recovery.edits.contains { $0.noteID == note.id && $0.text == edit.text })
            fail.withLock { $0 = false }
            if !failBookmark {
                try FileManager.default.removeItem(at: catalog)
                try catalogBytes.write(to: catalog)
            }
            guard case .saved = await store.retry(note.id) else { return XCTFail("Checkpoint retry failed") }
            let remaining = await store.retainedRecovery()
            XCTAssertFalse(remaining.edits.contains { $0.noteID == note.id })
        }
    }

    func testExternalReplacementDuringSaveReadPreservesExternalBytes() async throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("external.txt")
        try Data("original".utf8).write(to: url)
        let replaceOnRead = Mutex(false)
        let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks, readBody: { target in
            let data = try Data(contentsOf: target)
            if target == url, replaceOnRead.withLock({ flag in let old = flag; flag = false; return old }) {
                // Simulate an uncooperative writer replacing the resource after our initial identity check.
                try StorageFiles.atomic(Data("external replacement".utf8), at: target)
            }
            return data
        })
        let selection = try await store.openSelectedFolder()
        let note = try await store.registerFile(url, collectionToken: selection.collectionToken)
        replaceOnRead.withLock { $0 = true }
        let edit = EditSnapshot(id: note.id, collectionToken: note.collectionToken,
            revision: EditRevision(rawValue: 1), baseRevision: note.fileRevision, text: "retained local text")
        guard case let .recovered(recovery) = await store.save(edit) else { return XCTFail("Replacement must require conflict recovery") }
        XCTAssertEqual(recovery.text, edit.text)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "external replacement")
    }

    func testDocumentStagingFailurePreservesOriginalBytes() throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("external.txt")
        let original = Data("original".utf8)
        try original.write(to: url)
        XCTAssertThrowsError(try StorageFiles.saveAuthorizedFile(Data("new".utf8), at: url,
            afterStaging: { _ in throw NoteOperationError.inputOutput("staged failure") }))
        XCTAssertEqual(try Data(contentsOf: url), original)
        try StorageFiles.saveAuthorizedFile(Data("retry".utf8), at: url)
        XCTAssertEqual(try Data(contentsOf: url), Data("retry".utf8))
    }

    func testRegisterFileRejectsInvalidContentWithoutTrackingIt() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selection = try await store.openSelectedFolder()
        let external = fixture.root.appendingPathComponent("invalid.txt")
        try Data([0xff, 0xfe]).write(to: external)
        do {
            _ = try await store.registerFile(external, collectionToken: selection.collectionToken)
            XCTFail("Invalid UTF-8 accepted")
        } catch {}
        let notes = await store.records
        XCTAssertTrue(notes.isEmpty)
        XCTAssertEqual(try Data(contentsOf: external), Data([0xff, 0xfe]))
    }

    private var hooks: FolderAccessHooks {
        FolderAccessHooks(bookmark: { Data($0.path.utf8) }, resolve: { (URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)), false) }, start: { _ in true }, stop: { _ in })
    }

    private func setup(_ fixture: TestFixture, fault: @escaping StorageFault = { _ in }) async throws -> (NoteStore, NoteSnapshot, URL) {
        let store = try NoteStore(support: fixture.root, fault: fault, folderAccessHooks: hooks)
        let selection = try await store.openSelectedFolder()
        let note = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
        let edit = EditSnapshot(id: note.id, collectionToken: note.collectionToken, revision: EditRevision(rawValue: 1), baseRevision: note.fileRevision, text: "retained content")
        guard case .saved = await store.save(edit) else { throw NoteOperationError.unavailable }
        let saved = try await store.read(note.id, collectionToken: note.collectionToken)
        let destination = fixture.root.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        return (store, saved, destination)
    }

    private func move(_ store: NoteStore, _ note: NoteSnapshot, to url: URL) async -> NoteMoveResult {
        await store.moveNote(note.id, to: url, collectionToken: note.collectionToken, locationRevision: note.locationRevision, editRevision: note.editRevision)
    }

    func testFileOnlyMovePreservesIdentityAndReconcilesAfterRestart() async throws {
        for interrupted in [false, true] {
            let fixture = try TestFixture()
            var fileHooks = hooks
            fileHooks.start = { $0.pathExtension == "txt" }
            let bookmark = fileHooks.bookmark
            fileHooks.bookmark = { url in
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw CocoaError(.fileNoSuchFile)
                }
                return try bookmark(url)
            }
            let store = try NoteStore(support: fixture.root, fault: {
                if interrupted && $0 == .moveVerified { throw NoteOperationError.cancelled }
            }, folderAccessHooks: fileHooks)
            let selection = try await store.openSelectedFolder()
            let note = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
            let directory = fixture.root.appendingPathComponent("Destination", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = directory.appendingPathComponent("renamed.txt")
            let bytes = try Data(contentsOf: note.fileURL)
            let result = await move(store, note, to: target)
            if interrupted {
                guard case .interrupted = result.outcome else { return XCTFail("Expected interrupted move: \(result.outcome)") }
            } else {
                guard case .moved = result.outcome else { return XCTFail("Expected move: \(result.outcome)") }
            }
            let restarted = try NoteStore(support: fixture.root, folderAccessHooks: fileHooks)
            let reopened = try await restarted.openSelectedFolder()
            let moved = try await restarted.read(note.id, collectionToken: reopened.collectionToken)
            XCTAssertEqual(moved.id, note.id)
            XCTAssertEqual(moved.fileURL, target)
            XCTAssertEqual(try Data(contentsOf: target), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: note.fileURL.path))
        }
    }

    func testMovePreservesIdentityBytesTimestampAndRejectsOldSaveAcrossRestart() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture)
        let bytes = try Data(contentsOf: note.fileURL)
        let target = directory.appendingPathComponent("Unicode 文.txt")
        let result = await move(store, note, to: target)
        guard case .moved = result.outcome else { return XCTFail("Expected move: \(result.outcome)") }
        XCTAssertEqual(result.location.id, note.id)
        XCTAssertEqual(result.location.revision.rawValue, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.fileURL.path))
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        let moved = try await store.read(note.id, collectionToken: note.collectionToken)
        XCTAssertEqual(moved.fileRevision, note.fileRevision)
        let stale = EditSnapshot(id: note.id, collectionToken: note.collectionToken, revision: EditRevision(rawValue: 2), baseRevision: note.fileRevision, text: "stale")
        guard case .failed(.staleLocation) = await store.save(stale) else { return XCTFail("Old location accepted") }
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selection = try await restarted.openSelectedFolder()
        XCTAssertEqual(selection.notes.first(where: { $0.fileURL == target })?.id, note.id)
        XCTAssertEqual(selection.notes.count, 1)
    }

    func testNoOpCollisionCaseRenameAndInvalidName() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture)
        guard case .unchanged = await move(store, note, to: note.fileURL).outcome else { return XCTFail("No-op failed") }
        let occupied = directory.appendingPathComponent("occupied.txt")
        try Data("other".utf8).write(to: occupied)
        guard case .failed(.destinationOccupied) = await move(store, note, to: occupied).outcome else { return XCTFail("Collision not reported") }
        guard case .failed(.invalidFilename) = await move(store, note, to: directory.appendingPathComponent(".txt")).outcome else { return XCTFail("Name accepted") }
        XCTAssertEqual(try String(contentsOf: occupied, encoding: .utf8), "other")
        let target = note.fileURL.deletingLastPathComponent().appendingPathComponent(note.fileURL.lastPathComponent.uppercased())
        guard case .moved = await move(store, note, to: target).outcome else { return XCTFail("Case-only rename failed") }
        XCTAssertEqual(try Data(contentsOf: target), Data(note.text.utf8))
        let names = try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path)
        XCTAssertTrue(names.contains(target.lastPathComponent))
        XCTAssertFalse(names.contains(note.fileURL.lastPathComponent))
    }

    func testRestartAtEveryDurableMoveBoundary() async throws {
        for stage in [StorageStage.movePrepared, .moveAfterFilesystem, .moveVerified, .moveSourceRemoved, .moveCatalog, .moveComplete] {
            let fixture = try TestFixture()
            let (store, note, directory) = try await setup(fixture, fault: { if $0 == stage { throw NoteOperationError.inputOutput("interruption") } })
            let target = directory.appendingPathComponent("moved.txt")
            guard case .interrupted = await move(store, note, to: target).outcome else { return XCTFail("Expected interruption at \(stage)") }
            XCTAssertTrue(FileManager.default.fileExists(atPath: note.fileURL.path) || FileManager.default.fileExists(atPath: target.path))
            let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let selection = try await restarted.openSelectedFolder()
            XCTAssertEqual(selection.notes.count, 1, "\(stage)")
            XCTAssertEqual(selection.notes.first?.id, note.id, "\(stage)")
            XCTAssertEqual(selection.notes.first?.fileURL, target, "\(stage)")
            let operations = await restarted.unfinishedLocationOperations()
            XCTAssertTrue(operations.isEmpty, "\(stage)")
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), note.text)
        }
    }

    /// Forces the cross-volume path with an intent already on disk. This covers branches
    /// and faults only. Tests on a real mounted volume are separate.
    private func prepareCopy(_ fixture: TestFixture) async throws -> (NoteSnapshot, URL, UUID) {
        let (store, note, directory) = try await setup(fixture, fault: { if $0 == .movePrepared { throw NoteOperationError.cancelled } })
        let target = directory.appendingPathComponent("copy.txt")
        let result = await move(store, note, to: target)
        guard case let .interrupted(id, _) = result.outcome else { throw NoteOperationError.unavailable }
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        catalog.operations[id]?.transfer = .copy
        try CatalogPersistence.save(catalog, at: catalogURL)
        return (note, target, id)
    }

    func testCopyPreservesBytesPermissionsTimestampAndCleansOnlyVerifiedSource() async throws {
        let fixture = try TestFixture()
        let (note, target, _) = try await prepareCopy(fixture)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: note.fileURL.path)
        let attribute = Data("disposable extended metadata".utf8)
        let set = attribute.withUnsafeBytes { setxattr(note.fileURL.path, "dev.ramnotes.cp03", $0.baseAddress, $0.count, 0, 0) }
        XCTAssertEqual(set, 0)
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selection = try await restarted.openSelectedFolder()
        XCTAssertEqual(selection.notes.first?.id, note.id)
        XCTAssertEqual(selection.notes.first?.fileRevision, note.fileRevision)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o640)
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.fileURL.path))
        var restored = Data(count: attribute.count)
        let count = restored.withUnsafeMutableBytes { getxattr(target.path, "dev.ramnotes.cp03", $0.baseAddress, $0.count, 0, 0) }
        XCTAssertEqual(count, attribute.count)
        XCTAssertEqual(restored, attribute)
    }

    /// The coordinator can hand back a URL other than the recorded path. Verify the file that
    /// the effects will touch.
    func testMoveEffectsVerifyTheCoordinatedSource() async throws {
        let fixture = try TestFixture()
        let (note, target, id) = try await prepareCopy(fixture)
        let catalog = try CatalogPersistence.load(at: fixture.root.appendingPathComponent("collection.json"))
        var operation = try XCTUnwrap(catalog.operations[id])
        let other = note.fileURL.deletingLastPathComponent().appendingPathComponent("other.txt")
        try Data(contentsOf: note.fileURL).write(to: other)
        try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(note.fileRevision).modifiedAt], ofItemAtPath: other.path)

        XCTAssertThrowsError(try LocationFiles.createDestination(operation, from: other, to: target,
            coordinator: NSFileCoordinator(), fault: { _ in }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))

        try StorageFiles.copyExclusive(note.fileURL, to: target)
        operation.destinationResource = try LocationFiles.evidence(target)
        XCTAssertThrowsError(try LocationFiles.removeSource(operation, from: other, to: target,
            coordinator: NSFileCoordinator(), syncParentDirectory: true, fault: { _ in }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: note.fileURL.path))
    }

    func testCopyRemovalFailureRetainsBothAndRetriesWithoutCopyingAgain() async throws {
        let fixture = try TestFixture()
        let (note, target, id) = try await prepareCopy(fixture)
        let restarted = try NoteStore(support: fixture.root, fault: { if $0 == .moveSourceRemoval { throw NoteOperationError.permissionDenied } }, folderAccessHooks: hooks)
        let selection = try await restarted.openSelectedFolder()
        XCTAssertFalse(selection.recoveryDiagnostics.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: note.fileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        let destinationIdentity = try StorageFiles.fileResourceID(target)
        let retried = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        _ = try await retried.openSelectedFolder()
        XCTAssertEqual(try StorageFiles.fileResourceID(target), destinationIdentity)
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.fileURL.path))
        let catalog = try CatalogPersistence.load(at: fixture.root.appendingPathComponent("collection.json"))
        XCTAssertEqual(catalog.operations[id]?.stage, .complete)
    }

    func testExternalSourceEditAfterCopyIsNeverRemoved() async throws {
        let fixture = try TestFixture()
        let (note, target, _) = try await prepareCopy(fixture)
        let restarted = try NoteStore(support: fixture.root, fault: { stage in
            if stage == .moveSourceRemoval { try Data("external change".utf8).write(to: note.fileURL) }
        }, folderAccessHooks: hooks)
        let selection = try await restarted.openSelectedFolder()
        XCTAssertFalse(selection.recoveryDiagnostics.isEmpty)
        XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), "external change")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), note.text)
    }

    func testCancellationAfterIntentBeforeFilesystemDoesNotResumeCancelledMove() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture, fault: { if $0 == .movePrepared { throw CancellationError() } })
        let target = directory.appendingPathComponent("cancelled.txt")
        guard case .failed(.cancelled) = await move(store, note, to: target).outcome else { return XCTFail("Expected cancellation") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: note.fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selected = try await restarted.openSelectedFolder()
        XCTAssertEqual(selected.notes.first?.fileURL, note.fileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testRenameGapReconciliationProtectsReplacementAtFormerPath() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture, fault: { if $0 == .moveAfterFilesystem { throw NoteOperationError.cancelled } })
        let target = directory.appendingPathComponent("moved.txt")
        guard case .interrupted = await move(store, note, to: target).outcome else { return XCTFail("Expected gap interruption") }
        try Data("replacement at former path".utf8).write(to: note.fileURL)
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selected = try await restarted.openSelectedFolder()
        XCTAssertEqual(selected.notes.first(where: { $0.fileURL == target })?.id, note.id)
        XCTAssertNotEqual(selected.notes.first(where: { $0.fileURL == note.fileURL })?.id, note.id)
        XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), "replacement at former path")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), note.text)
    }

    func testEditsDuringInterruptedCustomMoveRemainJournaledAndFollowRestart() async throws {
        let fixture = try TestFixture()
        let armed = Mutex(false)
        let (store, initial, directory) = try await setup(fixture, fault: { if $0 == .movePrepared && armed.withLock({ $0 }) { throw NoteOperationError.cancelled } })
        let custom = directory.appendingPathComponent("custom-source.txt")
        guard case .moved = await move(store, initial, to: custom).outcome else { return XCTFail("Initial move failed") }
        let note = try await store.read(initial.id, collectionToken: initial.collectionToken)
        let other = fixture.root.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let target = other.appendingPathComponent("new-location.txt")
        armed.withLock { $0 = true }
        guard case .interrupted = await move(store, note, to: target).outcome else { return XCTFail("Expected interruption") }
        let edit = EditSnapshot(id: note.id, collectionToken: note.collectionToken, revision: EditRevision(rawValue: 2), baseRevision: note.fileRevision,
            text: "typed while cleanup pending", locationRevision: note.locationRevision)
        guard case .failed(.locationOperationPending) = await store.save(edit) else { return XCTFail("Operation guard missing") }
        let durable = await store.retainedRecovery()
        XCTAssertEqual(durable.edits.first?.text, edit.text)
        let canDispose = await store.canDispose(note.id)
        XCTAssertFalse(canDispose)
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selected = try await restarted.openSelectedFolder()
        XCTAssertEqual(selected.notes.first?.id, note.id)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), edit.text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: custom.path))
    }

    func testCustomMoveIntoDefaultDeduplicatesAfterRestart() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture)
        let custom = directory.appendingPathComponent("outside.txt")
        guard case .moved = await move(store, note, to: custom).outcome else { return XCTFail("Move failed") }
        let outside = try await store.read(note.id, collectionToken: note.collectionToken)
        let target = note.fileURL.deletingLastPathComponent().appendingPathComponent("returned.txt")
        guard case .moved = await move(store, outside, to: target).outcome else { return XCTFail("Return move failed") }
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selected = try await restarted.openSelectedFolder()
        XCTAssertEqual(selected.notes.count, 1)
        XCTAssertEqual(selected.notes.first?.id, note.id)
        XCTAssertEqual(selected.notes.first?.locationRevision.rawValue, 2)
    }

    func testDestinationEditBeforeCleanupKeepsVerifiedOriginal() async throws {
        let fixture = try TestFixture()
        let (note, target, _) = try await prepareCopy(fixture)
        let restarted = try NoteStore(support: fixture.root, fault: { stage in
            if stage == .moveSourceRemoval { try Data("external destination edit".utf8).write(to: target) }
        }, folderAccessHooks: hooks)
        let selection = try await restarted.openSelectedFolder()
        XCTAssertFalse(selection.recoveryDiagnostics.isEmpty)
        XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), note.text)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "external destination edit")
    }

    func testMoveRetainsGlobalWindowAppearanceAndRecoveryAssociations() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture)
        let metadata = MetadataStore(root: fixture.root)
        var state = NoteWindowMetadata(isOpen: true, frame: CGRect(x: 12, y: 34, width: 456, height: 567), displayID: 99,
            focusOrder: 7, fileResourceID: nil, lastKnownPath: note.fileURL.path, fontSize: 28)
        state.backgroundTone = .purple
        try await metadata.saveCollection(CollectionMetadata(notes: [note.id: state]))
        guard case .moved = await move(store, note, to: directory.appendingPathComponent("metadata.txt")).outcome else { return XCTFail("Move failed") }
        let reloaded = MetadataStore(root: fixture.root)
        let collection = await reloaded.loadCollection()
        XCTAssertEqual(collection.value.notes[note.id], state)
    }

    func testCopyRestartAtRemovalAndCatalogBoundaries() async throws {
        for stage in [StorageStage.moveAfterSourceRemoval, .moveSourceRemoved, .moveCatalog, .moveComplete] {
            let fixture = try TestFixture()
            let (note, target, _) = try await prepareCopy(fixture)
            let interrupted = try NoteStore(support: fixture.root, fault: { if $0 == stage { throw NoteOperationError.cancelled } }, folderAccessHooks: hooks)
            let first = try await interrupted.openSelectedFolder()
            XCTAssertFalse(first.recoveryDiagnostics.isEmpty, "\(stage)")
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), note.text)
            let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let final = try await restarted.openSelectedFolder()
            XCTAssertEqual(final.notes.first?.id, note.id, "\(stage)")
            XCTAssertEqual(final.notes.count, 1, "\(stage)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: note.fileURL.path))
            XCTAssertEqual(final.notes.first?.fileRevision, note.fileRevision)
        }
    }

    func testRepeatedMoveRetriesKeepOneGrantPerPath() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture, fault: {
            if $0 == .moveCatalog { throw NoteOperationError.permissionDenied }
        })
        guard case .interrupted = await move(store, note, to: directory.appendingPathComponent("moved.txt")).outcome
        else { return XCTFail("Expected interruption") }
        _ = await store.reconcileLocationOperations()
        let first = await store.accessLeases[note.id]?.count
        for _ in 0..<5 { _ = await store.reconcileLocationOperations() }
        let last = await store.accessLeases[note.id]
        XCTAssertGreaterThan(last?.count ?? 0, 0)
        XCTAssertEqual(last?.count, first)
        XCTAssertEqual(Set(last?.map(\.url.path) ?? []).count, last?.count)
    }

    /// A symlink in an ancestor gives one file two spellings. A bookmark returns the other one.
    func testSymlinkedAncestorCausesNoConflictOrRevisionChurn() async throws {
        let fixture = try TestFixture()
        let aliasRoot = try TestFixture()
        let alias = aliasRoot.root.appendingPathComponent("Alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root)
        var aliasHooks = hooks
        let real = fixture.root.path
        aliasHooks.resolve = { data in
            let path = String(decoding: data, as: UTF8.self)
            return (URL(fileURLWithPath: path.hasPrefix(real) ? alias.path + path.dropFirst(real.count) : path), false)
        }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: aliasHooks)
        let selection = try await store.openSelectedFolder()
        let inside = selection.url.appendingPathComponent("inside.txt")
        try Data("inside".utf8).write(to: inside)
        let custom = try directory("Custom", in: fixture).appendingPathComponent("custom.txt")
        try Data("custom".utf8).write(to: custom)
        _ = try await store.registerFile(custom, collectionToken: selection.collectionToken)
        try await store.reconcile(collectionToken: selection.collectionToken)
        let before = await store.records
        XCTAssertEqual(before.count, 2)
        for pass in 0..<3 {
            // A new file ID makes the store resolve the bookmark of the default-folder note again.
            try Data("inside \(pass)".utf8).write(to: inside, options: .atomic)
            try await store.reconcile(collectionToken: selection.collectionToken)
        }
        let after = await store.records
        XCTAssertEqual(Set(after.keys), Set(before.keys))
        for (id, note) in after {
            XCTAssertEqual(note.availability, .available)
            XCTAssertNil(note.accessFailure)
            XCTAssertEqual(note.locationRevision, before[id]?.locationRevision)
            XCTAssertEqual(note.fileURL.path, before[id]?.fileURL.path, "Stored spelling stays")
        }

        // The same folder, chosen by its other spelling, is not a second location of the note.
        let changed = try await store.changeDefaultFolder(to: alias.appendingPathComponent("Custom", isDirectory: true),
            moveExisting: false, from: selection.collectionToken)
        XCTAssertNil(changed.error)
        let tracked = await store.identities.mapping
        XCTAssertEqual(Set(tracked.map(\.id)), Set(before.keys))
    }

    private func directory(_ name: String, in fixture: TestFixture) throws -> URL {
        let url = fixture.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testUncheckpointedCopyNeverDeletesEitherFileBasedOnText() async throws {
        let fixture = try TestFixture()
        let (note, target, _) = try await prepareCopy(fixture)
        try StorageFiles.copyExclusive(note.fileURL, to: target)
        let copiedIdentity = try StorageFiles.fileResourceID(target)
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selection = try await restarted.openSelectedFolder()
        XCTAssertFalse(selection.recoveryDiagnostics.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: note.fileURL.path))
        XCTAssertEqual(try StorageFiles.fileResourceID(target), copiedIdentity)
        let unfinished = await restarted.unfinishedLocationOperations()
        XCTAssertEqual(unfinished.count, 1)
    }

    private static func truncateDate(_ url: URL) throws {
        let date = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))],
                                              ofItemAtPath: url.path)
    }

    /// The state of an operation that failed between the copy and its checkpoint.
    private func leaveUncheckpointedCopy(_ note: NoteSnapshot, _ target: URL) throws {
        try StorageFiles.copyExclusive(note.fileURL, to: target)
        try Self.truncateDate(target)
    }

    func testCopyToCoarseTimestampVolumeCompletes() async throws {
        let fixture = try TestFixture()
        let (note, target, _) = try await prepareCopy(fixture)
        let store = try NoteStore(support: fixture.root, fault: {
            if $0 == .moveAfterFilesystem { try Self.truncateDate(target) }
        }, folderAccessHooks: hooks)
        let selection = try await store.openSelectedFolder()
        XCTAssertEqual(selection.recoveryDiagnostics, [])
        XCTAssertEqual(selection.notes.map(\.fileURL), [target])
        XCTAssertEqual(selection.notes.first?.id, note.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.fileURL.path))
        let unfinished = await store.unfinishedLocationOperations()
        XCTAssertTrue(unfinished.isEmpty)
    }

    func testRetryRecoversOperationStuckAfterItsCopy() async throws {
        let fixture = try TestFixture()
        let (note, target, id) = try await prepareCopy(fixture)
        try leaveUncheckpointedCopy(note, target)
        let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selection = try await store.openSelectedFolder()
        XCTAssertFalse(selection.recoveryDiagnostics.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: note.fileURL.path), "Only the user's Retry continues without a checkpoint")
        let result = try await store.retryLocationOperation(id)
        guard case .moved = result.outcome else { return XCTFail("Retry stayed stuck: \(result)") }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), note.text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.fileURL.path))
        let moved = try await store.read(note.id, collectionToken: selection.collectionToken)
        XCTAssertEqual(moved.fileURL, target)
        // The note accepts edits again.
        let edit = EditSnapshot(id: note.id, collectionToken: selection.collectionToken, revision: EditRevision(rawValue: 9),
            baseRevision: moved.fileRevision, text: "after retry", locationRevision: moved.locationRevision)
        guard case .saved = await store.save(edit) else { return XCTFail("Save stayed blocked") }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "after retry")
    }

    func testRetryReleasesNoteWhenDestinationIsNotProvenOurs() async throws {
        for text in ["other", nil] {
            let fixture = try TestFixture()
            let (note, target, id) = try await prepareCopy(fixture)
            // The same text with another date is also somebody else's file.
            try Data((text ?? note.text).utf8).write(to: target)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: target.path)
            let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let selection = try await store.openSelectedFolder()
            let result = try await store.retryLocationOperation(id)
            guard case .failed(.destinationOccupied) = result.outcome else { return XCTFail("Unexpected: \(result)") }
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), text ?? note.text)
            XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), note.text)
            let current = try await store.read(note.id, collectionToken: selection.collectionToken)
            let again = await store.moveNote(note.id, to: target.deletingLastPathComponent().appendingPathComponent("free.txt"),
                collectionToken: selection.collectionToken, locationRevision: current.locationRevision, editRevision: current.editRevision)
            guard case .moved = again.outcome else { return XCTFail("The note stayed locked: \(again)") }
        }
    }

    func testRetryReleasesNoteWhenVerifiedCopyWasEditedOutside() async throws {
        let fixture = try TestFixture()
        let (note, target, id) = try await prepareCopy(fixture)
        let store = try NoteStore(support: fixture.root, fault: { stage in
            if stage == .moveVerified { try Data("external destination edit".utf8).write(to: target) }
        }, folderAccessHooks: hooks)
        _ = try await store.openSelectedFolder()
        let result = try await store.retryLocationOperation(id)
        guard case .failed(.conflict) = result.outcome else { return XCTFail("Unexpected: \(result)") }
        XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), note.text)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "external destination edit")
        let unfinished = await store.unfinishedLocationOperations()
        XCTAssertTrue(unfinished.isEmpty)
    }

    /// A retry must never read the source as its own copy through another spelling and then delete it.
    func testRetryNeverAdoptsTheSourceAsItsOwnCopy() async throws {
        let fixture = try TestFixture()
        let (note, _, id) = try await prepareCopy(fixture)
        let folder = note.fileURL.deletingLastPathComponent()
        let respelled = folder.appendingPathComponent(note.fileURL.lastPathComponent.uppercased())
        try XCTSkipUnless(FileManager.default.fileExists(atPath: respelled.path), "The volume distinguishes case")
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        catalog.operations[id]?.destination = NoteAccessDescriptor(url: folder, bookmark: nil, scope: .appContainer)
        catalog.operations[id]?.destinationParentResource = try StorageFiles.resourceID(folder)
        catalog.operations[id]?.destinationName = respelled.lastPathComponent
        try CatalogPersistence.save(catalog, at: catalogURL)
        let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        _ = try await store.openSelectedFolder()
        _ = try await store.retryLocationOperation(id)
        XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), note.text)
    }

    func testMoveOntoPathOfMissingNoteIsRejectedBeforeAnyEffect() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture)
        let target = directory.appendingPathComponent("target.txt")
        try Data("other note".utf8).write(to: target)
        let other = try await store.registerFile(target, collectionToken: note.collectionToken)
        try FileManager.default.removeItem(at: target)
        for name in ["target.txt", "Target.txt"] {
            let result = await move(store, note, to: directory.appendingPathComponent(name))
            guard case .failed(.destinationOccupied) = result.outcome else { return XCTFail("Unexpected: \(result)") }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: note.fileURL.path))
        let state = await (store.identities.identity(other.id), store.unfinishedLocationOperations())
        XCTAssertNotNil(state.0)
        XCTAssertTrue(state.1.isEmpty)
    }

    /// The source is already gone and another note holds the destination path in the catalog.
    func testOperationStuckAfterSourceRemovalCommitsNextToOtherRegistration() async throws {
        for duplicate in [false, true] {
            let fixture = try TestFixture()
            let (store, note, directory) = try await setup(fixture, fault: { if $0 == .moveCatalog { throw NoteOperationError.cancelled } })
            let target = directory.appendingPathComponent("target.txt")
            guard case let .interrupted(id, _) = await move(store, note, to: target).outcome else { return XCTFail("Expected interruption") }
            let catalogURL = fixture.root.appendingPathComponent("collection.json")
            var catalog = try CatalogPersistence.load(at: catalogURL)
            XCTAssertEqual(catalog.operations[id]?.stage, .sourceRemoved)
            let other = NoteLocationRecord(id: NoteID(), resource: duplicate ? try LocationFiles.evidence(target) : "vol:gone:1",
                path: target.path, parentResource: try StorageFiles.resourceID(directory),
                fileAccess: NoteAccessDescriptor(url: target, bookmark: Data(target.path.utf8), scope: .file))
            catalog.notes[other.id] = other
            try CatalogPersistence.save(catalog, at: catalogURL)

            let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let selection = try await restarted.openSelectedFolder()
            XCTAssertEqual(selection.recoveryDiagnostics, [])
            let moved = try XCTUnwrap(selection.notes.first { $0.id == note.id })
            XCTAssertEqual(moved.fileURL, target)
            XCTAssertEqual(moved.text, note.text)
            let read = try await restarted.read(note.id, collectionToken: selection.collectionToken)
            XCTAssertEqual(read.text, note.text)
            let state = await (restarted.unfinishedLocationOperations(), restarted.identities.identity(other.id))
            XCTAssertTrue(state.0.isEmpty)
            if duplicate { XCTAssertNil(state.1, "One file is one note") }
            else { XCTAssertNotNil(state.1, "A missing custom-path note stays for Locate or Remove") }
        }
    }

    /// A crash came between a copy into the default folder and its checkpoint.
    private func leaveCopyInDefaultFolder(_ fixture: TestFixture, fileScope: Bool = false) async throws -> (NoteSnapshot, URL, UUID) {
        let custom = try directory("Custom", in: fixture).appendingPathComponent("custom.txt")
        try Data("only copy".utf8).write(to: custom)
        let store = try NoteStore(support: fixture.root, fault: { if $0 == .movePrepared { throw NoteOperationError.cancelled } }, folderAccessHooks: hooks)
        let selection = try await store.openSelectedFolder()
        let target = selection.url.appendingPathComponent("moved.txt")
        let note = try await store.registerFile(custom, collectionToken: selection.collectionToken)
        guard case let .interrupted(id, _) = await move(store, note, to: target).outcome else { throw NoteOperationError.unavailable }
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        catalog.operations[id]?.transfer = .copy
        if fileScope { catalog.operations[id]?.destination = NoteAccessDescriptor(url: target, bookmark: nil, scope: .file) }
        try CatalogPersistence.save(catalog, at: catalogURL)
        try StorageFiles.copyExclusive(custom, to: target)
        return (note, target, id)
    }

    func testOnlyRemainingCopyIsListedAndRetryFinishesItsMove() async throws {
        for (fileScope, removesFolder) in [(false, false), (true, false), (false, true), (true, true)] {
            let fixture = try TestFixture()
            let (note, target, id) = try await leaveCopyInDefaultFolder(fixture, fileScope: fileScope)
            try FileManager.default.removeItem(at: removesFolder ? note.fileURL.deletingLastPathComponent() : note.fileURL)
            let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let selection = try await store.openSelectedFolder()
            XCTAssertEqual(selection.notes.filter { $0.availability == .available }.map(\.text), ["only copy"], "The only copy was hidden")
            let result = try await store.retryLocationOperation(id)
            guard case .moved = result.outcome else { return XCTFail("Retry stayed stuck: \(result)") }
            try await store.reconcile(collectionToken: selection.collectionToken)
            let records = await store.records
            XCTAssertEqual(records.keys.map { $0 }, [note.id])
            XCTAssertEqual(records[note.id]?.fileURL, target)
            XCTAssertEqual(records[note.id]?.text, "only copy")
            let unfinished = await store.unfinishedLocationOperations()
            XCTAssertTrue(unfinished.isEmpty)
        }
    }

    func testRetryFreesNoteWhenSourceIsGoneAndTheCopyWasEditedOrDeleted() async throws {
        for text in ["edited copy", nil] {
            let fixture = try TestFixture()
            let (note, target, id) = try await leaveCopyInDefaultFolder(fixture)
            try FileManager.default.removeItem(at: note.fileURL)
            if let text { try Data(text.utf8).write(to: target) } else { try FileManager.default.removeItem(at: target) }
            let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let selection = try await store.openSelectedFolder()
            let result = try await store.retryLocationOperation(id)
            guard case .failed(.conflict) = result.outcome else { return XCTFail("Unexpected: \(result)") }
            try await store.reconcile(collectionToken: selection.collectionToken)
            let records = await store.records
            let missing = try XCTUnwrap(records[note.id])
            XCTAssertEqual(missing.availability, .missingOriginal)
            XCTAssertEqual(records.values.filter { $0.id != note.id }.map(\.text), text.map { [$0] } ?? [])
            try await store.removeUnavailableNote(note.id, collectionToken: selection.collectionToken, locationRevision: missing.locationRevision)
        }
    }

    func testSourceIsMissingOnlyOnAReachableVolume() throws {
        let fixture = try TestFixture()
        let folder = try directory("Gone", in: fixture)
        let url = folder.appendingPathComponent("note.txt")
        try Data("text".utf8).write(to: url)
        let source = NoteLocationRecord(id: NoteID(), resource: nil, path: url.path, parentResource: try StorageFiles.resourceID(folder))
        XCTAssertFalse(LocationFiles.isSourceMissing(source, at: url))
        try FileManager.default.removeItem(at: folder)
        XCTAssertTrue(LocationFiles.isSourceMissing(source, at: url))
        let ejected = NoteLocationRecord(id: NoteID(), resource: nil, path: url.path, parentResource: FolderResourceID(volumeUUID: UUID().uuidString, fileID: 2))
        XCTAssertFalse(LocationFiles.isSourceMissing(ejected, at: url))
    }

    /// The source was removed, the checkpoint was not saved, and somebody else's file took the old path.
    func testRetryFinishesMoveWhenAStrangersFileTookTheSourcePath() async throws {
        for editsCopy in [false, true] {
            let fixture = try TestFixture()
            let (note, target, id) = try await prepareCopy(fixture)
            let crashed = try NoteStore(support: fixture.root, fault: { if $0 == .moveAfterSourceRemoval { throw NoteOperationError.cancelled } }, folderAccessHooks: hooks)
            _ = try await crashed.openSelectedFolder()
            XCTAssertFalse(FileManager.default.fileExists(atPath: note.fileURL.path))
            try Data("stranger".utf8).write(to: note.fileURL)
            if editsCopy { try Data("edited copy".utf8).write(to: target) }
            let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let selection = try await store.openSelectedFolder()
            let result = try await store.retryLocationOperation(id)
            XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), "stranger")
            if editsCopy {
                guard case .failed(.conflict) = result.outcome else { return XCTFail("Unexpected: \(result)") }
                XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "edited copy")
                continue
            }
            guard case .moved = result.outcome else { return XCTFail("The note took the stranger's file: \(result)") }
            try await store.reconcile(collectionToken: selection.collectionToken)
            let records = await store.records
            XCTAssertEqual(records[note.id]?.fileURL, target)
            XCTAssertEqual(records[note.id]?.text, note.text)
            XCTAssertEqual(records.values.filter { $0.id != note.id }.map(\.text), ["stranger"])
        }
    }

    func testRetryFinishesRenameWithoutFileIDsAfterACrash() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture, fault: { if $0 == .moveAfterFilesystem { throw NoteOperationError.cancelled } })
        let target = directory.appendingPathComponent("moved.txt")
        guard case let .interrupted(id, _) = await move(store, note, to: target).outcome else { return XCTFail("Expected interruption") }
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        let saved = try XCTUnwrap(catalog.operations[id])
        var source = saved.source
        source.resource = .noFileID
        catalog.operations[id] = LocationOperation(id: id, noteID: note.id, source: source, destination: saved.destination,
            expectedEditRevision: saved.expectedEditRevision, stage: .prepared, expectedFileRevision: saved.expectedFileRevision,
            destinationParentResource: saved.destinationParentResource, crossVolume: false, destinationName: saved.destinationName)
        try CatalogPersistence.save(catalog, at: catalogURL)
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selection = try await restarted.openSelectedFolder()
        XCTAssertFalse(selection.recoveryDiagnostics.isEmpty, "Only the user's Retry accepts matching text")
        guard case .moved = try await restarted.retryLocationOperation(id).outcome else { return XCTFail("Retry stayed stuck") }
        let moved = try await restarted.read(note.id, collectionToken: selection.collectionToken)
        XCTAssertEqual(moved.fileURL, target)
        XCTAssertEqual(moved.text, note.text)
    }

    /// A move that removed its source and could not commit, next to another registration at its destination.
    private func leaveUncommittedMove(_ fixture: TestFixture, to folder: String, resource: ((URL) throws -> FileResourceID?)) async throws -> (note: NoteSnapshot, target: URL, id: UUID, other: NoteLocationRecord) {
        let custom = try directory("Custom", in: fixture).appendingPathComponent("custom.txt")
        try Data("moved text".utf8).write(to: custom)
        // Without folder access the move copies, so the destination gets its own file ID.
        var fileHooks = hooks
        fileHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, fault: { if $0 == .moveCatalog { throw NoteOperationError.cancelled } }, folderAccessHooks: fileHooks)
        let selection = try await store.openSelectedFolder()
        let note = try await store.registerFile(custom, collectionToken: selection.collectionToken)
        let target = try directory(folder, in: fixture).appendingPathComponent("target.txt")
        guard case let .interrupted(id, _) = await move(store, note, to: target).outcome else { throw NoteOperationError.unavailable }
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        let other = NoteLocationRecord(id: NoteID(), resource: try resource(target).map(FileEvidence.known), path: target.path,
            parentResource: try StorageFiles.resourceID(target.deletingLastPathComponent()),
            fileAccess: NoteAccessDescriptor(url: target, bookmark: Data(target.path.utf8), scope: .file))
        catalog.notes[other.id] = other
        try CatalogPersistence.save(catalog, at: catalogURL)
        return (note, target, id, other)
    }

    /// The order of the catalog is random, so one pass proves little.
    func testMovedNoteOwnsItsFileAndTheVacatedNoteStaysListed() async throws {
        for _ in 0..<8 {
            let fixture = try TestFixture()
            let (note, target, _, other) = try await leaveUncommittedMove(fixture, to: "Destination", resource: { _ in "vol:gone:1" })
            let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let selection = try await store.openSelectedFolder()
            func check(_ notes: [NoteSnapshot], _ text: String) {
                XCTAssertEqual(Set(notes.map(\.id)), [note.id, other.id])
                XCTAssertEqual(notes.count, 2)
                let moved = notes.first { $0.id == note.id }, vacated = notes.first { $0.id == other.id }
                XCTAssertEqual(moved?.availability, .available)
                XCTAssertEqual(moved?.fileURL, target)
                XCTAssertEqual(moved?.text, text)
                XCTAssertNotEqual(vacated?.availability, .available)
                XCTAssertEqual(vacated?.text, "")
            }
            check(selection.notes, "moved text")
            // An editor that saves atomically gives the file a new ID.
            try Data("outside edit".utf8).write(to: target, options: .atomic)
            try await store.reconcile(collectionToken: selection.collectionToken)
            check(Array(await store.records.values), "outside edit")
            let read = try await store.read(note.id, collectionToken: selection.collectionToken)
            XCTAssertEqual(read.text, "outside edit")
            let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let reopened = try await restarted.openSelectedFolder()
            check(reopened.notes, "outside edit")
            let vacated = try XCTUnwrap(reopened.notes.first { $0.id == other.id })
            try await restarted.removeUnavailableNote(other.id, collectionToken: reopened.collectionToken, locationRevision: vacated.locationRevision)
            try await restarted.reconcile(collectionToken: reopened.collectionToken)
            let left = await restarted.records
            XCTAssertEqual(left.keys.map { $0 }, [note.id])
        }
    }

    /// Every place that can hold the text: recovery notes, journals of either kind, and pending edits.
    private func places(of text: String, in store: NoteStore) async -> (notes: Int, detached: Int, active: Int, pending: Int) {
        let records = await store.records.values, pending = await store.pending.values
        let journals = await store.recovery.load().records.filter { $0.text == text }
        return (records.filter { $0.text == text }.count, journals.filter(\.trackingRemoved).count,
                journals.filter { !$0.trackingRemoved }.count, pending.filter { $0.text == text }.count)
    }

    func testUnsavedTextOfADroppedRegistrationMovesToOneRecoveryNote() async throws {
        for composing in [false, true] {
            let fixture = try TestFixture()
            let (note, target, id, other) = try await leaveUncommittedMove(fixture, to: "Destination", resource: StorageFiles.fileResourceID)
            let blocked = Mutex(true)
            let store = try NoteStore(support: fixture.root, timing: StoreTiming(saveDebounce: .seconds(60)),
                fault: { if $0 == .moveCatalog, blocked.withLock({ $0 }) { throw NoteOperationError.cancelled } }, folderAccessHooks: hooks)
            let selection = try await store.openSelectedFolder()
            let duplicate = try XCTUnwrap(selection.notes.first { $0.id == other.id })
            func edit(_ revision: UInt64, _ text: String) -> EditSnapshot {
                EditSnapshot(id: other.id, collectionToken: selection.collectionToken, revision: EditRevision(rawValue: revision),
                    baseRevision: duplicate.fileRevision, text: text, locationRevision: duplicate.locationRevision)
            }
            if composing { try await store.setWriting(true, for: other.id) }
            guard case .pending = await store.submit(edit(1, "unsaved")) else { return XCTFail("The edit was not accepted") }
            blocked.withLock { $0 = false }
            guard case .moved = try await store.retryLocationOperation(id).outcome else { return XCTFail("Retry failed") }
            let registered = await store.registeredNoteIDs()
            XCTAssertFalse(registered.contains(other.id))
            try await store.reconcile(collectionToken: selection.collectionToken)
            let final = composing ? "unsaved composed" : "unsaved"
            if composing {
                let open = await store.pending[other.id]
                XCTAssertEqual(open?.text, "unsaved", "An open composition keeps its text")
                try await store.finishWriting(edit(2, final))
            }
            for _ in 0..<2 {
                let found = await places(of: final, in: store)
                XCTAssertTrue(found == (1, 0, 0, 0), "composing \(composing): \(found)")
                try await store.reconcile(collectionToken: selection.collectionToken)
            }
            let records = await store.records
            XCTAssertEqual(records.count, 2)
            XCTAssertNil(records[other.id])
            XCTAssertEqual(records[note.id]?.text, "moved text")
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "moved text")
            let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let reopened = try await restarted.openSelectedFolder()
            XCTAssertEqual(reopened.notes.filter { $0.text == final }.count, 1)
        }
    }

    func testJournalOfADroppedRegistrationIsKeptOnceAfterRestart() async throws {
        for (folder, resource) in [("Destination", StorageFiles.fileResourceID), ("Notes", { _ in "vol:gone:1" })] as [(String, (URL) throws -> FileResourceID?)] {
            let fixture = try TestFixture()
            let (note, target, _, other) = try await leaveUncommittedMove(fixture, to: folder, resource: resource)
            try RecoveryStore(root: fixture.root.appendingPathComponent("Recovery"), fault: { _ in }).persist(RecoveryRecord(
                id: UUID(), noteID: other.id, collectionToken: CollectionToken(), originalURL: target,
                folderIdentity: other.parentResource, originalResourceIdentity: other.resource, baseRevision: nil,
                editRevision: EditRevision(rawValue: 3), text: "journaled", createdAt: Date(), reason: .saveFailure))
            for _ in 0..<2 {
                let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
                let selection = try await store.openSelectedFolder()
                try await store.reconcile(collectionToken: selection.collectionToken)
                let found = await places(of: "journaled", in: store)
                XCTAssertTrue(found == (folder == "Notes" ? (1, 0, 0, 0) : (0, 1, 0, 0)), "\(folder): \(found)")
                let records = await store.records
                XCTAssertEqual(records[note.id]?.text, "moved text")
                XCTAssertNil(records[other.id])
            }
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "moved text")
        }
    }

    /// A file grant can come without access to its folder, so the operation can lack the folder identity.
    func testFileOnlyMoveCompletesWithoutFolderIdentity() async throws {
        let fixture = try TestFixture()
        let blocked: StorageFault = { if $0 == .moveFilesystem { throw NoteOperationError.permissionDenied } }
        var fileHooks = hooks
        fileHooks.start = { $0.pathExtension == "txt" }
        let custom = try directory("Custom", in: fixture).appendingPathComponent("custom.txt")
        try Data("file only".utf8).write(to: custom)
        let first = try NoteStore(support: fixture.root, fault: blocked, folderAccessHooks: fileHooks)
        let opened = try await first.openSelectedFolder()
        let note = try await first.registerFile(custom, collectionToken: opened.collectionToken)
        let target = try directory("Destination", in: fixture).appendingPathComponent("moved.txt")
        guard case let .interrupted(id, _) = await move(first, note, to: target).outcome else { return XCTFail("Expected interruption") }
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        let saved = try XCTUnwrap(catalog.operations[id])
        var source = saved.source
        source.parentResource = nil
        catalog.notes[note.id]?.parentResource = nil
        catalog.operations[id] = LocationOperation(id: id, noteID: note.id, source: source, destination: saved.destination,
            expectedEditRevision: saved.expectedEditRevision, stage: .prepared, expectedFileRevision: saved.expectedFileRevision,
            destinationParentResource: saved.destinationParentResource, crossVolume: true, destinationName: saved.destinationName)
        try CatalogPersistence.save(catalog, at: catalogURL)

        let waiting = try await NoteStore(support: fixture.root, fault: blocked, folderAccessHooks: fileHooks).openSelectedFolder()
        XCTAssertEqual(waiting.notes.first { $0.id == note.id }?.availability, .available, "The original is still in place")
        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileHooks)
        let selection = try await store.openSelectedFolder()
        XCTAssertEqual(selection.recoveryDiagnostics, [])
        XCTAssertEqual(selection.notes.first { $0.id == note.id }?.fileURL, target)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "file only")
        XCTAssertFalse(FileManager.default.fileExists(atPath: custom.path))
    }

    func testSourceWithoutFolderIdentityStillNeedsItsFileIDRevisionAndSingleLink() throws {
        let fixture = try TestFixture()
        let folder = try directory("Custom", in: fixture)
        let url = folder.appendingPathComponent("source.txt")
        try Data("text".utf8).write(to: url)
        let revision = try StorageFiles.locationRevision(url)
        func source(_ resource: FileEvidence?, _ parent: FolderResourceID? = nil) -> NoteLocationRecord {
            NoteLocationRecord(id: NoteID(), resource: resource, path: url.path, parentResource: parent)
        }
        let resource = try LocationFiles.evidence(url)
        XCTAssertNoThrow(try LocationFiles.verifySource(source(resource), revision: revision, at: url))
        XCTAssertThrowsError(try LocationFiles.verifySource(source(resource, "vol:other:1"), revision: revision, at: url))
        XCTAssertThrowsError(try LocationFiles.verifySource(source("vol:other:1"), revision: revision, at: url))
        XCTAssertFalse(LocationFiles.isInRecordedFolder(source(nil), at: url), "Without a file ID, only the folder can prove the original")
        XCTAssertFalse(LocationFiles.isInRecordedFolder(source(.noFileID), at: url))
        let link = folder.appendingPathComponent("link.txt")
        try FileManager.default.linkItem(at: url, to: link)
        XCTAssertThrowsError(try LocationFiles.verifySource(source(resource), revision: revision, at: url))
        try FileManager.default.removeItem(at: link)
        try Data("edited".utf8).write(to: url)
        XCTAssertThrowsError(try LocationFiles.verifySource(source(resource), revision: revision, at: url))
    }

    /// After a restart, only the operation knows the source grant, and a Save panel grants the destination.
    func testRetryAfterRestartRestoresTheSourceGrant() async throws {
        let fixture = try TestFixture()
        let custom = try directory("Custom", in: fixture).appendingPathComponent("custom.txt")
        try Data("custom".utf8).write(to: custom)
        let target = try directory("Destination", in: fixture).appendingPathComponent("moved.txt")
        var fileHooks = hooks
        fileHooks.start = { $0.pathExtension == "txt" }
        let crashed = try NoteStore(support: fixture.root, fault: { if $0 == .moveFilesystem { throw NoteOperationError.cancelled } }, folderAccessHooks: fileHooks)
        let opened = try await crashed.openSelectedFolder()
        let note = try await crashed.registerFile(custom, collectionToken: opened.collectionToken)
        guard case let .interrupted(id, _) = await move(crashed, note, to: target).outcome else { return XCTFail("Expected interruption") }

        let granted = Mutex(false), scopes = Mutex([String: Int]())
        fileHooks.start = { url in
            guard url.pathExtension == "txt", url.path != target.path || granted.withLock({ $0 }) else { return false }
            scopes.withLock { $0[url.path, default: 0] += 1 }
            return true
        }
        fileHooks.stop = { url in scopes.withLock { $0[url.path, default: 0] -= 1 } }
        let sourceScopes = Mutex<Int?>(nil)
        let store = try NoteStore(support: fixture.root, fault: {
            if $0 == .moveFilesystem { sourceScopes.withLock { $0 = scopes.withLock { $0[custom.path] } } }
        }, folderAccessHooks: fileHooks)
        let selection = try await store.openSelectedFolder()
        XCTAssertFalse(selection.recoveryDiagnostics.isEmpty)
        granted.withLock { $0 = true }
        guard case .moved = try await store.retryLocationOperation(id).outcome else { return XCTFail("Retry failed") }
        XCTAssertEqual(sourceScopes.withLock { $0 }, 1, "The move ran without the source grant")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "custom")
        XCTAssertFalse(FileManager.default.fileExists(atPath: custom.path))
        // A reconcile can finish the move while the user confirms Retry.
        guard case .moved = try await store.retryLocationOperation(id).outcome else { return XCTFail("A finished move is not a failure") }
    }

    func testRetryReleasesNoteWhenTheCopyOrItsFolderIsGone() async throws {
        for removesFolder in [false, true] {
            let fixture = try TestFixture()
            var fileHooks = hooks
            fileHooks.start = { $0.pathExtension == "txt" }
            // A bookmark of a deleted file does not resolve.
            fileHooks.resolve = { data in
                let url = URL(fileURLWithPath: String(decoding: data, as: UTF8.self))
                guard FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileNoSuchFile) }
                return (url, false)
            }
            let store = try NoteStore(support: fixture.root, fault: { if $0 == .moveVerified { throw NoteOperationError.cancelled } }, folderAccessHooks: fileHooks)
            let selection = try await store.openSelectedFolder()
            let note = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
            let target = try directory("Destination", in: fixture).appendingPathComponent("moved.txt")
            guard case let .interrupted(id, _) = await move(store, note, to: target).outcome else { return XCTFail("Expected interruption") }
            try FileManager.default.removeItem(at: removesFolder ? target.deletingLastPathComponent() : target)
            guard case .failed = try await store.retryLocationOperation(id).outcome else { return XCTFail("The note stayed locked") }
            let unfinished = await store.unfinishedLocationOperations()
            XCTAssertTrue(unfinished.isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: note.fileURL.path))
        }
    }

    func testRemovalFinishesTheMoveInsteadOfForgettingIt() async throws {
        let fixture = try TestFixture()
        let (note, target, _) = try await leaveCopyInDefaultFolder(fixture)
        try FileManager.default.removeItem(at: note.fileURL)
        let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selection = try await store.openSelectedFolder()
        let waiting = try XCTUnwrap(selection.notes.first { $0.id == note.id })
        XCTAssertNotEqual(waiting.availability, .available)
        do {
            try await store.removeUnavailableNote(note.id, collectionToken: selection.collectionToken, locationRevision: waiting.locationRevision)
            XCTFail("The move was forgotten")
        } catch { XCTAssertEqual(error as? NoteOperationError, .originalNotMissing) }
        try await store.reconcile(collectionToken: selection.collectionToken)
        let records = await store.records
        XCTAssertEqual(records.keys.map { $0 }, [note.id])
        XCTAssertEqual(records[note.id]?.fileURL, target)
        XCTAssertEqual(records[note.id]?.text, "only copy")
    }

    func testRemovalFreesNoteWhoseMoveCanNeverFinish() async throws {
        for removesFolder in [false, true] {
            let fixture = try TestFixture()
            // Every file of the move is gone after the source removal, so Retry has nothing to bind.
            let (note, target, _, _) = try await leaveUncommittedMove(fixture, to: "Destination", resource: { _ in "vol:gone:1" })
            try FileManager.default.removeItem(at: removesFolder ? target.deletingLastPathComponent() : target)
            let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let selection = try await store.openSelectedFolder()
            let waiting = try XCTUnwrap(selection.notes.first { $0.id == note.id })
            try await store.removeUnavailableNote(note.id, collectionToken: selection.collectionToken, locationRevision: waiting.locationRevision)
            let state = await (store.registeredNoteIDs(), store.unfinishedLocationOperations())
            XCTAssertFalse(state.0.contains(note.id))
            XCTAssertTrue(state.1.isEmpty)
        }
    }

    func testRemovalWaitsWhileRetryCanStillSettleTheMove() async throws {
        // The copy needs a new grant from the Save panel.
        let fixture = try TestFixture()
        let (note, target, id) = try await leaveCopyInDefaultFolder(fixture, fileScope: true)
        try FileManager.default.removeItem(at: note.fileURL)
        let granted = Mutex(false)
        var fileHooks = hooks
        fileHooks.start = { $0.path != target.path || granted.withLock { $0 } }
        // The destination is outside the container, where a path alone gives no access.
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        let outside = try directory("Outside", in: fixture).appendingPathComponent("moved.txt")
        try FileManager.default.moveItem(at: target, to: outside)
        var catalog = try CatalogPersistence.load(at: catalogURL)
        catalog.operations[id]?.destination = NoteAccessDescriptor(url: outside, bookmark: nil, scope: .file)
        catalog.operations[id]?.destinationParentResource = try StorageFiles.resourceID(outside.deletingLastPathComponent())
        try CatalogPersistence.save(catalog, at: catalogURL)
        fileHooks.start = { $0.path != outside.path || granted.withLock { $0 } }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileHooks)
        let selection = try await store.openSelectedFolder()
        let waiting = try XCTUnwrap(selection.notes.first { $0.id == note.id })
        do {
            try await store.removeUnavailableNote(note.id, collectionToken: selection.collectionToken, locationRevision: waiting.locationRevision)
            XCTFail("The move was forgotten")
        } catch { XCTAssertEqual(error as? NoteOperationError, .locationOperationPending) }
        let unfinished = await store.unfinishedLocationOperations()
        XCTAssertEqual(unfinished.map(\.id), [id])
        granted.withLock { $0 = true }
        guard case .moved = try await store.retryLocationOperation(id).outcome else { return XCTFail("Retry failed") }
    }

    /// The original is in place but its text cannot be read. Finishing the move would delete it.
    func testRemovalNeverFinishesAMoveWithItsOriginalInPlace() async throws {
        let fixture = try TestFixture()
        let (note, target, id) = try await prepareCopy(fixture)
        let store = try NoteStore(support: fixture.root, fault: { if $0 == .moveVerified { throw NoteOperationError.cancelled } }, folderAccessHooks: hooks)
        let selection = try await store.openSelectedFolder()
        let bytes = Data([0xff, 0xfe])
        try bytes.write(to: note.fileURL)
        try await store.reconcile(collectionToken: selection.collectionToken)
        do {
            try await store.removeUnavailableNote(note.id, collectionToken: selection.collectionToken, locationRevision: note.locationRevision)
            XCTFail("The move was forgotten")
        } catch { XCTAssertEqual(error as? NoteOperationError, .locationOperationPending) }
        XCTAssertEqual(try Data(contentsOf: note.fileURL), bytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        // Retry ends the move, and then removal frees the note.
        guard case .failed = try await store.retryLocationOperation(id).outcome else { return XCTFail("Retry did not end the move") }
        try await store.removeUnavailableNote(note.id, collectionToken: selection.collectionToken, locationRevision: note.locationRevision)
        XCTAssertEqual(try Data(contentsOf: note.fileURL), bytes)
    }

    func testDeletedFileOfAMovedNotePromotesItsUnsavedText() async throws {
        let fixture = try TestFixture()
        let custom = try directory("Custom", in: fixture).appendingPathComponent("custom.txt")
        try Data("custom".utf8).write(to: custom)
        let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selection = try await store.openSelectedFolder()
        let note = try await store.registerFile(custom, collectionToken: selection.collectionToken)
        let target = selection.url.appendingPathComponent("moved.txt")
        guard case .moved = await move(store, note, to: target).outcome else { return XCTFail("Move failed") }
        let moved = try await store.read(note.id, collectionToken: selection.collectionToken)
        let access = await store.identities.identity(note.id)?.access
        XCTAssertNil(access, "Only a legacy registration has a folder grant")
        try FileManager.default.removeItem(at: target)
        let result = await store.save(EditSnapshot(id: note.id, collectionToken: selection.collectionToken, revision: EditRevision(rawValue: 1),
            baseRevision: moved.fileRevision, text: "unsaved", locationRevision: moved.locationRevision))
        guard case .recovered = result else { return XCTFail("The text has no recovery note: \(result)") }
        let found = await places(of: "unsaved", in: store)
        XCTAssertTrue(found == (1, 0, 0, 0), "\(found)")
    }

    func testCommittedMoveCompletesAfterAnOutsideChange() async throws {
        for text in ["outside edit", nil] {
            let fixture = try TestFixture()
            let (store, note, directory) = try await setup(fixture, fault: { if $0 == .moveComplete { throw NoteOperationError.cancelled } })
            let target = directory.appendingPathComponent("moved.txt")
            guard case .interrupted = await move(store, note, to: target).outcome else { return XCTFail("Expected interruption") }
            if let text { try Data(text.utf8).write(to: target, options: .atomic) } else { try FileManager.default.removeItem(at: target) }
            let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let selection = try await restarted.openSelectedFolder()
            XCTAssertEqual(selection.recoveryDiagnostics, [])
            let unfinished = await restarted.unfinishedLocationOperations()
            XCTAssertTrue(unfinished.isEmpty)
            let moved = try XCTUnwrap(selection.notes.first { $0.id == note.id })
            XCTAssertEqual(moved.fileURL, target)
            XCTAssertEqual(moved.text, text ?? "")
            XCTAssertEqual(moved.availability, text == nil ? .missingOriginal : .available)
        }
    }

    func testMoveKeepsTheReservedRecoveryFileOfItsJournal() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture, fault: { if $0 == .movePrepared { throw NoteOperationError.cancelled } })
        guard case .interrupted = await move(store, note, to: directory.appendingPathComponent("moved.txt")).outcome else { return XCTFail("Expected interruption") }
        let folder = note.fileURL.deletingLastPathComponent()
        let reserved = folder.appendingPathComponent("rn-reserved.txt")
        try Data("draft".utf8).write(to: reserved)
        var record = RecoveryRecord(id: UUID(), noteID: note.id, collectionToken: CollectionToken(), originalURL: note.fileURL,
            folderIdentity: try StorageFiles.resourceID(folder), baseRevision: FileRevision(fingerprint: "other", modifiedAt: .distantPast),
            editRevision: EditRevision(rawValue: 3), text: "draft", createdAt: Date(), reason: .conflict)
        record.promotion = .init(url: reserved, access: NoteAccessDescriptor(url: folder, bookmark: nil, scope: .appContainer),
            parentResource: try StorageFiles.resourceID(folder), createdResource: try StorageFiles.fileResourceID(reserved))
        try RecoveryStore(root: fixture.root.appendingPathComponent("Recovery"), fault: { _ in }).persist(record)
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selection = try await restarted.openSelectedFolder()
        XCTAssertEqual(selection.notes.filter { $0.text == "draft" }.map(\.fileURL.lastPathComponent), ["rn-reserved.txt"], "The promotion made a second file")
    }

    /// The saved keys of an odd old journal can name parts of a promotion without its file.
    func testPromotionEvidenceWithoutAReservedFileKeepsItsChecks() async throws {
        enum Leftover: CaseIterable { case createdResource, otherFolder, sameFolder }
        for leftover in Leftover.allCases {
            let fixture = try TestFixture()
            let (_, note, _) = try await setup(fixture)
            let folder = note.fileURL.deletingLastPathComponent()
            let resource = try StorageFiles.resourceID(folder)
            let access = NoteAccessDescriptor(url: folder, bookmark: nil, scope: .appContainer)
            let record = RecoveryRecord(id: UUID(), noteID: note.id, collectionToken: CollectionToken(), originalURL: note.fileURL,
                folderIdentity: resource, baseRevision: FileRevision(fingerprint: "other", modifiedAt: .distantPast),
                editRevision: EditRevision(rawValue: 3), text: "draft", createdAt: Date(), reason: .conflict,
                promotionAccess: leftover == .createdResource ? nil : access,
                promotionParentResource: leftover == .sameFolder ? resource : "volume:other",
                promotionResource: leftover == .createdResource ? "volume:created" : nil, promotedNoteID: NoteID())
            let journals = RecoveryStore(root: fixture.root.appendingPathComponent("Recovery"), fault: { _ in })
            try journals.persist(record)
            let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let selection = try await restarted.openSelectedFolder()
            let recovered = selection.notes.filter { $0.text == "draft" }
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { (try? Data(contentsOf: $0)) == Data("draft".utf8) }
            let kept = journals.load().records.first
            if leftover == .sameFolder {
                XCTAssertEqual(files.count, 1, "\(leftover)")
                XCTAssertEqual(recovered.count, 1, "\(leftover)")
                XCTAssertNil(kept, "\(leftover)")
            } else {
                XCTAssertEqual(files, [], "\(leftover)")
                XCTAssertEqual(kept?.id, record.id, "\(leftover)")
                XCTAssertEqual(kept?.text, "draft", "\(leftover)")
            }
        }
    }

    /// The app stopped after a move removed a second registration and before reconcile placed its unsaved text.
    func testUnsavedTextOfADroppedCustomNoteIsDetachedAfterACrash() async throws {
        let fixture = try TestFixture()
        let (note, _, id, other) = try await leaveUncommittedMove(fixture, to: "Destination", resource: StorageFiles.fileResourceID)
        let stage = Mutex(StorageStage.moveCatalog)
        var timing = StoreTiming(saveDebounce: .seconds(60))
        timing.reconcileDebounce = .seconds(60)
        let store = try NoteStore(support: fixture.root, timing: timing,
            fault: { if $0 == stage.withLock({ $0 }) { throw NoteOperationError.cancelled } }, folderAccessHooks: hooks)
        let selection = try await store.openSelectedFolder()
        let duplicate = try XCTUnwrap(selection.notes.first { $0.id == other.id })
        guard case .pending = await store.submit(EditSnapshot(id: other.id, collectionToken: selection.collectionToken, revision: EditRevision(rawValue: 1),
            baseRevision: duplicate.fileRevision, text: "unsaved", locationRevision: duplicate.locationRevision)) else { return XCTFail("The edit was not accepted") }
        stage.withLock { $0 = .moveComplete }
        guard case .interrupted = try await store.retryLocationOperation(id).outcome else { return XCTFail("Expected interruption") }
        for _ in 0..<2 {
            let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            _ = try await restarted.openSelectedFolder()
            let found = await places(of: "unsaved", in: restarted)
            XCTAssertTrue(found == (0, 1, 0, 0), "\(found)")
            let registered = await restarted.registeredNoteIDs()
            XCTAssertEqual(registered, [note.id])
        }
    }

    func testFileOnlyCaseRenameCompletes() async throws {
        let fixture = try TestFixture()
        var fileHooks = hooks
        fileHooks.start = { $0.pathExtension.lowercased() == "txt" }
        let directory = try directory("Custom", in: fixture)
        let source = directory.appendingPathComponent("case.txt"), target = directory.appendingPathComponent("Case.txt")
        try Data("case text".utf8).write(to: source)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: target.path), "The volume distinguishes case")
        for stage in [StorageStage.moveComplete, .moveAfterFilesystem] {
            let store = try NoteStore(support: fixture.root, fault: {
                if stage == .moveAfterFilesystem, $0 == stage { throw NoteOperationError.cancelled }
            }, folderAccessHooks: fileHooks)
            let selection = try await store.openSelectedFolder()
            let note = try await store.registerFile(source, collectionToken: selection.collectionToken)
            let destination = note.fileURL.lastPathComponent == "case.txt" ? target : source
            let result = await move(store, note, to: destination)
            if stage == .moveAfterFilesystem {
                guard case .interrupted = result.outcome else { return XCTFail("Expected interruption: \(result)") }
                let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
                let resumed = try await restarted.openSelectedFolder()
                XCTAssertEqual(resumed.recoveryDiagnostics, [])
                XCTAssertEqual(resumed.notes.first { $0.id == note.id }?.fileURL.lastPathComponent, destination.lastPathComponent)
            } else {
                guard case .moved = result.outcome else { return XCTFail("Case rename failed: \(result)") }
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [destination.lastPathComponent])
            XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "case text")
        }
    }

    func testUnfinishedMoveDestinationInDefaultFolderIsNotASecondNote() async throws {
        for stage in [StorageStage.moveAfterFilesystem, .moveVerified, .moveSourceRemoved] {
            let fixture = try TestFixture()
            let custom = try directory("Custom", in: fixture).appendingPathComponent("custom.txt")
            try Data("custom text".utf8).write(to: custom)
            let target = fixture.root.appendingPathComponent("Notes/moved.txt")
            var fileHooks = hooks
            fileHooks.start = { _ in true }
            // The Save panel grants only the file, and a failed resume keeps the operation unfinished.
            fileHooks.resolve = { data in
                let url = URL(fileURLWithPath: String(decoding: data, as: UTF8.self))
                if url.lastPathComponent == "moved.txt" { throw NoteOperationError.permissionDenied }
                return (url, false)
            }
            let store = try NoteStore(support: fixture.root, fault: { if $0 == stage { throw NoteOperationError.permissionDenied } },
                                      folderAccessHooks: fileHooks)
            let selection = try await store.openSelectedFolder()
            let note = try await store.registerFile(custom, collectionToken: selection.collectionToken)
            guard case let .interrupted(id, _) = await move(store, note, to: target).outcome else { return XCTFail("Expected interruption") }
            let catalogURL = fixture.root.appendingPathComponent("collection.json")
            var catalog = try CatalogPersistence.load(at: catalogURL)
            var operation = try XCTUnwrap(catalog.operations[id])
            operation.destination = NoteAccessDescriptor(url: target, bookmark: Data(target.path.utf8), scope: .file)
            operation.transfer = .copy
            if stage == .moveAfterFilesystem {
                try FileManager.default.moveItem(at: target, to: custom)
                try StorageFiles.copyExclusive(custom, to: target)
            }
            catalog.operations[id] = operation
            try CatalogPersistence.save(catalog, at: catalogURL)

            let restarted = try NoteStore(support: fixture.root, folderAccessHooks: fileHooks)
            let reopened = try await restarted.openSelectedFolder()
            XCTAssertEqual(reopened.notes.map(\.id), [note.id], "\(stage)")
        }
    }

    /// The default folder cannot be read, and one of its notes has an unfinished move without a source.
    func testUnreadableDefaultFolderReportsInterruptedNoteOnce() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture, fault: { if $0 == .moveCatalog { throw NoteOperationError.cancelled } })
        guard case .interrupted = await move(store, note, to: directory.appendingPathComponent("moved.txt")).outcome else { return XCTFail("Expected interruption") }
        try FileManager.default.removeItem(at: note.fileURL.deletingLastPathComponent())
        let restored = try NoteStore(support: fixture.root, fault: { if $0 == .moveCatalog { throw NoteOperationError.cancelled } }, folderAccessHooks: hooks)
        let folder = await restored.defaultFolder()
        let identities = await restored.identities
        let custom = try await restored.customLocations(defaultURL: folder)
        let scan = try await restored.scanner.run(folder, identities: identities, cache: [:], collectionToken: CollectionToken(),
            custom: custom, defaultFailure: .unavailable, check: {})
        XCTAssertEqual(scan.snapshots.map(\.id), [note.id])
        XCTAssertEqual(scan.discovery.mapping.map(\.id), [note.id])
    }

    func testDestinationCreationRaceReturnsExactCollisionAndAllowsNewDecision() async throws {
        let fixture = try TestFixture()
        let target = fixture.root.appendingPathComponent("Destination/race.txt")
        let (store, note, _) = try await setup(fixture, fault: { if $0 == .moveFilesystem { try Data("other".utf8).write(to: target) } })
        let result = await move(store, note, to: target)
        guard case .failed(.destinationOccupied) = result.outcome else { return XCTFail("Expected exact collision: \(result.outcome)") }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "other")
        XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), note.text)
        let unfinished = await store.unfinishedLocationOperations()
        XCTAssertTrue(unfinished.isEmpty)
    }

    func testRenameRefreshesFilenameSearchWithoutChangingModificationOrder() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture)
        let index = SearchIndex()
        let old = await index.search(notes: [note], query: note.fileURL.lastPathComponent)
        XCTAssertEqual(old.count, 1)
        let target = directory.appendingPathComponent("new-search-name.txt")
        guard case .moved = await move(store, note, to: target).outcome else { return XCTFail("Move failed") }
        let moved = try await store.read(note.id, collectionToken: note.collectionToken)
        let oldMatches = await index.search(notes: [moved], query: note.fileURL.lastPathComponent)
        let newMatches = await index.search(notes: [moved], query: "new-search-name")
        XCTAssertTrue(oldMatches.isEmpty)
        XCTAssertEqual(newMatches.first?.note.id, note.id)
        XCTAssertEqual(moved.fileRevision?.modifiedAt, note.fileRevision?.modifiedAt)
    }

    func testRelinkToDifferentResourceKeepsPendingEditRecoverableWithoutOverwritingTarget() async throws {
        let fixture = try TestFixture()
        let (store, _, directory) = try await setup(fixture)
        let source = directory.appendingPathComponent("source.txt")
        try Data("original".utf8).write(to: source)
        let parent = try await store.folderAccess.acquire(directory)
        let note = try await store.registerCustomFile(source, parent: parent)
        let edit = EditSnapshot(id: note.id, collectionToken: note.collectionToken, revision: .init(rawValue: 1),
            baseRevision: note.fileRevision, text: "retained draft", locationRevision: note.locationRevision)
        _ = await store.submit(edit)
        try FileManager.default.removeItem(at: source)
        let target = directory.appendingPathComponent("target.txt")
        try Data("original".utf8).write(to: target)
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 2000)], ofItemAtPath: target.path)
        let linked = try await store.relinkNote(note.id, file: try await store.acquireFile(target),
            collectionToken: note.collectionToken, locationRevision: note.locationRevision)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "original")
        XCTAssertEqual(linked.id, note.id)
        XCTAssertNotEqual(linked.createdAt, note.createdAt)
        XCTAssertEqual(linked.createdAt, Date(timeIntervalSince1970: 2000))
        let laterEdit = EditSnapshot(id: linked.id, collectionToken: linked.collectionToken,
            revision: EditRevision(rawValue: 2), baseRevision: linked.fileRevision,
            text: "new target edit", locationRevision: linked.locationRevision)
        guard case .saved = await store.save(laterEdit) else { return XCTFail("New target edit did not save") }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "new target edit")
        let recovery = await store.retainedRecovery()
        XCTAssertTrue(recovery.edits.contains { $0.noteID == note.id && $0.text == "retained draft" })
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        _ = try await restarted.openSelectedFolder()
        let afterRestart = await restarted.retainedRecovery()
        XCTAssertTrue(afterRestart.edits.contains { $0.noteID == note.id && $0.text == "retained draft" })
    }

    func testRelinkToSameResourceRenewsLocationAndPreservesNoteIdentity() async throws {
        let fixture = try TestFixture()
        let original = fixture.root.appendingPathComponent("same-resource.txt")
        try Data("original".utf8).write(to: original)
        var fileHooks = hooks
        fileHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileHooks)
        let selection = try await store.openSelectedFolder()
        let note = try await store.registerFile(original, collectionToken: selection.collectionToken)
        let relocated = fixture.root.appendingPathComponent("same-resource-moved.txt")
        try FileManager.default.moveItem(at: original, to: relocated)

        let renewed = try await store.relinkNote(note.id, file: try await store.acquireFile(relocated),
            collectionToken: note.collectionToken, locationRevision: note.locationRevision)

        XCTAssertEqual(renewed.id, note.id)
        XCTAssertEqual(renewed.fileURL, relocated)
        XCTAssertGreaterThan(renewed.locationRevision.rawValue, note.locationRevision.rawValue)
        XCTAssertEqual(renewed.text, "original")
        XCTAssertEqual(try String(contentsOf: relocated, encoding: .utf8), "original")
    }

    func testRelinkConflictPromotesOnceAndRejectsStaleEdit() async throws {
        let fixture = try TestFixture()
        let (store, _, directory) = try await setup(fixture)
        let source = directory.appendingPathComponent("source.txt")
        try Data("original".utf8).write(to: source)
        let parent = try await store.folderAccess.acquire(directory)
        let note = try await store.registerCustomFile(source, parent: parent)
        let edit = EditSnapshot(id: note.id, collectionToken: note.collectionToken, revision: .init(rawValue: 1),
            baseRevision: note.fileRevision, text: "retained draft", locationRevision: note.locationRevision)
        _ = await store.submit(edit)
        try FileManager.default.removeItem(at: source)
        let target = directory.appendingPathComponent("target.txt")
        try Data("unrelated".utf8).write(to: target)
        let linked = try await store.relinkNote(note.id, file: try await store.acquireFile(target),
            collectionToken: note.collectionToken, locationRevision: note.locationRevision)
        guard case .failed(.staleLocation) = await store.save(edit) else { return XCTFail("Old location accepted") }
        // The relink used up the revision of the detached draft.
        XCTAssertEqual(linked.editRevision, edit.revision)
        let editorEdit = EditSnapshot(id: note.id, collectionToken: note.collectionToken, revision: EditRevision(rawValue: 2),
            baseRevision: edit.baseRevision, text: edit.text, locationRevision: linked.locationRevision)
        _ = await store.submit(editorEdit)
        try await waitUntil { !(await store.hasPendingEdits()) }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "unrelated")
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let restored = try await restarted.openSelectedFolder()
        XCTAssertEqual(restored.notes.filter { $0.text == "retained draft" }.count, 1)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "unrelated")
    }

    func testRelinkToDifferentResourceDoesNotReplayOldBufferOverTargetAfterRestart() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, timing: StoreTiming(saveDebounce: .seconds(3600)), folderAccessHooks: hooks)
        _ = try await store.openSelectedFolder()
        let directory = fixture.root.appendingPathComponent("External", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("source.txt")
        try Data("original".utf8).write(to: source)
        let parent = try await store.folderAccess.acquire(directory)
        let note = try await store.registerCustomFile(source, parent: parent)
        let edit = EditSnapshot(id: note.id, collectionToken: note.collectionToken, revision: .init(rawValue: 1),
            baseRevision: note.fileRevision, text: "retained draft", locationRevision: note.locationRevision)
        _ = await store.submit(edit)
        try FileManager.default.removeItem(at: source)
        let target = directory.appendingPathComponent("target.txt")
        try Data("original".utf8).write(to: target)
        _ = try await store.relinkNote(note.id, file: try await store.acquireFile(target),
            collectionToken: note.collectionToken, locationRevision: note.locationRevision)
        let journal = try XCTUnwrap(RecoveryStore(root: fixture.root.appendingPathComponent("Recovery"), fault: { _ in }).load().records.first)
        XCTAssertEqual(journal.originalURL, source)
        XCTAssertEqual(journal.baseRevision, edit.baseRevision)
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let restored = try await restarted.openSelectedFolder()
        XCTAssertEqual(restored.notes.first { $0.id == note.id }?.text, "original")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "original")
        let retained = await restarted.retainedRecovery()
        XCTAssertTrue(retained.edits.contains { $0.noteID == note.id && $0.text == "retained draft" })
    }

    func testMoveAndRelinkKeepUnreplayedDraftApartFromNewEdits() async throws {
        for relinks in [false, true] {
            let fixture = try TestFixture()
            let (store, note, directory) = try await setup(fixture)
            let recovery = await store.recovery
            // Equal and higher revisions of the new session must not replace this draft.
            try recovery.write(RecoveryRecord(id: UUID(), noteID: note.id, collectionToken: CollectionToken(),
                originalURL: note.fileURL, folderIdentity: "another folder", baseRevision: note.fileRevision,
                editRevision: .init(rawValue: 2), text: "earlier draft", createdAt: .distantPast, reason: .saveFailure))
            let target = directory.appendingPathComponent("target.txt")
            if relinks {
                try FileManager.default.removeItem(at: note.fileURL)
                try Data("target".utf8).write(to: target)
                _ = try await store.relinkNote(note.id, file: try await store.acquireFile(target),
                    collectionToken: note.collectionToken, locationRevision: note.locationRevision)
                XCTAssertFalse(StorageFiles.exists(recovery.url(note.id)))
            } else {
                guard case .moved = await move(store, note, to: target).outcome else { return XCTFail("Move failed") }
            }
            let updated = await store.records[note.id]
            let current = try XCTUnwrap(updated)
            for revision: UInt64 in [2, 3] {
                _ = await store.submit(EditSnapshot(id: note.id, collectionToken: note.collectionToken,
                    revision: .init(rawValue: revision), baseRevision: current.fileRevision, text: "new edit \(revision)",
                    locationRevision: current.locationRevision))
                XCTAssertEqual(Set(recovery.load().records.map(\.text)), ["earlier draft", "new edit \(revision)"])
            }
        }
    }

    func testRelinkDoesNotAutomaticallySaveExportedBuffer() async throws {
        let fixture = try TestFixture()
        let (store, _, directory) = try await setup(fixture)
        let source = directory.appendingPathComponent("source.txt")
        try Data("original".utf8).write(to: source)
        let parent = try await store.folderAccess.acquire(directory)
        let note = try await store.registerCustomFile(source, parent: parent)
        let edit = EditSnapshot(id: note.id, collectionToken: note.collectionToken, revision: .init(rawValue: 1),
            baseRevision: note.fileRevision, text: "exported draft", locationRevision: note.locationRevision)
        _ = await store.submit(edit)
        try await store.export(note.id, to: fixture.root.appendingPathComponent("export.txt"))
        try FileManager.default.removeItem(at: source)
        let target = directory.appendingPathComponent("target.txt")
        try Data("original".utf8).write(to: target)
        _ = try await store.relinkNote(note.id, file: try await store.acquireFile(target),
            collectionToken: note.collectionToken, locationRevision: note.locationRevision)
        // A fixed wait, twice the save debounce: it shows that no save follows.
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "original")
        let pending = await store.hasPendingEdits()
        XCTAssertFalse(pending)
        // The buffer belonged to the old file. Only the recovery record keeps it now.
        let buffer = await store.retainedBuffer(note.id)
        XCTAssertNil(buffer)
        let retained = await store.retainedRecovery()
        XCTAssertEqual(retained.edits.map(\.text), ["exported draft"])
    }

    func testRelinkRejectsDuplicateAndRemovalForgetsNoteCompletely() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture)
        let customURL = directory.appendingPathComponent("custom.txt")
        try Data("custom".utf8).write(to: customURL)
        let parent = try await store.folderAccess.acquire(directory)
        let custom = try await store.registerCustomFile(customURL, parent: parent)
        try FileManager.default.removeItem(at: customURL)
        _ = try await store.read(custom.id, collectionToken: custom.collectionToken)
        do {
            _ = try await store.relinkNote(custom.id, file: try await store.acquireFile(note.fileURL), collectionToken: custom.collectionToken, locationRevision: custom.locationRevision)
            XCTFail("Duplicate accepted")
        } catch {}
        let replacement = directory.appendingPathComponent("located.txt")
        try Data("located".utf8).write(to: replacement)
        let linked = try await store.relinkNote(custom.id, file: try await store.acquireFile(replacement), collectionToken: custom.collectionToken, locationRevision: custom.locationRevision)
        XCTAssertEqual(linked.id, custom.id)
        let edit = EditSnapshot(id: linked.id, collectionToken: linked.collectionToken, revision: EditRevision(rawValue: 1), baseRevision: linked.fileRevision, text: "unsaved", locationRevision: linked.locationRevision)
        _ = await store.submit(edit)
        try FileManager.default.removeItem(at: replacement)
        _ = try await store.read(linked.id, collectionToken: linked.collectionToken)
        try await store.removeUnavailableNote(linked.id, collectionToken: linked.collectionToken, locationRevision: linked.locationRevision)
        let recovery = await store.retainedRecovery()
        XCTAssertFalse(recovery.edits.contains { $0.noteID == linked.id })
        let buffer = await store.retainedBuffer(linked.id)
        XCTAssertNil(buffer)
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let reopened = try await restarted.openSelectedFolder()
        XCTAssertFalse(reopened.notes.contains { $0.id == linked.id })
        let retained = await restarted.retainedRecovery()
        XCTAssertFalse(retained.edits.contains { $0.noteID == linked.id })
        let catalog = try CatalogPersistence.load(at: fixture.root.appendingPathComponent("collection.json"))
        XCTAssertNil(catalog.notes[linked.id])
        XCTAssertFalse(catalog.operations.values.contains { $0.noteID == linked.id })
    }

    func testRemovalRejectsFileReturnedBeforeCommit() async throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("returned.txt")
        try Data("original".utf8).write(to: url)
        var fileHooks = hooks
        fileHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileHooks)
        let selection = try await store.openSelectedFolder()
        let note = try await store.registerFile(url, collectionToken: selection.collectionToken)

        try FileManager.default.removeItem(at: url)
        _ = try await store.read(note.id, collectionToken: note.collectionToken)
        try Data("returned original".utf8).write(to: url)

        do {
            try await store.removeUnavailableNote(note.id, collectionToken: note.collectionToken,
                locationRevision: note.locationRevision)
            XCTFail("A file that returned before removal was committed was untracked")
        } catch { XCTAssertEqual(error as? NoteOperationError, .originalNotMissing) }
        let records = await store.records
        XCTAssertNotNil(records[note.id])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "returned original")
    }

    func testRemovalForgetsUnreadableFileWithoutTouchingIt() async throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("unsupported.txt")
        try Data("initial text".utf8).write(to: url)
        var fileHooks = hooks
        fileHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileHooks)
        let selection = try await store.openSelectedFolder()
        let note = try await store.registerFile(url, collectionToken: selection.collectionToken)
        try Data([0xff, 0xfe]).write(to: url)
        _ = try await store.read(note.id, collectionToken: note.collectionToken)

        try await store.removeUnavailableNote(note.id, collectionToken: note.collectionToken,
            locationRevision: note.locationRevision)
        let records = await store.records
        XCTAssertNil(records[note.id])
        XCTAssertEqual(try Data(contentsOf: url), Data([0xff, 0xfe]))
    }
}

final class DefaultFolderChangeTests: XCTestCase {
    private var hooks: FolderAccessHooks {
        FolderAccessHooks(bookmark: { Data($0.path.utf8) }, resolve: { (URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)), false) }, start: { _ in true }, stop: { _ in })
    }
    private func directory(_ name: String, _ fixture: TestFixture) throws -> URL {
        let url = fixture.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func start(_ fixture: TestFixture, fault: @escaping StorageFault = { _ in }) async throws -> (NoteStore, FolderSelection, NoteSnapshot) {
        let store = try NoteStore(support: fixture.root, fault: fault, folderAccessHooks: hooks)
        let root = await store.defaultFolder()
        try Data("old default".utf8).write(to: root.appendingPathComponent("Note.txt"))
        let selection = try await store.openSelectedFolder()
        return (store, selection, try XCTUnwrap(selection.notes.first))
    }

    func testUncheckedRetainsOldAndCustomNotesAndStopsOldSiblingDiscoveryAcrossRestart() async throws {
        let fixture = try TestFixture()
        let (store, selection, old) = try await start(fixture)
        let customRoot = try directory("Custom", fixture)
        let customURL = customRoot.appendingPathComponent("custom.txt")
        try Data("custom".utf8).write(to: customURL)
        let access = FolderAccess(support: fixture.root, hooks: hooks)
        let custom = try await store.registerCustomFile(customURL, parent: access.acquire(customRoot))
        let destination = try directory("Destination", fixture)
        try Data("destination".utf8).write(to: destination.appendingPathComponent("external.TXT"))
        let result = try await store.changeDefaultFolder(to: destination, moveExisting: false, from: selection.collectionToken)
        XCTAssertEqual(result.collectionToken, selection.collectionToken)
        XCTAssertEqual(result.batch?.entries.count, 0)
        let notes = await store.records
        XCTAssertEqual(notes.count, 3)
        XCTAssertEqual(notes[old.id]?.fileURL, old.fileURL)
        XCTAssertEqual(notes[custom.id]?.fileURL, customURL)
        try Data("late sibling".utf8).write(to: old.fileURL.deletingLastPathComponent().appendingPathComponent("late.txt"))
        try await store.reconcile(collectionToken: selection.collectionToken)
        let live = await store.records
        XCTAssertEqual(live.count, 3)
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let restored = try await restarted.openSelectedFolder()
        XCTAssertEqual(Set(restored.notes.map(\.id)), Set(live.keys))
        XCTAssertEqual(restored.url, destination)
    }

    func testLateCollisionUsesNextCandidateAndPreservesExtensionCase() async throws {
        let fixture = try TestFixture()
        let destination = try directory("Destination", fixture)
        let store = try NoteStore(support: fixture.root, fault: { stage in
            if stage == .defaultCommitted {
                try Data("late arrival".utf8).write(to: destination.appendingPathComponent("Note.TXT"))
            }
        }, folderAccessHooks: hooks)
        let root = await store.defaultFolder()
        try Data("source".utf8).write(to: root.appendingPathComponent("Note.TXT"))
        try Data("existing".utf8).write(to: destination.appendingPathComponent("Note (2).TXT"))
        let selection = try await store.openSelectedFolder()
        let result = try await store.changeDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken)
        let entry = try XCTUnwrap(result.batch?.entries.first)
        XCTAssertEqual(entry.state, .moved)
        XCTAssertEqual(entry.destination.lastPathComponent, "Note (3).TXT")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Note.TXT"), encoding: .utf8), "late arrival")
        XCTAssertEqual(try String(contentsOf: entry.destination, encoding: .utf8), "source")
    }

    func testMovedNotesSkipThePathOfAMissingNoteInTheDestination() async throws {
        let fixture = try TestFixture()
        let (store, selection, old) = try await start(fixture)
        let destination = try directory("Destination", fixture)
        let missing = destination.appendingPathComponent("note.txt")
        try Data("other".utf8).write(to: missing)
        _ = try await store.registerFile(missing, collectionToken: selection.collectionToken)
        try FileManager.default.removeItem(at: missing)
        let result = try await store.changeDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken)
        let entry = try XCTUnwrap(result.batch?.entries.first)
        XCTAssertEqual(entry.state, .moved, entry.message ?? "")
        XCTAssertEqual(entry.destination.lastPathComponent, "Note (2).txt")
        let record = await store.records[old.id]
        XCTAssertEqual(record?.fileURL.lastPathComponent, "Note (2).txt")
    }

    func testCheckedMovesOnlyCapturedMembersWithDeterministicCollisionNames() async throws {
        let fixture = try TestFixture()
        let (store, selection, old) = try await start(fixture)
        let destination = try directory("Destination", fixture)
        try Data("occupied".utf8).write(to: destination.appendingPathComponent("note.TXT"))
        try Data("occupied two".utf8).write(to: destination.appendingPathComponent("Note (2).txt"))
        let customRoot = try directory("Custom", fixture)
        let customURL = customRoot.appendingPathComponent("custom.txt")
        try Data("custom".utf8).write(to: customURL)
        let custom = try await store.registerCustomFile(customURL, parent: FolderAccess(support: fixture.root, hooks: hooks).acquire(customRoot))
        let prepared = try await store.prepareDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken)
        let late = old.fileURL.deletingLastPathComponent().appendingPathComponent("Late.txt")
        try Data("new arrival".utf8).write(to: late)
        let result = try await store.commitDefaultFolder(prepared)
        let entry = try XCTUnwrap(result.batch?.entries.first)
        XCTAssertEqual(entry.state, .moved)
        XCTAssertEqual(entry.destination.lastPathComponent, "Note (3).txt")
        let moved = try await store.read(old.id, collectionToken: old.collectionToken)
        XCTAssertEqual(moved.fileRevision, old.fileRevision)
        XCTAssertEqual(moved.fileURL, entry.destination)
        XCTAssertEqual(result.batch?.entries.count, 1)
        let customAfter = await store.records[custom.id]
        XCTAssertEqual(customAfter?.fileURL, customURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: late.path))
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("note.TXT"), encoding: .utf8), "occupied")
        let again = try await store.retryDefaultFolderChange(try XCTUnwrap(result.batch?.id), from: old.collectionToken)
        XCTAssertEqual(again.batch, result.batch)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("Note (4).txt").path))
    }

    func testPreparationFailureAndSameDirectoryAreNonmutating() async throws {
        let fixture = try TestFixture()
        let (store, selection, _) = try await start(fixture)
        let before = try Data(contentsOf: fixture.root.appendingPathComponent("collection.json"))
        let result = try await store.changeDefaultFolder(to: selection.url.appendingPathComponent("."), moveExisting: true, from: selection.collectionToken)
        XCTAssertTrue(result.unchanged)
        do {
            _ = try await store.changeDefaultFolder(to: fixture.root.appendingPathComponent("Missing"), moveExisting: true, from: selection.collectionToken)
            XCTFail("Missing destination accepted")
        } catch { }
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("collection.json")), before)
        let current = await store.currentFolder()
        XCTAssertEqual(current.url, selection.url)
    }

    func testPartialFailureRetainsNewDefaultAndRetryNeverRepeatsSuccess() async throws {
        let fixture = try TestFixture()
        let gate = Mutex(0)
        let (store, selection, old) = try await start(fixture, fault: { stage in
            if stage == .defaultEntry {
                let fail = gate.withLock { value in value += 1; return value == 1 }
                if fail { throw NoteOperationError.permissionDenied }
            }
        })
        let peer = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
        let destination = try directory("Destination", fixture)
        let result = try await store.changeDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken)
        let batch = try XCTUnwrap(result.batch)
        XCTAssertEqual(batch.entries.filter { $0.state == .failed }.count, 1)
        XCTAssertEqual(batch.entries.filter { $0.state == .moved }.count, 1)
        let current = await store.currentFolder()
        XCTAssertEqual(current.url, destination)
        let success = try XCTUnwrap(batch.entries.first { $0.state == .moved })
        let successfulBytes = try Data(contentsOf: success.destination)
        let successfulResource = try StorageFiles.fileResourceID(success.destination)
        let retry = try await store.retryDefaultFolderChange(batch.id, from: selection.collectionToken)
        XCTAssertTrue(retry.batch?.entries.allSatisfy { $0.state == .moved } == true)
        XCTAssertEqual(try StorageFiles.fileResourceID(success.destination), successfulResource)
        XCTAssertEqual(try Data(contentsOf: success.destination), successfulBytes)
        let records = await store.records
        XCTAssertEqual(Set(records.keys), [old.id, peer.id])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path).count, 2)
    }

    func testRestartResumesPendingBatchAtEveryDurableBoundary() async throws {
        for boundary in [StorageStage.defaultCommitted, .defaultAfterMove, .defaultCheckpoint, .defaultComplete] {
            let fixture = try TestFixture()
            let (store, selection, old) = try await start(fixture, fault: { if $0 == boundary { throw NoteOperationError.inputOutput("interrupted") } })
            let peer = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
            let destination = try directory("Destination", fixture)
            let interrupted = try await store.changeDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken)
            XCTAssertNotNil(interrupted.error, "\(boundary)")
            XCTAssertEqual(interrupted.folder, destination)
            let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            let restored = try await restarted.openSelectedFolder()
            XCTAssertEqual(Set(restored.notes.map(\.id)), [old.id, peer.id], "\(boundary)")
            XCTAssertTrue(restored.notes.allSatisfy { $0.fileURL.deletingLastPathComponent() == destination }, "\(boundary)")
            let batches = await restarted.defaultFolderBatches()
            XCTAssertTrue(batches.allSatisfy { $0.state == .settled }, "\(boundary)")
        }
    }

    func testSecondDecisionRejectsObsoleteRetryAndPreparation() async throws {
        let fixture = try TestFixture()
        let (store, selection, old) = try await start(fixture, fault: { if $0 == .defaultEntry { throw NoteOperationError.permissionDenied } })
        let destination = try directory("Destination", fixture)
        let another = try directory("Another", fixture)
        let stale = try await store.prepareDefaultFolder(to: another, moveExisting: true, from: selection.collectionToken)
        let result = try await store.changeDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken)
        do { _ = try await store.commitDefaultFolder(stale); XCTFail("Stale preparation accepted") } catch { }
        _ = try await store.changeDefaultFolder(to: another, moveExisting: false, from: selection.collectionToken)
        do { _ = try await store.retryDefaultFolderChange(try XCTUnwrap(result.batch?.id), from: selection.collectionToken); XCTFail("Obsolete destination accepted") } catch { }
        let note = await store.records[old.id]
        XCTAssertEqual(note?.fileURL, old.fileURL)
    }

    func testNotesAddedAfterPreparationBelongToTheChange() async throws {
        for moveExisting in [true, false] {
            let fixture = try TestFixture()
            let (store, selection, old) = try await start(fixture)
            let destination = try directory("Destination", fixture)
            let prepared = try await store.prepareDefaultFolder(to: destination, moveExisting: moveExisting, from: selection.collectionToken)
            let created = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
            // The flush inside the commit finds a conflict and puts the draft in the old folder.
            _ = await store.submit(EditSnapshot(id: old.id, collectionToken: old.collectionToken, revision: EditRevision(rawValue: 1), baseRevision: old.fileRevision, text: "draft"))
            try Data("external".utf8).write(to: old.fileURL)

            let result = try await store.commitDefaultFolder(prepared)

            let notices = await store.recoveryNotices()
            let recovered = try XCTUnwrap(notices.first).recoveryNoteID
            let expected = moveExisting ? destination : selection.url
            for id in [created.id, recovered] {
                let record = await store.records[id]
                XCTAssertEqual(record?.availability, .available)
                XCTAssertEqual(record?.fileURL.deletingLastPathComponent().path, expected.path)
                if !moveExisting {
                    let access = await store.identities.identity(id)?.access, leases = await store.accessLeases[id]
                    XCTAssertEqual(access?.url.path, selection.url.path)
                    XCTAssertFalse(leases?.isEmpty ?? true, "A note left behind keeps access to the old folder.")
                }
            }
            XCTAssertEqual(Set(result.batch?.entries.map(\.sourceID) ?? []), moveExisting ? [old.id, created.id, recovered] : [])
        }
    }

    func testCapturedNoteMovedElsewhereCannotBeMovedByBatch() async throws {
        let fixture = try TestFixture()
        let (store, selection, old) = try await start(fixture)
        let destination = try directory("Destination", fixture)
        let elsewhere = try directory("Elsewhere", fixture).appendingPathComponent("custom.txt")
        let prepared = try await store.prepareDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken)
        guard case .moved = await store.moveNote(old.id, to: elsewhere, collectionToken: old.collectionToken, locationRevision: old.locationRevision, editRevision: old.editRevision).outcome else { return XCTFail("Move failed") }
        do { _ = try await store.commitDefaultFolder(prepared); XCTFail("Changed membership accepted") } catch { }
        let current = await store.currentFolder()
        XCTAssertEqual(current.url, selection.url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere.path))
    }
}

extension DefaultFolderChangeTests {
    func testSaveAndCatalogCommitFailuresLeaveOldDefaultAndFilesUntouched() async throws {
        for stage in [StorageStage.destination, .defaultCommit] {
            let fixture = try TestFixture()
            let gate = Mutex(false)
            let (store, selection, old) = try await start(fixture, fault: { if $0 == stage && gate.withLock({ $0 }) { throw NoteOperationError.permissionDenied } })
            let destination = try directory("Destination", fixture)
            let prepared = try await store.prepareDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken)
            if stage == .destination {
                _ = await store.submit(EditSnapshot(id: old.id, collectionToken: old.collectionToken, revision: EditRevision(rawValue: 1), baseRevision: old.fileRevision, text: "dirty"))
            }
            let before = try Data(contentsOf: fixture.root.appendingPathComponent("collection.json"))
            gate.withLock { $0 = true }
            do { _ = try await store.commitDefaultFolder(prepared); XCTFail("Barrier failure committed \(stage)") } catch { }
            let current = await store.currentFolder()
            XCTAssertEqual(current.url, selection.url)
            XCTAssertEqual(current.collectionToken, selection.collectionToken)
            XCTAssertTrue(FileManager.default.fileExists(atPath: old.fileURL.path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
            XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("collection.json")), before)
        }
    }

    func testCancellationBeforeCommitAndBetweenFilesIsDurableAndExplicitlyRetryable() async throws {
        for boundary in [StorageStage.defaultPrepared, .defaultCommitted, .defaultCheckpoint] {
            let fixture = try TestFixture()
            let (store, selection, old) = try await start(fixture, fault: { if $0 == boundary { withUnsafeCurrentTask { $0?.cancel() } } })
            let peer = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
            let destination = try directory("Destination", fixture)
            let task = Task { try await store.changeDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken) }
            if boundary == .defaultPrepared {
                do { _ = try await task.value; XCTFail("Cancelled preparation committed") } catch is CancellationError { }
                let current = await store.currentFolder()
                XCTAssertEqual(current.url, selection.url)
            } else {
                let result = try await task.value
                XCTAssertEqual(result.batch?.state, .paused)
                let movedCount = result.batch?.entries.filter { $0.state == .moved }.count
                XCTAssertEqual(movedCount, boundary == .defaultCommitted ? 0 : 1)
                let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
                let restored = try await restarted.openSelectedFolder()
                XCTAssertEqual(Set(restored.notes.map(\.id)), [old.id, peer.id])
                let batches = await restarted.defaultFolderBatches()
                XCTAssertEqual(batches.first?.state, .paused)
                XCTAssertEqual(batches.first?.entries.filter { $0.state == .moved }.count, movedCount)
                let retry = try await restarted.retryDefaultFolderChange(try XCTUnwrap(result.batch?.id), from: restored.collectionToken)
                XCTAssertTrue(retry.batch?.entries.allSatisfy { $0.state == .moved } == true)
            }
        }
    }

    func testInterruptedSingleMoveInsideBatchIsResolvedWithoutDuplicateOnRetry() async throws {
        let fixture = try TestFixture()
        let (store, selection, old) = try await start(fixture, fault: { if $0 == .moveAfterFilesystem { throw NoteOperationError.inputOutput("interrupted after rename") } })
        let destination = try directory("Destination", fixture)
        let result = try await store.changeDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken)
        XCTAssertEqual(result.batch?.entries.first?.state, .failed)
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let restored = try await restarted.openSelectedFolder()
        XCTAssertEqual(restored.notes.first?.id, old.id)
        XCTAssertEqual(restored.notes.first?.fileURL, destination.appendingPathComponent("Note.txt"))
        let retried = try await restarted.retryDefaultFolderChange(try XCTUnwrap(result.batch?.id), from: restored.collectionToken)
        XCTAssertEqual(retried.batch?.entries.first?.state, .moved)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["Note.txt"])
    }

    func testRetryRevalidatesBindingAfterAnOrdinaryAtomicSave() async throws {
        let fixture = try TestFixture()
        let once = Mutex(true)
        let (store, selection, old) = try await start(fixture, fault: { if $0 == .defaultEntry && once.withLock({ value in let prior = value; value = false; return prior }) { throw NoteOperationError.permissionDenied } })
        let destination = try directory("Destination", fixture)
        let result = try await store.changeDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken)
        let edit = EditSnapshot(id: old.id, collectionToken: old.collectionToken, revision: EditRevision(rawValue: 1), baseRevision: old.fileRevision, text: "newer edit")
        guard case .saved = await store.save(edit) else { return XCTFail("Custom note save failed") }
        let retry = try await store.retryDefaultFolderChange(try XCTUnwrap(result.batch?.id), from: old.collectionToken)
        XCTAssertEqual(retry.batch?.entries.first?.state, .moved)
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Note.txt"), encoding: .utf8), "newer edit")
    }
}

extension DefaultFolderChangeTests {
    func testRetryFinishesInterruptedMoveBeforeSavingNewerJournaledText() async throws {
        let fixture = try TestFixture()
        let gate = Mutex(true)
        let (store, selection, old) = try await start(fixture, fault: { if $0 == .moveAfterFilesystem && gate.withLock({ $0 }) { throw NoteOperationError.permissionDenied } })
        let destination = try directory("Destination", fixture)
        let result = try await store.changeDefaultFolder(to: destination, moveExisting: true, from: old.collectionToken)
        _ = await store.submit(EditSnapshot(id: old.id, collectionToken: old.collectionToken, revision: EditRevision(rawValue: 1), baseRevision: old.fileRevision, text: "newer journaled text"))
        gate.withLock { $0 = false }
        let retry = try await store.retryDefaultFolderChange(try XCTUnwrap(result.batch?.id), from: selection.collectionToken)
        XCTAssertEqual(retry.batch?.entries.first?.state, .moved)
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Note.txt"), encoding: .utf8), "newer journaled text")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.fileURL.path))
        let disposable = await store.canDispose(old.id)
        XCTAssertTrue(disposable)
    }

    func testBatchCollisionRaceRetainsOccupantAndChoosesNewSuffixOnRetry() async throws {
        let fixture = try TestFixture()
        let destination = try directory("Destination", fixture)
        let once = Mutex(true)
        let (store, selection, old) = try await start(fixture, fault: { if $0 == .moveFilesystem && once.withLock({ value in let prior = value; value = false; return prior }) {
            try Data("race occupant".utf8).write(to: destination.appendingPathComponent("Note.txt"))
        } })
        let result = try await store.changeDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken)
        XCTAssertEqual(result.batch?.entries.first?.state, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.fileURL.path))
        let retry = try await store.retryDefaultFolderChange(try XCTUnwrap(result.batch?.id), from: selection.collectionToken)
        XCTAssertEqual(retry.batch?.entries.first?.destination.lastPathComponent, "Note (2).txt")
        XCTAssertEqual(retry.batch?.entries.first?.state, .moved)
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Note.txt"), encoding: .utf8), "race occupant")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Note (2).txt"), encoding: .utf8), old.text)
    }

    func testHardLinkInDestinationCannotStealCapturedIdentity() async throws {
        let fixture = try TestFixture()
        let (store, selection, old) = try await start(fixture)
        let destination = try directory("Destination", fixture)
        let target = destination.appendingPathComponent("linked.txt")
        try FileManager.default.linkItem(at: old.fileURL, to: target)
        do { _ = try await store.changeDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken); XCTFail("Ambiguous hard link accepted") } catch { }
        let current = await store.currentFolder()
        XCTAssertEqual(current.url, selection.url)
        XCTAssertEqual(try Data(contentsOf: target), Data(old.text.utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.fileURL.path))
    }
}

extension DefaultFolderChangeTests {
    func testRestartAfterMoveBeforeBatchCheckpointKeepsNewerSavedReplacement() async throws {
        let fixture = try TestFixture()
        let (store, selection, old) = try await start(fixture, fault: { if $0 == .defaultAfterMove { throw NoteOperationError.inputOutput("batch checkpoint interrupted") } })
        let destination = try directory("Destination", fixture)
        _ = try await store.changeDefaultFolder(to: destination, moveExisting: true, from: selection.collectionToken)
        let moved = try await store.read(old.id, collectionToken: old.collectionToken)
        guard case .saved = await store.save(EditSnapshot(id: moved.id, collectionToken: moved.collectionToken,
            revision: EditRevision(rawValue: 1), baseRevision: moved.fileRevision, text: "saved after interrupted checkpoint", locationRevision: moved.locationRevision)) else { return XCTFail("Save failed") }
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let restored = try await restarted.openSelectedFolder()
        XCTAssertEqual(restored.notes.count, 1)
        XCTAssertEqual(restored.notes.first?.id, old.id)
        XCTAssertEqual(restored.notes.first?.text, "saved after interrupted checkpoint")
        let batches = await restarted.defaultFolderBatches()
        XCTAssertEqual(batches.first?.entries.first?.state, .moved)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["Note.txt"])
    }
}

extension DefaultFolderChangeTests {
    func testExternalCustomMoveReplaysJournalAfterRestartBeforeAutosave() async throws {
        let fixture = try TestFixture()
        let resolutions = Mutex<[String: String]>([:])
        var followingHooks = hooks
        followingHooks.resolve = { data in
            let path = String(decoding: data, as: UTF8.self)
            return (URL(fileURLWithPath: resolutions.withLock { $0[path] ?? path }), false)
        }
        let store = try NoteStore(support: fixture.root, timing: StoreTiming(saveDebounce: .seconds(3600)), folderAccessHooks: followingHooks)
        let selection = try await store.openSelectedFolder()
        let a = try directory("A", fixture)
        let b = try directory("B", fixture)
        let source = a.appendingPathComponent("note.txt")
        let target = b.appendingPathComponent("note.txt")
        try Data("original".utf8).write(to: source)
        let note = try await store.registerCustomFile(source, parent: FolderAccess(support: fixture.root, hooks: followingHooks).acquire(a))
        let edit = EditSnapshot(id: note.id, collectionToken: selection.collectionToken, revision: .init(rawValue: 1),
            baseRevision: note.fileRevision, text: "retained draft", locationRevision: note.locationRevision)
        _ = await store.submit(edit)
        try FileManager.default.moveItem(at: source, to: target)
        resolutions.withLock { $0[source.path] = target.path }
        try await store.reconcile(collectionToken: selection.collectionToken)
        let journal = try XCTUnwrap(RecoveryStore(root: fixture.root.appendingPathComponent("Recovery"), fault: { _ in }).load().records.first)
        XCTAssertEqual(journal.originalURL, target)
        XCTAssertEqual(journal.folderIdentity, try StorageFiles.resourceID(b))
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: followingHooks)
        let restored = try await restarted.openSelectedFolder()
        let recovered = try XCTUnwrap(restored.notes.first { $0.id == note.id })
        XCTAssertEqual(recovered.fileURL, target)
        XCTAssertEqual(recovered.text, "retained draft")
    }

    func testSaveTimeCustomMoveCheckpointsJournalBeforeReplacement() async throws {
        let fixture = try TestFixture()
        let resolutions = Mutex<[String: String]>([:])
        var followingHooks = hooks
        followingHooks.resolve = { data in
            let path = String(decoding: data, as: UTF8.self)
            return (URL(fileURLWithPath: resolutions.withLock { $0[path] ?? path }), false)
        }
        let store = try NoteStore(support: fixture.root, timing: StoreTiming(saveDebounce: .seconds(3600)),
            fault: { if $0 == .destination { throw NoteOperationError.permissionDenied } }, folderAccessHooks: followingHooks)
        let selection = try await store.openSelectedFolder()
        let a = try directory("A", fixture)
        let b = try directory("B", fixture)
        let source = a.appendingPathComponent("note.txt")
        let target = b.appendingPathComponent("note.txt")
        try Data("original".utf8).write(to: source)
        let note = try await store.registerCustomFile(source, parent: FolderAccess(support: fixture.root, hooks: followingHooks).acquire(a))
        let edit = EditSnapshot(id: note.id, collectionToken: selection.collectionToken, revision: .init(rawValue: 1),
            baseRevision: note.fileRevision, text: "save-time draft", locationRevision: note.locationRevision)
        _ = await store.submit(edit)
        try FileManager.default.moveItem(at: source, to: target)
        resolutions.withLock { $0[source.path] = target.path }
        guard case .failed(.permissionDenied) = await store.save(edit) else { return XCTFail("Expected replacement failure") }
        let journal = try XCTUnwrap(RecoveryStore(root: fixture.root.appendingPathComponent("Recovery"), fault: { _ in }).load().records.first)
        XCTAssertEqual(journal.originalURL, target)
        XCTAssertEqual(journal.folderIdentity, try StorageFiles.resourceID(b))
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: followingHooks)
        let restored = try await restarted.openSelectedFolder()
        let recovered = try XCTUnwrap(restored.notes.first { $0.id == note.id })
        XCTAssertEqual(recovered.fileURL, target)
        XCTAssertEqual(recovered.text, "save-time draft")
    }

    func testNewDestinationDiscoveryPersistsLocatorBeforeFollowingFileOutsideDefault() async throws {
        let fixture = try TestFixture()
        let resolutions = Mutex<[String: String]>([:])
        var followingHooks = hooks
        followingHooks.resolve = { data in
            let path = String(decoding: data, as: UTF8.self)
            return (URL(fileURLWithPath: resolutions.withLock { $0[path] ?? path }), false)
        }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: followingHooks)
        let selection = try await store.openSelectedFolder()
        let destination = try directory("Destination", fixture)
        let file = destination.appendingPathComponent("external.txt")
        try Data("external note".utf8).write(to: file)
        _ = try await store.changeDefaultFolder(to: destination, moveExisting: false, from: selection.collectionToken)
        let discovered = await store.records.values.first { $0.fileURL == file }
        let note = try XCTUnwrap(discovered)
        let catalog = try CatalogPersistence.load(at: fixture.root.appendingPathComponent("collection.json"))
        XCTAssertNotNil(catalog.notes[note.id]?.fileAccess)
        let customRoot = try directory("Moved outside", fixture)
        let moved = customRoot.appendingPathComponent("moved.txt")
        try FileManager.default.moveItem(at: file, to: moved)
        try Data("unrelated sibling".utf8).write(to: customRoot.appendingPathComponent("sibling.txt"))
        resolutions.withLock { $0[file.path] = moved.path }
        try await store.reconcile(collectionToken: note.collectionToken)
        let notes = await store.records
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(notes[note.id]?.fileURL, moved)
    }
}

extension DefaultFolderChangeTests {
    func testReusedOldDefaultPathDoesNotCaptureHistoricalParentBinding() async throws {
        let fixture = try TestFixture()
        let (_, selection, old) = try await start(fixture)
        let archived = fixture.root.appendingPathComponent("Archived notes", isDirectory: true)
        try FileManager.default.moveItem(at: selection.url, to: archived)
        try FileManager.default.createDirectory(at: selection.url, withIntermediateDirectories: true)
        try Data("replacement folder note".utf8).write(to: old.fileURL)
        let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let current = try await store.openSelectedFolder()
        let replacement = try XCTUnwrap(current.notes.first { $0.id != old.id })
        let destination = try directory("Destination", fixture)
        let result = try await store.changeDefaultFolder(to: destination, moveExisting: true, from: current.collectionToken)
        XCTAssertEqual(result.batch?.entries.map { $0.sourceID }, [replacement.id])
        XCTAssertEqual(result.batch?.entries.first?.state, .moved)
        XCTAssertEqual(try String(contentsOf: archived.appendingPathComponent("Note.txt"), encoding: .utf8), "old default")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Note.txt"), encoding: .utf8), "replacement folder note")
    }
}

extension LocationTests {
    func testAccessClassificationMatchesDomainsAndPreservesBookmarkError() throws {
        let denied = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
        XCTAssertEqual(NoteFailureMapping.accessFailure(denied).reason, .permission)
        XCTAssertEqual(NoteFailureMapping.accessFailure(NSError(domain: "Other", code: NSFileReadNoPermissionError)).reason, .unknown)
        XCTAssertEqual(NoteFailureMapping.accessFailure(NSError(domain: NSPOSIXErrorDomain, code: Int(ENODEV))).reason, .unavailableVolume)
        XCTAssertEqual(NoteFailureMapping.accessFailure(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))).reason, .missingFile)
        XCTAssertEqual(NoteFailureMapping.accessFailure(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))).reason, .permission)
        XCTAssertFalse(NoteFailureMapping.accessFailure(NoteOperationError.unsupportedEncoding).requiresFolderAccess)
        let cloud = NoteAccessFailure(reason: .cloudPlaceholder, domain: NSCocoaErrorDomain, code: 0, message: "Download required")
        XCTAssertFalse(NoteFailureMapping.accessFailure(NoteOperationError.accessFailure(cloud)).requiresFolderAccess)
        let access = FolderAccess(support: URL(fileURLWithPath: "/tmp/unused"), hooks: FolderAccessHooks(resolve: { _ in throw denied }))
        XCTAssertThrowsError(try access.restore(NoteAccessDescriptor(url: URL(fileURLWithPath: "/tmp/custom"), bookmark: Data(), scope: .folder))) { error in
            guard case let .accessFailure(failure) = error as? NoteOperationError else { return XCTFail("Lost bookmark error") }
            XCTAssertTrue(failure.requiresFolderAccess)
            XCTAssertEqual(failure.domain, NSCocoaErrorDomain)
            XCTAssertEqual(failure.code, NSFileReadNoPermissionError)
        }
    }

    func testUnmountedVolumeIsNotReportedAsStaleBookmark() throws {
        let unmounted = NoteOperationError.accessFailure(NoteAccessFailure(reason: .unavailableVolume, domain: NSPOSIXErrorDomain,
                                                                           code: Int(ENODEV), message: "Disk"))
        let access = FolderAccess(support: URL(fileURLWithPath: "/tmp/unused"), hooks: FolderAccessHooks(resolve: { _ in throw unmounted }))
        for scope in [NoteAccessDescriptor.Scope.file, .folder] {
            XCTAssertThrowsError(try access.restore(NoteAccessDescriptor(url: URL(fileURLWithPath: "/Volumes/Disk/a.txt"), bookmark: Data(), scope: scope))) { error in
                guard case let .accessFailure(failure) = error as? NoteOperationError else { return XCTFail("Lost volume error") }
                XCTAssertEqual(failure.reason, .unavailableVolume)
                XCTAssertFalse(failure.requiresFolderAccess)
            }
        }
    }

    func testMountedVolumeBookmarkIsNotUnmounted() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertNil(FolderAccessHooks.unmountedVolume(of: try file.bookmarkData()))
    }

    func testRenewFolderAccessPreservesIdentityRetainedEditAndRestart() async throws {
        let fixture = try TestFixture()
        let (original, note, directory) = try await setup(fixture)
        let target = directory.appendingPathComponent("custom.txt")
        _ = await move(original, note, to: target)
        let denied = Mutex(true)
        var injected = hooks
        injected.resolve = { data in
            let url = URL(fileURLWithPath: String(decoding: data, as: UTF8.self))
            if (url == directory || url == target) && denied.withLock({ $0 }) { throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError) }
            return (url, false)
        }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: injected)
        let selection = try await store.openSelectedFolder()
        let unavailable = try XCTUnwrap(selection.notes.first(where: { $0.id == note.id }))
        XCTAssertTrue(unavailable.accessFailure?.requiresFolderAccess == true)
        let refreshed = try await store.read(note.id, collectionToken: selection.collectionToken)
        XCTAssertEqual(refreshed.accessFailure, unavailable.accessFailure)
        let message = try await store.retryAvailability(note.id, collectionToken: selection.collectionToken)
        XCTAssertEqual(message, unavailable.accessFailure.map { String(localized: $0.message) })
        let edit = EditSnapshot(id: note.id, collectionToken: selection.collectionToken, revision: EditRevision(rawValue: 20),
            baseRevision: note.fileRevision, text: "retained repair", locationRevision: unavailable.locationRevision)
        _ = await store.submit(edit)
        guard case let .failed(.accessFailure(saveFailure)) = await store.save(edit) else { return XCTFail("Save lost authorization reason") }
        XCTAssertEqual(saveFailure, unavailable.accessFailure)
        denied.withLock { $0 = false }
        let repaired = try await store.renewFileAccess(note.id, file: try await store.acquireFile(target), collectionToken: selection.collectionToken, locationRevision: unavailable.locationRevision)
        XCTAssertEqual(repaired.id, note.id)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "retained repair")
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let reopened = try await restarted.openSelectedFolder()
        XCTAssertEqual(reopened.notes.first(where: { $0.id == note.id })?.availability, .available)
    }

    func testRenewRejectsWrongFolderReplacementAndStaleRevision() async throws {
        let fixture = try TestFixture()
        let (store, note, directory) = try await setup(fixture)
        try Data(note.text.utf8).write(to: directory.appendingPathComponent("wrong.txt"))
        do {
            _ = try await store.renewFileAccess(note.id, file: try await store.acquireFile(directory.appendingPathComponent("wrong.txt")), collectionToken: note.collectionToken, locationRevision: note.locationRevision)
            XCTFail("Accepted another file with matching text")
        } catch { XCTAssertEqual(error as? NoteOperationError, .notOriginalFile) }
        // Replace by rename while retaining the original inode, so inode reuse is impossible.
        try FileManager.default.moveItem(at: note.fileURL, to: note.fileURL.appendingPathExtension("old"))
        try Data("replacement".utf8).write(to: note.fileURL)
        do {
            _ = try await store.renewFileAccess(note.id, file: try await store.acquireFile(note.fileURL), collectionToken: note.collectionToken, locationRevision: note.locationRevision)
            XCTFail("Accepted a replacement")
        } catch {}
        XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), "replacement")
        do {
            _ = try await store.renewFileAccess(note.id, file: try await store.acquireFile(note.fileURL), collectionToken: CollectionToken(), locationRevision: note.locationRevision)
            XCTFail("Accepted stale collection")
        } catch { XCTAssertEqual(error as? NoteOperationError, .staleCollection) }
        do {
            _ = try await store.renewFileAccess(note.id, file: try await store.acquireFile(note.fileURL), collectionToken: note.collectionToken, locationRevision: LocationRevision(rawValue: 99))
            XCTFail("Accepted stale location")
        } catch { XCTAssertEqual(error as? NoteOperationError, .staleLocation) }
    }
}

extension LocationTests {
    func testRenewRetainedEditConflictsWithoutOverwritingExternalChange() async throws {
        let fixture = try TestFixture()
        let (store, note, _) = try await setup(fixture)
        let edit = EditSnapshot(id: note.id, collectionToken: note.collectionToken, revision: EditRevision(rawValue: 20),
            baseRevision: note.fileRevision, text: "local repair buffer", locationRevision: note.locationRevision)
        _ = await store.submit(edit)
        // An in-place external write keeps identity but changes the base revision.
        try Data("external repair content".utf8).write(to: note.fileURL)
        _ = try await store.renewFileAccess(note.id, file: try await store.acquireFile(note.fileURL), collectionToken: note.collectionToken, locationRevision: note.locationRevision)
        XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), "external repair content")
        let status = await store.status(note.id)
        guard case let .recoverable(_, recoveryURL) = status else { return XCTFail("Expected conflict recovery, got \(String(describing: status))") }
        XCTAssertEqual(try String(contentsOf: recoveryURL, encoding: .utf8), edit.text)
    }

    func testFailedRenewBookmarkPersistenceRetainsLocationAndBalancesScopes() async throws {
        let fixture = try TestFixture()
        let (original, note, directory) = try await setup(fixture)
        _ = await move(original, note, to: directory.appendingPathComponent("custom.txt"))
        let fail = Mutex(false)
        let counts = Mutex((starts: 0, stops: 0))
        var injected = hooks
        injected.start = { _ in counts.withLock { $0.starts += 1 }; return true }
        injected.stop = { _ in counts.withLock { $0.stops += 1 } }
        injected.bookmark = { url in
            if fail.withLock({ $0 }) { throw NoteOperationError.inputOutput("bookmark persistence failed") }
            return Data(url.path.utf8)
        }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: injected)
        let selected = try await store.openSelectedFolder()
        let tracked = try XCTUnwrap(selected.notes.first(where: { $0.id == note.id }))
        let catalog = try Data(contentsOf: fixture.root.appendingPathComponent("collection.json"))
        fail.withLock { $0 = true }
        for _ in 0..<3 {
            do {
                _ = try await store.renewFileAccess(note.id, file: try await store.acquireFile(directory.appendingPathComponent("custom.txt")), collectionToken: selected.collectionToken, locationRevision: tracked.locationRevision)
                XCTFail("Accepted failed bookmark persistence")
            } catch {}
        }
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("collection.json")), catalog)
        let current = await store.records[note.id]
        XCTAssertEqual(current?.locationRevision, tracked.locationRevision)
        // Existing store-owned grants are shared, with no new starts on repeated failure.
        XCTAssertEqual(counts.withLock { $0.starts - $0.stops }, 1)
    }

    func testLegacyParentGrantMigratesToFileBookmarkAndReleasesParent() async throws {
        let fixture = try TestFixture()
        let external = fixture.root.appendingPathComponent("Legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let file = external.appendingPathComponent("legacy.txt")
        try Data("legacy note".utf8).write(to: file)
        let started = Mutex<[URL]>([])
        let stopped = Mutex<[URL]>([])
        let fileBookmarkCreated = Mutex(true)
        var trackingHooks = hooks
        trackingHooks.bookmark = { url in
            if url.standardizedFileURL == file.standardizedFileURL { fileBookmarkCreated.withLock { $0 = true } }
            return Data(url.path.utf8)
        }
        trackingHooks.start = { url in
            guard url.standardizedFileURL != file.standardizedFileURL || fileBookmarkCreated.withLock({ $0 }) else { return false }
            started.withLock { $0.append(url.standardizedFileURL) }
            return true
        }
        trackingHooks.stop = { url in stopped.withLock { $0.append(url.standardizedFileURL) } }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: trackingHooks)
        let selected = try await store.openSelectedFolder()
        let note = try await store.registerFile(file, collectionToken: selected.collectionToken)
        let metadataStore = MetadataStore(root: fixture.root)
        var metadata = CollectionMetadata()
        var noteMetadata = NoteWindowMetadata(isOpen: true, frame: CGRect(x: 11, y: 22, width: 333, height: 444),
            focusOrder: 7, lastKnownPath: file.path, fontSize: 19, backgroundTone: .purple)
        noteMetadata.editorPosition = EditorPosition(selections: [.init(location: 3, length: 2)], scrollX: 4, scrollY: 5,
            hasActiveCaret: true, fileModifiedAt: note.fileRevision?.modifiedAt)
        metadata.notes[note.id] = noteMetadata
        try await metadataStore.saveCollection(metadata)
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        var legacy = try XCTUnwrap(catalog.notes[note.id])
        legacy.access = NoteAccessDescriptor(url: external, bookmark: Data(external.path.utf8), scope: .folder)
        legacy.fileAccess = nil
        catalog.notes[note.id] = legacy
        try CatalogPersistence.save(catalog, at: catalogURL)

        let startsBeforeMigration = started.withLock { $0.count }
        // A parent-derived URL has no independent file scope until its bookmark exists.
        fileBookmarkCreated.withLock { $0 = false }
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: trackingHooks)
        let reopened = try await restarted.openSelectedFolder()

        let migrated = try XCTUnwrap(CatalogPersistence.load(at: catalogURL).notes[note.id])
        XCTAssertEqual(reopened.notes.first(where: { $0.id == note.id })?.text, "legacy note")
        XCTAssertNil(migrated.access)
        XCTAssertEqual(migrated.fileAccess?.url, file)
        XCTAssertEqual(migrated.fileAccess?.scope, .file)
        XCTAssertNotNil(migrated.fileAccess?.bookmark)
        let migrationStarts = Array(started.withLock { $0.dropFirst(startsBeforeMigration) })
        XCTAssertEqual(migrationStarts.filter { $0 == external.standardizedFileURL }.count, 1)
        XCTAssertEqual(migrationStarts.filter { $0 == file.standardizedFileURL }.count, 1)
        XCTAssertEqual(stopped.withLock { $0.filter { $0 == external.standardizedFileURL }.count }, 1,
            "The temporary legacy parent grant is released after the durable migration checkpoint")
        let loadedMetadata = await metadataStore.loadCollection()
        XCTAssertEqual(loadedMetadata.value, metadata,
            "Location migration must leave window, tint, and editor metadata unchanged")
    }

    func testValidFileBookmarkMigratesEvenWhenLegacyParentBookmarkIsBroken() async throws {
        let fixture = try TestFixture()
        let parent = fixture.root.appendingPathComponent("Legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let file = parent.appendingPathComponent("legacy.txt")
        try Data("file grant wins".utf8).write(to: file)
        let starts = Mutex<[URL]>([])
        var trackingHooks = hooks
        trackingHooks.start = { url in starts.withLock { $0.append(url.standardizedFileURL) }; return true }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: trackingHooks)
        let selected = try await store.openSelectedFolder()
        let note = try await store.registerFile(file, collectionToken: selected.collectionToken)
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        var legacy = try XCTUnwrap(catalog.notes[note.id])
        legacy.access = NoteAccessDescriptor(url: parent, bookmark: Data(parent.path.utf8), scope: .folder)
        legacy.access?.bookmark = Data("broken parent bookmark".utf8)
        catalog.notes[note.id] = legacy
        try CatalogPersistence.save(catalog, at: catalogURL)
        var selective = trackingHooks
        selective.resolve = { data in
            guard data != Data("broken parent bookmark".utf8) else { throw NoteOperationError.permissionDenied }
            return (URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), false)
        }

        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: selective)
        let reopened = try await restarted.openSelectedFolder()

        let migrated = try XCTUnwrap(CatalogPersistence.load(at: catalogURL).notes[note.id])
        XCTAssertEqual(reopened.notes.first(where: { $0.id == note.id })?.availability, .available)
        XCTAssertNil(migrated.access)
        XCTAssertEqual(migrated.fileAccess?.scope, .file)
        XCTAssertEqual(starts.withLock { $0.filter { $0 == parent.standardizedFileURL }.count }, 0,
            "A valid file bookmark must be sufficient without starting the legacy parent scope")
    }

    func testReadingOneCustomNoteResolvesOnlyItsBookmark() async throws {
        let fixture = try TestFixture()
        let outside = fixture.root.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let first = outside.appendingPathComponent("first.txt")
        let second = outside.appendingPathComponent("second.txt")
        try Data("one".utf8).write(to: first)
        try Data("two".utf8).write(to: second)
        let resolved = Mutex<[String]>([])
        var tracking = hooks
        tracking.resolve = { data in
            resolved.withLock { $0.append(String(decoding: data, as: UTF8.self)) }
            return (URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), false)
        }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: tracking)
        let selected = try await store.openSelectedFolder()
        let one = try await store.registerFile(first, collectionToken: selected.collectionToken)
        _ = try await store.registerFile(second, collectionToken: selected.collectionToken)
        resolved.withLock { $0.removeAll() }

        _ = try await store.read(one.id, collectionToken: selected.collectionToken)

        let paths = resolved.withLock { $0 }
        XCTAssertFalse(paths.contains(second.standardizedFileURL.path), "Reading one note must not resolve another note's bookmark")
    }

    func testFailedLegacyMigrationRetainsDescriptorsAndRetriesAfterPartialCheckpoint() async throws {
        let fixture = try TestFixture()
        let parent = fixture.root.appendingPathComponent("Legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let file = parent.appendingPathComponent("legacy.txt")
        try Data("migration retry".utf8).write(to: file)
        let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selected = try await store.openSelectedFolder()
        let note = try await store.registerFile(file, collectionToken: selected.collectionToken)
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        var legacy = try XCTUnwrap(catalog.notes[note.id])
        legacy.access = NoteAccessDescriptor(url: parent, bookmark: Data(parent.path.utf8), scope: .folder)
        legacy.fileAccess = nil
        catalog.notes[note.id] = legacy
        try CatalogPersistence.save(catalog, at: catalogURL)
        let original = try XCTUnwrap(CatalogPersistence.load(at: catalogURL).notes[note.id])
        let failBookmark = Mutex(true)
        var failing = hooks
        failing.bookmark = { url in
            if failBookmark.withLock({ $0 }) { throw NoteOperationError.inputOutput("injected bookmark failure") }
            return Data(url.path.utf8)
        }

        let failedRestart = try NoteStore(support: fixture.root, folderAccessHooks: failing)
        let failedSelection = try await failedRestart.openSelectedFolder()
        let failedNote = try XCTUnwrap(failedSelection.notes.first(where: { $0.id == note.id }))
        let afterFailure = try XCTUnwrap(CatalogPersistence.load(at: catalogURL).notes[note.id])
        XCTAssertEqual(afterFailure, original)
        guard case .unavailable = failedNote.availability else { return XCTFail("Expected a transient migration availability failure") }
        XCTAssertTrue(failedNote.accessFailure?.requiresFolderAccess == true)

        failBookmark.withLock { $0 = false }
        let retry = try NoteStore(support: fixture.root, folderAccessHooks: failing)
        let retried = try await retry.openSelectedFolder()
        let afterRetry = try XCTUnwrap(CatalogPersistence.load(at: catalogURL).notes[note.id])
        XCTAssertEqual(retried.notes.first(where: { $0.id == note.id })?.availability, .available)
        XCTAssertNil(afterRetry.access)
        XCTAssertEqual(afterRetry.fileAccess?.scope, .file)
        XCTAssertNotNil(afterRetry.fileAccess?.bookmark)
    }

    func testLegacyMigrationCatalogCheckpointFailureRetainsCatalogAndRetries() async throws {
        let fixture = try TestFixture()
        let parent = fixture.root.appendingPathComponent("Legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let file = parent.appendingPathComponent("legacy.txt")
        try Data("catalog retry".utf8).write(to: file)
        let initial = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selected = try await initial.openSelectedFolder()
        let note = try await initial.registerFile(file, collectionToken: selected.collectionToken)
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        var legacy = try XCTUnwrap(catalog.notes[note.id])
        legacy.access = NoteAccessDescriptor(url: parent, bookmark: Data(parent.path.utf8), scope: .folder)
        legacy.fileAccess = nil
        catalog.notes[note.id] = legacy
        try CatalogPersistence.save(catalog, at: catalogURL)
        let originalCatalog = try Data(contentsOf: catalogURL)
        let fail = Mutex(true)
        let failedStore = try NoteStore(support: fixture.root, fault: { stage in
            if case .accessMigrationCatalog = stage, fail.withLock({ $0 }) {
                throw NoteOperationError.inputOutput("injected migration catalog failure")
            }
        }, folderAccessHooks: hooks)

        let failed = try await failedStore.openSelectedFolder()
        let failedNote = try XCTUnwrap(failed.notes.first(where: { $0.id == note.id }))
        XCTAssertEqual(try Data(contentsOf: catalogURL), originalCatalog)
        XCTAssertNotNil(failedNote.accessFailure)

        fail.withLock { $0 = false }
        let retry = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let retried = try await retry.openSelectedFolder()
        let migrated = try XCTUnwrap(CatalogPersistence.load(at: catalogURL).notes[note.id])
        XCTAssertEqual(retried.notes.first(where: { $0.id == note.id })?.availability, .available)
        XCTAssertNil(migrated.access)
        XCTAssertEqual(migrated.fileAccess?.scope, .file)
        XCTAssertNotNil(migrated.fileAccess?.bookmark)
    }

    func testPerNoteMigrationCheckpointsSuccessAndPreservesFailedNoteJournalForRetry() async throws {
        let fixture = try TestFixture()
        let parent = fixture.root.appendingPathComponent("Legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let failedFile = parent.appendingPathComponent("A failed.txt")
        let successfulFile = parent.appendingPathComponent("B successful.txt")
        try Data("failed note".utf8).write(to: failedFile)
        try Data("successful note".utf8).write(to: successfulFile)
        let initial = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selected = try await initial.openSelectedFolder()
        let failedNote = try await initial.registerFile(failedFile, collectionToken: selected.collectionToken)
        let successfulNote = try await initial.registerFile(successfulFile, collectionToken: selected.collectionToken)
        let journalStore = RecoveryStore(root: fixture.root.appendingPathComponent("Recovery"), fault: { _ in })
        var journal = RecoveryRecord(id: UUID(), noteID: failedNote.id, collectionToken: failedNote.collectionToken,
            originalURL: failedFile, baseRevision: failedNote.fileRevision, editRevision: EditRevision(rawValue: 1),
            text: "retained draft", createdAt: Date(timeIntervalSince1970: 10), reason: .saveFailure)
        journal.trackingRemoved = true
        try journalStore.retain(journal)
        let journalURL = fixture.root.appendingPathComponent("Recovery/Retained", isDirectory: true)
            .appendingPathComponent(journal.id.uuidString + ".json")
        let journalBytes = try Data(contentsOf: journalURL)

        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        for id in [failedNote.id, successfulNote.id] {
            var legacy = try XCTUnwrap(catalog.notes[id])
            legacy.access = NoteAccessDescriptor(url: parent, bookmark: Data(parent.path.utf8), scope: .folder)
            legacy.fileAccess = nil
            catalog.notes[id] = legacy
        }
        try CatalogPersistence.save(catalog, at: catalogURL)
        let legacyFailed = try XCTUnwrap(catalog.notes[failedNote.id])
        let failingPath = Mutex(true)
        let started = Mutex<[URL]>([])
        var migrationHooks = hooks
        migrationHooks.start = { url in started.withLock { $0.append(url.standardizedFileURL) }; return true }
        migrationHooks.bookmark = { url in
            if url.standardizedFileURL == failedFile.standardizedFileURL && failingPath.withLock({ $0 }) {
                throw NoteOperationError.inputOutput("injected per-note bookmark failure")
            }
            return Data(url.path.utf8)
        }

        let retryableStore = try NoteStore(support: fixture.root, folderAccessHooks: migrationHooks)
        let firstOpen = try await retryableStore.openSelectedFolder()
        let partial = try CatalogPersistence.load(at: catalogURL)
        let stillLegacy = try XCTUnwrap(partial.notes[failedNote.id])
        let migrated = try XCTUnwrap(partial.notes[successfulNote.id])
        XCTAssertEqual(stillLegacy, legacyFailed)
        XCTAssertNil(migrated.access)
        XCTAssertEqual(migrated.fileAccess?.scope, .file)
        XCTAssertEqual(try Data(contentsOf: journalURL), journalBytes,
            "A failed location migration must preserve the retained recovery journal bytes")
        XCTAssertEqual(firstOpen.notes.first(where: { $0.id == successfulNote.id })?.availability, .available)

        let startsBeforeRetry = started.withLock { $0.count }
        failingPath.withLock { $0 = false }
        _ = try await retryableStore.customLocations(defaultURL: firstOpen.url)
        let retryStarts = Array(started.withLock { $0.dropFirst(startsBeforeRetry) })
        XCTAssertEqual(retryStarts.filter { $0 == parent.standardizedFileURL }.count, 1,
            "Retry should use the parent only for the still-legacy failed note")
        let afterRetry = try CatalogPersistence.load(at: catalogURL)
        XCTAssertNil(afterRetry.notes[failedNote.id]?.access)
        XCTAssertNil(afterRetry.notes[successfulNote.id]?.access)
        XCTAssertNotNil(afterRetry.notes[failedNote.id]?.fileAccess?.bookmark)
        XCTAssertNotNil(afterRetry.notes[successfulNote.id]?.fileAccess?.bookmark)
        XCTAssertEqual(try Data(contentsOf: journalURL), journalBytes)
    }

    func testWrongFileBookmarkResourceRetainsLegacyParentDescriptor() async throws {
        let fixture = try TestFixture()
        let parent = fixture.root.appendingPathComponent("Legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let file = parent.appendingPathComponent("tracked.txt")
        let impostor = parent.appendingPathComponent("impostor.txt")
        try Data("tracked".utf8).write(to: file)
        try Data("impostor".utf8).write(to: impostor)
        let initial = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selected = try await initial.openSelectedFolder()
        let note = try await initial.registerFile(file, collectionToken: selected.collectionToken)
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        var legacy = try XCTUnwrap(catalog.notes[note.id])
        legacy.access = NoteAccessDescriptor(url: parent, bookmark: Data("damaged legacy parent".utf8), scope: .folder)
        legacy.fileAccess = NoteAccessDescriptor(url: impostor, bookmark: Data(impostor.path.utf8), scope: .file)
        catalog.notes[note.id] = legacy
        try CatalogPersistence.save(catalog, at: catalogURL)
        let original = legacy

        var guardedHooks = hooks
        guardedHooks.resolve = { data in
            guard data != Data("damaged legacy parent".utf8) else { throw NoteOperationError.permissionDenied }
            return (URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), false)
        }
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: guardedHooks)
        _ = try await restarted.openSelectedFolder()

        let after = try XCTUnwrap(CatalogPersistence.load(at: catalogURL).notes[note.id])
        XCTAssertEqual(after.access, original.access,
            "A file bookmark resolving to another resource must not clear the legacy parent grant")
    }

    func testMigrationRejectsFileBookmarkPathOwnedByAnotherCatalogIdentity() async throws {
        let fixture = try TestFixture()
        let parent = fixture.root.appendingPathComponent("Legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let originalURL = parent.appendingPathComponent("original.txt")
        let trackedAlias = parent.appendingPathComponent("tracked-alias.txt")
        try Data("same underlying file".utf8).write(to: originalURL)
        try FileManager.default.linkItem(at: originalURL, to: trackedAlias)
        let initial = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selected = try await initial.openSelectedFolder()
        let first = try await initial.registerFile(originalURL, collectionToken: selected.collectionToken)
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        var catalog = try CatalogPersistence.load(at: catalogURL)
        var firstLegacy = try XCTUnwrap(catalog.notes[first.id])
        firstLegacy.access = NoteAccessDescriptor(url: parent, bookmark: Data(parent.path.utf8), scope: .folder)
        firstLegacy.fileAccess = NoteAccessDescriptor(url: trackedAlias, bookmark: Data(trackedAlias.path.utf8), scope: .file)
        catalog.notes[first.id] = firstLegacy

        let secondID = NoteID()
        let second = NoteLocationRecord(id: secondID, resource: firstLegacy.resource, path: trackedAlias.path,
            parentResource: firstLegacy.parentResource,
            fileAccess: NoteAccessDescriptor(url: trackedAlias, bookmark: Data(trackedAlias.path.utf8), scope: .file))
        catalog.notes[secondID] = second
        try CatalogPersistence.save(catalog, at: catalogURL)

        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        _ = try await restarted.customLocations(defaultURL: selected.url)

        let after = try CatalogPersistence.load(at: catalogURL)
        XCTAssertEqual(Set(after.notes.keys), Set([first.id, secondID]),
            "Migration must not let IdentityMap displace the identity already tracked at the target path")
        XCTAssertEqual(after.notes[first.id], firstLegacy,
            "A path collision must preserve the first identity and its legacy parent descriptor")
        XCTAssertNotNil(after.notes[secondID])
        let failure = await restarted.accessFailures[first.id]
        XCTAssertNotNil(failure)
    }

    func testLiteralVersionOneCatalogKeepsUnfinishedOperationGrantEvidence() async throws {
        let fixture = try TestFixture()
        let parent = fixture.root.appendingPathComponent("Legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let file = parent.appendingPathComponent("legacy.txt")
        try Data("unfinished operation".utf8).write(to: file)
        let noteID = "11111111-2222-3333-4444-555555555555"
        let operationID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let parentURL = parent.absoluteString
        let json = #"""
        {
          "version": 1,
          "defaultFolder": null,
          "notes": [
            {"rawValue":"\#(noteID)"},
            {"id":{"rawValue":"\#(noteID)"},"resource":"file-resource-1","path":"\#(file.path)",
             "parentResource":"parent-resource-1",
             "access":{"url":"\#(parentURL)","bookmark":"YnJva2VuLXBhcmVudA==","scope":"folder"},
             "availability":{"available":{}},"revision":{"rawValue":0}}
          ],
          "operations": [
            "\#(operationID)",
            {"id":"\#(operationID)","noteID":{"rawValue":"\#(noteID)"},
             "source":{"id":{"rawValue":"\#(noteID)"},"resource":"file-resource-1","path":"\#(file.path)",
               "parentResource":"parent-resource-1",
               "access":{"url":"\#(parentURL)","bookmark":"YnJva2VuLXBhcmVudA==","scope":"folder"},
               "availability":{"available":{}},"revision":{"rawValue":0}},
             "destination":{"url":"\#(parentURL)","bookmark":"YnJva2VuLWRlc3RpbmF0aW9u","scope":"folder"},
             "expectedEditRevision":{"rawValue":1},"stage":"prepared","crossVolume":false}
          ],
          "recoveryLinks": [],
          "defaultDecision":"bbbbbbbb-cccc-dddd-eeee-ffffffffffff",
          "defaultBatches": []
        }
        """#
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        try Data(json.utf8).write(to: catalogURL)
        let original = try CatalogPersistence.load(at: catalogURL)
        let originalNote = try XCTUnwrap(original.notes[NoteID(UUID(uuidString: noteID)! )])
        let originalOperation = try XCTUnwrap(original.operations[UUID(uuidString: operationID)!])
        var fileHooks = hooks
        fileHooks.resolve = { data in
            if data == Data("broken-parent".utf8) || data == Data("broken-destination".utf8) {
                throw NoteOperationError.permissionDenied
            }
            return (URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), false)
        }

        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileHooks)
        _ = try await store.openSelectedFolder()

        let after = try CatalogPersistence.load(at: catalogURL)
        XCTAssertEqual(after.notes[originalNote.id], originalNote,
            "The unfinished operation keeps its legacy source grant evidence unchanged")
        XCTAssertEqual(after.operations[originalOperation.id], originalOperation)
    }

    func testSaveCopyCreatesNewNoteAndLeavesRetainedOriginalEditsUntouched() async throws {
        let fixture = try TestFixture()
        let originalURL = fixture.root.appendingPathComponent("original.txt")
        let copyURL = fixture.root.appendingPathComponent("copy.txt")
        try Data("disk original".utf8).write(to: originalURL)
        var fileOnlyHooks = hooks
        fileOnlyHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, timing: StoreTiming(saveDebounce: .seconds(30)),
                                  folderAccessHooks: fileOnlyHooks)
        let selection = try await store.openSelectedFolder()
        let original = try await store.registerFile(originalURL, collectionToken: selection.collectionToken)
        let edit = EditSnapshot(id: original.id, collectionToken: selection.collectionToken,
            revision: EditRevision(rawValue: 1), baseRevision: original.fileRevision, text: "retained original edit",
            locationRevision: original.locationRevision)
        _ = await store.submit(edit)
        let journalBefore = await store.journalRecords[original.id]
        let statusBefore = await store.status(original.id)
        let retained = try await store.copySource(original.id, collectionToken: selection.collectionToken)
        XCTAssertEqual(retained.editRevision, edit.revision)
        XCTAssertEqual(retained.text, edit.text)
        let grant = try await store.acquireDestinationFile(copyURL)

        let copy = try await store.createCopy(from: original, editRevision: retained.editRevision,
            text: "copy editor text", to: grant)

        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertEqual(copy.fileURL, copyURL)
        XCTAssertEqual(copy.text, "copy editor text")
        XCTAssertEqual(try Data(contentsOf: copyURL), Data("copy editor text".utf8))
        XCTAssertEqual(try Data(contentsOf: originalURL), Data("disk original".utf8))
        let statusAfter = await store.status(original.id)
        let journalAfter = await store.journalRecords[original.id]
        let originalRecord = await store.records[original.id]
        XCTAssertEqual(statusAfter, statusBefore)
        XCTAssertEqual(journalAfter, journalBefore)
        XCTAssertEqual(originalRecord?.id, original.id)
    }

    func testSaveCopyRejectsTrackedDestinationBeforeWriting() async throws {
        let fixture = try TestFixture()
        let sourceURL = fixture.root.appendingPathComponent("source.txt")
        let trackedURL = fixture.root.appendingPathComponent("tracked.txt")
        try Data("source".utf8).write(to: sourceURL)
        try Data("tracked".utf8).write(to: trackedURL)
        var fileOnlyHooks = hooks
        fileOnlyHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileOnlyHooks)
        let selection = try await store.openSelectedFolder()
        let source = try await store.registerFile(sourceURL, collectionToken: selection.collectionToken)
        _ = try await store.registerFile(trackedURL, collectionToken: selection.collectionToken)
        let grant = try await store.acquireDestinationFile(trackedURL)

        do {
            _ = try await store.createCopy(from: source, editRevision: source.editRevision, text: "replacement", to: grant)
            XCTFail("Expected a tracked destination to be rejected")
        } catch let error as NoteOperationError {
            XCTAssertEqual(error, .destinationOccupied)
        }
        XCTAssertEqual(try Data(contentsOf: trackedURL), Data("tracked".utf8))
    }


    func testSaveCopyAllowsUnavailableSourceAndDoesNotRegisterBeforeVerification() async throws {
        let fixture = try TestFixture()
        let originalURL = fixture.root.appendingPathComponent("original.txt")
        let copyURL = fixture.root.appendingPathComponent("copy.txt")
        try Data("disk original".utf8).write(to: originalURL)
        var fileOnlyHooks = hooks
        fileOnlyHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, fault: { stage in
            if case .copyVerification = stage { throw NoteOperationError.permissionDenied }
        }, folderAccessHooks: fileOnlyHooks)
        let selection = try await store.openSelectedFolder()
        let original = try await store.registerFile(originalURL, collectionToken: selection.collectionToken)
        let unavailable = NoteSnapshot(id: original.id, collectionToken: original.collectionToken, fileURL: original.fileURL,
            fileRevision: original.fileRevision, text: original.text, availability: .missingOriginal,
            editRevision: original.editRevision, locationRevision: original.locationRevision)
        let grant = try await store.acquireDestinationFile(copyURL)
        let countBefore = await store.records.count

        do {
            _ = try await store.createCopy(from: unavailable, editRevision: unavailable.editRevision,
                text: "retained conflict text", to: grant)
            XCTFail("Expected injected verification failure")
        } catch let error as NoteOperationError {
            XCTAssertEqual(error, .permissionDenied)
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: copyURL.path))
        let recordsAfter = await store.records
        XCTAssertEqual(recordsAfter.count, countBefore)
        XCTAssertEqual(recordsAfter[original.id]?.id, original.id)
        XCTAssertEqual(try Data(contentsOf: originalURL), Data("disk original".utf8))
    }

    func testVerifiedCopyOfUnsavedTextReleasesTheFailedNote() async throws {
        let fixture = try TestFixture()
        let originalURL = fixture.root.appendingPathComponent("original.txt")
        let copyURL = fixture.root.appendingPathComponent("copy.txt")
        let otherURL = fixture.root.appendingPathComponent("other.txt")
        try Data("disk original".utf8).write(to: originalURL)
        var fileOnlyHooks = hooks
        fileOnlyHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, fault: { stage in
            if case .destination = stage { throw NoteOperationError.inputOutput("destination write failed") }
        }, folderAccessHooks: fileOnlyHooks)
        let selection = try await store.openSelectedFolder()
        let original = try await store.registerFile(originalURL, collectionToken: selection.collectionToken)
        let edit = EditSnapshot(id: original.id, collectionToken: selection.collectionToken,
            revision: EditRevision(rawValue: 1), baseRevision: original.fileRevision, text: "caf\u{e9}",
            locationRevision: original.locationRevision)
        _ = await store.submit(edit)
        guard case .failed = await store.save(edit) else { return XCTFail("The save should fail") }
        let blocked = await store.canDispose(original.id)
        XCTAssertFalse(blocked)

        // A copy of different text, even in canonically equivalent form, must not release the note.
        _ = try await store.createCopy(from: original, editRevision: edit.revision, text: "cafe\u{301}",
            to: try await store.acquireDestinationFile(otherURL))
        let stillBlocked = await store.canDispose(original.id)
        XCTAssertFalse(stillBlocked)

        _ = try await store.createCopy(from: original, editRevision: edit.revision, text: "caf\u{e9}",
            to: try await store.acquireDestinationFile(copyURL))
        let released = await store.canDispose(original.id)
        let status = await store.status(original.id)
        XCTAssertTrue(released)
        XCTAssertEqual(status, StorageSaveStatus.recoverable(edit.revision, copyURL.standardizedFileURL))
        XCTAssertEqual(try Data(contentsOf: originalURL), Data("disk original".utf8))
    }

    func testSaveCopyCatalogFailureLeavesOriginalStateAndDoesNotRegisterCopy() async throws {
        let fixture = try TestFixture()
        let originalURL = fixture.root.appendingPathComponent("original.txt")
        let copyURL = fixture.root.appendingPathComponent("copy.txt")
        try Data("disk original".utf8).write(to: originalURL)
        var fileOnlyHooks = hooks
        fileOnlyHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, fault: { stage in
            if case .copyCatalog = stage { throw NoteOperationError.permissionDenied }
        }, folderAccessHooks: fileOnlyHooks)
        let selection = try await store.openSelectedFolder()
        let original = try await store.registerFile(originalURL, collectionToken: selection.collectionToken)
        let edit = EditSnapshot(id: original.id, collectionToken: selection.collectionToken,
            revision: EditRevision(rawValue: 1), baseRevision: original.fileRevision, text: "retained original edit",
            locationRevision: original.locationRevision)
        _ = await store.submit(edit)
        let journalBefore = await store.journalRecords[original.id]
        let statusBefore = await store.status(original.id)
        let grant = try await store.acquireDestinationFile(copyURL)

        do {
            _ = try await store.createCopy(from: original, editRevision: edit.revision,
                text: "copy text", to: grant)
            XCTFail("Expected injected catalog failure")
        } catch let error as NoteOperationError {
            XCTAssertEqual(error, .permissionDenied)
        }

        let statusAfter = await store.status(original.id)
        let journalAfter = await store.journalRecords[original.id]
        let recordsAfter = await store.records
        XCTAssertEqual(statusAfter, statusBefore)
        XCTAssertEqual(journalAfter, journalBefore)
        XCTAssertEqual(recordsAfter.count, 1)
        XCTAssertEqual(try Data(contentsOf: originalURL), Data("disk original".utf8))
        XCTAssertEqual(try Data(contentsOf: copyURL), Data("copy text".utf8))
    }


    func testSaveCopyOverwritesEligibleUntrackedDestinationAfterPanelConfirmation() async throws {
        let fixture = try TestFixture()
        let sourceURL = fixture.root.appendingPathComponent("source.txt")
        let destinationURL = fixture.root.appendingPathComponent("untracked.txt")
        try Data("source".utf8).write(to: sourceURL)
        try Data("previous untracked contents".utf8).write(to: destinationURL)
        var fileOnlyHooks = hooks
        fileOnlyHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileOnlyHooks)
        let selection = try await store.openSelectedFolder()
        let source = try await store.registerFile(sourceURL, collectionToken: selection.collectionToken)
        let grant = try await store.acquireDestinationFile(destinationURL)

        let copy = try await store.createCopy(from: source, editRevision: source.editRevision,
            text: "new copy text", to: grant)

        XCTAssertNotEqual(copy.id, source.id)
        XCTAssertEqual(try Data(contentsOf: destinationURL), Data("new copy text".utf8))
    }


    func testSaveCopyRejectsStaleEditRevisionBeforeCreatingDestination() async throws {
        let fixture = try TestFixture()
        let sourceURL = fixture.root.appendingPathComponent("source.txt")
        let copyURL = fixture.root.appendingPathComponent("copy.txt")
        try Data("source".utf8).write(to: sourceURL)
        var fileOnlyHooks = hooks
        fileOnlyHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileOnlyHooks)
        let selection = try await store.openSelectedFolder()
        let source = try await store.registerFile(sourceURL, collectionToken: selection.collectionToken)
        let grant = try await store.acquireDestinationFile(copyURL)

        do {
            _ = try await store.createCopy(from: source, editRevision: EditRevision(rawValue: 1),
                text: "stale text", to: grant)
            XCTFail("Expected stale editor state to be rejected")
        } catch let error as NoteOperationError {
            XCTAssertEqual(error, .conflict)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: copyURL.path))
        XCTAssertEqual(try Data(contentsOf: sourceURL), Data("source".utf8))
    }

    func testClosedMissingCopySourceRequiresRetainedText() async throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("missing-source.txt")
        try Data("original".utf8).write(to: url)
        var fileOnlyHooks = hooks
        fileOnlyHooks.start = { $0.pathExtension == "txt" }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: fileOnlyHooks)
        let selection = try await store.openSelectedFolder()
        let note = try await store.registerFile(url, collectionToken: selection.collectionToken)
        try FileManager.default.removeItem(at: url)
        do {
            _ = try await store.copySource(note.id, collectionToken: selection.collectionToken)
            XCTFail("Unavailable bytes must not become an empty copy")
        } catch let error as NoteOperationError {
            XCTAssertEqual(error, .unavailable)
        }
        let records = await store.records
        XCTAssertNotNil(records[note.id])
    }

}

extension DefaultFolderChangeTests {
    func testRenameThenMovedDefaultFolderLeavesNoRowsForOldPaths() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let first = try directory("First", fixture)
        try Data("one".utf8).write(to: first.appendingPathComponent("disk-1.txt"))
        try Data("two".utf8).write(to: first.appendingPathComponent("disk-2.txt"))
        let initial = try await store.openSelectedFolder()
        let firstResult = try await store.changeDefaultFolder(to: first, moveExisting: false, from: initial.collectionToken)
        _ = try await store.discover(in: first, collectionToken: firstResult.collectionToken)

        for name in ["disk-1", "disk-2"] {
            try FileManager.default.moveItem(at: first.appendingPathComponent("\(name).txt"), to: first.appendingPathComponent("\(name)-renamed.txt"))
        }
        try await store.reconcile(collectionToken: firstResult.collectionToken)

        let second = try directory("Second", fixture)
        let moved = try await store.changeDefaultFolder(to: second, moveExisting: true, from: firstResult.collectionToken)
        try await store.reconcile(collectionToken: moved.collectionToken)
        // The old folder disappears, as an ejected volume does.
        try FileManager.default.moveItem(at: first, to: fixture.root.appendingPathComponent("Ejected"))
        try await store.reconcile(collectionToken: moved.collectionToken)

        let records = await store.records.values
        let paths = records.map { $0.fileURL.path }.sorted()
        XCTAssertEqual(records.filter { $0.fileURL.deletingLastPathComponent().standardizedFileURL == first.standardizedFileURL }.map(\.fileURL.lastPathComponent), [],
                       "Rows for old paths: \(paths)")
        XCTAssertEqual(records.count, 2, "Notes: \(paths)")
    }
}

extension LocationTests {
    /// The volume UUID survives a remount. The volumeIdentifier can change.
    func testFileIDUsesVolumeUUIDAndFileIDAndChangesOnReplacement() throws {
        let fixture = try TestFixture()
        let file = fixture.root.appendingPathComponent("stable.txt")
        try Data("one".utf8).write(to: file)
        let values = try file.resourceValues(forKeys: [.volumeUUIDStringKey, .fileIdentifierKey])
        let volume = try XCTUnwrap(values.volumeUUIDString)
        let inode = try XCTUnwrap(values.fileIdentifier)
        let id = try XCTUnwrap(StorageFiles.fileResourceID(file))
        XCTAssertEqual(id.rawValue, "vol:\(volume):\(inode)")
        XCTAssertEqual(try StorageFiles.fileResourceID(file), id)
        XCTAssertEqual(try StorageFiles.resourceID(fixture.root).rawValue, "vol:\(volume):\(try XCTUnwrap(fixture.root.resourceValues(forKeys: [.fileIdentifierKey]).fileIdentifier))")

        let renamed = fixture.root.appendingPathComponent("renamed.txt")
        try FileManager.default.moveItem(at: file, to: renamed)
        XCTAssertEqual(try StorageFiles.fileResourceID(renamed), id, "A rename keeps the ID")

        try Data("two".utf8).write(to: renamed, options: .atomic)
        XCTAssertNotEqual(try StorageFiles.fileResourceID(renamed), id, "An atomic replacement is a different file")
    }
}

final class CatalogForgettingTests: XCTestCase {
    func testForgettingDropsEveryReferenceToTheNote() {
        let gone = NoteID(), kept = NoteID()
        let goneRecord = NoteLocationRecord(id: gone, resource: nil, path: "/gone.txt")
        let keptRecord = NoteLocationRecord(id: kept, resource: nil, path: "/kept.txt")
        let access = NoteAccessDescriptor(url: URL(fileURLWithPath: "/dest"), bookmark: nil, scope: .folder)
        var catalog = CollectionCatalog()
        catalog.notes = [gone: goneRecord, kept: keptRecord]
        let op = LocationOperation(id: UUID(), noteID: gone, source: goneRecord, destination: access,
                                   expectedEditRevision: EditRevision(rawValue: 0), stage: .prepared)
        catalog.operations[op.id] = op
        let onlyGone = DefaultFolderBatch(id: UUID(), decision: UUID(), sourceFolder: URL(fileURLWithPath: "/"), sourceResource: nil,
            destination: access, destinationResource: "r", moveExisting: true, state: .paused,
            entries: [.init(source: goneRecord, destination: URL(fileURLWithPath: "/dest/gone.txt"), state: .failed)])
        var mixed = onlyGone
        mixed = DefaultFolderBatch(id: UUID(), decision: mixed.decision, sourceFolder: mixed.sourceFolder, sourceResource: nil,
            destination: access, destinationResource: "r", moveExisting: true, state: .paused,
            entries: mixed.entries + [.init(source: keptRecord, destination: URL(fileURLWithPath: "/dest/kept.txt"), state: .failed)])
        catalog.defaultBatches = [onlyGone.id: onlyGone, mixed.id: mixed]
        let link = UUID()
        catalog.recoveryLinks[link] = RecoveryNotice(originalURL: URL(fileURLWithPath: "/gone.txt"),
            recoveryURL: URL(fileURLWithPath: "/r.txt"), originalMissing: true, recoveryNoteID: kept, sourceNoteID: gone)

        let forgotten = catalog.forgetting([gone])

        XCTAssertNil(forgotten.notes[gone])
        XCTAssertNotNil(forgotten.notes[kept])
        XCTAssertTrue(forgotten.operations.isEmpty)
        XCTAssertNil(forgotten.defaultBatches[onlyGone.id])
        XCTAssertEqual(forgotten.defaultBatches[mixed.id]?.entries.map(\.source.id), [kept])
        XCTAssertTrue(forgotten.recoveryLinks.isEmpty)

        XCTAssertNotNil(catalog.forgetting([gone], keepingNoticesOf: [gone]).recoveryLinks[link])
        XCTAssertTrue(catalog.forgetting([gone, kept], keepingNoticesOf: [gone, kept]).recoveryLinks.isEmpty)
    }

    /// A catalog saved before batches were pruned can keep entries for notes it no longer
    /// registers. Startup must drop them, or the batch stays retryable and fails forever.
    func testStartupDropsBatchEntriesForUnregisteredNotes() throws {
        let gone = NoteID(), kept = NoteID()
        let goneRecord = NoteLocationRecord(id: gone, resource: nil, path: "/gone.txt")
        let keptRecord = NoteLocationRecord(id: kept, resource: nil, path: "/kept.txt")
        let access = NoteAccessDescriptor(url: URL(fileURLWithPath: "/dest"), bookmark: nil, scope: .folder)
        func batch(_ records: [NoteLocationRecord]) -> DefaultFolderBatch {
            DefaultFolderBatch(id: UUID(), decision: UUID(), sourceFolder: URL(fileURLWithPath: "/"), sourceResource: nil,
                destination: access, destinationResource: "r", moveExisting: true, state: .paused,
                entries: records.map { .init(source: $0, destination: URL(fileURLWithPath: "/dest" + $0.path), state: .failed) })
        }
        let onlyGone = batch([goneRecord]), mixed = batch([goneRecord, keptRecord])
        var catalog = CollectionCatalog()
        catalog.notes = [kept: keptRecord]
        catalog.defaultBatches = [onlyGone.id: onlyGone, mixed.id: mixed]

        let pruned = catalog.pruningOrphans()

        XCTAssertNil(pruned.defaultBatches[onlyGone.id])
        XCTAssertEqual(pruned.defaultBatches[mixed.id]?.entries.map(\.source.id), [kept])
    }
}

extension LocationTests {
    /// Each forget path leaves no durable trace: after a restart and the app's window-state
    /// pruning, the NoteID is in no file under the support directory. A rescan is not a user
    /// decision to discard text, so it keeps the unsaved draft as a detached record, and the
    /// notice that names the remaining recovery note.
    func testRemovedNoteLeavesNoDurableTraceAfterRestart() async throws { try await assertNoDurableTrace(.removeFromList) }
    func testTrashedNoteLeavesNoDurableTraceAfterRestart() async throws { try await assertNoDurableTrace(.trash) }
    func testRescanDroppingGoneTrashedFileLeavesOnlyDetachedDraftAndNoticeAfterRestart() async throws { try await assertNoDurableTrace(.rescan) }

    private enum ForgetPath { case removeFromList, trash, rescan }

    private func assertNoDurableTrace(_ path: ForgetPath, file: StaticString = #filePath, line: UInt = #line) async throws {
        let fixture = try TestFixture()
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        let trashRoot = fixture.root.appendingPathComponent("SyntheticTrash", isDirectory: true)
        let trash = TrashService(move: { url in
            try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
            let target = trashRoot.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        })
        func makeStore() throws -> NoteStore { try NoteStore(support: fixture.root, trashService: trash, folderAccessHooks: hooks) }
        let goneID: NoteID
        let keptID: NoteID
        let customURL: URL
        do {
            let store = try makeStore()
            let selection = try await store.openSelectedFolder()
            keptID = try await store.create(in: selection.url, collectionToken: selection.collectionToken).id
            let directory = fixture.root.appendingPathComponent("Destination", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            customURL = directory.appendingPathComponent("gone.txt")
            try Data("gone".utf8).write(to: customURL)
            let parent = try await store.folderAccess.acquire(directory)
            let custom = try await store.registerCustomFile(customURL, parent: parent)
            goneID = custom.id
            let recovery = await store.recovery
            try recovery.write(RecoveryRecord(id: UUID(), noteID: custom.id, collectionToken: custom.collectionToken,
                originalURL: customURL, baseRevision: nil, editRevision: .init(rawValue: 1),
                text: "journaled", createdAt: .distantPast, reason: .saveFailure))
        }
        // Window state, a recovery notice, and a failed default-folder batch entry.
        try await MetadataStore(root: fixture.root).saveCollection(CollectionMetadata(notes: [
            goneID: NoteWindowMetadata(isOpen: true), keptID: NoteWindowMetadata(isOpen: false)]))
        var catalog = try CatalogPersistence.load(at: catalogURL)
        let goneRecord = try XCTUnwrap(catalog.notes[goneID], file: file, line: line)
        let keptRecord = try XCTUnwrap(catalog.notes[keptID], file: file, line: line)
        catalog.recoveryLinks[UUID()] = RecoveryNotice(originalURL: URL(fileURLWithPath: goneRecord.path),
            recoveryURL: URL(fileURLWithPath: keptRecord.path), originalMissing: true, recoveryNoteID: keptID, sourceNoteID: goneID)
        let access = NoteAccessDescriptor(url: fixture.root.appendingPathComponent("Elsewhere"), bookmark: nil, scope: .folder)
        let batch = DefaultFolderBatch(id: UUID(), decision: UUID(), sourceFolder: fixture.root, sourceResource: nil,
            destination: access, destinationResource: "r", moveExisting: true, state: .paused,
            entries: [.init(source: goneRecord, destination: access.url.appendingPathComponent("gone.txt"), state: .failed),
                      .init(source: keptRecord, destination: access.url.appendingPathComponent("kept.txt"), state: .failed)])
        catalog.defaultBatches[batch.id] = batch
        if path == .rescan { catalog.notes[goneID]?.availability = .trashed }
        try CatalogPersistence.save(catalog, at: catalogURL)
        if path != .trash { try FileManager.default.removeItem(at: customURL) }
        let needle = Data(goneID.rawValue.uuidString.utf8)
        XCTAssertFalse(Self.filesContaining(needle, under: fixture.root).isEmpty, "Fixture must seed the NoteID", file: file, line: line)

        let store = try makeStore()
        let selection = try await store.openSelectedFolder()
        switch path {
        case .removeFromList:
            let before = await store.records[goneID]
            let gone = try XCTUnwrap(before, file: file, line: line)
            _ = try? await store.read(goneID, collectionToken: gone.collectionToken)
            let after = await store.records[goneID]
            let current = try XCTUnwrap(after, file: file, line: line)
            try await store.removeUnavailableNote(goneID, collectionToken: current.collectionToken, locationRevision: current.locationRevision)
        case .trash:
            try await store.moveToTrash(goneID, collectionToken: selection.collectionToken)
        case .rescan:
            try await store.reconcile(collectionToken: selection.collectionToken)
        }
        let forgotten = await store.records[goneID]
        XCTAssertNil(forgotten, file: file, line: line)

        // Relaunch: a new store and metadata store on the same support directory, pruned by the app's own function.
        let restarted = try makeStore()
        _ = try await restarted.openSelectedFolder()
        let metadata = MetadataStore(root: fixture.root)
        let stored = await metadata.loadCollection().value
        let registered = await restarted.registeredNoteIDs()
        let pruned = try XCTUnwrap(WindowStatePruning.prune(stored, registered: registered),
            "The stored window state still holds the forgotten note", file: file, line: line)
        XCTAssertNotNil(pruned.notes[keptID], file: file, line: line)
        try await metadata.saveCollection(pruned)

        let detached = await restarted.recovery.load().records.filter { $0.noteID == goneID }
        XCTAssertEqual(detached.map(\.text), path == .rescan ? ["journaled"] : [], file: file, line: line)
        XCTAssertTrue(detached.allSatisfy(\.trackingRemoved), file: file, line: line)
        let final = try CatalogPersistence.load(at: catalogURL)
        XCTAssertNil(final.notes[goneID], file: file, line: line)
        XCTAssertFalse(final.defaultBatches.values.contains { $0.entries.contains { $0.source.id == goneID } }, file: file, line: line)
        XCTAssertEqual(final.recoveryLinks.values.map(\.recoveryNoteID), path == .rescan ? [keptID] : [], file: file, line: line)
        XCTAssertEqual(Set(Self.filesContaining(needle, under: fixture.root)),
            Set(detached.map { $0.id.uuidString + ".json" } + (path == .rescan ? ["collection.json"] : [])), file: file, line: line)
        XCTAssertEqual(Self.filesContaining(Data(goneID.rawValue.uuidString.lowercased().utf8), under: fixture.root), [], file: file, line: line)
    }

    private static func filesContaining(_ needle: Data, under root: URL) -> [String] {
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])?
            .compactMap { $0 as? URL } ?? []
        return files.filter { url in
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                && (try? Data(contentsOf: url))?.range(of: needle) != nil
        }.map(\.lastPathComponent)
    }

    func testPruningFinishedKeepsUnfinishedWorkAndRetryableBatches() {
        let note = NoteID(), other = NoteID()
        let record = NoteLocationRecord(id: note, resource: nil, path: "/a.txt")
        let otherRecord = NoteLocationRecord(id: other, resource: nil, path: "/b.txt")
        let access = NoteAccessDescriptor(url: URL(fileURLWithPath: "/dest"), bookmark: nil, scope: .folder)
        func operation(_ id: NoteID, _ source: NoteLocationRecord, _ stage: LocationOperationStage) -> LocationOperation {
            LocationOperation(id: UUID(), noteID: id, source: source, destination: access, expectedEditRevision: EditRevision(rawValue: 0), stage: stage)
        }
        func batch(_ state: DefaultFolderBatch.State, _ entryState: DefaultFolderBatch.Entry.State, _ source: NoteLocationRecord) -> DefaultFolderBatch {
            DefaultFolderBatch(id: UUID(), decision: UUID(), sourceFolder: URL(fileURLWithPath: "/"), sourceResource: nil,
                destination: access, destinationResource: "r", moveExisting: true, state: state,
                entries: [.init(source: source, destination: URL(fileURLWithPath: "/dest/x.txt"), state: entryState)])
        }
        let doneOp = operation(note, record, .complete), openOp = operation(other, otherRecord, .sourceRemoved)
        let settled = batch(.settled, .moved, record), failed = batch(.settled, .failed, otherRecord)
        var catalog = CollectionCatalog()
        catalog.operations = [doneOp.id: doneOp, openOp.id: openOp]
        catalog.defaultBatches = [settled.id: settled, failed.id: failed]

        let pruned = catalog.pruningFinished()

        XCTAssertNil(pruned.defaultBatches[settled.id])
        XCTAssertNotNil(pruned.defaultBatches[failed.id])
        XCTAssertNil(pruned.operations[doneOp.id])
        XCTAssertNotNil(pruned.operations[openOp.id])

        var running = batch(.running, .pending, record)
        running.state = .running
        catalog.defaultBatches = [running.id: running]
        XCTAssertNotNil(catalog.pruningFinished().operations[doneOp.id], "a running batch may still need the finished operation")
    }
}

/// Relinks, renewed access, registration, and names of files that exist on disk.
final class LocationBindingTests: XCTestCase {
    private var hooks: FolderAccessHooks {
        FolderAccessHooks(bookmark: { Data($0.path.utf8) }, resolve: { (URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)), false) }, start: { _ in true }, stop: { _ in })
    }

    private func folder(_ name: String, in fixture: TestFixture) throws -> URL {
        let url = fixture.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func start(_ fixture: TestFixture) async throws -> (NoteStore, FolderSelection) {
        let store = try NoteStore(support: fixture.root, timing: StoreTiming(saveDebounce: .seconds(3600)), folderAccessHooks: hooks)
        return (store, try await store.openSelectedFolder())
    }

    private func edit(_ note: NoteSnapshot, _ revision: UInt64, _ text: String) -> EditSnapshot {
        EditSnapshot(id: note.id, collectionToken: note.collectionToken, revision: EditRevision(rawValue: revision),
            baseRevision: note.fileRevision, text: text, locationRevision: note.locationRevision)
    }

    /// A note with an unsaved draft whose file is gone, and another file with the same bytes.
    private func prepareRelink(_ fixture: TestFixture) async throws -> (store: NoteStore, note: NoteSnapshot, target: URL) {
        let (store, selection) = try await start(fixture)
        let directory = try folder("External", in: fixture)
        let source = directory.appendingPathComponent("source.txt"), target = directory.appendingPathComponent("target.txt")
        try Data("same bytes".utf8).write(to: source)
        try Data("same bytes".utf8).write(to: target)
        let note = try await store.registerFile(source, collectionToken: selection.collectionToken)
        _ = await store.submit(edit(note, 5, "old draft"))
        try FileManager.default.removeItem(at: source)
        return (store, note, target)
    }

    private func relink(_ store: NoteStore, _ note: NoteSnapshot, to target: URL) async throws -> NoteSnapshot {
        try await store.relinkNote(note.id, file: try await store.acquireFile(target),
            collectionToken: note.collectionToken, locationRevision: note.locationRevision)
    }

    func testRenewedAccessRecordsTheNewFolder() async throws {
        for toDefault in [false, true] {
            let fixture = try TestFixture()
            let (store, selection) = try await start(fixture)
            let source = try folder("A", in: fixture).appendingPathComponent("note.txt")
            try Data("text".utf8).write(to: source)
            let note = try await store.registerFile(source, collectionToken: selection.collectionToken)
            let target = (toDefault ? selection.url : try folder("B", in: fixture)).appendingPathComponent("note.txt")
            try FileManager.default.moveItem(at: source, to: target)
            let renewed = try await relink(store, note, to: target)
            guard case .saved = await store.save(edit(renewed, 1, "edited")) else { return XCTFail("Save failed, default=\(toDefault)") }
            let destination = try folder("C", in: fixture).appendingPathComponent("note.txt")
            let moved = await store.moveNote(note.id, to: destination, collectionToken: note.collectionToken,
                locationRevision: renewed.locationRevision, editRevision: nil)
            guard case .moved = moved.outcome else { return XCTFail("Move failed, default=\(toDefault): \(moved)") }
            XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "edited")
        }
    }

    func testDraftSurvivesFailedSaveAfterRenewedAccess() async throws {
        // The first round fails the save after renewal. The second also keeps the journal of the old folder.
        for staleJournal in [false, true] {
            let fixture = try TestFixture()
            let failing = Mutex(true)
            let store = try NoteStore(support: fixture.root, fault: {
                if $0 == .beforeReplacement, failing.withLock({ $0 }) { throw NoteOperationError.permissionDenied }
            }, folderAccessHooks: hooks)
            let selection = try await store.openSelectedFolder()
            let source = try folder("A", in: fixture).appendingPathComponent("note.txt")
            try Data("text".utf8).write(to: source)
            let note = try await store.registerFile(source, collectionToken: selection.collectionToken)
            _ = await store.save(edit(note, 1, "draft"))
            let journal = await store.recovery.url(note.id)
            let old = try Data(contentsOf: journal)
            let target = try folder("B", in: fixture).appendingPathComponent("note.txt")
            try FileManager.default.moveItem(at: source, to: target)
            _ = try? await relink(store, note, to: target)
            if staleJournal { try old.write(to: journal) }

            let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
            _ = try await restarted.openSelectedFolder()
            try await restarted.flush()
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "draft", "staleJournal=\(staleJournal)")
        }
    }

    func testRenewedAccessKeepsTheNoteRegisteredAtThatPath() async throws {
        let fixture = try TestFixture()
        let (store, selection) = try await start(fixture)
        let first = try folder("A", in: fixture).appendingPathComponent("note.txt")
        let second = try folder("B", in: fixture).appendingPathComponent("note.txt")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)
        let note = try await store.registerFile(first, collectionToken: selection.collectionToken)
        let other = try await store.registerFile(second, collectionToken: selection.collectionToken)
        _ = try FileManager.default.replaceItemAt(second, withItemAt: first, options: .usingNewMetadataOnly)
        try? FileManager.default.removeItem(at: first)
        _ = try? await relink(store, note, to: second)
        let registered = await store.registeredNoteIDs()
        XCTAssertEqual(registered, [note.id, other.id])
    }

    func testOldDraftNeverReachesTheLinkedFile() async throws {
        let fixture = try TestFixture()
        let (store, note, target) = try await prepareRelink(fixture)
        let linked = try await relink(store, note, to: target)
        let renewed = try await store.renewFileAccess(note.id, file: try await store.acquireFile(target),
            collectionToken: linked.collectionToken, locationRevision: linked.locationRevision)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "same bytes")
        let source = try await store.copySource(note.id, collectionToken: note.collectionToken)
        XCTAssertEqual(source.text, "same bytes")
        XCTAssertEqual(source.editRevision, linked.editRevision)
        // An editor continues from the revision of the detached draft, also after a later reconcile.
        try await store.reconcile(collectionToken: note.collectionToken)
        let current = await store.records[note.id]
        XCTAssertEqual(current?.editRevision, EditRevision(rawValue: 5))
        let copyURL = target.deletingLastPathComponent().appendingPathComponent("copy.txt")
        let copy = try await store.createCopy(from: renewed, editRevision: renewed.editRevision, text: renewed.text,
            to: try await store.acquireDestinationFile(copyURL))
        XCTAssertEqual(copy.text, "same bytes")
        let recovery = await store.retainedRecovery()
        XCTAssertEqual(recovery.edits.map(\.text), ["old draft"])
        guard case .saved = await store.save(edit(renewed, 6, "new edit")) else { return XCTFail("New edit was not saved") }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "new edit")
    }

    func testFailedRelinkKeepsTheJournalAndThePendingEdit() async throws {
        let fixture = try TestFixture()
        let (store, note, target) = try await prepareRelink(fixture)
        let recovery = await store.recovery
        let journal = try XCTUnwrap(recovery.active(note.id))
        // The catalog cannot be replaced, but Recovery stays writable.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixture.root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.root.path) }
        do {
            _ = try await relink(store, note, to: target)
            XCTFail("The catalog write should fail")
        } catch {}
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.root.path)
        XCTAssertEqual(recovery.active(note.id), journal)
        XCTAssertEqual(recovery.load().records, [journal])
        let retainedFiles = try FileManager.default.contentsOfDirectory(atPath: recovery.root.appendingPathComponent("Retained").path)
        XCTAssertEqual(retainedFiles, [])
        let pending = await store.pending[note.id]
        XCTAssertEqual(pending?.text, "old draft")
        // The next attempt works.
        _ = try await relink(store, note, to: target)
        XCTAssertNil(recovery.active(note.id))
        XCTAssertEqual(recovery.load().records.map(\.text), ["old draft"])
    }

    func testJournalLeftByACrashAfterRelinkIsNotReplayed() async throws {
        let fixture = try TestFixture()
        let (store, note, target) = try await prepareRelink(fixture)
        let slot = await store.recovery.url(note.id)
        let journal = try Data(contentsOf: slot)
        _ = try await relink(store, note, to: target)
        // The state between the catalog commit and the removal of the journal.
        try journal.write(to: slot)
        let restarted = try NoteStore(support: fixture.root, folderAccessHooks: hooks)
        let selection = try await restarted.openSelectedFolder()
        XCTAssertEqual(selection.notes.map(\.text), ["same bytes"])
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "same bytes")
        XCTAssertFalse(StorageFiles.exists(slot))
        let recovery = await restarted.retainedRecovery()
        XCTAssertEqual(recovery.edits.map(\.text), ["old draft"])
    }

    func testReaddedOriginalOfARecoveredNoteKeepsItsIdentity() async throws {
        let fixture = try TestFixture()
        let (store, selection) = try await start(fixture)
        let directory = try folder("External", in: fixture)
        let source = directory.appendingPathComponent("note.txt"), moved = directory.appendingPathComponent("moved.txt")
        try Data("text".utf8).write(to: source)
        let note = try await store.registerFile(source, collectionToken: selection.collectionToken)
        let pending = edit(note, 1, "draft")
        _ = await store.submit(pending)
        try FileManager.default.moveItem(at: source, to: moved)
        _ = await store.promote(pending, original: source, missing: true)
        let published = await store.records[note.id]
        XCTAssertNil(published)
        let added = try await store.registerFile(moved, collectionToken: selection.collectionToken)
        XCTAssertEqual(added.id, note.id)
        XCTAssertEqual(added.text, "text")
        let registered = await store.registeredNoteIDs()
        XCTAssertEqual(registered.count, 2, "The note and its recovery note")
    }

    func testSymlinkedFolderCannotRegisterATakenPathAgain() async throws {
        let fixture = try TestFixture()
        let (store, selection) = try await start(fixture)
        let directory = try folder("Real", in: fixture)
        let alias = fixture.root.appendingPathComponent("Alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        let source = directory.appendingPathComponent("note.txt")
        try Data("text".utf8).write(to: source)
        let note = try await store.registerFile(source, collectionToken: selection.collectionToken)
        try FileManager.default.moveItem(at: source, to: fixture.root.appendingPathComponent("elsewhere.txt"))
        try Data("replacement".utf8).write(to: source)
        do {
            _ = try await store.registerFile(alias.appendingPathComponent("note.txt"), collectionToken: selection.collectionToken)
            XCTFail("One path was registered twice")
        } catch { XCTAssertEqual(error as? NoteOperationError, .conflict) }
        let registered = await store.registeredNoteIDs()
        XCTAssertEqual(registered, [note.id])
    }

    func testAppleDoubleFileIsNotANote() async throws {
        let fixture = try TestFixture()
        let (store, selection) = try await start(fixture)
        let directory = try folder("External", in: fixture)
        let companion = directory.appendingPathComponent("._note.md"), note = directory.appendingPathComponent("._user.md")
        let bytes = Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00])
        try bytes.write(to: companion)
        try Data("a real note".utf8).write(to: note)
        let results = await store.registerFiles([companion, note], collectionToken: selection.collectionToken)
        guard case .failed = results[0].outcome else { return XCTFail("The metadata file was registered") }
        guard case let .added(added) = results[1].outcome else { return XCTFail("The note was not registered") }
        XCTAssertEqual(added.text, "a real note")
        XCTAssertEqual(try Data(contentsOf: companion), bytes)
    }

    func testDefaultFolderChangeClearsTheFailureOfAnAdoptedNote() async throws {
        let fixture = try TestFixture()
        let denied = Mutex(false)
        var injected = hooks
        injected.resolve = { data in
            let url = URL(fileURLWithPath: String(decoding: data, as: UTF8.self))
            if url.pathExtension == "txt", denied.withLock({ $0 }) { throw CocoaError(.fileReadNoPermission) }
            return (url, false)
        }
        let store = try NoteStore(support: fixture.root, folderAccessHooks: injected)
        let selection = try await store.openSelectedFolder()
        let directory = try folder("New default", in: fixture)
        let url = directory.appendingPathComponent("note.txt")
        try Data("text".utf8).write(to: url)
        let note = try await store.registerFile(url, collectionToken: selection.collectionToken)
        denied.withLock { $0 = true }
        try await store.reconcile(collectionToken: selection.collectionToken)
        let failed = await store.records[note.id]
        XCTAssertNotNil(failed?.accessFailure)
        _ = try await store.changeDefaultFolder(to: directory, moveExisting: false, from: selection.collectionToken)
        try await store.reconcile(collectionToken: selection.collectionToken)
        let adopted = await store.records[note.id]
        XCTAssertNil(adopted?.accessFailure)
        XCTAssertEqual(adopted?.availability, .available)
    }

    func testFinderSlashNamesMoveAndConvert() async throws {
        let fixture = try TestFixture()
        let (store, selection) = try await start(fixture)
        try Data("text".utf8).write(to: selection.url.appendingPathComponent("a:b.txt"))
        try await store.reconcile(collectionToken: selection.collectionToken)
        let prepared = try await store.prepareFormatConversion(to: .markdown, collectionToken: selection.collectionToken)
        let converted = try await store.convertFormat(XCTUnwrap(prepared))
        guard case .converted? = converted.entries.first?.outcome else { return XCTFail("Not converted: \(converted)") }
        let directory = try folder("New default", in: fixture)
        try Data("occupied".utf8).write(to: directory.appendingPathComponent("a:b.md"))
        let result = try await store.changeDefaultFolder(to: directory, moveExisting: true, from: selection.collectionToken)
        XCTAssertEqual(result.batch?.entries.map(\.state), [.moved])
        let target = directory.appendingPathComponent("a:b (2).md")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "text")
        let records = await store.records
        let note = try XCTUnwrap(records.values.first { $0.fileURL.lastPathComponent == target.lastPathComponent })
        let moved = await store.moveNote(note.id, to: try folder("Other", in: fixture).appendingPathComponent("a:b.md"),
            collectionToken: note.collectionToken, locationRevision: note.locationRevision, editRevision: nil)
        guard case .moved = moved.outcome else { return XCTFail("Move To failed: \(moved)") }
    }

    func testLongNamesNeverLeaveAnUnfinishedMove() async throws {
        let fixture = try TestFixture()
        let (store, selection) = try await start(fixture)
        let name = String(repeating: "é", count: 126) + ".md"
        XCTAssertEqual(name.utf8.count, 255)
        try Data("text".utf8).write(to: selection.url.appendingPathComponent(name))
        try await store.reconcile(collectionToken: selection.collectionToken)
        let prepared = try await store.prepareFormatConversion(to: .text, collectionToken: selection.collectionToken)
        let converted = try await store.convertFormat(XCTUnwrap(prepared))
        guard case .failed(.invalidFilename)? = converted.entries.first?.outcome else { return XCTFail("Unexpected: \(converted)") }
        let unfinished = await store.unfinishedLocationOperations()
        XCTAssertTrue(unfinished.isEmpty)
        let directory = try folder("New default", in: fixture)
        try Data("occupied".utf8).write(to: directory.appendingPathComponent(name))
        let result = try await store.changeDefaultFolder(to: directory, moveExisting: true, from: selection.collectionToken)
        XCTAssertEqual(result.batch?.entries.map(\.state), [.moved])
        XCTAssertEqual(Set(try StorageFiles.childNames(directory).map { $0.precomposedStringWithCanonicalMapping }),
            [name, String(repeating: "é", count: 124) + " (2).md"])
    }

    func testMoveEndsWhenTheVolumeRefusesTheName() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, fault: {
            if $0 == .moveFilesystem { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG)) }
        }, folderAccessHooks: hooks)
        let selection = try await store.openSelectedFolder()
        let note = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
        let moved = await store.moveNote(note.id, to: selection.url.appendingPathComponent("long.md"),
            collectionToken: note.collectionToken, locationRevision: note.locationRevision, editRevision: nil)
        guard case .failed(.invalidFilename) = moved.outcome else { return XCTFail("Unexpected: \(moved)") }
        let unfinished = await store.unfinishedLocationOperations()
        XCTAssertTrue(unfinished.isEmpty)
        XCTAssertTrue(StorageFiles.exists(note.fileURL))
    }

    func testTrashUsesTheSelectedFolderGrantWithoutAFileGrant() async throws {
        let fixture = try TestFixture()
        var folderOnly = hooks
        folderOnly.bookmark = { url in
            guard url.pathExtension.isEmpty else { throw CocoaError(.fileReadNoPermission) }
            return Data(url.path.utf8)
        }
        let trash = try folder("Trash", in: fixture)
        let service = TrashService(move: { source in
            let target = trash.appendingPathComponent(source.lastPathComponent)
            try FileManager.default.moveItem(at: source, to: target)
            return target
        })
        let store = try NoteStore(support: fixture.root, trashService: service, folderAccessHooks: folderOnly)
        let selection = try await store.setUpNotesFolder(try folder("Chosen", in: fixture))
        let note = try await store.create(in: selection.url, collectionToken: selection.collectionToken)
        try await store.moveToTrash(note.id, collectionToken: selection.collectionToken)
        XCTAssertFalse(StorageFiles.exists(note.fileURL))
        XCTAssertTrue(StorageFiles.exists(trash.appendingPathComponent(note.fileURL.lastPathComponent)))
    }
}

// Saved move format: literal JSON for each saved state. Keep these independent of the current types.
extension LocationTests {
    /// Decodes, checks the fields every state shares, then requires the re-encoded operation to hold the same JSON.
    private func decodeSavedOperation(_ json: String, file: StaticString = #filePath, line: UInt = #line) throws -> LocationOperation {
        let operation = try JSONDecoder().decode(LocationOperation.self, from: Data(json.utf8))
        XCTAssertEqual(operation.id.uuidString, "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE", file: file, line: line)
        XCTAssertEqual(operation.noteID.rawValue.uuidString, "11111111-2222-4333-8444-555555555555", file: file, line: line)
        XCTAssertEqual(operation.source.id, operation.noteID, file: file, line: line)
        XCTAssertEqual(try savedString(operation.source.resource), "volume:source", file: file, line: line)
        XCTAssertEqual(operation.source.path, "/Users/sample/Notes/Original.txt", file: file, line: line)
        XCTAssertEqual(try savedString(operation.source.parentResource), "volume:source-folder", file: file, line: line)
        XCTAssertEqual(operation.source.access?.url.absoluteString, "file:///Users/sample/Notes/", file: file, line: line)
        XCTAssertEqual(operation.source.access?.bookmark, Data([1, 2, 3]), file: file, line: line)
        XCTAssertEqual(operation.source.access?.scope, .folder, file: file, line: line)
        XCTAssertEqual(operation.source.availability, .available, file: file, line: line)
        XCTAssertEqual(operation.source.revision.rawValue, 4, file: file, line: line)
        XCTAssertEqual(operation.destination.url.absoluteString, "file:///Users/sample/Archive/Moved.txt", file: file, line: line)
        XCTAssertEqual(operation.destination.bookmark, Data([4, 5, 6]), file: file, line: line)
        XCTAssertEqual(operation.destination.scope, .file, file: file, line: line)
        XCTAssertEqual(operation.expectedEditRevision.rawValue, 7, file: file, line: line)
        XCTAssertEqual(operation.expectedFileRevision?.fingerprint, "source-fingerprint", file: file, line: line)
        XCTAssertEqual(operation.expectedFileRevision?.modifiedAt.timeIntervalSinceReferenceDate, 721_692_800, file: file, line: line)
        XCTAssertEqual(try savedString(operation.destinationParentResource), "volume:destination-folder", file: file, line: line)
        XCTAssertEqual(operation.destinationName, "Moved.txt", file: file, line: line)
        XCTAssertEqual(try canonicalJSON(JSONEncoder().encode(operation)), try canonicalJSON(Data(json.utf8)), file: file, line: line)
        return operation
    }

    func testSavedPreparedMoveKeepsItsFormat() throws {
        let operation = try decodeSavedOperation(#"""
            {"id":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE",
             "noteID":{"rawValue":"11111111-2222-4333-8444-555555555555"},
             "source":{"id":{"rawValue":"11111111-2222-4333-8444-555555555555"},"resource":"volume:source",
               "path":"/Users/sample/Notes/Original.txt","parentResource":"volume:source-folder",
               "access":{"url":"file:///Users/sample/Notes/","bookmark":"AQID","scope":"folder"},
               "availability":{"available":{}},"revision":{"rawValue":4}},
             "destination":{"url":"file:///Users/sample/Archive/Moved.txt","bookmark":"BAUG","scope":"file"},
             "expectedEditRevision":{"rawValue":7},
             "expectedFileRevision":{"fingerprint":"source-fingerprint","modifiedAt":721692800},
             "destinationParentResource":"volume:destination-folder","destinationName":"Moved.txt",
             "stage":"prepared","crossVolume":false}
            """#)
        XCTAssertEqual(operation.stage, .prepared)
        XCTAssertFalse(operation.crossVolume)
        XCTAssertNil(operation.destinationResource)
        XCTAssertNil(operation.source.fileAccess)
        XCTAssertNil(operation.source.detachedJournal)
    }

    func testSavedVerifiedMoveKeepsItsFormat() throws {
        let operation = try decodeSavedOperation(#"""
            {"id":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE",
             "noteID":{"rawValue":"11111111-2222-4333-8444-555555555555"},
             "source":{"id":{"rawValue":"11111111-2222-4333-8444-555555555555"},"resource":"volume:source",
               "path":"/Users/sample/Notes/Original.txt","parentResource":"volume:source-folder",
               "access":{"url":"file:///Users/sample/Notes/","bookmark":"AQID","scope":"folder"},
               "fileAccess":{"url":"file:///Users/sample/Notes/Original.txt","bookmark":"BwgJ","scope":"file"},
               "detachedJournal":"99999999-8888-4777-8666-555555555555",
               "availability":{"available":{}},"revision":{"rawValue":4}},
             "destination":{"url":"file:///Users/sample/Archive/Moved.txt","bookmark":"BAUG","scope":"file"},
             "expectedEditRevision":{"rawValue":7},
             "expectedFileRevision":{"fingerprint":"source-fingerprint","modifiedAt":721692800},
             "destinationResource":"volume:destination",
             "destinationParentResource":"volume:destination-folder","destinationName":"Moved.txt",
             "stage":"destinationVerified","crossVolume":true}
            """#)
        XCTAssertEqual(operation.stage, .destinationVerified)
        XCTAssertTrue(operation.crossVolume)
        XCTAssertEqual(try savedString(operation.destinationResource), "volume:destination")
        XCTAssertEqual(operation.source.fileAccess?.url.absoluteString, "file:///Users/sample/Notes/Original.txt")
        XCTAssertEqual(operation.source.fileAccess?.bookmark, Data([7, 8, 9]))
        XCTAssertEqual(operation.source.fileAccess?.scope, .file)
        XCTAssertEqual(operation.source.detachedJournal?.uuidString, "99999999-8888-4777-8666-555555555555")
    }

    func testSavedCompleteMoveWithDestinationKeepsItsFormat() throws {
        let operation = try decodeSavedOperation(#"""
            {"id":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE",
             "noteID":{"rawValue":"11111111-2222-4333-8444-555555555555"},
             "source":{"id":{"rawValue":"11111111-2222-4333-8444-555555555555"},"resource":"volume:source",
               "path":"/Users/sample/Notes/Original.txt","parentResource":"volume:source-folder",
               "access":{"url":"file:///Users/sample/Notes/","bookmark":"AQID","scope":"folder"},
               "availability":{"available":{}},"revision":{"rawValue":4}},
             "destination":{"url":"file:///Users/sample/Archive/Moved.txt","bookmark":"BAUG","scope":"file"},
             "expectedEditRevision":{"rawValue":7},
             "expectedFileRevision":{"fingerprint":"source-fingerprint","modifiedAt":721692800},
             "destinationResource":"volume:destination",
             "destinationParentResource":"volume:destination-folder","destinationName":"Moved.txt",
             "stage":"complete","crossVolume":false}
            """#)
        XCTAssertEqual(operation.stage, .complete)
        XCTAssertFalse(operation.crossVolume)
        XCTAssertEqual(try savedString(operation.destinationResource), "volume:destination")
    }

    func testSavedCompleteMoveWithoutDestinationKeepsItsFormat() throws {
        let operation = try decodeSavedOperation(#"""
            {"id":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE",
             "noteID":{"rawValue":"11111111-2222-4333-8444-555555555555"},
             "source":{"id":{"rawValue":"11111111-2222-4333-8444-555555555555"},"resource":"volume:source",
               "path":"/Users/sample/Notes/Original.txt","parentResource":"volume:source-folder",
               "access":{"url":"file:///Users/sample/Notes/","bookmark":"AQID","scope":"folder"},
               "availability":{"available":{}},"revision":{"rawValue":4}},
             "destination":{"url":"file:///Users/sample/Archive/Moved.txt","bookmark":"BAUG","scope":"file"},
             "expectedEditRevision":{"rawValue":7},
             "expectedFileRevision":{"fingerprint":"source-fingerprint","modifiedAt":721692800},
             "destinationParentResource":"volume:destination-folder","destinationName":"Moved.txt",
             "stage":"complete","crossVolume":true}
            """#)
        XCTAssertEqual(operation.stage, .complete)
        XCTAssertTrue(operation.crossVolume)
        XCTAssertNil(operation.destinationResource)
    }

    /// Resource text as saved on a volume without file IDs, and text of old or damaged records.
    func testSavedMovesKeepEveryResourceText() throws {
        for (source, sourceFolder, destination, destinationFolder) in [
            ("no-file-id", "path:/Users/sample/Notes", "no-file-id", "path:/Users/sample/Archive"),
            ("vol:AAAA:7", "vol:AAAA:2", "no-file-id", "path:/Users/sample/Archive"),
            ("no-file-id", "path:/Users/sample/Notes", "vol:BBBB:9", "vol:BBBB:2"),
            ("file-resource-1", "folder-resource-1", "", ""),
            ("path:/Users/sample/Notes/Original.txt", "no-file-id", "path:/Users/sample/Archive/Moved.txt", "no-file-id")
        ] {
            let json = #"""
                {"id":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE",
                 "noteID":{"rawValue":"11111111-2222-4333-8444-555555555555"},
                 "source":{"id":{"rawValue":"11111111-2222-4333-8444-555555555555"},"resource":"\#(source)",
                   "path":"/Users/sample/Notes/Original.txt","parentResource":"\#(sourceFolder)",
                   "availability":{"available":{}},"revision":{"rawValue":4}},
                 "destination":{"url":"file:///Users/sample/Archive/Moved.txt","bookmark":"BAUG","scope":"file"},
                 "expectedEditRevision":{"rawValue":7},
                 "expectedFileRevision":{"fingerprint":"source-fingerprint","modifiedAt":721692800},
                 "destinationResource":"\#(destination)",
                 "destinationParentResource":"\#(destinationFolder)","destinationName":"Moved.txt",
                 "stage":"complete","crossVolume":true}
                """#
            let operation = try JSONDecoder().decode(LocationOperation.self, from: Data(json.utf8))
            XCTAssertEqual(try savedString(operation.source.resource), source)
            XCTAssertEqual(try savedString(operation.source.parentResource), sourceFolder)
            XCTAssertEqual(try savedString(operation.destinationResource), destination)
            XCTAssertEqual(try savedString(operation.destinationParentResource), destinationFolder)
            XCTAssertNotEqual(operation.completion, .abandoned, "Any recorded destination counts as moved")
            XCTAssertEqual(try canonicalJSON(JSONEncoder().encode(operation)), try canonicalJSON(Data(json.utf8)))
        }
    }

    func testSavedDefaultFolderBatchKeepsItsFormat() throws {
        let json = #"""
            {"id":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE","decision":"BBBBBBBB-CCCC-4DDD-8EEE-FFFFFFFFFFFF",
             "sourceFolder":"file:///Users/sample/Notes/","sourceResource":"path:/Users/sample/Notes",
             "destination":{"url":"file:///Users/sample/Archive/","bookmark":"BAUG","scope":"folder"},
             "destinationResource":"vol:AAAA:2","moveExisting":true,"state":"paused",
             "entries":[
               {"source":{"id":{"rawValue":"11111111-2222-4333-8444-555555555551"},
                  "path":"/Users/sample/Notes/Pending.txt","parentResource":"path:/Users/sample/Notes",
                  "availability":{"available":{}},"revision":{"rawValue":1}},
                "destination":"file:///Users/sample/Archive/Pending.txt","state":"pending"},
               {"source":{"id":{"rawValue":"11111111-2222-4333-8444-555555555552"},"resource":"vol:AAAA:7",
                  "path":"/Users/sample/Notes/Moved.txt","parentResource":"vol:AAAA:1",
                  "access":{"url":"file:///Users/sample/Notes/","bookmark":"AQID","scope":"folder"},
                  "availability":{"available":{}},"revision":{"rawValue":2}},
                "destination":"file:///Users/sample/Archive/Moved.txt","state":"moved",
                "operationID":"99999999-8888-4777-8666-555555555555"},
               {"source":{"id":{"rawValue":"11111111-2222-4333-8444-555555555553"},"resource":"no-file-id",
                  "path":"/Users/sample/Notes/Failed.txt","parentResource":"folder-resource-1",
                  "availability":{"missingOriginal":{}},"revision":{"rawValue":3}},
                "destination":"file:///Users/sample/Archive/Failed-2.txt","state":"failed",
                "operationID":"99999999-8888-4777-8666-555555555556","message":"The file changed."}]}
            """#
        let batch = try JSONDecoder().decode(DefaultFolderBatch.self, from: Data(json.utf8))
        XCTAssertEqual(batch.id.uuidString, "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE")
        XCTAssertEqual(batch.decision.uuidString, "BBBBBBBB-CCCC-4DDD-8EEE-FFFFFFFFFFFF")
        XCTAssertEqual(batch.sourceFolder.absoluteString, "file:///Users/sample/Notes/")
        XCTAssertEqual(try savedString(batch.sourceResource), "path:/Users/sample/Notes")
        XCTAssertEqual(batch.destination.bookmark, Data([4, 5, 6]))
        XCTAssertEqual(try savedString(batch.destinationResource), "vol:AAAA:2")
        XCTAssertTrue(batch.moveExisting)
        XCTAssertEqual(batch.state, .paused)
        XCTAssertEqual(batch.entries.map(\.state), [.pending, .moved, .failed])
        XCTAssertEqual(try batch.entries.map { try savedString($0.source.resource) }, [nil, "vol:AAAA:7", "no-file-id"])
        XCTAssertEqual(try batch.entries.map { try savedString($0.source.parentResource) },
                       ["path:/Users/sample/Notes", "vol:AAAA:1", "folder-resource-1"])
        XCTAssertEqual(batch.entries.map { $0.operationID?.uuidString },
                       [nil, "99999999-8888-4777-8666-555555555555", "99999999-8888-4777-8666-555555555556"])
        XCTAssertEqual(batch.entries.map(\.message), [nil, nil, "The file changed."])
        XCTAssertEqual(try canonicalJSON(JSONEncoder().encode(batch)), try canonicalJSON(Data(json.utf8)))
    }

    func testSavedDefaultFolderBatchWithoutSourceResourceKeepsItsFormat() throws {
        for (destinationResource, state) in [("path:/Volumes/Card/Notes", "running"), ("folder-resource-1", "settled"), ("", "settled")] {
            let json = #"""
                {"id":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE","decision":"BBBBBBBB-CCCC-4DDD-8EEE-FFFFFFFFFFFF",
                 "sourceFolder":"file:///Users/sample/Notes/",
                 "destination":{"url":"file:///Volumes/Card/Notes/","scope":"appContainer"},
                 "destinationResource":"\#(destinationResource)","moveExisting":false,"state":"\#(state)","entries":[]}
                """#
            let batch = try JSONDecoder().decode(DefaultFolderBatch.self, from: Data(json.utf8))
            XCTAssertNil(batch.sourceResource)
            XCTAssertEqual(try savedString(batch.destinationResource), destinationResource)
            XCTAssertEqual(batch.state.rawValue, state)
            XCTAssertEqual(try canonicalJSON(JSONEncoder().encode(batch)), try canonicalJSON(Data(json.utf8)))
        }
    }
}

extension LocationTests {
    /// A volume without file IDs saves nil for the note, `no-file-id` for its move, and finds nil on disk.
    /// These answers decide which file a move or a replay may touch.
    func testMissingResourceIDsKeepTheirMatches() throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("Moved.txt")
        try Data("text".utf8).write(to: url)
        let known = try XCTUnwrap(savedString(StorageFiles.fileResourceID(url)))
        let folder = try XCTUnwrap(savedString(StorageFiles.resourceID(fixture.root)))
        let revision = try StorageFiles.locationRevision(url)
        func location(_ resource: String?, parent: String?, path: String) throws -> NoteLocationRecord {
            var fields: [String: Any] = ["id": ["rawValue": UUID().uuidString], "path": path,
                                         "availability": ["available": [String: Any]()], "revision": ["rawValue": 0]]
            fields["resource"] = resource
            fields["parentResource"] = parent
            return try JSONDecoder().decode(NoteLocationRecord.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        for (resource, passes) in [(known, true), ("no-file-id", false), ("file-resource-1", false), (nil, false)] as [(String?, Bool)] {
            let source = try location(resource, parent: folder, path: url.path)
            XCTAssertEqual((try? LocationFiles.verifySource(source, revision: revision, at: url)) != nil, passes, resource ?? "nil")
        }
        for (resource, passes) in [("file-resource-1", true), ("", true), ("no-file-id", false), (nil, false)] as [(String?, Bool)] {
            XCTAssertEqual(LocationFiles.isInRecordedFolder(try location(resource, parent: nil, path: url.path), at: url), passes, resource ?? "nil")
        }
        for (resource, parent, isMissing) in [
            (nil, folder, true), (known, nil, true), ("vol:other:1", nil, false), ("no-file-id", nil, false),
            (known, "path:/gone", false), (nil, "vol:other:1", false), (nil, nil, false), (known, "", false),
            (nil, "vol:5", true)
        ] as [(String?, String?, Bool)] {
            // Two folders are gone, so only the volume in the saved ID can prove a deletion.
            let gone = fixture.root.appendingPathComponent("Gone/Inner/Note.txt")
            XCTAssertFalse(StorageFiles.isMissing(gone))
            let source = try location(resource, parent: parent, path: gone.path)
            XCTAssertEqual(LocationFiles.isSourceMissing(source, at: gone), isMissing,
                           "\(resource ?? "nil") in \(parent ?? "nil")")
        }
        // Candidate file and folder, then the source file and the destination file and folder of the operation.
        for (file, parent, source, destination, destinationFolder, expected) in [
            (nil, nil, nil, "no-file-id", nil, true),
            (nil, nil, "no-file-id", "no-file-id", nil, true),
            (nil, "p", nil, "no-file-id", "p", true),
            (nil, "p", nil, "no-file-id", nil, false),
            (nil, nil, nil, "vol:A:1", nil, false),
            ("vol:A:1", nil, nil, "no-file-id", nil, false),
            ("vol:A:1", nil, nil, "vol:A:1", nil, true),
            ("vol:A:1", nil, "vol:A:1", "no-file-id", nil, true)
        ] as [(String?, String?, String?, String, String?, Bool)] {
            var fields: [String: Any] = [
                "id": UUID().uuidString, "expectedEditRevision": ["rawValue": 0], "stage": "sourceRemoved", "crossVolume": true,
                "destination": ["url": "file:///other/Moved.txt", "scope": "file"], "destinationName": "Moved.txt",
                "destinationResource": destination]
            let record = try location(source, parent: nil, path: "/source/Note.txt")
            fields["noteID"] = ["rawValue": record.id.rawValue.uuidString]
            fields["source"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record))
            fields["destinationParentResource"] = destinationFolder
            let operation = try JSONDecoder().decode(LocationOperation.self, from: JSONSerialization.data(withJSONObject: fields))
            let found = try location(file, parent: parent, path: url.path)
            XCTAssertEqual(LocationFiles.isDestination(try candidate(found), of: operation), expected,
                           "file \(file ?? "nil") in \(parent ?? "nil"), source \(source ?? "nil"), destination \(destination) in \(destinationFolder ?? "nil")")
        }
    }

    private func candidate(_ found: NoteLocationRecord) throws -> FileCandidate {
        FileCandidate(url: URL(fileURLWithPath: found.path), resource: try savedString(found.resource).map(FileResourceID.init(rawValue:)), parentResource: found.parentResource)
    }
}
