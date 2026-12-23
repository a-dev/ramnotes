import ramnotesDomain
import Foundation

extension NoteStore {
    func acquireFile(_ url: URL) throws -> any FileGrant { AuthorizedFile(try folderAccess.acquireFile(url)) }

    func acquireDestinationFile(_ url: URL) throws -> any FileGrant {
        AuthorizedFile(try folderAccess.acquireDestinationFile(url))
    }

    /// Writes and verifies the copy before registering it. When the copy holds the source's
    /// pending edit, that edit is released like a verified export: close is unblocked and the
    /// original file, journal, and conflict state stay as they are.
    func createCopy(from source: NoteSnapshot, editRevision: EditRevision, text: String,
                    to destination: any FileGrant) throws -> NoteSnapshot {
        defer { withExtendedLifetime(destination) {} }
        try validate(source.collectionToken)
        guard let current = records[source.id], current.collectionToken == source.collectionToken,
              let location = identities.identity(source.id), location.revision.matches(source.locationRevision) else {
            throw NoteOperationError.staleLocation
        }
        let latestEditRevision = [
            pending[source.id]?.revision.rawValue,
            preservedBuffers[source.id]?.revision.rawValue,
            session.journalRecords[source.id]?.editRevision.rawValue,
            session.completions[source.id]?.revision.rawValue,
            current.editRevision.rawValue
        ].compactMap { $0 }.max() ?? 0
        guard editRevision.rawValue == latestEditRevision else { throw NoteOperationError.conflict }
        let target = destination.url.standardizedFileURL
        guard target.isFileURL, NoteFilename.permits(target.lastPathComponent, renaming: current.fileURL.lastPathComponent) else {
            throw NoteOperationError.invalidFilename
        }
        let destinationResource = try SaveCopyFiles.existingResourceID(at: target)
        guard !identities.mapping.contains(where: {
            StorageFiles.sameFile(URL(fileURLWithPath: $0.path), target) || ResourceMatch.provesSameFile($0.resource, current: destinationResource)
        }) else { throw NoteOperationError.destinationOccupied }
        let bytes = Data(text.utf8)
        try SaveCopyFiles.write(bytes, to: target)
        try fault(.copyVerification)
        try SaveCopyFiles.verify(bytes, at: target)
        try fault(.copyCatalog)
        let copy = try registerFile(target, collectionToken: source.collectionToken)
        if let edit = pending[source.id], edit.revision == editRevision, edit.text.hasSameBytes(as: text) { release(edit, to: target) }
        return copy
    }
}


extension NoteStore {
    /// Register the selected file with its file grant.
    func registerFile(_ url: URL, collectionToken token: CollectionToken) throws -> NoteSnapshot {
        try validate(token)
        guard url.isFileURL, NoteFilename(existing: url.lastPathComponent) != nil else { throw NoteOperationError.invalidFilename }
        let file = try folderAccess.acquireFile(url)
        let target = file.url.standardizedFileURL
        let resource = try StorageFiles.fileResourceID(target)
        let body = try StorageFiles.read(target, readBody: readBody)
        guard ResourceMatch.sameOrBothMissing(try StorageFiles.fileResourceID(target), resource) else { throw NoteOperationError.conflict }
        if let known = identities.mapping.first(where: { ResourceMatch.provesSameFile($0.resource, current: resource) }) {
            if let note = records[known.id], note.availability == .available { return note }
            // A promoted missing original stays in the catalog without a published record.
            return try renewFileAccess(known.id, file: AuthorizedFile(file), collectionToken: token, locationRevision: known.revision)
        }
        guard !identities.mapping.contains(where: { StorageFiles.sameFile(URL(fileURLWithPath: $0.path), target) }) else { throw NoteOperationError.conflict }
        let id = NoteID()
        let location = NoteLocationRecord(id: id, resource: resource.map(FileEvidence.known), path: target.path,
            parentResource: try? StorageFiles.resourceID(target.deletingLastPathComponent()),
            fileAccess: try folderAccess.descriptor(for: file, scope: .file))
        var updated = identities
        _ = updated.remember(location)
        try writeIdentities(updated)
        let note = NoteSnapshot(id: id, collectionToken: token, fileURL: target,
            fileRevision: body.revision, text: body.text, availability: .available, createdAt: StorageFiles.creationDate(target))
        accessLeases[id] = [file]
        records[id] = note
        session.knownLocations[id] = target
        startObserving()
        emit(.discovered(note))
        return note
    }
}

struct NoteRegistrationResult: Sendable {
    enum Outcome: Sendable {
        case added(NoteSnapshot), alreadyRegistered(NoteSnapshot), failed(NoteOperationError)
    }
    let url: URL
    let outcome: Outcome
}

extension NoteStore {
    func registerFiles(_ urls: [URL], collectionToken token: CollectionToken) -> [NoteRegistrationResult] {
        urls.map { url in
            do {
                let tracked = Set(identities.mapping.map(\.id))
                let note = try registerFile(url, collectionToken: token)
                return NoteRegistrationResult(url: url, outcome: tracked.contains(note.id) ? .alreadyRegistered(note) : .added(note))
            }
            catch { return NoteRegistrationResult(url: url, outcome: .failed(NoteFailureMapping.operationError(error))) }
        }
    }
}
