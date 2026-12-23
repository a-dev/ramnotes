import ramnotesDomain
import Foundation
import Darwin

/// Coordinated filesystem facts and effects. The caller retains leases and owns all
/// durable checkpoints; the synchronous callback never releases the coordination claim.
enum LocationFiles {
    /// Evidence for a file that has no file ID, such as an empty file on FAT or ExFAT.
    static let missingFileID = "no-file-id"

    static func evidence(_ url: URL) throws -> String { try StorageFiles.fileResourceID(url) ?? missingFileID }

    /// `url` is the file the effects will touch: under coordination, the claimed URL.
    static func verifySource(_ source: NoteLocationRecord, revision: FileRevision?, at url: URL) throws {
        guard let revision, try StorageFiles.supported(url),
              isInRecordedFolder(source, at: url),
              try evidence(url) == source.resource ?? missingFileID,
              try StorageFiles.locationRevision(url) == revision else { throw NoteOperationError.conflict }
        guard try StorageFiles.linkCount(url) ?? 1 <= 1 else { throw NoteOperationError.conflict }
    }

    /// A file grant can come without access to the folder. Then the file ID must prove the original, so a
    /// file without an ID does not pass. A folder that can be read must be the recorded one.
    static func isInRecordedFolder(_ source: NoteLocationRecord, at url: URL) -> Bool {
        guard let recorded = source.parentResource,
              let current = try? StorageFiles.resourceID(url.deletingLastPathComponent()) else {
            return source.resource != nil && source.resource != missingFileID
        }
        return current == recorded
    }

    /// True only when nothing is left at the path of the original and its volume is reachable. The folder of
    /// the original can be gone too. A lost volume or denied access is never a deletion.
    static func isSourceMissing(_ source: NoteLocationRecord, at url: URL) -> Bool {
        if StorageFiles.isMissing(url) { return true }
        guard let known = source.parentResource ?? source.resource, known.hasPrefix("vol:"), let end = known.lastIndex(of: ":") else { return false }
        var existing = url, info = stat()
        while lstat(existing.path, &info) != 0 {
            guard errno == ENOENT, existing.path != "/" else { return false }
            existing.deleteLastPathComponent()
        }
        return existing != url && (try? StorageFiles.resourceID(existing))?.hasPrefix(known[...end]) == true
    }

    static func isReadable(_ url: URL) -> Bool { FileManager.default.isReadableFile(atPath: url.path) }

    /// True when a different file took the path of the original. An edit in place keeps the file ID, and a
    /// restored copy keeps the bytes, so both must differ.
    private static func isSourceReplaced(_ operation: LocationOperation, revision: FileRevision, at url: URL) throws -> Bool {
        guard try evidence(url) != operation.source.resource ?? missingFileID else { return false }
        do { return try !StorageFiles.supported(url) || StorageFiles.locationRevision(url).fingerprint != revision.fingerprint }
        // The bytes of the original were read, so a file over the limit has other bytes.
        catch NoteOperationError.fileTooLarge { return true }
    }

    /// True when both URLs lead to one file. Two spellings can do that on a volume that ignores case.
    static func isSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        var first = stat(), second = stat()
        return lstat(lhs.path, &first) == 0 && lstat(rhs.path, &second) == 0
            && first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    /// Both URLs name one folder entry, and only the letter case differs.
    static func isCaseRename(_ from: URL, _ to: URL) -> Bool {
        from.lastPathComponent != to.lastPathComponent
            && from.lastPathComponent.compare(to.lastPathComponent, options: .caseInsensitive) == .orderedSame
            && StorageFiles.sameDirectory(from.deletingLastPathComponent(), to.deletingLastPathComponent())
            && isSameFile(from, to)
    }

    /// A copy that a crash separated from its checkpoint. The path was free when the intent was saved,
    /// and a copy keeps the source's bytes and date. FAT stores dates in steps of two seconds.
    /// This never proves enough to delete the copy or, without the user's Retry, to continue.
    static func isUncheckpointedCopy(_ operation: LocationOperation, at url: URL) -> Bool {
        guard operation.stage == .prepared, let expected = operation.expectedFileRevision,
              let found = try? StorageFiles.locationRevision(url) else { return false }
        return found.fingerprint == expected.fingerprint
            && abs(found.modifiedAt.timeIntervalSince(expected.modifiedAt)) <= 2
    }

    /// True when a discovered file belongs to an unfinished move and is not a second note.
    /// Until the source is removed, a copy is hidden only next to its intact source. The only remaining
    /// copy of a text always stays in the list.
    static func isDestination(_ candidate: FileCandidate, of operation: LocationOperation) -> Bool {
        let destination = operation.destination.url
        let folder = operation.destination.scope == .file ? destination.deletingLastPathComponent() : destination
        guard candidate.url.path != operation.source.path, candidate.url.lastPathComponent == operation.destinationName,
              candidate.parentResource == operation.destinationParentResource
                || candidate.url.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL else { return false }
        if candidate.resource != nil, candidate.resource == operation.source.resource { return true }
        let isCopy = operation.destinationResource.map { $0 == candidate.resource ?? missingFileID }
            ?? isUncheckpointedCopy(operation, at: candidate.url)
        guard isCopy, operation.stage == .prepared || operation.stage == .destinationVerified else { return isCopy }
        return (try? verifySource(operation.source, revision: operation.expectedFileRevision,
                                  at: URL(fileURLWithPath: operation.source.path))) != nil
    }

    static func coordinate(source: URL, target: URL, presenter: NSFilePresenter?,
                           work: (URL, URL, NSFileCoordinator) throws -> Void) throws {
        let coordinator = NSFileCoordinator(filePresenter: presenter)
        var failure: NSError?
        var result: Result<Void, Error>?
        coordinator.coordinate(writingItemAt: source, options: .forMoving,
                               writingItemAt: target, options: [], error: &failure) { from, to in
            result = Result { try work(from, to, coordinator) }
        }
        if let failure { throw failure }
        guard let result else { throw NoteOperationError.unavailable }
        try result.get()
    }

    /// `adoptingCopy`: the user chose Retry, so a file that matches the uncheckpointed copy continues the move.
    /// If the original is gone, the same bytes at the recorded path are enough, also after a rename.
    static func createDestination(_ operation: LocationOperation, from: URL, to: URL, adoptingCopy: Bool = false,
                                  coordinator: NSFileCoordinator, fault: StorageFault) throws -> String {
        guard let revision = operation.expectedFileRevision else { throw NoteOperationError.conflict }
        let syncParentDirectory = operation.destination.scope != .file
        // A same-volume rename can land before its checkpoint. The resource ID,
        // not matching text, proves the destination holds the original.
        let arrived = !operation.crossVolume && operation.source.resource != nil &&
            (StorageFiles.isMissing(from) || (try? StorageFiles.fileResourceID(from)) != operation.source.resource) &&
            (try? StorageFiles.fileResourceID(to)) == operation.source.resource
        if !arrived, adoptingCopy, isSourceMissing(operation.source, at: from) {
            guard !StorageFiles.isMissing(to), try StorageFiles.supported(to),
                  try StorageFiles.locationRevision(to).fingerprint == revision.fingerprint else { throw NoteOperationError.conflict }
            try StorageFiles.syncFile(to, syncParentDirectory: syncParentDirectory)
            return try evidence(to)
        }
        if !arrived {
            try verifySource(operation.source, revision: revision, at: from)
            try fault(.moveFilesystem)
            if !operation.crossVolume {
                if isCaseRename(from, to) {
                    try StorageFiles.renameCase(from, to: to, syncParentDirectory: syncParentDirectory)
                } else {
                    try StorageFiles.renameExclusive(from, to: to)
                }
                coordinator.item(at: from, didMoveTo: to)
            } else if adoptingCopy, !isSameFile(from, to), isUncheckpointedCopy(operation, at: to) {
                // The crash can have come before the flush.
                try StorageFiles.syncFile(to, syncParentDirectory: syncParentDirectory)
            } else {
                try StorageFiles.copyExclusive(from, to: to, syncParentDirectory: syncParentDirectory)
            }
        }
        try fault(.moveAfterFilesystem)
        let resource = try evidence(to)
        // Dates are not evidence for a copy: many file systems store them with less precision.
        let verified = try StorageFiles.supported(to) && (operation.crossVolume
            ? !isSameFile(from, to) && StorageFiles.locationRevision(to).fingerprint == revision.fingerprint
            : resource == operation.source.resource ?? missingFileID)
        guard verified else {
            throw NoteOperationError.inputOutput(LocalizedStringResource("The destination could not be verified. Both locations were retained for review.", comment: "Error when a moved file could not be verified at its destination"))
        }
        return resource
    }

    static func removeSource(_ operation: LocationOperation, from: URL, to: URL, retrying: Bool = false,
                             coordinator: NSFileCoordinator, syncParentDirectory: Bool,
                             fault: StorageFault) throws {
        guard let revision = operation.expectedFileRevision else { throw NoteOperationError.conflict }
        let missing = isSourceMissing(operation.source, at: from)
        guard operation.crossVolume, !missing else {
            // Nothing is left to remove. A new file may now be at the old path of a rename. The original
            // is verified at the destination, so never touch the new file.
            guard missing || operation.destinationResource == operation.source.resource ?? missingFileID else {
                throw NoteOperationError.conflict
            }
            return try verifyDestination(operation, at: to, retrying: retrying)
        }
        func isCopyIntact() throws -> Bool {
            try !StorageFiles.isMissing(to) && !isSameFile(from, to) && evidence(to) == operation.destinationResource
                && StorageFiles.locationRevision(to).fingerprint == revision.fingerprint
        }
        // The crash can have come between the removal and its checkpoint. The copy is the note, and the file
        // now at the old path is not ours.
        if retrying, try isSourceReplaced(operation, revision: revision, at: from), try isCopyIntact() { return }
        func verifyBoth() throws {
            try verifySource(operation.source, revision: revision, at: from)
            guard try isCopyIntact() else { throw NoteOperationError.conflict }
        }
        try verifyBoth()
        try fault(.moveSourceRemoval)
        // Check again after the delay, under the same coordination.
        try verifyBoth()
        try FileManager.default.removeItem(at: from)
        if syncParentDirectory { try StorageFiles.syncDirectory(from.deletingLastPathComponent()) }
        coordinator.item(at: from, didMoveTo: to)
        try fault(.moveAfterSourceRemoval)
    }

    /// The source is gone, so this decides only which file the note is bound to. An outside edit keeps the
    /// file ID, and an identical replacement keeps the bytes. The user's Retry accepts any note file at the path.
    static func verifyDestination(_ operation: LocationOperation, at target: URL, retrying: Bool = false) throws {
        if retrying, StorageFiles.isMissing(target) { throw NoteOperationError.conflict }
        guard let revision = operation.expectedFileRevision, try StorageFiles.supported(target) else { throw NoteOperationError.conflict }
        if retrying { return }
        if try evidence(target) == operation.destinationResource, operation.destinationResource != missingFileID { return }
        guard try StorageFiles.locationRevision(target).fingerprint == revision.fingerprint else { throw NoteOperationError.conflict }
    }
}

extension StorageFiles {
    /// Reads directly, inside a move that is already coordinated. A second coordinator
    /// here would wait on our own write claim and deadlock.
    static func locationRevision(_ url: URL) throws -> FileRevision {
        guard try supported(url) else { throw NoteOperationError.unavailable }
        let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey, .ubiquitousItemDownloadingStatusKey])
        guard values.ubiquitousItemDownloadingStatus != .notDownloaded else { throw NoteOperationError.unavailable }
        return FileRevision(fingerprint: digest(try readNote(url)), modifiedAt: values.contentModificationDate ?? .distantPast)
    }

    static func volume(_ url: URL) throws -> String {
        guard let volume = try url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier else { throw NoteOperationError.unavailable }
        return String(describing: volume)
    }

    static func renameExclusive(_ source: URL, to destination: URL) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw NoteOperationError.destinationOccupied }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try syncDirectory(destination.deletingLastPathComponent())
        if source.deletingLastPathComponent() != destination.deletingLastPathComponent() { try syncDirectory(source.deletingLastPathComponent()) }
    }

    static func volumeSupportsExclusiveRename(_ url: URL) throws -> Bool {
        try url.resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey]).volumeSupportsExclusiveRenaming ?? false
    }

    /// Changes only the letter case of a name. The caller proved that both names lead to one file, so this
    /// replaces no other file. File systems without an exclusive rename also accept it.
    static func renameCase(_ source: URL, to destination: URL, syncParentDirectory: Bool) throws {
        guard rename(source.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if syncParentDirectory { try syncDirectory(destination.deletingLastPathComponent()) }
    }

    static func syncFile(_ url: URL, syncParentDirectory: Bool) throws {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }
        try barrier(descriptor)
        // A Save panel authorizes the selected file, not opening its parent for fsync.
        // Flush the file above; sync the directory only with a retained folder grant.
        if syncParentDirectory { try syncDirectory(url.deletingLastPathComponent()) }
    }

    static func copyExclusive(_ source: URL, to destination: URL, syncParentDirectory: Bool = true) throws {
        // COPYFILE_ALL keeps extended attributes, ACLs, permissions, flags, and times.
        guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL)) == 0 else {
            if errno == EEXIST { throw NoteOperationError.destinationOccupied }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        // COPYFILE_EXCL made the copy ours. A leftover would block every retry with EEXIST.
        do { try syncFile(destination, syncParentDirectory: syncParentDirectory) }
        catch {
            unlink(destination.path)
            throw error
        }
    }
}
import Foundation

/// File effects for Save a Copy. The caller retains the destination grant and owns
/// collection registration after these write and verification steps succeed.
enum SaveCopyFiles {
    static func write(_ data: Data, to url: URL) throws {
        try StorageFiles.requireNoteSize(data)
        try StorageFiles.saveAuthorizedFile(data, at: url)
    }

    static func existingResourceID(at url: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard try StorageFiles.supported(url) else { throw NoteOperationError.unavailable }
        return try StorageFiles.fileResourceID(url)
    }

    static func verify(_ expected: Data, at url: URL) throws {
        guard try StorageFiles.coordinatedRead(url) == expected else {
            throw NoteOperationError.inputOutput(LocalizedStringResource("Copy verification failed", comment: "Error when a copied file does not match the original"))
        }
    }
}
