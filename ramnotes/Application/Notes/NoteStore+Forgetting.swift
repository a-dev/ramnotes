import ramnotesDomain
import Foundation

extension NoteStore {
    /// The user confirmed that this text may be lost.
    func discardRetainedEdit(_ edit: RetainedEditSummary) throws {
        guard let current = retainedRecovery().edits.first(where: { $0.id == edit.id }) else { return }
        guard current.custody != .live, current.text.hasSameBytes(as: edit.text) else { throw NoteOperationError.conflict }
        try journals.discard(edit.id, of: edit.noteID, text: edit.text)
    }

    /// True when Remove from List would delete unsaved text of this note.
    func removalDeletesText(_ id: NoteID) -> Bool {
        retainedBuffer(id) != nil || recovery.active(id)?.trackingRemoved == false
    }

    /// Forgets an unavailable note completely: catalog entries (see
    /// `CollectionCatalog.forgetting`), its draft, and buffers. Detached records stay listed in the
    /// note list until the user discards them. Deletes no note file.
    func removeUnavailableNote(_ id: NoteID, collectionToken token: CollectionToken, locationRevision: LocationRevision) throws {
        try validate(token)
        guard identities.identity(id)?.revision.matches(locationRevision) == true else { throw NoteOperationError.staleLocation }
        guard !session.writing.contains(id) else { throw NoteOperationError.conflict }
        try settleMoveBeforeRemoval(id)
        guard let location = identities.identity(id) else { throw NoteOperationError.staleLocation }
        // Resolve again at both checkpoints: a moved or returned file stays registered.
        func originalIsMissing() -> Bool {
            if let descriptor = location.fileAccess,
               let (lease, _) = try? folderAccess.restore(descriptor),
               let resource = location.resource,
               (try? StorageFiles.fileResourceID(lease.url)) == resource,
               (try? lease.url.checkResourceIsReachable()) == true {
                return false
            }
            return StorageFiles.isMissing(URL(fileURLWithPath: location.path))
        }
        let availability = records[id]?.availability ?? location.availability
        let needsMissingCheck = availability == .missingOriginal
        guard NoteTrackingRemovalPolicy.permitsRemoval(availability: availability,
                  confirmedMissing: needsMissingCheck && originalIsMissing()) else {
            throw NoteOperationError.originalNotMissing
        }
        guard !needsMissingCheck || originalIsMissing() else { throw NoteOperationError.conflict }
        var updated = identities
        updated.remove(id)
        try writeIdentities(updated, removedByUser: [id])
        forget(id, path: location.path, discardingDraft: true)
    }

    /// Clear session state after catalog removal. Journal cleanup errors still permit the removal event.
    /// Only Remove from List discards the draft, after a confirmation. Other callers drop this session's finished
    /// journal and keep unreplayed drafts. Detached records always stay. `keepingNotice` is for a source that vanished
    /// from disk: its recovery note stays, so the notice stays too.
    func forget(_ id: NoteID, path: String? = nil, discardingDraft: Bool = false, keepingNotice: Bool = false) {
        do {
            if discardingDraft { try journals.forget(id) }
            else { try removeJournal(id, through: EditRevision(rawValue: .max)) }
        } catch { emit(.failed(id, NoteFailureMapping.operationError(error))) }
        notices.removeAll { $0.recoveryNoteID == id || (!keepingNotice && $0.sourceNoteID == id) }
        if let path = path ?? records[id]?.fileURL.path ?? session.knownLocations[id]?.path { bodyCache[path] = nil }
        session.forget(id)
        clearStatus(id)
        pending[id] = nil
        preservedBuffers[id] = nil
        records[id] = nil
        accessFailures[id] = nil
        accessLeases[id] = nil
        fileObservers.removeValue(forKey: id)?.cancel()
        emit(.removed(id, collectionToken))
    }

    /// Detaches journals that replay can no longer place: the note is unregistered, and the record
    /// names no reserved promotion. Run it after `replayRecovery`, which moves the text of the default
    /// folder to recovery notes. A crash can leave the journal of a custom-path note that a finished move
    /// of another note removed. While the default folder is unavailable, records with a folder wait.
    func detachUnregisteredJournals() {
        let registered = registeredNoteIDs()
        for record in recovery.load().records where !record.trackingRemoved && record.promotionURL == nil
            && !registered.contains(record.noteID)
            && (record.folderIdentity == nil || defaultAccessFailure == nil && activeFolderIdentity != nil
                && record.folderIdentity != activeFolderIdentity) {
            do { try journals.detach(record) }
            catch { emit(.failed(record.noteID, NoteFailureMapping.operationError(error))) }
        }
    }
}
