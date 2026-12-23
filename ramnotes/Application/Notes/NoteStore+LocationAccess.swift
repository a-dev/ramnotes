import ramnotesDomain
import Foundation

extension NoteStore {
    func renewFileAccess(_ id: NoteID, file grant: any FileGrant,
                           collectionToken token: CollectionToken, locationRevision: LocationRevision) throws -> NoteSnapshot {
        try validate(token)
        try requireNoLocationOperation(id)
        guard var location = identities.identity(id), location.revision.matches(locationRevision) else { throw NoteOperationError.staleLocation }
        guard !session.writing.contains(id) else { throw NoteOperationError.conflict }
        if let edit = pending[id] ?? preservedBuffers[id] {
            try persistJournal(journal(for: edit, url: URL(fileURLWithPath: location.path)))
        }
        guard let authorized = grant as? AuthorizedFile else { throw NoteOperationError.permissionDenied }
        let file = authorized.lease
        let target = file.url
        let known = URL(fileURLWithPath: location.path)
        guard let resource = location.resource, NoteFileIdentityPolicy.permitsRenewal(tracked: resource, selected: try StorageFiles.fileResourceID(target))
        else { throw NoteOperationError.notOriginalFile }
        guard try StorageFiles.supported(target) else { throw NoteOperationError.conflict }
        let body = try StorageFiles.read(target, readBody: readBody)
        let parentResource = try? StorageFiles.resourceID(target.deletingLastPathComponent())
        // Storing this note must not evict the note registered there. Without a parent identity, a missing
        // note gave up its path to a finished move.
        guard !identities.mapping.contains(where: {
            $0.id != id && ($0.parentResource != nil || parentResource == nil || $0.resource == resource)
                && StorageFiles.sameFile(URL(fileURLWithPath: $0.path), target)
        }) else { throw NoteOperationError.conflict }
        location.access = nil
        location.fileAccess = try folderAccess.descriptor(for: file, scope: .file)
        location.path = target.path
        location.parentResource = parentResource
        location.availability = .available
        location.revision.advance()
        guard try StorageFiles.fileResourceID(target) == resource else { throw NoteOperationError.conflict }
        var updated = identities
        _ = updated.remember(location)
        try writeIdentities(updated)
        accessLeases[id] = [file]
        accessFailures[id] = nil
        session.saveTasks[id]?.cancel()
        let edit = pending[id] ?? preservedBuffers[id]
        if let edit {
            pending[id] = EditSnapshot(id: id, collectionToken: token, revision: edit.revision,
                baseRevision: edit.baseRevision, text: edit.text, locationRevision: location.revision)
        }
        let note = NoteSnapshot(id: id, collectionToken: token, fileURL: target, fileRevision: body.revision,
            text: body.text, availability: .available, editRevision: session.completions[id]?.revision ?? EditRevision(rawValue: 0),
            locationRevision: location.revision, createdAt: StorageFiles.creationDate(target))
        records[id] = note
        session.knownLocations[id] = target
        bodyCache[known.path] = nil
        startObserving()
        emit(.changed(note))
        if let retained = pending[id] {
            // `save` writes this record first. With the old folder, a later launch would not replay it.
            session.journalRecords[id] = journal(for: retained, url: target, verifiedRelocation: true)
            // Normal saving compares the retained base with disk and promotes conflicts.
            let result = save(retained)
            if case let .failed(error) = result { throw error }
        }
        return records[id] ?? note
    }

    func relinkNote(_ id: NoteID, file grant: any FileGrant,
                    collectionToken token: CollectionToken, locationRevision: LocationRevision) throws -> NoteSnapshot {
        try validate(token)
        try requireNoLocationOperation(id)
        guard var location = identities.identity(id), location.revision.matches(locationRevision) else { throw NoteOperationError.staleLocation }
        let old = URL(fileURLWithPath: location.path)
        guard !session.writing.contains(id), records[id]?.availability != .available || StorageFiles.isMissing(old) else { throw NoteOperationError.conflict }
        guard let authorized = grant as? AuthorizedFile else { throw NoteOperationError.permissionDenied }
        let file = authorized.lease
        let url = file.url
        guard try StorageFiles.supported(url) else { throw NoteOperationError.unavailable }
        let resource = try StorageFiles.fileResourceID(url)
        if NoteFileIdentityPolicy.permitsRenewal(tracked: location.resource, selected: resource) {
            return try renewFileAccess(id, file: grant, collectionToken: token, locationRevision: locationRevision)
        }
        guard !identities.mapping.contains(where: { $0.id != id && (StorageFiles.sameFile(URL(fileURLWithPath: $0.path), url) || (resource != nil && $0.resource == resource)) }) else {
            throw NoteOperationError.inputOutput(LocalizedStringResource("This file is already linked to another note. Choose a different file.", comment: "Error when relinking a note to a file that another note already uses"))
        }
        let body = try StorageFiles.read(url)
        location.path = url.path
        location.resource = resource
        location.parentResource = try? StorageFiles.resourceID(url.deletingLastPathComponent())
        location.access = nil
        location.fileAccess = try folderAccess.descriptor(for: file, scope: .file)
        location.availability = .available
        location.revision.advance()
        let retained = pending[id] ?? preservedBuffers[id]
        let slot = recovery.active(id)
        let detached = retained.map { journal(for: $0, url: old) } ?? slot
        // Commits together with the new binding, so a journal left behind is never replayed onto this file.
        location.detachedJournal = slot?.id ?? detached?.id
        var updated = identities
        _ = updated.remember(location)
        // Copy the old binding's text first. Until the catalog commits, its journal and pending edit stay in use.
        if let detached { try recovery.copyDetached(detached) }
        do {
            guard try StorageFiles.fileResourceID(url) == resource else { throw NoteOperationError.conflict }
            try writeIdentities(updated)
        } catch {
            if let detached { recovery.dropCopy(ofActive: detached) }
            throw error
        }
        session.rebind(id)
        clearStatus(id)
        if let detached {
            do { try detachJournal(detached) }
            catch { emit(.failed(id, NoteFailureMapping.operationError(error))) }
            // The text now belongs to the recovery record. Its revision stays used, so an open editor, which
            // continues above it, and the store agree on the latest revision.
            if let retained { edits.completeRecovered(retained, summary: RetainedEditSummary(detached), session: &session) }
        }
        accessFailures[id] = nil
        accessLeases[id] = [file]
        let note = NoteSnapshot(id: id, collectionToken: token, fileURL: url, fileRevision: body.revision, text: body.text,
            availability: .available, editRevision: session.completions[id]?.revision ?? EditRevision(rawValue: 0), locationRevision: location.revision,
            createdAt: StorageFiles.creationDate(url))
        records[id] = note
        session.knownLocations[id] = url
        startObserving()
        emit(.rebound(note))
        return note
    }
}
