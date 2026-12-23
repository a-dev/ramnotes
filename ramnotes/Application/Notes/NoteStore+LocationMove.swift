import ramnotesDomain
import Foundation
import os


private extension LocationOperation {
    var domainState: LocationOperationState {
        LocationOperationState(noteID: noteID, sourceID: source.id, sourceResource: source.resource,
            expectedFileRevision: expectedFileRevision,
            destinationParentResource: destinationParentResource, destinationName: destinationName,
            stage: stage, destinationResource: destinationResource)
    }

    func validateForExecution() throws {
        do { try domainState.validateForExecution() }
        catch { throw NoteOperationError.inputOutput(LocalizedStringResource("The interrupted location operation lacks verified identity or revision evidence. Its record was preserved for review.", comment: "Error when an unfinished move cannot be proven safe to resume")) }
    }

    mutating func transition(_ change: (inout LocationOperationState) throws -> Void) throws {
        var state = domainState
        do { try change(&state) }
        catch LocationOperationState.Failure.missingEvidence {
            throw NoteOperationError.inputOutput(LocalizedStringResource("The interrupted location operation lacks verified identity or revision evidence. Its record was preserved for review.", comment: "Error when an unfinished move cannot be proven safe to resume"))
        } catch { throw NoteOperationError.conflict }
        stage = state.stage
        destinationResource = state.destinationResource
    }
}

extension NoteStore {
    /// Captures direct children of the active default folder for one confirmation.
    /// Discovery also registers files added outside the app before Settings opened.
    func prepareFormatConversion(to format: NoteFileExtension, collectionToken token: CollectionToken) async throws -> PreparedFormatConversion? {
        try validate(token)
        guard let folder, let activeFolderIdentity else { return nil }
        guard try StorageFiles.resourceID(folder) == activeFolderIdentity else { throw NoteOperationError.staleCollection }
        // Reconciliation uses the same default-folder discovery and retains custom
        // registrations. A direct scan here would drop those identities.
        try await reconcile(collectionToken: token)
        try validate(token)
        guard self.folder == folder, self.activeFolderIdentity == activeFolderIdentity else { throw NoteOperationError.staleCollection }
        if let defaultAccessFailure { throw defaultAccessFailure }
        try verifyFolderReadable(folder)
        let notes = Array(records.values)
        var candidates: [PreparedFormatConversion.Candidate] = []
        for note in notes where note.availability == .available {
            let url = note.fileURL
            guard Self.sameDirectory(url.deletingLastPathComponent(), folder),
                  let sourceFormat = NoteFileExtension(urlPathExtension: url.pathExtension), sourceFormat != format,
                  note.fileRevision != nil,
                  let location = identities.identity(note.id), location.parentResource == activeFolderIdentity,
                  (try? LocationFiles.evidence(url)) == location.resource ?? LocationFiles.missingFileID else { continue }
            candidates.append(.init(id: note.id, name: url.lastPathComponent,
                locationRevision: location.revision))
        }
        return PreparedFormatConversion(format: format, folder: folder, folderResource: activeFolderIdentity,
            defaultDecision: identities.catalog.defaultDecision,
            collectionToken: token, candidates: candidates.sorted { $0.name < $1.name })
    }

    /// Reconciliation records an unreadable folder on the notes instead of throwing, so this
    /// scan is what makes preparation fail with the real error before anything is offered.
    private func verifyFolderReadable(_ folder: URL) throws {
        _ = try FolderScanner.candidates(in: folder) { try Task.checkCancellation() }
    }

    /// Each move retains its own durable checkpoint. A failed entry never stops its neighbors.
    func convertFormat(_ prepared: PreparedFormatConversion) throws -> FormatConversionResult {
        try validate(prepared.collectionToken)
        guard let folder, Self.sameDirectory(folder, prepared.folder),
              activeFolderIdentity == prepared.folderResource,
              identities.catalog.defaultDecision == prepared.defaultDecision,
              try StorageFiles.resourceID(folder) == prepared.folderResource else { throw NoteOperationError.staleCollection }
        var entries: [FormatConversionResult.Entry] = []
        for candidate in prepared.candidates {
            do {
                try Task.checkCancellation()
                guard let location = identities.identity(candidate.id),
                      StorageFiles.sameFile(URL(fileURLWithPath: location.path), folder.appendingPathComponent(candidate.name)),
                      location.revision == candidate.locationRevision,
                      location.parentResource == prepared.folderResource,
                      records[candidate.id]?.availability == .available,
                      !unfinishedLocationOperations().contains(where: { $0.noteID == candidate.id }),
                      let sourceFormat = NoteFileExtension(urlPathExtension: URL(fileURLWithPath: candidate.name).pathExtension),
                      sourceFormat != prepared.format else { throw NoteOperationError.conflict }
                // Pending edits move with the note, as in Move To. The save checks its
                // base revision, so a file changed outside RAMnotes still fails here.
                // An atomic save replaces the file and records its new resource, so a
                // save after preparation changes it. Read the saved location again.
                try flush(candidate.id)
                guard let saved = identities.identity(candidate.id), saved.path == location.path,
                      saved.parentResource == prepared.folderResource,
                      let note = records[candidate.id], note.availability == .available,
                      let revision = note.fileRevision else { throw NoteOperationError.conflict }
                try verifyLocationSource(saved, revision: revision)
                let source = URL(fileURLWithPath: saved.path)
                // Read with the same codec as ordinary note opening; a changed or
                // invalid UTF-8 file must not be renamed based on an old snapshot.
                guard try StorageFiles.read(source).revision == revision else { throw NoteOperationError.conflict }
                let stem = String(candidate.name.dropLast(sourceFormat.suffix.count))
                let destination = folder.appendingPathComponent(stem + prepared.format.suffix)
                guard !StorageFiles.exists(destination) else { throw NoteOperationError.destinationOccupied }
                let moved = moveNote(candidate.id, to: destination, collectionToken: prepared.collectionToken,
                    locationRevision: saved.revision,
                    editRevision: session.completions[candidate.id]?.revision ?? EditRevision(rawValue: 0))
                switch moved.outcome {
                case .moved: entries.append(.init(name: candidate.name, outcome: .converted))
                // The move found nothing to do: the file already has the target name, or
                // the destination resolves to the same resource under another name.
                case .unchanged:
                    let alreadyNamed = destination.lastPathComponent == candidate.name
                    entries.append(.init(name: candidate.name, outcome: alreadyNamed ? .converted : .conflict))
                case .failed(.destinationOccupied): entries.append(.init(name: candidate.name, outcome: .conflict))
                case let .failed(error): entries.append(.init(name: candidate.name, outcome: .failed(error)))
                case .interrupted: entries.append(.init(name: candidate.name, outcome: .failed(moved.error ?? .locationOperationPending)))
                }
            } catch {
                let failure = NoteFailureMapping.operationError(error)
                entries.append(.init(name: candidate.name,
                    outcome: failure == .destinationOccupied ? .conflict : .failed(failure)))
            }
        }
        return FormatConversionResult(entries: entries)
    }

    /// Runs as one storage transaction. First the caller ends composition, flushes the
    /// editor under its own lock, and then passes the edit revision. A note without an editor passes nil:
    /// its unsaved edits are only here, and the flush below saves them.
    func moveNote(_ id: NoteID, to destination: URL, collectionToken token: CollectionToken,
                  locationRevision: LocationRevision, editRevision: EditRevision?) -> NoteMoveResult {
        let fallback = identities.identity(id) ?? NoteLocationRecord(id: id, resource: nil, path: destination.path)
        var intent: LocationOperation?
        var filesystemWorkStarted = false
        do {
            try validate(token)
            guard identities.identity(id)?.revision == locationRevision else { throw NoteOperationError.staleLocation }
            try requireNoLocationOperation(id)
            try Task.checkCancellation()
            try flush(id)
            let flushed = session.completions[id]?.revision ?? EditRevision(rawValue: 0)
            guard editRevision == nil || editRevision == flushed,
                  let note = records[id], note.availability == .available,
                  let source = identities.identity(id), source.revision == locationRevision else { throw NoteOperationError.conflict }
            guard NoteFilename.permits(destination.lastPathComponent, renaming: URL(fileURLWithPath: source.path).lastPathComponent) else {
                throw NoteOperationError.invalidFilename
            }
            // Default-folder batches retain folder grants; a Save panel grants only its selected file.
            let parent: FolderLease
            let destinationAccess: NoteAccessDescriptor
            if let folder = try? folderAccess.acquire(destination.deletingLastPathComponent()) {
                parent = folder
                destinationAccess = try folderAccess.descriptor(for: folder)
            } else {
                parent = try folderAccess.acquireDestinationFile(destination)
                // macOS cannot bookmark a file until it exists. Keep the live Save panel
                // grant through creation, then checkpoint its bookmark before source removal.
                destinationAccess = NoteAccessDescriptor(url: parent.url, bookmark: nil, scope: .file)
            }
            let target = destination.standardizedFileURL
            let parentURL = target.deletingLastPathComponent()
            let origin = URL(fileURLWithPath: source.path)
            try verifyLocationSource(source, revision: note.fileRevision)
            let sameResource = LocationFiles.isSameFile(origin, target)
            if sameResource && origin.lastPathComponent == target.lastPathComponent && Self.sameDirectory(origin.deletingLastPathComponent(), parentURL) {
                return NoteMoveResult(noteID: id, location: source.applicationLocation, outcome: .unchanged)
            }
            if StorageFiles.exists(target), !sameResource { throw NoteOperationError.destinationOccupied }
            // The same file under another folder entry is a hard link, not a rename.
            if sameResource, !Self.sameDirectory(origin.deletingLastPathComponent(), parentURL) {
                throw NoteOperationError.destinationOccupied
            }
            let parentResource = try StorageFiles.resourceID(parentURL)
            // The path of a missing file still belongs to its note. The catalog cannot hold two notes there.
            guard !isLocationTaken(target, parentResource: parentResource, except: id) else { throw NoteOperationError.destinationOccupied }
            // File-only moves copy first so the source survives until a destination
            // bookmark is durable, including a crash immediately after creation.
            // A copy cannot change the letter case of a name, so that is always a rename.
            let crossVolume = try !sameResource && (destinationAccess.scope == .file || StorageFiles.volume(origin) != StorageFiles.volume(parentURL))
            var evidence = source
            evidence.resource = source.resource ?? LocationFiles.missingFileID
            var operation = LocationOperation(id: UUID(), noteID: id, source: evidence,
                destination: destinationAccess, expectedEditRevision: flushed, stage: .prepared,
                expectedFileRevision: note.fileRevision, destinationParentResource: parentResource,
                crossVolume: crossVolume, destinationName: target.lastPathComponent)
            try persistLocationOperation(operation)
            intent = operation
            try fault(.movePrepared)
            try Task.checkCancellation()
            filesystemWorkStarted = true
            try performLocationOperation(&operation, parent: parent)
            return NoteMoveResult(noteID: id, location: (identities.identity(id)!).applicationLocation, outcome: .moved)
        } catch {
            let failure: NoteOperationError = error is CancellationError ? .cancelled : NoteFailureMapping.operationError(error)
            Log.move.error("move failed note=\(id.rawValue, privacy: .public) error=\(error.localizedDescription, privacy: .private)")
            if var intent {
                if error is CancellationError, !filesystemWorkStarted,
                   identities.catalog.operations[intent.id]?.stage == .prepared,
                   (try? verifyLocationSource(intent.source, revision: intent.expectedFileRevision)) != nil {
                    if (try? intent.transition { try $0.abandonPrepared() }) != nil,
                       (try? persistLocationOperation(intent)) != nil {
                        return NoteMoveResult(noteID: id, location: intent.source.applicationLocation, outcome: .failed(.cancelled))
                    }
                }
                // The name is taken, or the volume refused it. Nothing was created or moved.
                if failure == .destinationOccupied || failure == .invalidFilename,
                   identities.catalog.operations[intent.id]?.stage == .prepared,
                   (try? verifyLocationSource(intent.source, revision: intent.expectedFileRevision)) != nil {
                    if (try? intent.transition { try $0.abandonPrepared() }) != nil,
                       (try? persistLocationOperation(intent)) != nil {
                        return NoteMoveResult(noteID: id, location: intent.source.applicationLocation, outcome: .failed(failure))
                    }
                }
                // The source may have moved already. Report an interruption, not an untouched source.
                return NoteMoveResult(noteID: id, location: (identities.identity(id) ?? fallback).applicationLocation, outcome: .interrupted(intent.id), error: failure)
            }
            return NoteMoveResult(noteID: id, location: fallback.applicationLocation, outcome: .failed(failure))
        }
    }

    /// True when another note is registered at this path, or an unfinished move of another note ends there.
    func isLocationTaken(_ target: URL, parentResource: String, except id: NoteID) -> Bool {
        let folder = target.deletingLastPathComponent(), name = target.lastPathComponent
        let caseSensitive = (try? folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
        func matches(_ other: String) -> Bool {
            caseSensitive ? other == name : other.compare(name, options: .caseInsensitive) == .orderedSame
        }
        return identities.mapping.contains {
            let url = URL(fileURLWithPath: $0.path)
            return $0.id != id && matches(url.lastPathComponent)
                && ($0.parentResource == parentResource || url.deletingLastPathComponent().path == folder.path)
        } || unfinishedLocationOperations().contains {
            $0.noteID != id && $0.destinationParentResource == parentResource && $0.destinationName.map(matches) == true
        }
    }

    func requireNoLocationOperation(_ id: NoteID) throws {
        guard !unfinishedLocationOperations().contains(where: { $0.noteID == id }) else {
            throw NoteOperationError.locationOperationPending
        }
    }

    func unfinishedLocationOperations() -> [LocationOperation] {
        identities.catalog.operations.values.filter { $0.stage != .complete }
    }

    private func persistLocationOperation(_ operation: LocationOperation, location: NoteLocationRecord? = nil) throws {
        try checkpointDiskCatalog { catalog in
            if let location {
                try vacate(location, in: &catalog)
                catalog.notes[location.id] = location
            }
            catalog.operations[operation.id] = operation
        }
    }

    /// The file at this path is the moved note's own, so another registration there is out of date. It must
    /// not stop the commit: the source is already gone. A second registration of the same file, or a missing
    /// default-folder note, leaves the list, and reconcile moves its unsaved text to a recovery note.
    /// A custom-path note stays listed as unavailable without its parent identity, so the user can locate or remove it.
    private func vacate(_ location: NoteLocationRecord, in catalog: inout CollectionCatalog) throws {
        let unfinished = Set(unfinishedLocationOperations().map(\.noteID))
        let defaultFolder = folder ?? catalog.defaultFolder?.url ?? folderAccess.defaultURL
        let inDefault = Self.sameDirectory(URL(fileURLWithPath: location.path).deletingLastPathComponent(), defaultFolder)
        let target = URL(fileURLWithPath: location.path)
        // Another spelling of the path can lead to the same file.
        func holds(_ other: NoteLocationRecord) -> Bool {
            let url = URL(fileURLWithPath: other.path)
            return other.parentResource == location.parentResource && (other.path == location.path
                || url.lastPathComponent.compare(target.lastPathComponent, options: .caseInsensitive) == .orderedSame
                && LocationFiles.isSameFile(url, target))
        }
        var dropped: Set<NoteID> = []
        for (id, other) in catalog.notes where id != location.id && holds(other) {
            if !unfinished.contains(id), inDefault || (other.resource != nil && other.resource == location.resource) { dropped.insert(id) }
            else { catalog.notes[id]?.parentResource = nil }
        }
        guard !dropped.isEmpty else { return }
        // Replay cannot place the journal of an unregistered custom-path note. Keep it as detached text.
        for id in dropped where !inDefault && pending[id] == nil {
            if let journal = recovery.active(id) { try detachJournal(journal) }
        }
        catalog = catalog.forgetting(dropped, keepingNoticesOf: dropped)
        externalEvent(collectionToken: collectionToken)
    }

    func verifyLocationSource(_ source: NoteLocationRecord, revision: FileRevision?) throws {
        try LocationFiles.verifySource(source, revision: revision, at: URL(fileURLWithPath: source.path))
    }

    /// Keeps both access scopes open from the copy through the presenter update.
    /// `retrying`: the user asked for this attempt, which accepts evidence that a resume cannot.
    private func performLocationOperation(_ operation: inout LocationOperation, parent: FolderLease, retrying: Bool = false) throws {
        try operation.validateForExecution()
        let (stage, opID, noteID) = (String(describing: operation.stage), operation.id.uuidString, operation.noteID.rawValue)
        Log.move.notice("move stage=\(stage, privacy: .public) op=\(opID, privacy: .public) note=\(noteID, privacy: .public)")
        let parentURL = operation.destination.scope == .file ? parent.url.deletingLastPathComponent() : parent.url
        guard let name = operation.destinationName,
              try StorageFiles.resourceID(parentURL) == operation.destinationParentResource else { throw NoteOperationError.unavailable }
        guard operation.stage != .prepared || NoteFilename.canCreate(name) else { throw NoteOperationError.invalidFilename }
        let source = URL(fileURLWithPath: operation.source.path)
        let target = parentURL.appendingPathComponent(name)
        // FAT and ExFAT have no exclusive rename. Copy exclusively instead, also for an operation saved as a rename.
        if operation.stage == .prepared, !operation.crossVolume, !StorageFiles.isMissing(source),
           !LocationFiles.isCaseRename(source, target), try !StorageFiles.volumeSupportsExclusiveRename(parentURL) {
            operation.crossVolume = true
        }
        if operation.stage == .prepared || operation.stage == .destinationVerified {
            try LocationFiles.coordinate(source: source, target: target,
                presenter: fileObservers[operation.noteID] ?? observer) { from, to, coordinator in
                guard try StorageFiles.resourceID(to.deletingLastPathComponent()) == operation.destinationParentResource else { throw NoteOperationError.unavailable }
                if operation.stage == .prepared {
                    let resource = try LocationFiles.createDestination(operation, from: from, to: to, adoptingCopy: retrying,
                        coordinator: coordinator, fault: fault)
                    if operation.destination.scope == .file {
                        let file = try folderAccess.acquireFile(to)
                        operation.destination = try folderAccess.descriptor(for: file, scope: .file)
                    }
                    try operation.transition { try $0.verifyDestination(resource) }
                    try persistLocationOperation(operation)
                    try fault(.moveVerified)
                }
                if operation.stage == .destinationVerified {
                    try LocationFiles.removeSource(operation, from: from, to: to, retrying: retrying,
                        coordinator: coordinator,
                        syncParentDirectory: operation.source.access != nil ||
                            Self.sameDirectory(source.deletingLastPathComponent(), folderAccess.defaultURL) ||
                            lease.map { Self.sameDirectory(source.deletingLastPathComponent(), $0.url) } == true,
                        fault: fault)
                    try operation.transition { try $0.advance(to: .sourceRemoved) }
                    try persistLocationOperation(operation)
                    try fault(.moveSourceRemoved)
                }
            }
        }
        try LocationFiles.verifyDestination(operation, at: target, retrying: retrying)
        let file = try folderAccess.acquireFile(target)
        var location = operation.source
        location.path = target.path
        location.resource = try StorageFiles.fileResourceID(target)
        location.parentResource = operation.destinationParentResource
        // The file grant is enough. A folder grant marks a legacy registration that still needs migration.
        location.access = nil
        location.fileAccess = try folderAccess.descriptor(for: file, scope: .file)
        location.availability = .available
        location.revision = operation.source.revision.advanced()
        try fault(.moveCatalog)
        try operation.transition { try $0.advance(to: .catalogCommitted) }
        try persistLocationOperation(operation, location: location)
        try completeCommittedMove(&operation, leases: [parent, file])
    }

    /// The catalog already holds the new location, so the file is an ordinary note file. An outside edit, a
    /// deletion, or a lost disk cannot stop this last step.
    private func completeCommittedMove(_ operation: inout LocationOperation, leases: [FolderLease] = []) throws {
        guard let location = identities.identity(operation.noteID) else { throw NoteOperationError.unavailable }
        let target = URL(fileURLWithPath: location.path)
        // The user can keep typing after an interrupted move unlocks the UI.
        // Move the journal and the latest pending edit to the new location.
        // Write a deferred journal first, because `persistJournal` below replaces it.
        flushDeferredJournal(location.id)
        if let prior = recovery.load().records.first(where: { $0.noteID == location.id && !$0.trackingRemoved }) {
            let rebound = prior.moved(to: target, folderIdentity: location.parentResource, resourceIdentity: location.resource)
            try persistJournal(rebound)
            // An unreplayed draft from an earlier session is not the history of new edits.
            if session.journalRecords[location.id]?.id == prior.id { session.journalRecords[location.id] = rebound }
        }
        if let edit = pending[location.id] {
            pending[location.id] = EditSnapshot(id: edit.id, collectionToken: collectionToken, revision: edit.revision,
                baseRevision: edit.baseRevision, text: edit.text, locationRevision: location.revision)
        }
        if !leases.isEmpty { accessLeases[location.id] = leases }
        if folder != nil {
            var note = snapshot(id: location.id, url: target, collectionToken: collectionToken)
            note.editRevision = session.completions[location.id]?.revision ?? operation.expectedEditRevision
            // The move can change the date, for example on FAT. The same bytes are not an outside edit.
            if note.fileRevision?.fingerprint == operation.expectedFileRevision?.fingerprint { note.fileObservation = .ownWrite }
            records[location.id] = note
            session.knownLocations[location.id] = target
            bodyCache[operation.source.path] = nil
            startObserving()
            emit(.changed(note))
        }
        try fault(.moveComplete)
        try operation.transition { try $0.advance(to: .complete) }
        try persistLocationOperation(operation)
        if let edit = pending[location.id] { schedule(edit, delay: timing.saveDebounce) }
    }

    /// Runs before discovery, so a renamed original never gets a second NoteID.
    /// Unverified copies stay visible as interrupted moves. Matching text never allows cleanup.
    func reconcileLocationOperations() -> [LocalizedStringResource] {
        var diagnostics: [LocalizedStringResource] = []
        for var operation in unfinishedLocationOperations() {
            do {
                try resume(&operation, retrying: false)
            } catch {
                let id = operation.id.uuidString, reason = error.localizedDescription
                Log.move.error("resume failed op=\(id, privacy: .public) note=\(operation.noteID.rawValue, privacy: .public) stage=\(String(describing: operation.stage), privacy: .public) error=\(reason, privacy: .private)")
                diagnostics.append(LocalizedStringResource("Location operation \(id) needs retry or review: \(reason)", comment: "Value 1 is an operation ID, value 2 is the system error"))
            }
        }
        return diagnostics
    }

    private func resume(_ operation: inout LocationOperation, retrying: Bool) throws {
        if operation.stage == .catalogCommitted { return try completeCommittedMove(&operation) }
        let parent = try restoreAccess(for: &operation, retrying: retrying)
        try performLocationOperation(&operation, parent: parent, retrying: retrying)
    }

    /// Restores the grants of both files and returns the destination grant. After a restart, nothing else
    /// restores the source of an unfinished move.
    private func restoreAccess(for operation: inout LocationOperation, retrying: Bool) throws -> FolderLease {
        var retained = accessLeases[operation.noteID] ?? []
        // Each retry gets new grants. They replace the grants of the last retry.
        func retain(_ lease: FolderLease) {
            retained.removeAll { $0.url.path == lease.url.path }
            retained.append(lease)
            accessLeases[operation.noteID] = retained
        }
        if operation.stage == .prepared || operation.stage == .destinationVerified {
            var failure: Error?
            for access in [operation.source.access, operation.source.fileAccess].compactMap({ $0 }) {
                do { retain(try folderAccess.restore(access).0) }
                catch { failure = failure ?? error }
            }
            // The bookmark of a file that this move already removed cannot resolve, and that is no failure.
            let source = URL(fileURLWithPath: operation.source.path)
            if let failure, !LocationFiles.isReadable(source), !LocationFiles.isSourceMissing(operation.source, at: source) { throw failure }
        }
        let parent: FolderLease
        do { (parent, operation.destination) = try folderAccess.restore(operation.destination) }
        catch {
            // The bookmark of a deleted copy cannot resolve. The Save panel granted the same path again.
            guard retrying, operation.destination.scope == .file,
                  let selected = try? folderAccess.acquireDestinationFile(operation.destination.url) else { throw error }
            parent = selected
        }
        retain(parent)
        return parent
    }

    /// A copy without its checkpoint, or a source that must stay, waits here for the user.
    func retryLocationOperation(_ operationID: UUID) throws -> NoteMoveResult {
        try resumeLocationOperation(operationID, retrying: true)
    }

    func resumeLocationOperation(_ operationID: UUID, retrying: Bool) throws -> NoteMoveResult {
        guard var operation = identities.catalog.operations[operationID] else { throw NoteOperationError.unavailable }
        if operation.stage == .complete {
            // A reconcile can finish the move while the user chooses Retry. An abandoned move has no destination.
            guard operation.destinationResource != nil, let current = identities.identity(operation.noteID) else { throw NoteOperationError.unavailable }
            return NoteMoveResult(noteID: operation.noteID, location: current.applicationLocation, outcome: .moved)
        }
        do {
            try resume(&operation, retrying: retrying)
            return NoteMoveResult(noteID: operation.noteID, location: (identities.identity(operation.noteID)!).applicationLocation, outcome: .moved)
        } catch {
            Log.move.error("retry failed op=\(operationID.uuidString, privacy: .public) note=\(operation.noteID.rawValue, privacy: .public) error=\(error.localizedDescription, privacy: .private)")
            let failure = NoteFailureMapping.operationError(error)
            let location = (identities.identity(operation.noteID) ?? operation.source).applicationLocation
            let destination = operation.destination.url
            let folder = operation.destination.scope == .file ? destination.deletingLastPathComponent() : destination
            if retrying, failure == .conflict || failure == .destinationOccupied || failure == .invalidFilename || StorageFiles.isFolderMissing(folder),
               releaseSource(operationID) {
                return NoteMoveResult(noteID: operation.noteID, location: location, outcome: .failed(failure))
            }
            return NoteMoveResult(noteID: operation.noteID, location: location, outcome: .interrupted(operationID), error: failure)
        }
    }

    /// True when the file at the registered path is the note's own. A finished move of another note can take
    /// the path of a missing note, which then has no parent identity. A file grant can also come without one.
    func holdsOwnFile(_ location: NoteLocationRecord) -> Bool {
        let url = URL(fileURLWithPath: location.path)
        guard (try? StorageFiles.supported(url)) == true else { return false }
        return location.parentResource != nil || location.resource != nil
            && (try? StorageFiles.fileResourceID(url)) == location.resource
            && !identities.mapping.contains { $0.id != location.id && $0.path == location.path }
    }

    /// Finishes or ends the unfinished move of a note that the user removes, because the operation is the
    /// only record of where the file went. Throws while Retry can still settle the move. A move with a lost
    /// disk or folder can never settle, so it is forgotten with the note, and every file stays.
    func settleMoveBeforeRemoval(_ id: NoteID) throws {
        guard let operation = unfinishedLocationOperations().first(where: { $0.noteID == id }) else { return }
        func isOriginalInPlace() -> Bool { identities.identity(id).map(holdsOwnFile) == true }
        // With the original in place, finishing the move would delete it. That needs an explicit Retry.
        guard !isOriginalInPlace() else { throw NoteOperationError.locationOperationPending }
        _ = try? resumeLocationOperation(operation.id, retrying: true)
        // The attempt can mount an ejected disk, so look for the file again.
        if let left = identities.catalog.operations[operation.id], left.stage != .complete {
            guard !isOriginalInPlace(), !canSettle(left) else { throw NoteOperationError.locationOperationPending }
        } else if isOriginalInPlace() { throw NoteOperationError.originalNotMissing }
    }

    private func canSettle(_ operation: LocationOperation) -> Bool {
        guard (try? operation.validateForExecution()) != nil, let name = operation.destinationName else { return false }
        let folder: URL
        if operation.destination.scope == .file { folder = operation.destination.url.deletingLastPathComponent() }
        else if let restored = try? folderAccess.restore(operation.destination) { folder = restored.0.url }
        else { return false }
        let needsSource = operation.stage == .prepared || operation.stage == .destinationVerified
        return (try? StorageFiles.resourceID(folder)) == operation.destinationParentResource
            && (try? StorageFiles.supported(folder.appendingPathComponent(name))) == true
            && (!needsSource || LocationFiles.isSourceMissing(operation.source, at: URL(fileURLWithPath: operation.source.path)))
    }

    /// Ends a move that can never finish, so the note does not stay locked. The note keeps its source, or
    /// becomes a missing note if the source is gone.
    /// A file at the destination stays: it can hold an outside edit, or belong to somebody else.
    private func releaseSource(_ operationID: UUID) -> Bool {
        guard var operation = identities.catalog.operations[operationID],
              operation.stage == .prepared || operation.stage == .destinationVerified else { return false }
        let source = URL(fileURLWithPath: operation.source.path)
        // A replaced file at the path of a copied source is an ordinary outside edit. After a rename,
        // only the file ID proves that the original did not move.
        let kept = (try? StorageFiles.supported(source)) == true
            && LocationFiles.isInRecordedFolder(operation.source, at: source)
            && (operation.crossVolume || (try? LocationFiles.evidence(source)) == operation.source.resource ?? LocationFiles.missingFileID)
        guard kept || LocationFiles.isSourceMissing(operation.source, at: source),
              (try? operation.transition { try $0.stage == .prepared ? $0.abandonPrepared() : $0.abandonCopy() }) != nil,
              (try? persistLocationOperation(operation)) != nil else { return false }
        if let edit = pending[operation.noteID] { schedule(edit, delay: timing.saveDebounce) }
        externalEvent(collectionToken: collectionToken)
        return true
    }
}
