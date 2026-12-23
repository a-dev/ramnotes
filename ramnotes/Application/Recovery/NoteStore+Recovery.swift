import ramnotesDomain
import Foundation
import os

/// Serialized application recovery workflow. Every journal and catalog checkpoint
/// stays synchronous on NoteStore, including the checkpoints around file creation.
extension NoteStore {
#if DEBUG
    /// Writes a recovery link between two registered notes and emits `.notice`, as a real
    /// promotion does. The DEBUG layout fixture uses it so the store holds the notice it shows.
    func seedRecoveryNoticeForFixture(original: NoteSnapshot, recovery: NoteSnapshot) throws {
        let notice = RecoveryNotice(originalURL: original.fileURL, recoveryURL: recovery.fileURL,
                                    originalMissing: false, recoveryNoteID: recovery.id, sourceNoteID: original.id)
        try checkpointMemoryCatalog { $0.recoveryLinks[UUID()] = notice }
        notices.append(notice)
        emit(.notice(notice))
    }
#endif

    /// Detaches the live buffer without writing to the observed Trash resource.
    /// Returning acknowledges durable retention of this exact revision and text, so it also
    /// releases the pending edit and the composition.
    func retainForExternalTrash(_ edit: EditSnapshot) throws {
        try validate(edit.collectionToken)
        guard let identity = identities.identity(edit.id), identity.revision == edit.locationRevision else {
            throw NoteOperationError.staleLocation
        }
        guard identity.availability == .trashed else {
            // Put Back won the race. The text belongs to the live note again.
            if case let .failed(_, error, journaled: false) = submit(edit) { throw error }
            return
        }
        // Reconcile can have moved this exact text to a recovery note already.
        if let completed = session.completions[edit.id], completed.revision == edit.revision,
           case let .recovered(summary) = completed.result, summary.text.hasSameBytes(as: edit.text) {
            session.writing.remove(edit.id)
            return
        }
        try detachJournal(RecoveryPolicy.journal(for: edit, url: URL(fileURLWithPath: identity.path), prior: nil,
            folderIdentity: identity.parentResource ?? activeFolderIdentity,
            resourceIdentity: knownResourceIdentity(edit.id), now: clock.now()))
        session.journalRecords[edit.id] = nil
        session.writing.remove(edit.id)
        session.saveTasks[edit.id]?.cancel()
        pending[edit.id] = nil
        preservedBuffers[edit.id] = nil
        clearStatus(edit.id)
    }

    /// The edit lives on in a recovery note. Its journal record goes even if journal removal fails.
    func finishRecovered(_ edit: EditSnapshot, summary: RetainedEditSummary) {
        edits.completeRecovered(edit, summary: summary, session: &session)
        // An editor opened later must start above this revision, or the store refuses its text.
        if var note = records[edit.id], note.editRevision < edit.revision,
           identities.identity(edit.id)?.availability == .available {
            note.editRevision = edit.revision
            note.fileObservation = nil
            records[edit.id] = note
            emit(.changed(note))
        }
        try? removeJournal(edit.id, through: edit.revision)
        session.journalRecords[edit.id] = nil
    }

    func promote(_ edit: EditSnapshot, original: URL, missing: Bool) -> SaveResult {
        Log.recovery.notice("promote to recovery note=\(edit.id.rawValue, privacy: .public) missing=\(missing) path=\(original.path, privacy: .private)")
        do {
            if var completed = session.journalRecords[edit.id],
               let link = RecoveryPolicy.completedPromotion(completed, for: edit, links: identities.catalog.recoveryLinks) {
                completed.promotedNoteID = link.recoveryNoteID
                completed.promotionURL = link.recoveryURL
                finishRecovered(edit, summary: RetainedEditSummary(completed))
                setStatus(edit.id, .recoverable(edit.revision, link.recoveryURL))
                publishPromotion(link, of: edit.id)
                return .recovered(RetainedEditSummary(completed))
            }
            if let updated = updateConflictRecovery(edit, missing: missing) { return updated }
            guard let folder, defaultAccessFailure == nil else { throw NoteOperationError.unavailable }
            guard try StorageFiles.resourceID(folder) == activeFolderIdentity else { throw NoteOperationError.unavailable }
            let retainedDefault = lease
            defer { withExtendedLifetime(retainedDefault) {} }
            let prior = session.journalRecords[edit.id] ?? journal(for: edit, url: original)
            var record = RecoveryPolicy.promotion(for: edit, original: original, missing: missing,
                prior: prior, collectionToken: collectionToken, folderIdentity: activeFolderIdentity,
                resourceIdentity: knownResourceIdentity(edit.id))
            // Save a reserved name before writing the recovery file.
            // If that file already exists, verify it. Never overwrite it.
            var promotionLease: FolderLease?
            if let access = record.promotionAccess {
                let restored = try folderAccess.restore(access).0
                promotionLease = restored
                guard try StorageFiles.resourceID(restored.url) == record.promotionParentResource else { throw NoteOperationError.unavailable }
                if let reserved = record.promotionURL {
                    record.promotionURL = restored.url.appendingPathComponent(reserved.lastPathComponent)
                }
            }
            defer { withExtendedLifetime(promotionLease) {} }
            if let reserved = record.promotionURL, record.promotionResource == nil,
               !StorageFiles.exists(reserved),
               (try? StorageFiles.resourceID(reserved.deletingLastPathComponent())) == record.promotionParentResource,
               !Self.sameDirectory(reserved.deletingLastPathComponent(), folder) {
                record.promotionURL = nil
            }
            if record.promotionURL == nil {
                let sourceExtension = NoteFileExtension(urlPathExtension: record.originalURL.pathExtension) ?? .defaultForNewNotes
                var candidate = folder.appendingPathComponent(filenameGenerator.next(fileExtension: sourceExtension))
                for _ in 0..<10_000 {
                    if !StorageFiles.exists(candidate) { break }
                    candidate = folder.appendingPathComponent(filenameGenerator.next(fileExtension: sourceExtension))
                }
                guard !StorageFiles.exists(candidate) else { throw NoteOperationError.destinationOccupied }
                record.promotionURL = candidate
                record.promotionAccess = try lease.map { try folderAccess.descriptor(for: $0) }
                record.promotionParentResource = activeFolderIdentity
            }
            session.journalRecords[edit.id] = record
            try persistJournal(record)
            try fault(.promotion)
            guard let promoted = record.promotionURL else { throw NoteOperationError.unavailable }
            record.promotionResource = try RecoveryFiles.createOrVerify(record)
            session.journalRecords[edit.id] = record
            try persistJournal(record)
            try fault(.promotionCreated)
            // Register the one known file. Don't rescan the folder for each conflicted note.
            let note = try adopt(promoted)
            record.promotedNoteID = note.id
            // Save completion before cleanup. Every retry uses the same promotion ID.
            try persistJournal(record)
            let notice = RecoveryNotice(originalURL: original, recoveryURL: promoted, originalMissing: missing,
                                        recoveryNoteID: note.id, sourceNoteID: edit.id)
            try checkpointMemoryCatalog { catalog in
                catalog.recoveryLinks[record.id] = notice
                if catalog.notes[note.id]?.fileAccess == nil { catalog.notes[note.id]?.access = record.promotionAccess }
            }
            accessLeases[note.id] = [promotionLease ?? retainedDefault].compactMap { $0 }
            startObserving()
            try fault(.promotionCatalog)
            setStatus(edit.id, .recoverable(edit.revision, promoted))
            finishRecovered(edit, summary: RetainedEditSummary(record))
            publishPromotion(notice, of: edit.id)
            session.conflictRecoveries[edit.id] = missing ? nil : ConflictRecovery(record: record,
                baseRevision: edit.baseRevision, sourceRevision: edit.revision,
                recoveryNoteID: note.id, recoveryRevision: note.editRevision,
                written: FileRevision(fingerprint: StorageFiles.digest(Data(edit.text.utf8)),
                                      modifiedAt: note.fileRevision?.modifiedAt ?? .distantPast))
            return .recovered(RetainedEditSummary(record))
        } catch {
            let failure = NoteFailureMapping.operationError(error)
            Log.recovery.error("promote failed note=\(edit.id.rawValue, privacy: .public) error=\(error.localizedDescription, privacy: .private)")
            setStatus(edit.id, .failed(edit.revision, failure, journaled: recovery.holds(edit)))
            return .failed(failure)
        }
    }

    /// Runs after the catalog link is durable, also when a retry finds the link of an earlier attempt.
    private func publishPromotion(_ notice: RecoveryNotice, of source: NoteID) {
        if !notices.contains(notice) { notices.append(notice) }
        // First, because a notice whose recovery note is unknown looks stale to the observer.
        if let note = records[notice.recoveryNoteID] { emit(.discovered(note)) }
        emit(.notice(notice))
        // A file still in Trash keeps its registration, row, and window metadata.
        let inTrash = identities.identity(source).map {
            $0.availability == .trashed && !StorageFiles.isMissing(URL(fileURLWithPath: $0.path))
        } ?? false
        if notice.originalMissing, !inTrash {
            records[source] = nil
            emit(.removed(source, collectionToken))
        }
    }

    /// Writes a later edit of a conflicted note into the recovery note of the same conflict.
    /// Returns nil when the window does not apply or the write fails; the caller then
    /// promotes to a new recovery note, so the text is never lost.
    /// The write acts like an external change of the recovery note: it takes no edit revision, and an
    /// open editor reloads, or keeps its own unsaved text and conflicts.
    private func updateConflictRecovery(_ edit: EditSnapshot, missing: Bool) -> SaveResult? {
        guard var window = session.conflictRecoveries[edit.id] else { return nil }
        let recoveryID = window.recoveryNoteID
        guard RecoveryPolicy.reusesConflictRecovery(window, for: edit, missing: missing,
                  recoveryEditRevision: records[recoveryID]?.editRevision,
                  recoveryBusy: retainedBuffer(recoveryID) != nil || session.writing.contains(recoveryID)),
              let target = records[recoveryID], target.availability == .available,
              let promoted = window.record.promotionURL,
              target.fileURL.standardizedFileURL == promoted.standardizedFileURL,
              !unfinishedLocationOperations().contains(where: { $0.noteID == recoveryID }) else {
            session.conflictRecoveries[edit.id] = nil
            return nil
        }
        let update = EditSnapshot(id: recoveryID, collectionToken: collectionToken, revision: target.editRevision,
            baseRevision: window.written, text: edit.text, locationRevision: target.locationRevision)
        do {
            guard try StorageFiles.linkCount(promoted) ?? 1 <= 1 else { throw NoteOperationError.conflict }
            try fault(.destination)
            let written = try replace(update, at: promoted)
            session.lastWritten[recoveryID] = written.revision
            // An editor that still shows the previous text must conflict, not count this as its own advance.
            session.ownBases[recoveryID] = nil
            window.written = written.revision
            emit(.changed(adoptWrite(written, of: target, editRevision: target.editRevision)))
        } catch {
            session.conflictRecoveries[edit.id] = nil
            return nil
        }
        var record = window.record
        record = RecoveryRecord(id: record.id, noteID: record.noteID, collectionToken: record.collectionToken,
            originalURL: record.originalURL, folderIdentity: record.folderIdentity,
            originalResourceIdentity: record.originalResourceIdentity, baseRevision: edit.baseRevision,
            editRevision: edit.revision, text: edit.text, createdAt: record.createdAt, reason: record.reason,
            promotedNoteID: record.promotedNoteID)
        record.promotionURL = window.record.promotionURL
        record.promotionAccess = window.record.promotionAccess
        record.promotionParentResource = window.record.promotionParentResource
        record.promotionResource = window.record.promotionResource
        window.sourceRevision = edit.revision
        session.conflictRecoveries[edit.id] = window
        finishRecovered(edit, summary: RetainedEditSummary(record))
        setStatus(edit.id, .recoverable(edit.revision, promoted))
        return .recovered(RetainedEditSummary(record))
    }

    func replayRecovery() -> [String] {
        let loaded = recovery.load()
        for record in loaded.records {
            let id = record.noteID
            if !record.trackingRemoved, identities.identity(id)?.detachedJournal == record.id {
                // A crash or an error came between the relink and the removal of this journal.
                do { try journals.detach(record) } catch { emit(.failed(id, NoteFailureMapping.operationError(error))) }
                continue
            }
            let decision = RecoveryPolicy.replay(record, folderAvailable: folder != nil,
                activeFolderIdentity: activeFolderIdentity, trackedParent: identities.identity(id)?.parentResource,
                trackedResource: identities.identity(id)?.resource,
                tracked: records[id] != nil)
            guard decision != .retain else { continue }
            // This session already has later text of the note. The record waits for the next launch.
            if let done = session.completions[id]?.revision, done >= record.editRevision { continue }
            // Revisions of different records do not compare, so any other pending text is kept too.
            if let edit = pending[id],
               session.journalRecords[id]?.id != record.id || edit.revision > record.editRevision { continue }
            let registered = identities.identity(id) != nil
            if records[id] == nil {
                records[id] = snapshot(id: id, url: record.originalURL, collectionToken: collectionToken)
            }
            session.knownLocations[id] = records[id]?.fileURL
            let edit = EditSnapshot(id: id, collectionToken: collectionToken, revision: record.editRevision,
                                    baseRevision: record.baseRevision, text: record.text, locationRevision: identities.identity(id)?.revision ?? LocationRevision())
            session.journalRecords[id] = record
            pending[id] = edit
            if !registered {
                // Discovery dropped the note, so no file is left to save to. After success only the
                // recovery note remains. After a failure the text stays pending and journaled.
                let missing = record.reason == .missingOriginal || StorageFiles.isMissing(record.originalURL)
                if case .recovered = promote(edit, original: record.originalURL, missing: missing) { records[id] = nil }
            } else if decision == .promote || identities.identity(id)?.availability == .trashed {
                // A trashed file accepts no save. Its text moves to a recovery note, as in reconcile.
                _ = promote(edit, original: record.originalURL,
                            missing: record.reason == .missingOriginal || identities.identity(id)?.availability == .trashed)
            } else { _ = save(edit) }
        }
        return loaded.diagnostics
    }
}
