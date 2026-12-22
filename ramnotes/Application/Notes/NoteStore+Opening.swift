import ramnotesDomain
import Foundation

struct FolderSelection: Sendable {
    let url: URL
    let collectionToken: CollectionToken
    let notes: [NoteSnapshot]
    let recoveryDiagnostics: [String]
}

extension NoteStore {
    var needsFolderSetup: Bool {
        identities.catalog.defaultFolder?.bookmark == nil
    }

    func hasLegacyNotes() throws -> Bool {
        try !FolderScanner.candidates(in: folderAccess.defaultURL, check: {}).isEmpty
    }

    /// Runs before any editors or collection observers are attached.
    func setUpNotesFolder(_ destination: URL?) throws -> FolderSelection {
        guard let destination else { throw NoteOperationError.cancelled }
        guard needsFolderSetup, folder == nil else { throw NoteOperationError.staleLocation }
        let grant = try folderAccess.acquire(destination)
        let descriptor = try folderAccess.descriptor(for: grant)
        guard descriptor.bookmark != nil else { throw NoteOperationError.permissionDenied }
        let legacy = folderAccess.defaultURL
        if identities.mapping.isEmpty, try FolderScanner.candidates(in: legacy, check: {}).isEmpty {
            try checkpointDiskCatalog { $0.defaultFolder = descriptor }
            return try openSelectedFolder()
        }

        // Restore pending edits before moving originals through the durable batch workflow.
        let previous = try openSelectedFolder()
        let result = try changeDefaultFolder(to: destination, moveExisting: true, from: previous.collectionToken)
        var diagnostics = previous.recoveryDiagnostics
        if let error = result.error { diagnostics.append(error.localizedDescription) }
        for entry in result.batch?.entries ?? [] where entry.state != .moved {
            diagnostics.append(entry.message ?? entry.sourceURL.path)
        }
        return FolderSelection(url: result.folder, collectionToken: result.collectionToken,
                               notes: Array(records.values), recoveryDiagnostics: diagnostics)
    }

    func currentFolder() -> (url: URL?, collectionToken: CollectionToken) { (folder, collectionToken) }

    func openSelectedFolder(progress: (@Sendable ([NoteSnapshot]) -> Void)? = nil) throws -> FolderSelection {
        guard folder == nil else { throw NoteOperationError.inputOutput(LocalizedStringResource("A notes folder is already active", comment: "Error when a notes folder is chosen while another is already open")) }
        try fault(.folderAccess)
        // A failed or cancelled open leaves no grants or failures behind. The next attempt restores its own.
        let prior = (leases: accessLeases, failures: accessFailures)
        var opened = false
        defer { if !opened { (accessLeases, accessFailures) = (prior.leases, prior.failures) } }
        let acquired: FolderLease?
        let selectedURL: URL
        var accessFailure: NoteOperationError?
        do {
            let restored = try folderAccess.restore()
            acquired = restored
            selectedURL = restored.url
        } catch {
            guard !identities.mapping.isEmpty else { throw error }
            acquired = nil
            accessFailure = NoteFailureMapping.operationError(error)
            selectedURL = try CatalogPersistence.load(at: folderAccess.selectionURL).defaultFolder?.url ?? folderAccess.defaultURL
        }
        let operationDiagnostics = reconcileLocationOperations()
        let token = CollectionToken()
        let identity = (try? StorageFiles.resourceID(selectedURL)) ?? identities.mapping.first {
            Self.sameDirectory(URL(fileURLWithPath: $0.path).deletingLastPathComponent(), selectedURL)
        }?.parentResource
        // Resolving a bookmark for each note would dominate a launch. The listing proves which notes did not move.
        let candidates = FolderScanner.Candidates.capture(selectedURL, failure: accessFailure)
        let custom = try customLocations(defaultURL: selectedURL, unchanged: candidates.unchangedIDs(previous: identities.mapping))
        let result = try scanner.run(selectedURL, identities: identities, cache: bodyCache, collectionToken: token,
                                     custom: custom, defaultFailure: accessFailure, prepared: candidates, check: { try Task.checkCancellation() })
        // Commit first: it clears the failure of a note that the scan found again.
        try commitIdentities(result.discovery)
        let notes = result.snapshots.map { note in
            var note = note
            note.accessFailure = accessFailures[note.id] ?? note.accessFailure
            return note
        }
        bodyCache = result.cache
        progress?(notes)
        try Task.checkCancellation()
        if let acquired {
            var catalog = try CatalogPersistence.load(at: folderAccess.selectionURL)
            try commitDefaultAccess(acquired, into: &catalog)
        }
        opened = true
        resetFolderState()
        lease = acquired
        defaultAccessFailure = accessFailure
        folder = selectedURL
        activeFolderIdentity = identity
        collectionToken = token
        records = Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0) })
        session.knownLocations = Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0.fileURL) })
        let diagnostics = operationDiagnostics.map { String(localized: $0) } + replayRecovery() + resumeDefaultFolderChanges()
        // Replay first: an unregistered note's journal can hold its only unsaved text.
        detachUnregisteredJournals()
        startObserving()
        return FolderSelection(url: selectedURL, collectionToken: token, notes: Array(records.values), recoveryDiagnostics: diagnostics)
    }

    func switchFolder(to requested: URL?, from token: CollectionToken) throws -> CollectionToken {
        guard let requested else { throw NoteOperationError.cancelled }
        return try switchFolder(to: requested, from: token)
    }

    /// Switches folders without moving files. Kept for older callers.
    /// A default-folder change keeps the collection token and all registered notes.
    func switchFolder(to requested: URL, from token: CollectionToken) throws -> CollectionToken {
        try validate(token)
        try Task.checkCancellation()
        try flush()
        let result = try changeDefaultFolder(to: requested, moveExisting: false, from: token)
        _ = replayRecovery()
        return result.collectionToken
    }


    /// Replaces `CollectionSession`, which drops every per-note record of the old folder.
    /// Keeps `pending` (empty after the flush), `preservedBuffers` (exports), `notices`
    /// (the app filters them by folder), and the recovery journals on disk.
    func resetFolderState() {
        flushDeferredJournals()
        session.cancelSaves()
        session = CollectionSession()
        clearStatuses()
        records.removeAll()
    }

    /// Retained buffers for the current folder only. Exports from an earlier folder stay
    /// available through `retainedBuffer(_:)`, but never fill editors in the new folder.
    func retainedEdits() -> [NoteID: EditSnapshot] {
        preservedBuffers.merging(pending) { _, pending in pending }.filter { $0.value.collectionToken == collectionToken }
    }

    /// Unsaved text that a new editor continues: every pending edit, and an exported buffer only if `known`
    /// still holds it, because Export releases the note.
    func restorableEdits(known: Set<NoteID>) -> [NoteID: EditSnapshot] {
        retainedEdits().filter { pending[$0.key] != nil || known.contains($0.key) }
    }

    func retainedRecovery() -> (edits: [RetainedEditSummary], diagnostics: [String]) {
        let loaded = recovery.load()
        return (loaded.records.map { record in
            var edit = RetainedEditSummary(record)
            if edit.custody == .waiting, session.journalRecords[record.noteID]?.id == record.id { edit.custody = .live }
            return edit
        }, loaded.diagnostics)
    }
}
