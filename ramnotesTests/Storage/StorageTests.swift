import ramnotesDomain
import XCTest
import AppKit
import UniformTypeIdentifiers
import Darwin
import Synchronization
@testable import ramnotes

final class StorageTests: XCTestCase {
    func testMarkdownAndTextFilesAreDiscoveredAndRegisteredAsLiteralUTF8() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        let markdown = fixture.root.appendingPathComponent("draft.v2.MD")
        let text = fixture.root.appendingPathComponent("plain.TXT")
        try Data("# Literal **Markdown**\r\n".utf8).write(to: markdown)
        try Data("Plain text".utf8).write(to: text)
        try Data(contentsOf: markdown).write(to: folder.appendingPathComponent(markdown.lastPathComponent))
        try Data(contentsOf: text).write(to: folder.appendingPathComponent(text.lastPathComponent))

        XCTAssertTrue(try StorageFiles.supported(markdown))
        XCTAssertTrue(try StorageFiles.supported(text))
        XCTAssertFalse(try StorageFiles.supported(folder.appendingPathComponent("unsupported.rtf")))
        let candidates = try FolderScanner.candidates(in: folder) {}
        XCTAssertEqual(Set(candidates.map(\.url.lastPathComponent)), ["draft.v2.MD", "plain.TXT"])

        let selection = try await store.openSelectedFolder()
        let results = await store.registerFiles([markdown, text], collectionToken: selection.collectionToken)
        XCTAssertEqual(results.count, 2)
        for result in results {
            guard case let .added(note) = result.outcome else {
                return XCTFail("Expected \(result.url.lastPathComponent) to register")
            }
            XCTAssertEqual(note.text, result.url == markdown ? "# Literal **Markdown**\r\n" : "Plain text")
            XCTAssertEqual(try Data(contentsOf: note.fileURL), try Data(contentsOf: result.url))
        }
    }

    @MainActor
    func testOpenPanelAcceptsExplicitMarkdownAndTextContentTypes() {
        let panel = NSOpenPanel()
        NoteFilePanelTypes.configure(panel)

        let extensions = Set(panel.allowedContentTypes.flatMap { $0.tags[.filenameExtension] ?? [] })
        XCTAssertTrue(extensions.contains("md"))
        XCTAssertTrue(extensions.contains("txt"))
        XCTAssertEqual(panel.allowedContentTypes.count, 2,
            "The picker should derive one allowed content type for each supported suffix.")
    }

    func testCloudDownloadRequestFailureRemainsPlaceholderAndRetryReadsExactBytes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = Data([0xef, 0xbb, 0xbf] + Array("hello\r\nworld".utf8))
        try bytes.write(to: url)
        let requestError = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT),
            userInfo: [NSLocalizedDescriptionKey: "Network is unavailable"])

        XCTAssertThrowsError(try StorageFiles.read(url, readBody: { _ in
            XCTFail("A placeholder read must wait for the requested download")
            return bytes
        }, startDownload: { _ in }, isPlaceholder: { _ in true })) { error in
            guard case let .accessFailure(access) = error as? NoteOperationError else {
                return XCTFail("Expected a placeholder access failure")
            }
            XCTAssertEqual(access.reason, .cloudPlaceholder)
            XCTAssertEqual(String(localized: access.message), "iCloud download requested…")
        }

        XCTAssertThrowsError(try StorageFiles.read(url, readBody: { _ in
            XCTFail("Placeholder bytes must never be read")
            return bytes
        }, startDownload: { _ in throw requestError }, isPlaceholder: { _ in true })) { error in
            guard case let .accessFailure(access) = error as? NoteOperationError else {
                return XCTFail("Expected a placeholder access failure")
            }
            XCTAssertEqual(access.reason, .cloudPlaceholder)
            XCTAssertEqual(access.domain, requestError.domain)
            XCTAssertEqual(access.code, requestError.code)
            XCTAssertTrue(String(localized: access.message).contains("Network is unavailable"))
            XCTAssertTrue(String(localized: access.message).contains("Open the note again to retry"))
        }

        // A save makes the same check before its coordinated write.
        var requests: [URL] = []
        XCTAssertThrowsError(try StorageFiles.requireDownloaded(url, startDownload: { requests.append($0) }, isPlaceholder: { _ in true })) { error in
            guard case let .accessFailure(access) = error as? NoteOperationError else { return XCTFail("Expected a retryable failure") }
            XCTAssertEqual(access.reason, .cloudPlaceholder)
        }
        XCTAssertEqual(requests, [url])
        XCTAssertNoThrow(try StorageFiles.requireDownloaded(url))

        let read = try StorageFiles.read(url, readBody: { _ in bytes }, isPlaceholder: { _ in false })
        XCTAssertEqual(read.text, "hello\r\nworld")
        XCTAssertEqual(read.revision.fingerprint, StorageFiles.digest(bytes))
    }

    func testIdentityResolutionRejectsDuplicateResourcesAndPersistedCandidates() throws {
        let id = NoteID()
        let a = URL(fileURLWithPath: "/notes/A.txt")
        let b = URL(fileURLWithPath: "/notes/B.txt")
        let old = NoteLocationRecord(id: id, resource: "resource", path: a.path)
        let links = try IdentityResolution.resolve([
            .init(url: a, resource: "resource"), .init(url: b, resource: "resource")
        ], previous: [old])
        XCTAssertFalse(links.contains { $0.id == id })
        XCTAssertEqual(Set(links.map(\.id)).count, 2)
        let duplicateCandidateID = NoteID()
        let duplicate = try IdentityResolution.resolve([.init(url: a, resource: "resource")],
            previous: [old, .init(id: duplicateCandidateID, resource: "resource", path: b.path)])
        XCTAssertEqual(duplicate.count, 1)
        let duplicateResult = try XCTUnwrap(duplicate.first)
        XCTAssertFalse([id, duplicateCandidateID].contains(duplicateResult.id))
        let replacementCandidateID = NoteID()
        let replacement = try IdentityResolution.resolve([.init(url: a, resource: "replacement")],
            previous: [old, .init(id: replacementCandidateID, resource: "resource", path: b.path)])
        XCTAssertEqual(replacement.count, 1)
        let replacementResult = try XCTUnwrap(replacement.first)
        // Two stored candidates share this resource identity. The path alone cannot identify the note.
        XCTAssertFalse([id, replacementCandidateID].contains(replacementResult.id))
    }

    func testHardLinkedFilesNeverClaimOriginalIdentity() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        let a = folder.appendingPathComponent("A.txt")
        let b = folder.appendingPathComponent("B.txt")
        try Data("shared".utf8).write(to: a)
        let collectionToken = CollectionToken()
        let original = try await store.discover(in: folder, collectionToken: collectionToken)
        let id = try XCTUnwrap(original.first?.id)
        try FileManager.default.linkItem(at: a, to: b)
        let linked = try await store.discover(in: folder, collectionToken: collectionToken)
        XCTAssertEqual(linked.count, 2)
        XCTAssertFalse(linked.contains { $0.id == id })
        XCTAssertEqual(Set(linked.map(\.id)).count, 2)
    }

    func testMissingResourceUsesOnlyUniquePathContinuity() throws {
        let a = URL(fileURLWithPath: "/notes/A.txt")
        let id = NoteID()
        let old = NoteLocationRecord(id: id, resource: nil, path: a.path)
        let resolved = try IdentityResolution.resolve([.init(url: a, resource: nil)], previous: [old])
        XCTAssertEqual(resolved.first?.id, id)
        let duplicateCandidateID = NoteID()
        let duplicate = try IdentityResolution.resolve([.init(url: a, resource: nil)],
            previous: [old, .init(id: duplicateCandidateID, resource: nil, path: a.path)])
        XCTAssertEqual(duplicate.count, 1)
        let duplicateResult = try XCTUnwrap(duplicate.first)
        XCTAssertFalse([id, duplicateCandidateID].contains(duplicateResult.id))
    }

    func testPreparatoryDiscoveryDoesNotLoadBodiesOrConsumeRenameAndReplacementEvents() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        let a = folder.appendingPathComponent("A.txt")
        let b = folder.appendingPathComponent("B.txt")
        try Data("original".utf8).write(to: a)
        let collectionToken = CollectionToken()
        let notes = try await store.discover(in: folder, collectionToken: collectionToken)
        let original = try XCTUnwrap(notes.first)
        let identityURL = fixture.root.appendingPathComponent("collection.json")
        let before = try Data(contentsOf: identityURL)
        try FileManager.default.moveItem(at: a, to: b)
        try Data([0xff]).write(to: a)
        let lookup = try await store.discoverIdentities(in: folder)
        XCTAssertEqual(lookup.mapping.first { $0.path == b.path }?.id, original.id)
        XCTAssertNotEqual(lookup.mapping.first { $0.path == a.path }?.id, original.id)
        XCTAssertEqual(try Data(contentsOf: identityURL), before)
        let stream = await store.events()
        try await store.reconcile(collectionToken: collectionToken)
        await store.emit(.failed(nil, .cancelled))
        var changed: NoteSnapshot?
        var added: NoteSnapshot?
        for await event in stream {
            if case .failed(nil, .cancelled) = event { break }
            if case .changed(let note) = event { changed = note }
            if case .discovered(let note) = event { added = note }
        }
        XCTAssertEqual(changed?.id, original.id)
        XCTAssertEqual(changed?.fileURL, b)
        XCTAssertEqual(added?.fileURL, a)
        XCTAssertNotEqual(added?.availability, .available)
    }

    func testInterruptedLoadingLeavesMappingsAndRecordsUnchanged() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        try Data("original".utf8).write(to: folder.appendingPathComponent("A.txt"))
        let collectionToken = CollectionToken()
        let original = try await store.discover(in: folder, collectionToken: collectionToken)
        let identityURL = fixture.root.appendingPathComponent("collection.json")
        let before = try Data(contentsOf: identityURL)
        try Data("new".utf8).write(to: folder.appendingPathComponent("B.txt"))
        let task = Task {
            try await store.scan(in: folder, collectionToken: collectionToken, progress: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError { }
        XCTAssertEqual(try Data(contentsOf: identityURL), before)
        let records = await store.records
        XCTAssertEqual(Set(records.keys), Set(original.map(\.id)))
    }

    func testMissingDefaultFolderIsDistinctFromMissingNote() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        let token = CollectionToken()
        let note = try await store.create(in: folder, collectionToken: token)
        try FileManager.default.removeItem(at: note.fileURL)
        let noteMissing = try await store.isDefaultFolderMissing(collectionToken: token)
        XCTAssertFalse(noteMissing)
        try FileManager.default.removeItem(at: folder)
        let folderMissing = try await store.isDefaultFolderMissing(collectionToken: token)
        XCTAssertTrue(folderMissing)
    }

    func testMissingDefaultFolderWithDeletedParent() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let parent = fixture.root.appendingPathComponent("Parent", isDirectory: true)
        let folder = parent.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let token = CollectionToken()
        _ = try await store.discover(in: folder, collectionToken: token)
        try FileManager.default.removeItem(at: parent)
        let missing = try await store.isDefaultFolderMissing(collectionToken: token)
        XCTAssertTrue(missing)
    }

    func testCreateNoteWhenExistingNoteFileIsMissing() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        let token = CollectionToken()
        let original = try await store.create(in: folder, collectionToken: token)
        try FileManager.default.removeItem(at: original.fileURL)
        _ = try await store.read(original.id, collectionToken: token)

        let created = try await store.create(in: folder, collectionToken: token)
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.fileURL.path))
        XCTAssertNotEqual(created.id, original.id)
    }

    func testCreateRegistersNewNoteWithoutScanningFolder() async throws {
        let fixture = try TestFixture()
        let reads = BodyReads()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock, readBody: reads.read)
        let folder = await store.defaultFolder()
        let url = folder.appendingPathComponent("Existing.txt")
        try Data("original".utf8).write(to: url)
        let collectionToken = CollectionToken()
        let original = try await store.discover(in: folder, collectionToken: collectionToken)
        let id = try XCTUnwrap(original.first?.id)
        let stream = await store.events()
        try Data("external".utf8).write(to: url)
        let passes = await store.reconcileCount
        reads.reset()

        let created = try await store.create(in: folder, collectionToken: collectionToken)
        await store.emit(.failed(nil, .cancelled))
        var discovered: NoteSnapshot?
        for await event in stream {
            if case .failed(nil, .cancelled) = event { break }
            if case let .discovered(note) = event { discovered = note }
        }
        let afterPasses = await store.reconcileCount
        XCTAssertEqual(afterPasses, passes, "New Note must not reconcile the folder.")
        XCTAssertEqual(reads.urls, [created.fileURL], "Only the new file may be read.")
        XCTAssertEqual(discovered, created)
        let existing = await store.records[id]
        XCTAssertEqual(existing?.text, "original", "External changes wait for their own event.")

        // The adopted identity is saved. A later scan keeps it and still reports the external change.
        try await store.reconcile(collectionToken: collectionToken)
        let records = await store.records
        XCTAssertEqual(records[created.id]?.fileURL, created.fileURL)
        XCTAssertEqual(records[id]?.text, "external")
        XCTAssertEqual(records.count, 2)
    }

    func testCreateUsesSelectedFormatAndRetriesMarkdownCollision() async throws {
        let fixture = try TestFixture()
        let entropy = FilenameEntropySequence()
        let generator = NoteFilenameGenerator(randomIndex: { _ in entropy.next() })
        let store = try NoteStore(support: fixture.root, clock: fixture.clock, filenameGenerator: generator)
        let folder = await store.defaultFolder()
        let occupied = folder.appendingPathComponent("rn-acid-acid-acid.md")
        try Data("keep".utf8).write(to: occupied)
        let token = CollectionToken()
        let markdown = try await store.create(in: folder, collectionToken: token, fileExtension: .markdown)
        XCTAssertEqual(markdown.fileURL.lastPathComponent, "rn-acorn-acorn-acorn.md")
        XCTAssertEqual(try Data(contentsOf: occupied), Data("keep".utf8))
        let text = try await store.create(in: folder, collectionToken: token, fileExtension: .text)
        XCTAssertEqual(text.fileURL.pathExtension, "txt")
    }

    func testDiscoverEmptyFolderReturnsNoNotes() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        let notes = try await store.discover(in: folder, collectionToken: CollectionToken())

        XCTAssertTrue(notes.isEmpty)
    }

    func testDiscoverReadsUnicodeUppercaseExtensionAndEmptyNoteTitle() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        let blankURL = folder.appendingPathComponent("Blank.txt")
        let unicodeURL = folder.appendingPathComponent("Été.TXT")
        try Data().write(to: blankURL)
        try Data("  \nこんにちは 🌿\nbody".utf8).write(to: unicodeURL)

        let notes = try await store.discover(in: folder, collectionToken: CollectionToken())
        let byFilename = Dictionary(uniqueKeysWithValues: notes.map { ($0.fileURL.lastPathComponent, $0) })

        XCTAssertEqual(notes.count, 2)
        XCTAssertEqual(byFilename["Blank.txt"]?.text, "")
        XCTAssertEqual(byFilename["Blank.txt"]?.title, "Blank")
        XCTAssertEqual(byFilename["Été.TXT"]?.text, "  \nこんにちは 🌿\nbody")
        XCTAssertEqual(byFilename["Été.TXT"]?.title, "こんにちは 🌿")
        XCTAssertEqual(byFilename["Été.TXT"]?.availability, .available)
    }

    func testInvalidUTF8IsUnavailableWithEmptyText() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        let url = folder.appendingPathComponent("Invalid.txt")
        let invalidBytes = Data([0xff, 0xfe, 0xfd])
        try invalidBytes.write(to: url)

        let collectionToken = CollectionToken()
        let notes = try await store.discover(in: folder, collectionToken: collectionToken)
        let note = try XCTUnwrap(notes.first)
        let read = try await store.read(note.id, collectionToken: collectionToken)

        XCTAssertEqual(note.availability, read.availability)
        XCTAssertNotEqual(note.availability, .available)
        XCTAssertEqual(note.text, "")
        XCTAssertEqual(read.text, "")
        XCTAssertNil(note.fileRevision)
        XCTAssertEqual(try Data(contentsOf: url), invalidBytes)
    }

    func testDiscoverIncludesMarkdownAndSkipsNestedFilesAndSymbolicLinks() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        let nested = folder.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: nested.appendingPathComponent("Nested.txt"))
        try Data("markdown".utf8).write(to: folder.appendingPathComponent("Readme.md"))
        let target = folder.appendingPathComponent("Target.txt")
        try Data("target".utf8).write(to: target)
        let link = folder.appendingPathComponent("Link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let notes = try await store.discover(in: folder, collectionToken: CollectionToken())

        XCTAssertEqual(Set(notes.map { $0.fileURL.lastPathComponent }), ["Readme.md", "Target.txt"])
    }

    func testDiscoverSkipsEntriesThatAreNotRegularFilesAndReportsUnreadableNotes() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        try Data("good".utf8).write(to: folder.appendingPathComponent("Good.md"))
        try Data([0xff, 0xfe, 0x00]).write(to: folder.appendingPathComponent("Binary.md"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Folder.md"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("Dangling.md"),
            withDestinationURL: folder.appendingPathComponent("Missing"))
        // A read of a FIFO without a writer never returns.
        XCTAssertEqual(mkfifo(folder.appendingPathComponent("Pipe.md").path, 0o600), 0)

        let candidates = try FolderScanner.candidates(in: folder) {}
        XCTAssertEqual(Set(candidates.map(\.url.lastPathComponent)), ["Good.md", "Binary.md"])

        let notes = try await store.discover(in: folder, collectionToken: CollectionToken())
        XCTAssertEqual(notes.first { $0.fileURL.lastPathComponent == "Good.md" }?.text, "good")
        let binary = try XCTUnwrap(notes.first { $0.fileURL.lastPathComponent == "Binary.md" })
        XCTAssertNotEqual(binary.availability, .available)
        XCTAssertEqual(binary.text, "")
    }

    func testSparseFileOverTheSizeLimitIsUnavailableAndNotLoaded() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        try makeSparseFile(folder.appendingPathComponent("Huge.md"), size: 1 << 40)
        try makeSparseFile(folder.appendingPathComponent("Over.md"), size: StorageFiles.noteSizeLimit + 1)
        try makeSparseFile(folder.appendingPathComponent("Limit.md"), size: StorageFiles.noteSizeLimit)

        let notes = try await store.discover(in: folder, collectionToken: CollectionToken())

        XCTAssertEqual(notes.count, 3)
        for name in ["Huge.md", "Over.md"] {
            let note = try XCTUnwrap(notes.first { $0.fileURL.lastPathComponent == name })
            XCTAssertEqual(note.availability, .unavailable(reason: NoteOperationError.fileTooLarge.localizedDescription))
            XCTAssertEqual(note.accessFailure?.reason, .fileTooLarge)
            XCTAssertEqual(note.text, "")
            let cached = await store.bodyCache[note.fileURL.path]
            XCTAssertNil(cached)
            XCTAssertThrowsError(try StorageFiles.coordinatedRead(note.fileURL)) { XCTAssertEqual($0 as? NoteOperationError, .fileTooLarge) }
            XCTAssertThrowsError(try StorageFiles.locationRevision(note.fileURL)) { XCTAssertEqual($0 as? NoteOperationError, .fileTooLarge) }
        }
        let limit = try XCTUnwrap(notes.first { $0.fileURL.lastPathComponent == "Limit.md" })
        XCTAssertEqual(limit.availability, .available)
        XCTAssertEqual(limit.text.utf8.count, StorageFiles.noteSizeLimit)
    }

    func testReadRefusesSymlinkOrPipeSwappedInAfterTheTypeCheck() throws {
        let fixture = try TestFixture()
        let secret = fixture.root.appendingPathComponent("Secret.txt")
        try Data("secret".utf8).write(to: secret)
        let url = fixture.root.appendingPathComponent("Note.txt")
        let swaps: [@Sendable () throws -> Void] = [
            { try FileManager.default.createSymbolicLink(at: url, withDestinationURL: secret) },
            { XCTAssertEqual(mkfifo(url.path, 0o600), 0) },
        ]
        for swap in swaps {
            try Data("note".utf8).write(to: url)
            // `readBody` runs after the check of the path.
            XCTAssertThrowsError(try StorageFiles.read(url, readBody: { claimed in
                try FileManager.default.removeItem(at: url)
                try swap()
                return try StorageFiles.readNote(claimed)
            })) { XCTAssertEqual($0 as? NoteOperationError, .unavailable) }
            try FileManager.default.removeItem(at: url)
        }
    }

    func testReadNoteKeepsTheErrorsOfMissingAndUnreadableFiles() throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("Note.txt")
        XCTAssertThrowsError(try StorageFiles.readNote(url)) { XCTAssertEqual(NoteFailureMapping.accessFailure($0).reason, .missingFile) }
        try Data("note".utf8).write(to: url)
        XCTAssertEqual(try StorageFiles.readNote(url), Data("note".utf8))
        XCTAssertEqual(chmod(url.path, 0), 0)
        XCTAssertThrowsError(try StorageFiles.readNote(url)) { XCTAssertEqual(NoteFailureMapping.accessFailure($0).reason, .permission) }
        XCTAssertEqual(chmod(url.path, 0o600), 0)
    }

    func testCreateRetriesOccupiedShortNameWithoutOverwriting() async throws {
        let fixture = try TestFixture()
        let entropy = FilenameEntropySequence()
        let generator = NoteFilenameGenerator(randomIndex: { _ in entropy.next() })
        let occupiedName = "rn-acid-acid-acid.txt"
        let firstName = "rn-acorn-acorn-acorn.txt"
        let secondName = "rn-acre-acre-acre.txt"
        let store = try NoteStore(support: fixture.root, clock: fixture.clock, filenameGenerator: generator)
        let folder = await store.defaultFolder()
        let expectedFirst = folder.appendingPathComponent(occupiedName)
        try Data("collision".utf8).write(to: expectedFirst)
        let collectionToken = CollectionToken()

        let first = try await store.create(in: folder, collectionToken: collectionToken, fileExtension: .text)
        let second = try await store.create(in: folder, collectionToken: collectionToken, fileExtension: .text)

        XCTAssertEqual(first.fileURL.lastPathComponent, firstName)
        XCTAssertEqual(second.fileURL.lastPathComponent, secondName)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.text, "")
        XCTAssertEqual(second.text, "")
        XCTAssertEqual(try Data(contentsOf: expectedFirst), Data("collision".utf8))
    }

    func testRenameAndStoreRestartPreserveNoteIdentity() async throws {
        let fixture = try TestFixture()
        let folder = fixture.root.appendingPathComponent("Notes", isDirectory: true)
        let originalURL = folder.appendingPathComponent("Original.txt")
        let renamedURL = folder.appendingPathComponent("Renamed.txt")
        let collectionToken = CollectionToken()
        let firstStore = try NoteStore(support: fixture.root, clock: fixture.clock)
        try Data("Stable identity".utf8).write(to: originalURL)
        let originalNotes = try await firstStore.discover(in: folder, collectionToken: collectionToken)
        let original = try XCTUnwrap(originalNotes.first)
        try FileManager.default.moveItem(at: originalURL, to: renamedURL)

        let restartedStore = try NoteStore(support: fixture.root, clock: fixture.clock)
        let restartedNotes = try await restartedStore.discover(in: folder, collectionToken: collectionToken)
        let afterRestart = try XCTUnwrap(restartedNotes.first)
        let read = try await restartedStore.read(original.id, collectionToken: collectionToken)

        XCTAssertEqual(afterRestart.id, original.id)
        XCTAssertEqual(afterRestart.fileURL, renamedURL)
        XCTAssertEqual(read.id, original.id)
        XCTAssertEqual(read.text, "Stable identity")
    }

    func testKnownPathAtomicReplacementPreservesIdentityAndReadsNewContents() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        let url = folder.appendingPathComponent("Replace.txt")
        try Data("before".utf8).write(to: url)
        let collectionToken = CollectionToken()
        let originalNotes = try await store.discover(in: folder, collectionToken: collectionToken)
        let original = try XCTUnwrap(originalNotes.first)
        let oldResource = try StorageFiles.resourceID(url)

        let temporaryURL = folder.appendingPathComponent("Replacement.tmp")
        try Data("after".utf8).write(to: temporaryURL)
        guard Darwin.rename(temporaryURL.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let newResource = try StorageFiles.resourceID(URL(fileURLWithPath: url.path))
        XCTAssertNotEqual(oldResource, newResource, "Atomic replacement should create a new file resource")

        let replacementNotes = try await store.discover(in: folder, collectionToken: collectionToken)
        let replacement = try XCTUnwrap(replacementNotes.first)
        XCTAssertEqual(replacement.id, original.id)
        XCTAssertEqual(replacement.text, "after")
    }

    func testUnreadableFileIsUnavailableWhenPermissionsAreEnforced() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        let url = folder.appendingPathComponent("Unreadable.txt")
        try Data("restricted".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }

        guard (try? Data(contentsOf: url)) == nil else {
            throw XCTSkip("The current test process can still read a mode-000 file; permission enforcement cannot be verified here.")
        }

        let notes = try await store.discover(in: folder, collectionToken: CollectionToken())
        let note = try XCTUnwrap(notes.first)
        XCTAssertNotEqual(note.availability, .available)
        XCTAssertEqual(note.text, "")
    }
}

extension StorageTests {
    func testUnsupportedCompleteCatalogVersionIsRejectedWithoutReplacingFile() throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("collection.json")
        let fixtureJSON = #"""
        {
          "version": 999,
          "defaultFolder": null,
          "notes": [],
          "operations": [],
          "recoveryLinks": [],
          "defaultDecision": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
          "defaultBatches": []
        }
        """#
        let bytes = Data(fixtureJSON.utf8)
        try bytes.write(to: url)

        XCTAssertThrowsError(try CatalogPersistence.load(at: url))
        XCTAssertThrowsError(try CatalogPersistence.save(CollectionCatalog(), at: url))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testPreMigrationJournalRetainsTextIdentityAndPendingPromotion() throws {
        let fixture = try TestFixture()
        let root = fixture.root.appendingPathComponent("LegacyRecovery", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Version-one bytes generated from the 1701cde record schema, independently of current encoding.
        let bytes = Data(#"""
        {"payload":"eyJjb2xsZWN0aW9uVG9rZW4iOnsicmF3VmFsdWUiOiJBQUFBQUFBQS1CQkJCLTRDQ0MtOERERC1FRUVFRUVFRUVFRUUifSwibm90ZUlEIjp7InJhd1ZhbHVlIjoiMTExMTExMTEtMjIyMi00MzMzLTg0NDQtNTU1NTU1NTU1NTU1In0sImJhc2VSZXZpc2lvbiI6eyJtb2RpZmllZEF0Ijo3MjE2OTI4MDAsImZpbmdlcnByaW50IjoiMDEyMzQ1Njc4OWFiY2RlZiJ9LCJmb2xkZXJJZGVudGl0eSI6InZvbHVtZTpmb2xkZXItNDIiLCJ0cmFja2luZ1JlbW92ZWQiOmZhbHNlLCJlZGl0UmV2aXNpb24iOnsicmF3VmFsdWUiOjl9LCJvcmlnaW5hbFVSTCI6ImZpbGU6XC9cL1wvVXNlcnNcL2FuZHJlaVwvTm90ZXNcL2xlZ2FjeS50eHQiLCJwcm9tb3Rpb25VUkwiOiJmaWxlOlwvXC9cL1VzZXJzXC9hbmRyZWlcL1JlY292ZXJ5XC9sZWdhY3ktcmVjb3ZlcmVkLnR4dCIsInByb21vdGlvblBhcmVudFJlc291cmNlIjoidm9sdW1lOmRlc3RpbmF0aW9uLWZvbGRlciIsInJlYXNvbiI6InNhdmVGYWlsdXJlIiwidGV4dCI6IkxlZ2FjeSBwZW5kaW5nIHRleHRcbndpdGggVW5pY29kZTogY2Fmw6kg8J+MvyIsImlkIjoiOTk5OTk5OTktODg4OC00Nzc3LTg2NjYtNTU1NTU1NTU1NTU1IiwicHJvbW90aW9uQWNjZXNzIjp7InNjb3BlIjoiZm9sZGVyIiwidXJsIjoiZmlsZTpcL1wvXC9Vc2Vyc1wvYW5kcmVpXC9SZWNvdmVyeSIsImJvb2ttYXJrIjoiQVFJRCJ9LCJvcmlnaW5hbFJlc291cmNlSWRlbnRpdHkiOiJ2b2x1bWU6ZmlsZS03IiwiY3JlYXRlZEF0Ijo3MjE2OTI5MjN9","checksum":"9dccba182ecc79623f902f07aef548cce3be523d66a041654caf1d980195c7a8","version":1}
        """#.utf8)
        let id = NoteID(UUID(uuidString: "11111111-2222-4333-8444-555555555555")!)
        let store = RecoveryStore(root: root, fault: { _ in })
        try bytes.write(to: store.url(id))

        let reopened = store.load()
        XCTAssertTrue(reopened.diagnostics.isEmpty)
        let record = try XCTUnwrap(reopened.records.first)
        XCTAssertEqual(reopened.records.count, 1)
        XCTAssertEqual(record.noteID, id)
        XCTAssertEqual(record.collectionToken.rawValue, UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"))
        XCTAssertEqual(record.editRevision, EditRevision(rawValue: 9))
        XCTAssertEqual(record.text, "Legacy pending text\nwith Unicode: café 🌿")
        XCTAssertEqual(record.originalResourceIdentity, "volume:file-7")
        let promotion = try XCTUnwrap(record.promotion)
        XCTAssertEqual(promotion.url.lastPathComponent, "legacy-recovered.txt")
        XCTAssertEqual(promotion.access?.bookmark, Data([1, 2, 3]))
        XCTAssertEqual(promotion.parentResource, "volume:destination-folder")
        XCTAssertNil(promotion.createdResource)
        XCTAssertNil(promotion.noteID)
        XCTAssertEqual(RecoveryPolicy.replay(record, folderAvailable: false,
            activeFolderIdentity: nil, trackedParent: nil, tracked: false), .retain)
        XCTAssertEqual(try Data(contentsOf: store.url(id)), bytes)

        // A current writer can checkpoint and reopen the old record without losing its retry evidence.
        try store.persist(record)
        XCTAssertEqual(store.load().records, [record])
        XCTAssertTrue(store.load().diagnostics.isEmpty)
    }

    func testVersionOneCatalogFixtureLoadsAndPreservesNoteIdentity() throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("collection.json")
        let noteID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let fixtureJSON = #"""
        {
          "version": 1,
          "defaultFolder": null,
          "notes": [
            {"rawValue":"11111111-2222-3333-4444-555555555555"},
            {"id":{"rawValue":"11111111-2222-3333-4444-555555555555"},"resource":"file-resource-1","path":"/notes/Original.txt","availability":{"available":{}},"revision":{"rawValue":4}}
          ],
          "operations": [],
          "recoveryLinks": [],
          "defaultDecision":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
          "defaultBatches": []
        }
        """#
        try Data(fixtureJSON.utf8).write(to: url)

        let catalog = try CatalogPersistence.load(at: url)
        let id = NoteID(noteID)
        let note = try XCTUnwrap(catalog.notes[id])
        XCTAssertEqual(note.id, id)
        XCTAssertEqual(note.resource, "file-resource-1")
        XCTAssertEqual(note.path, "/notes/Original.txt")
        XCTAssertNil(note.parentResource)
        XCTAssertNil(note.access)
        XCTAssertNil(note.fileAccess)
        XCTAssertEqual(note.availability, .available)
        XCTAssertEqual(note.revision.rawValue, 4)

        try CatalogPersistence.save(catalog, at: url)
        let reloaded = try CatalogPersistence.load(at: url)
        XCTAssertEqual(reloaded, catalog)
        XCTAssertEqual(reloaded.notes[id]?.id, id)
        XCTAssertEqual(reloaded.notes[id]?.resource, "file-resource-1")
    }

    func testCatalogIgnoresUnknownFieldsAndMissingFileLoadsEmpty() throws {
        let fixture = try TestFixture()
        let missingURL = fixture.root.appendingPathComponent("missing-collection.json")
        let missingCatalog = try CatalogPersistence.load(at: missingURL)
        XCTAssertEqual(missingCatalog.version, 1)
        XCTAssertNil(missingCatalog.defaultFolder)
        XCTAssertTrue(missingCatalog.notes.isEmpty)
        XCTAssertTrue(missingCatalog.operations.isEmpty)
        XCTAssertTrue(missingCatalog.recoveryLinks.isEmpty)
        XCTAssertTrue(missingCatalog.defaultBatches.isEmpty)

        let url = fixture.root.appendingPathComponent("collection.json")
        let fixtureJSON = #"""
        {"version":1,"defaultFolder":null,"notes":[],"operations":[],"recoveryLinks":[],
         "defaultDecision":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","defaultBatches":[],
         "futureField":{"ignored":true}}
        """#
        try Data(fixtureJSON.utf8).write(to: url)
        XCTAssertEqual(try CatalogPersistence.load(at: url).version, 1)
    }

    func testCatalogSaveAfterStartupCorruptionPreservesCorruptFile() throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("collection.json")
        let id = NoteID(UUID(uuidString: "11111111-2222-3333-4444-555555555555")!)
        let record = NoteLocationRecord(id: id, resource: "resource", path: "/notes/Note.txt")
        let catalog = CollectionCatalog(notes: [id: record])
        try CatalogPersistence.save(catalog, at: url)
        XCTAssertEqual(try CatalogPersistence.load(at: url), catalog)

        let corruptBytes = Data(#"{"version":999,"notes":[]}"#.utf8)
        try corruptBytes.write(to: url)
        XCTAssertThrowsError(try CatalogPersistence.save(catalog, at: url))
        XCTAssertEqual(try Data(contentsOf: url), corruptBytes)
    }

    func testCatalogFileReadsChangesOfAnotherWriterAndPreservesCorruptFile() throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("collection.json")
        let file = CatalogFile(url: url)
        XCTAssertEqual(try file.load().notes, [:])
        func catalog(_ name: String) -> CollectionCatalog {
            let id = NoteID()
            return CollectionCatalog(notes: [id: NoteLocationRecord(id: id, resource: .known(FileResourceID(rawValue: name)), path: "/notes/\(name).txt")])
        }
        let first = catalog("First"), second = catalog("Second")
        try file.save(first)
        XCTAssertEqual(try file.load(), first)
        XCTAssertEqual(try CatalogPersistence.load(at: url), first)
        try CatalogPersistence.save(second, at: url)
        XCTAssertEqual(try file.load(), second)

        // Same size and the same file: only the dates tell it apart.
        var corrupt = try Data(contentsOf: url)
        corrupt[0] = UInt8(ascii: "[")
        try corrupt.write(to: url)
        XCTAssertThrowsError(try file.save(first))
        XCTAssertThrowsError(try file.load())
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
    }

    func testCollectionRestartPreservesIdentityAndMetadataAcrossThreeParents() async throws {
        let fixture = try TestFixture()
        let metadata = MetadataStore(root: fixture.root)
        var appearance = CollectionMetadata()
        var expected: [URL: NoteID] = [:]
        for name in ["First", "Second", "Third"] {
            let parent = fixture.root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let file = parent.appendingPathComponent("arbitrary.txt")
            try Data("same contents".utf8).write(to: file)
            let store = try NoteStore(support: fixture.root)
            let notes = try await store.discover(in: parent, collectionToken: CollectionToken())
            let note = try XCTUnwrap(notes.first)
            expected[parent] = note.id
            appearance.notes[note.id] = NoteWindowMetadata(isOpen: true, frame: CGRect(x: 10, y: 20, width: 400, height: 300),
                focusOrder: UInt64(expected.count), lastKnownPath: file.path, fontSize: 23, backgroundTone: .purple)
        }
        try await metadata.saveCollection(appearance)
        let restartedMetadata = await MetadataStore(root: fixture.root).loadCollection()
        XCTAssertNil(restartedMetadata.diagnostic)
        XCTAssertEqual(restartedMetadata.value, appearance)
        XCTAssertEqual(Set(expected.values).count, 3, "Equal contents and filenames never define identity")
        for (parent, id) in expected {
            let restarted = try NoteStore(support: fixture.root)
            let notes = try await restarted.discover(in: parent, collectionToken: CollectionToken())
            XCTAssertEqual(notes.first?.id, id)
        }
        let catalog = try CatalogPersistence.load(at: fixture.root.appendingPathComponent("collection.json"))
        XCTAssertEqual(Set(catalog.notes.keys), Set(expected.values))
    }

    func testGlobalIdentityFollowsResourceAcrossParentsAndKeepsLocationState() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root)
        let source = await store.defaultFolder()
        let destination = fixture.root.appendingPathComponent("Elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let original = source.appendingPathComponent("any name.txt")
        try Data("unchanged".utf8).write(to: original)
        let notes = try await store.discover(in: source, collectionToken: CollectionToken())
        let id = try XCTUnwrap(notes.first?.id)
        let moved = destination.appendingPathComponent("renamed.txt")
        try FileManager.default.moveItem(at: original, to: moved)
        let restarted = try NoteStore(support: fixture.root)
        let found = try await restarted.discover(in: destination, collectionToken: CollectionToken())
        XCTAssertEqual(found.first?.id, id)
        let catalog = try CatalogPersistence.load(at: fixture.root.appendingPathComponent("collection.json"))
        XCTAssertEqual(catalog.notes[id]?.path, moved.path)
        XCTAssertEqual(catalog.notes[id]?.revision.rawValue, 1)
    }

    func testMalformedCatalogBlocksStartupAndReplacementWithoutChangingFiles() async throws {
        let fixture = try TestFixture()
        let file = fixture.root.appendingPathComponent("personal.txt")
        try Data("preserve me".utf8).write(to: file)
        let url = fixture.root.appendingPathComponent("collection.json")
        for bytes in [Data("broken".utf8), Data(#"{"version":999,"notes":[],"operations":[]}"#.utf8)] {
            try bytes.write(to: url)
            XCTAssertThrowsError(try NoteStore(support: fixture.root))
            XCTAssertThrowsError(try CatalogPersistence.save(CollectionCatalog(), at: url))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "preserve me")
        }
        let metadataURL = fixture.root.appendingPathComponent("collection-metadata.json")
        let bytes = Data("broken metadata".utf8)
        try bytes.write(to: metadataURL)
        let metadata = MetadataStore(root: fixture.root)
        let loaded = await metadata.loadCollection()
        XCTAssertNotNil(loaded.diagnostic)
        do { try await metadata.saveCollection(CollectionMetadata()); XCTFail("Must preserve corrupt metadata") } catch { }
        XCTAssertEqual(try Data(contentsOf: metadataURL), bytes)
    }

    func testInterruptedOperationAndAccessDescriptorsRoundTrip() throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("collection.json")
        let id = NoteID()
        let access = NoteAccessDescriptor(url: fixture.root, bookmark: Data([1, 2, 3]), scope: .folder)
        let location = NoteLocationRecord(id: id, resource: "verified-resource", path: fixture.root.appendingPathComponent("note-0001.txt").path,
            access: access, availability: .unavailable(reason: "Disconnected"), revision: .init(rawValue: 12))
        for stage in LocationOperation.Stage.allCases {
            let operation = LocationOperation(id: UUID(), noteID: id, source: location, destination: access,
                expectedEditRevision: .init(rawValue: 7), stage: stage)
            let catalog = CollectionCatalog(defaultFolder: access, notes: [id: location], operations: [operation.id: operation])
            try CatalogPersistence.save(catalog, at: url)
            XCTAssertEqual(try CatalogPersistence.load(at: url), catalog)
        }
        var invalid = CollectionCatalog(notes: [NoteID(): location])
        XCTAssertThrowsError(try CatalogPersistence.save(invalid, at: url))
        invalid = CollectionCatalog(notes: [id: location, NoteID(): location])
        XCTAssertThrowsError(try CatalogPersistence.save(invalid, at: url))
    }

    func testIncompleteLegacyLocationOperationIsPreservedAndDiagnosedOnReconcile() async throws {
        let fixture = try TestFixture()
        let folder = fixture.root.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sourceURL = folder.appendingPathComponent("Original.txt")
        let originalBytes = Data("keep original".utf8)
        try originalBytes.write(to: sourceURL)

        let access = NoteAccessDescriptor(url: folder, bookmark: nil, scope: .appContainer)
        let noteID = NoteID()
        let source = NoteLocationRecord(id: noteID, resource: "legacy-source-resource", path: sourceURL.path,
            parentResource: "legacy-parent-resource", access: access)
        let operation = LocationOperation(id: UUID(), noteID: noteID, source: source, destination: access,
            expectedEditRevision: .init(rawValue: 1), stage: .prepared,
            expectedFileRevision: FileRevision(fingerprint: "legacy-fingerprint", modifiedAt: .distantPast),
            destinationParentResource: "legacy-destination-parent", destinationName: "Moved.txt")
        let catalogURL = fixture.root.appendingPathComponent("collection.json")
        let encoded = try JSONEncoder().encode(CollectionCatalog(defaultFolder: access,
            notes: [noteID: source], operations: [operation.id: operation]))
        var legacyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        if var operations = legacyJSON["operations"] as? [String: [String: Any]] {
            var legacyOperation = try XCTUnwrap(operations[operation.id.uuidString])
            legacyOperation.removeValue(forKey: "expectedFileRevision")
            legacyOperation.removeValue(forKey: "destinationParentResource")
            legacyOperation.removeValue(forKey: "destinationName")
            operations[operation.id.uuidString] = legacyOperation
            legacyJSON["operations"] = operations
        } else {
            // Codable uses alternating key/value array representation for UUID-keyed dictionaries.
            var entries = try XCTUnwrap(legacyJSON["operations"] as? [Any])
            guard let index = stride(from: 0, to: entries.count, by: 2).first(where: {
                (entries[$0] as? String) == operation.id.uuidString
            }), var legacyOperation = entries[index + 1] as? [String: Any] else {
                return XCTFail("Could not locate the UUID-keyed legacy operation")
            }
            legacyOperation.removeValue(forKey: "expectedFileRevision")
            legacyOperation.removeValue(forKey: "destinationParentResource")
            legacyOperation.removeValue(forKey: "destinationName")
            entries[index + 1] = legacyOperation
            legacyJSON["operations"] = entries
        }
        let legacyBytes = try JSONSerialization.data(withJSONObject: legacyJSON, options: [.sortedKeys])
        try legacyBytes.write(to: catalogURL)

        let decoded = try CatalogPersistence.load(at: catalogURL)
        XCTAssertEqual(decoded.operations[operation.id]?.expectedFileRevision, nil)
        XCTAssertEqual(decoded.operations[operation.id]?.destinationParentResource, nil)
        XCTAssertEqual(decoded.operations[operation.id]?.destinationName, nil)

        let restarted = try NoteStore(support: fixture.root, clock: fixture.clock)
        let selection = try await restarted.openSelectedFolder()
        XCTAssertTrue(selection.recoveryDiagnostics.contains { $0.contains("lacks verified identity or revision evidence") })
        XCTAssertEqual(try Data(contentsOf: sourceURL), originalBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Moved.txt").path))
        let preserved = try CatalogPersistence.load(at: catalogURL)
        XCTAssertEqual(preserved.operations[operation.id], decoded.operations[operation.id])
    }

    func testLoadDetachesJournalsOfUnregisteredNotesAndKeepsRetainedRecovery() async throws {
        let fixture = try TestFixture()
        let first = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await first.defaultFolder()
        try Data("kept".utf8).write(to: folder.appendingPathComponent("Note.txt"))
        let selection = try await first.openSelectedFolder()
        let token = selection.collectionToken

        let recoveryRoot = fixture.root.appendingPathComponent("Recovery")
        let journals = RecoveryStore(root: recoveryRoot, fault: { _ in })
        func record(_ id: NoteID, removed: Bool) -> RecoveryRecord {
            var record = RecoveryRecord(id: UUID(), noteID: id, collectionToken: token,
                originalURL: folder.appendingPathComponent("Gone.txt"), baseRevision: nil,
                editRevision: .init(rawValue: 1), text: "draft", createdAt: .distantPast, reason: .saveFailure)
            record.trackingRemoved = removed
            return record
        }
        let stray = NoteID()
        let retainedID = NoteID()
        try journals.write(record(stray, removed: false))
        let retained = record(retainedID, removed: true)
        try journals.retain(retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journals.url(stray).path))

        let restarted = try NoteStore(support: fixture.root, clock: fixture.clock)
        _ = try await restarted.openSelectedFolder()

        XCTAssertFalse(FileManager.default.fileExists(atPath: journals.url(stray).path))
        let kept = journals.load().records
        XCTAssertEqual(Set(kept.map(\.noteID)), [stray, retainedID])
        XCTAssertTrue(kept.allSatisfy { $0.trackingRemoved && $0.text == "draft" })
    }

    func testRecoveryReplayPolicyRetainsRemovedUnavailableAndWrongFolderRecords() {
        let noteID = NoteID()
        let token = CollectionToken()
        let record = RecoveryRecord(id: UUID(), noteID: noteID, collectionToken: token,
            originalURL: URL(fileURLWithPath: "/notes/original.txt"), folderIdentity: "folder-a",
            baseRevision: nil, editRevision: .init(rawValue: 1), text: "draft", createdAt: .distantPast,
            reason: .conflict)

        XCTAssertEqual(RecoveryPolicy.replay(record, folderAvailable: true, activeFolderIdentity: "folder-a",
            trackedParent: "folder-a", tracked: true), .promote)
        XCTAssertEqual(RecoveryPolicy.replay(record, folderAvailable: true, activeFolderIdentity: "folder-b",
            trackedParent: "folder-b", tracked: true), .retain)
        XCTAssertEqual(RecoveryPolicy.replay(record, folderAvailable: false, activeFolderIdentity: "folder-a",
            trackedParent: "folder-a", tracked: true), .retain)
        var removed = record
        removed.trackingRemoved = true
        XCTAssertEqual(RecoveryPolicy.replay(removed, folderAvailable: true, activeFolderIdentity: "folder-a",
            trackedParent: "folder-a", tracked: true), .retain)
    }

    func testSameEditJournalRebindsVerifiedLocationWithoutChangingPromotion() throws {
        let edit = EditSnapshot(id: NoteID(), collectionToken: CollectionToken(), revision: .init(rawValue: 1),
            baseRevision: nil, text: "retained")
        var prior = RecoveryPolicy.journal(for: edit, url: URL(fileURLWithPath: "/a/note.txt"), prior: nil,
            folderIdentity: "parent-a", resourceIdentity: "resource-a", now: .distantPast)
        prior.promotion = .init(url: URL(fileURLWithPath: "/recovery/reserved.txt"), noteID: NoteID())
        let rebound = RecoveryPolicy.journal(for: edit, url: URL(fileURLWithPath: "/b/note.txt"), prior: prior,
            folderIdentity: "parent-b", resourceIdentity: "resource-b", now: .distantFuture, verifiedRelocation: true)
        XCTAssertEqual(rebound.originalURL.path, "/b/note.txt")
        XCTAssertEqual(rebound.folderIdentity, "parent-b")
        XCTAssertEqual(rebound.originalResourceIdentity, "resource-b")
        XCTAssertEqual(rebound.id, prior.id)
        XCTAssertEqual(rebound.createdAt, prior.createdAt)
        XCTAssertEqual(rebound.text, prior.text)
        XCTAssertEqual(rebound.baseRevision, prior.baseRevision)
        XCTAssertEqual(rebound.editRevision, prior.editRevision)
        XCTAssertNotNil(rebound.promotion)
        XCTAssertEqual(rebound.promotion, prior.promotion)
    }

    func testRecoveryPolicyUsesNewIdentityAfterPromotionAndCompletesOnlyMatchingEdit() throws {
        let noteID = NoteID()
        let token = CollectionToken()
        let firstEdit = EditSnapshot(id: noteID, collectionToken: token, revision: .init(rawValue: 1),
            baseRevision: nil, text: "first draft")
        var prior = RecoveryPolicy.journal(for: firstEdit, url: URL(fileURLWithPath: "/notes/original.txt"),
            prior: nil, folderIdentity: "folder-a", resourceIdentity: "source", now: .distantPast)
        prior.promotion = .init(url: URL(fileURLWithPath: "/support/Recovery/rn-first.txt"))
        let sameRevision = RecoveryPolicy.journal(for: firstEdit, url: prior.originalURL, prior: prior,
            folderIdentity: "folder-a", resourceIdentity: "source", now: .distantFuture)
        XCTAssertEqual(sameRevision.id, prior.id)

        let nextEdit = EditSnapshot(id: noteID, collectionToken: token, revision: .init(rawValue: 2),
            baseRevision: nil, text: "second draft")
        let next = RecoveryPolicy.journal(for: nextEdit, url: prior.originalURL, prior: prior,
            folderIdentity: "folder-a", resourceIdentity: "source", now: .distantFuture)
        XCTAssertNotEqual(next.id, prior.id)

        prior.promotion?.noteID = NoteID()
        let matchingLink = RecoveryNotice(originalURL: prior.originalURL, recoveryURL: try XCTUnwrap(prior.promotion?.url),
            originalMissing: false, recoveryNoteID: try XCTUnwrap(prior.promotion?.noteID))
        XCTAssertEqual(RecoveryPolicy.completedPromotion(prior, for: firstEdit, links: [prior.id: matchingLink]), matchingLink)
        XCTAssertNil(RecoveryPolicy.completedPromotion(prior, for: nextEdit, links: [prior.id: matchingLink]))
    }
}

private final class FilenameEntropySequence: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        defer { value += 1 }
        return value / 3
    }
}

/// Deferred identity changes live only in memory until a checkpoint writes them.
extension StorageTests {
    private func deferredFixture() async throws -> (TestFixture, NoteStore, NoteSnapshot, NoteSnapshot, URL) {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = fixture.root.appendingPathComponent("Deferred", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["Original", "Recovery"] { try Data(name.utf8).write(to: folder.appendingPathComponent(name + ".txt")) }
        let notes = try await store.discover(in: folder, collectionToken: CollectionToken())
        let original = try XCTUnwrap(notes.first { $0.fileURL.lastPathComponent == "Original.txt" })
        let recovery = try XCTUnwrap(notes.first { $0.fileURL.lastPathComponent == "Recovery.txt" })
        try await store.seedRecoveryNoticeForFixture(original: original, recovery: recovery)
        var map = await store.identities
        var identity = try XCTUnwrap(map.identity(original.id))
        identity.path = "/deferred/Original.txt"
        XCTAssertTrue(map.remember(identity))
        await store.deferIdentityWrite(map)
        return (fixture, store, original, recovery, fixture.root.appendingPathComponent("collection.json"))
    }

    func testForgettingRecoveryNoticeWritesDeferredIdentity() async throws {
        let (fixture, store, original, recovery, url) = try await deferredFixture()
        defer { withExtendedLifetime(fixture) {} }
        try await store.forgetRecoveryNotices([recovery.fileURL])
        let disk = try CatalogPersistence.load(at: url)
        XCTAssertEqual(disk.notes[original.id]?.path, "/deferred/Original.txt")
        XCTAssertTrue(disk.recoveryLinks.isEmpty)
    }

    func testRemovalWithDeferredIdentityForgetsRecoveryLinksAndKeepsOtherChange() async throws {
        let (fixture, store, original, recovery, url) = try await deferredFixture()
        defer { withExtendedLifetime(fixture) {} }
        let catalog = await store.identities.catalog
        try await store.writeIdentities(IdentityMap(catalog: catalog.forgetting([recovery.id])))
        let disk = try CatalogPersistence.load(at: url)
        XCTAssertNil(disk.notes[recovery.id])
        XCTAssertTrue(disk.recoveryLinks.isEmpty)
        XCTAssertEqual(disk.notes[original.id]?.path, "/deferred/Original.txt")
        let dirty = await store.identitiesDirty
        XCTAssertFalse(dirty)
    }

    func testCorruptCatalogCheckpointKeepsFileAndDeferredIdentity() async throws {
        let (fixture, store, original, recovery, url) = try await deferredFixture()
        defer { withExtendedLifetime(fixture) {} }
        let corrupt = Data(#"{"version":999,"notes":[]}"#.utf8)
        try corrupt.write(to: url)
        do {
            try await store.forgetRecoveryNotices([recovery.fileURL])
            XCTFail("A corrupt catalog must stop the checkpoint")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
        let path = await store.identities.identity(original.id)?.path
        let dirty = await store.identitiesDirty
        let notices = await store.recoveryNotices()
        XCTAssertEqual(path, "/deferred/Original.txt")
        XCTAssertTrue(dirty)
        XCTAssertEqual(notices.count, 1)
    }

    /// Search and write without read: files can be created, but the directory cannot be opened.
    /// This stands in for a Save panel grant, which covers the file and not its parent.
    /// The caller restores the permissions, so that the fixture can remove the directory.
    private func unopenableDirectory(_ fixture: TestFixture) throws -> URL {
        let folder = fixture.root.appendingPathComponent("Unopenable", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(folder.path, 0o300), 0)
        return folder
    }

    func testExportToNewFileNeedsNoParentDirectoryAccess() async throws {
        let fixture = try TestFixture()
        let folder = try unopenableDirectory(fixture)
        defer { _ = chmod(folder.path, 0o700) }
        let exported = folder.appendingPathComponent("export.txt")
        let recovered = folder.appendingPathComponent("recovered.txt")

        try StorageFiles.export(Data("exported".utf8), to: exported)
        try await VerifiedRecoveryExporter().exportRecoveryText(Data("recovered".utf8), to: recovered)

        XCTAssertEqual(try Data(contentsOf: exported), Data("exported".utf8))
        XCTAssertEqual(try Data(contentsOf: recovered), Data("recovered".utf8))
    }

    func testExportStagesReplacementOutsideTheTargetFolder() throws {
        let fixture = try TestFixture()
        let folder = try unopenableDirectory(fixture)
        defer { _ = chmod(folder.path, 0o700) }
        let target = folder.appendingPathComponent("export.txt")
        try Data("old, longer text".utf8).write(to: target)
        XCTAssertEqual(chmod(target.path, 0o640), 0)
        let stagedURL = Mutex<URL?>(nil)

        XCTAssertThrowsError(try StorageFiles.export(Data("new".utf8), to: target, afterStaging: { staged in
            stagedURL.withLock { $0 = staged }
            XCTAssertEqual(try Data(contentsOf: staged), Data("new".utf8))
            XCTAssertEqual(try Data(contentsOf: target), Data("old, longer text".utf8))
            throw NoteOperationError.inputOutput("staged failure")
        })) { XCTAssertEqual($0 as? NoteOperationError, .inputOutput("staged failure")) }
        XCTAssertEqual(try Data(contentsOf: target), Data("old, longer text".utf8))
        let failed = try XCTUnwrap(stagedURL.withLock { $0 })
        XCTAssertFalse(StorageFiles.sameDirectory(failed.deletingLastPathComponent(), folder))
        XCTAssertFalse(StorageFiles.exists(failed.deletingLastPathComponent()), "The staging folder is removed after a failure")

        try StorageFiles.export(Data("new".utf8), to: target, afterStaging: { staged in stagedURL.withLock { $0 = staged } })
        XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
        let replaced = try XCTUnwrap(stagedURL.withLock { $0 })
        XCTAssertFalse(StorageFiles.exists(replaced.deletingLastPathComponent()), "The staging folder is removed after a replacement")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o640)
        XCTAssertEqual(chmod(folder.path, 0o700), 0)
        XCTAssertEqual(try StorageFiles.childNames(folder), ["export.txt"])
    }

    func testExportWritesThroughSymlinkAndRefusesFolder() throws {
        let fixture = try TestFixture()
        let target = fixture.root.appendingPathComponent("target.txt"), link = fixture.root.appendingPathComponent("link.txt")
        try Data("old".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        try StorageFiles.export(Data("new".utf8), to: link)
        XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType, .typeSymbolicLink)

        let folder = fixture.root.appendingPathComponent("folder.txt", isDirectory: true)
        try StorageFiles.createDirectory(folder)
        try Data("child".utf8).write(to: folder.appendingPathComponent("child.txt"))
        XCTAssertThrowsError(try StorageFiles.export(Data("new".utf8), to: folder))
        XCTAssertEqual(try StorageFiles.childNames(folder), ["child.txt"])
    }

    func testFailedExclusiveWritesLeaveNoOrphanAndKeepExistingFiles() throws {
        let fixture = try TestFixture()
        let source = fixture.root.appendingPathComponent("source.txt")
        try Data("source".utf8).write(to: source)
        let folder = try unopenableDirectory(fixture)
        defer { _ = chmod(folder.path, 0o700) }
        let created = folder.appendingPathComponent("created.txt")
        let copied = folder.appendingPathComponent("copied.txt")

        XCTAssertThrowsError(try StorageFiles.create(Data("text".utf8), at: created))
        XCTAssertThrowsError(try StorageFiles.copyExclusive(source, to: copied))
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copied.path))
        XCTAssertEqual(try Data(contentsOf: source), Data("source".utf8))

        XCTAssertThrowsError(try StorageFiles.create(Data("new".utf8), at: source))
        XCTAssertEqual(try Data(contentsOf: source), Data("source".utf8))
    }

    func testDirectorySyncRejectsRegularFile() throws {
        let fixture = try TestFixture()
        let file = fixture.root.appendingPathComponent("file.txt")
        try Data("text".utf8).write(to: file)

        XCTAssertThrowsError(try StorageFiles.syncDirectory(file))
    }

    func testReadTakesModificationDateTogetherWithBytes() throws {
        let fixture = try TestFixture()
        let url = fixture.root.appendingPathComponent("note.txt")
        try Data("old".utf8).write(to: url)
        let old = Date(timeIntervalSince1970: 1_000), new = Date(timeIntervalSince1970: 2_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        // A cached value on the caller's URL must not reach the revision.
        XCTAssertEqual(try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, old)

        // Another writer finishes after the read starts and before the bytes are taken.
        let read = try StorageFiles.read(url, readBody: { claimed in
            try Data("new".utf8).write(to: claimed)
            try FileManager.default.setAttributes([.modificationDate: new], ofItemAtPath: claimed.path)
            return try Data(contentsOf: claimed)
        })

        XCTAssertEqual(read.text, "new")
        XCTAssertEqual(read.revision.modifiedAt, new)
    }
}

/// Claims `size` bytes without using disk space.
private func makeSparseFile(_ url: URL, size: Int) throws {
    try Data().write(to: url)
    guard truncate(url.path, off_t(size)) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}

// Saved journal format: literal bytes for each promotion step. Keep these independent of the current types.
extension StorageTests {
    /// Decodes, checks the fields every step shares, then requires the re-encoded journal to hold the same JSON and text.
    private func decodeSavedJournal(_ journal: String, file: StaticString = #filePath, line: UInt = #line) throws -> RecoveryRecord {
        let record = try XCTUnwrap(RecoveryStore.decode(Data(journal.utf8)), file: file, line: line)
        XCTAssertEqual(record.id.uuidString, "99999999-8888-4777-8666-555555555555", file: file, line: line)
        XCTAssertEqual(record.noteID.rawValue.uuidString, "11111111-2222-4333-8444-555555555555", file: file, line: line)
        XCTAssertEqual(record.collectionToken.rawValue.uuidString, "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE", file: file, line: line)
        XCTAssertEqual(record.originalURL.absoluteString, "file:///Users/sample/Notes/original.txt", file: file, line: line)
        XCTAssertEqual(record.editRevision.rawValue, 9, file: file, line: line)
        XCTAssertEqual(record.createdAt.timeIntervalSinceReferenceDate, 721_692_923, file: file, line: line)
        XCTAssertEqual(record.reason, .saveFailure, file: file, line: line)
        XCTAssertEqual(record.text, "Unsaved text\ncafé 🌿", file: file, line: line)

        // Header, metadata, checksum, then the text, which can contain line breaks.
        let saved = journal.split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false)
        let encoded = String(decoding: try RecoveryStore.encode(record), as: UTF8.self)
            .split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false)
        XCTAssertEqual(encoded.count, 4, file: file, line: line)
        XCTAssertEqual(encoded.first, saved.first, file: file, line: line)
        XCTAssertEqual(try canonicalJSON(Data(encoded[1].utf8)), try canonicalJSON(Data(saved[1].utf8)), file: file, line: line)
        XCTAssertEqual(Data(encoded[3].utf8), Data(saved[3].utf8), file: file, line: line)
        return record
    }

    private func assertOriginalEvidence(_ record: RecoveryRecord, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(record.baseRevision?.fingerprint, "base-fingerprint", file: file, line: line)
        XCTAssertEqual(record.baseRevision?.modifiedAt.timeIntervalSinceReferenceDate, 721_692_800, file: file, line: line)
        XCTAssertEqual(try savedString(record.folderIdentity), "volume:folder", file: file, line: line)
        XCTAssertEqual(try savedString(record.originalResourceIdentity), "volume:original", file: file, line: line)
    }

    private func assertReservedName(_ record: RecoveryRecord, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(record.promotionURL?.absoluteString, "file:///Users/sample/Recovery/recovered.txt", file: file, line: line)
        XCTAssertEqual(record.promotionAccess?.url.absoluteString, "file:///Users/sample/Recovery/", file: file, line: line)
        XCTAssertEqual(record.promotionAccess?.bookmark, Data([1, 2, 3]), file: file, line: line)
        XCTAssertEqual(record.promotionAccess?.scope, .folder, file: file, line: line)
        XCTAssertEqual(try savedString(record.promotionParentResource), "volume:destination-folder", file: file, line: line)
    }

    func testSavedJournalWithoutPromotionKeepsItsFormat() throws {
        let record = try decodeSavedJournal(#"""
            RAMNOTES-JOURNAL 2
            {"baseRevision":{"fingerprint":"base-fingerprint","modifiedAt":721692800},"collectionToken":{"rawValue":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"},"createdAt":721692923,"editRevision":{"rawValue":9},"folderIdentity":"volume:folder","id":"99999999-8888-4777-8666-555555555555","noteID":{"rawValue":"11111111-2222-4333-8444-555555555555"},"originalResourceIdentity":"volume:original","originalURL":"file:\/\/\/Users\/sample\/Notes\/original.txt","reason":"saveFailure","trackingRemoved":true}
            9a7e41a5930354a0087dfca479acafdb7f7d1afe2243ffff6208aac6b87998dc
            Unsaved text
            café 🌿
            """#)
        try assertOriginalEvidence(record)
        XCTAssertTrue(record.trackingRemoved)
        XCTAssertNil(record.promotionURL)
        XCTAssertNil(record.promotionAccess)
        XCTAssertNil(record.promotionParentResource)
        XCTAssertNil(record.promotionResource)
        XCTAssertNil(record.promotedNoteID)
    }

    func testSavedJournalWithReservedPromotionNameKeepsItsFormat() throws {
        let record = try decodeSavedJournal(#"""
            RAMNOTES-JOURNAL 2
            {"baseRevision":{"fingerprint":"base-fingerprint","modifiedAt":721692800},"collectionToken":{"rawValue":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"},"createdAt":721692923,"editRevision":{"rawValue":9},"folderIdentity":"volume:folder","id":"99999999-8888-4777-8666-555555555555","noteID":{"rawValue":"11111111-2222-4333-8444-555555555555"},"originalResourceIdentity":"volume:original","originalURL":"file:\/\/\/Users\/sample\/Notes\/original.txt","promotionAccess":{"bookmark":"AQID","scope":"folder","url":"file:\/\/\/Users\/sample\/Recovery\/"},"promotionParentResource":"volume:destination-folder","promotionURL":"file:\/\/\/Users\/sample\/Recovery\/recovered.txt","reason":"saveFailure","trackingRemoved":false}
            423d8bf09bd35d280696818db65b199d72f8ee45310c272b18d1a57882065eb2
            Unsaved text
            café 🌿
            """#)
        try assertOriginalEvidence(record)
        try assertReservedName(record)
        XCTAssertFalse(record.trackingRemoved)
        XCTAssertNil(record.promotionResource)
        XCTAssertNil(record.promotedNoteID)
    }

    func testSavedJournalWithCreatedPromotionFileKeepsItsFormat() throws {
        let record = try decodeSavedJournal(#"""
            RAMNOTES-JOURNAL 2
            {"baseRevision":{"fingerprint":"base-fingerprint","modifiedAt":721692800},"collectionToken":{"rawValue":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"},"createdAt":721692923,"editRevision":{"rawValue":9},"folderIdentity":"volume:folder","id":"99999999-8888-4777-8666-555555555555","noteID":{"rawValue":"11111111-2222-4333-8444-555555555555"},"originalResourceIdentity":"volume:original","originalURL":"file:\/\/\/Users\/sample\/Notes\/original.txt","promotionAccess":{"bookmark":"AQID","scope":"folder","url":"file:\/\/\/Users\/sample\/Recovery\/"},"promotionParentResource":"volume:destination-folder","promotionResource":"volume:created","promotionURL":"file:\/\/\/Users\/sample\/Recovery\/recovered.txt","reason":"saveFailure","trackingRemoved":false}
            7ea6e638088cd66c87f43369e81a9b89c56e4b8cb7bc0638a3c929004f38785f
            Unsaved text
            café 🌿
            """#)
        try assertOriginalEvidence(record)
        try assertReservedName(record)
        XCTAssertFalse(record.trackingRemoved)
        XCTAssertEqual(try savedString(record.promotionResource), "volume:created")
        XCTAssertNil(record.promotedNoteID)
    }

    func testSavedJournalWithRegisteredPromotionKeepsItsFormat() throws {
        let record = try decodeSavedJournal(#"""
            RAMNOTES-JOURNAL 2
            {"baseRevision":{"fingerprint":"base-fingerprint","modifiedAt":721692800},"collectionToken":{"rawValue":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"},"createdAt":721692923,"editRevision":{"rawValue":9},"folderIdentity":"volume:folder","id":"99999999-8888-4777-8666-555555555555","noteID":{"rawValue":"11111111-2222-4333-8444-555555555555"},"originalResourceIdentity":"volume:original","originalURL":"file:\/\/\/Users\/sample\/Notes\/original.txt","promotedNoteID":{"rawValue":"22222222-3333-4444-8555-666666666666"},"promotionAccess":{"bookmark":"AQID","scope":"folder","url":"file:\/\/\/Users\/sample\/Recovery\/"},"promotionParentResource":"volume:destination-folder","promotionResource":"volume:created","promotionURL":"file:\/\/\/Users\/sample\/Recovery\/recovered.txt","reason":"saveFailure","trackingRemoved":false}
            e63220668d8c66274994667b2fa5cae1ecf2d9d624c8e821f5f971938d3716b2
            Unsaved text
            café 🌿
            """#)
        try assertOriginalEvidence(record)
        try assertReservedName(record)
        XCTAssertFalse(record.trackingRemoved)
        XCTAssertEqual(try savedString(record.promotionResource), "volume:created")
        XCTAssertEqual(record.promotedNoteID?.rawValue.uuidString, "22222222-3333-4444-8555-666666666666")
    }

    func testSavedJournalWithRegisteredPromotionAndNoFileIDKeepsItsFormat() throws {
        let record = try decodeSavedJournal(#"""
            RAMNOTES-JOURNAL 2
            {"collectionToken":{"rawValue":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"},"createdAt":721692923,"editRevision":{"rawValue":9},"id":"99999999-8888-4777-8666-555555555555","noteID":{"rawValue":"11111111-2222-4333-8444-555555555555"},"originalURL":"file:\/\/\/Users\/sample\/Notes\/original.txt","promotedNoteID":{"rawValue":"22222222-3333-4444-8555-666666666666"},"promotionAccess":{"bookmark":"AQID","scope":"folder","url":"file:\/\/\/Users\/sample\/Recovery\/"},"promotionParentResource":"volume:destination-folder","promotionURL":"file:\/\/\/Users\/sample\/Recovery\/recovered.txt","reason":"saveFailure","trackingRemoved":false}
            6f1b672c8e3b7296a4409b32124a87c1b9c2717686ee183711fea4d5a2815295
            Unsaved text
            café 🌿
            """#)
        try assertReservedName(record)
        XCTAssertFalse(record.trackingRemoved)
        XCTAssertNil(record.baseRevision)
        XCTAssertNil(record.folderIdentity)
        XCTAssertNil(record.originalResourceIdentity)
        XCTAssertNil(record.promotionResource)
        XCTAssertEqual(record.promotedNoteID?.rawValue.uuidString, "22222222-3333-4444-8555-666666666666")
    }

    func testSavedJournalFromVolumeWithoutFileIDsKeepsItsFormat() throws {
        let record = try decodeSavedJournal(#"""
            RAMNOTES-JOURNAL 2
            {"collectionToken":{"rawValue":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"},"createdAt":721692923,"editRevision":{"rawValue":9},"folderIdentity":"path:\/Users\/sample\/Notes","id":"99999999-8888-4777-8666-555555555555","noteID":{"rawValue":"11111111-2222-4333-8444-555555555555"},"originalResourceIdentity":"no-file-id","originalURL":"file:\/\/\/Users\/sample\/Notes\/original.txt","promotedNoteID":{"rawValue":"22222222-3333-4444-8555-666666666666"},"promotionAccess":{"bookmark":"AQID","scope":"folder","url":"file:\/\/\/Users\/sample\/Recovery\/"},"promotionParentResource":"path:\/Users\/sample\/Recovery","promotionResource":"no-file-id","promotionURL":"file:\/\/\/Users\/sample\/Recovery\/recovered.txt","reason":"saveFailure","trackingRemoved":false}
            61c9bbf877ef970b57d29e12ba75ab90ff2cc6fae48c23e26d8fd11331235c67
            Unsaved text
            café 🌿
            """#)
        XCTAssertEqual(try savedString(record.folderIdentity), "path:/Users/sample/Notes")
        XCTAssertEqual(try savedString(record.originalResourceIdentity), "no-file-id")
        XCTAssertEqual(try savedString(record.promotionParentResource), "path:/Users/sample/Recovery")
        XCTAssertEqual(try savedString(record.promotionResource), "no-file-id")
    }

    func testSavedJournalWithUnknownResourceTextKeepsItsFormat() throws {
        let record = try decodeSavedJournal(#"""
            RAMNOTES-JOURNAL 2
            {"collectionToken":{"rawValue":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"},"createdAt":721692923,"editRevision":{"rawValue":9},"folderIdentity":"","id":"99999999-8888-4777-8666-555555555555","noteID":{"rawValue":"11111111-2222-4333-8444-555555555555"},"originalResourceIdentity":"file-resource-1","originalURL":"file:\/\/\/Users\/sample\/Notes\/original.txt","promotedNoteID":{"rawValue":"22222222-3333-4444-8555-666666666666"},"promotionAccess":{"bookmark":"AQID","scope":"folder","url":"file:\/\/\/Users\/sample\/Recovery\/"},"promotionParentResource":"folder-resource-1","promotionResource":"","promotionURL":"file:\/\/\/Users\/sample\/Recovery\/recovered.txt","reason":"saveFailure","trackingRemoved":false}
            eb3ad75fdae2e7fb82182432d5b8a8c5876764d0ddcbaef6cacb7750d296f888
            Unsaved text
            café 🌿
            """#)
        XCTAssertEqual(try savedString(record.folderIdentity), "")
        XCTAssertEqual(try savedString(record.originalResourceIdentity), "file-resource-1")
        XCTAssertEqual(try savedString(record.promotionParentResource), "folder-resource-1")
        XCTAssertEqual(try savedString(record.promotionResource), "")
    }
}
