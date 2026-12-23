import ramnotesDomain
import Foundation
import Synchronization

/// Reads a notes folder off the storage actor. Coordinated reads block their thread, so a
/// scan on the storage actor would hold up every save and journal write.
/// The result depends only on the inputs. The storage actor decides if it still applies.
struct FolderScanner: Sendable {
    struct Scan: Sendable {
        let discovery: IdentityDiscovery
        /// Edit revisions are zero here. The storage actor fills them in when it applies the scan.
        let snapshots: [NoteSnapshot]
        /// The input cache, refreshed and trimmed to the files that still exist.
        let cache: [String: CachedBody]
    }

    struct Candidates: Sendable {
        let files: [FileCandidate]
        let parentResource: FolderResourceID?
        let failure: NoteOperationError?

        static func capture(_ folder: URL, failure: NoteOperationError?,
                            check: () throws -> Void = { try Task.checkCancellation() }) -> Self {
            do {
                try check()
                if let failure { throw failure }
                let files = try FolderScanner.candidates(in: folder, check: check)
                return Self(files: files, parentResource: try StorageFiles.stableFolderID(folder), failure: nil)
            } catch {
                return Self(files: [], parentResource: nil, failure: NoteFailureMapping.operationError(error))
            }
        }

        func unchangedIDs(previous: [NoteLocationRecord]) -> Set<NoteID> {
            let old = Dictionary(grouping: previous.compactMap { $0.resource }, by: { $0 })
            let current = Dictionary(grouping: files.filter { $0.resource != nil }, by: { FileEvidence.known($0.resource!) })
            let ids = Dictionary(grouping: previous, by: \.id)
            return Set(previous.compactMap { location in
                guard failure == nil, location.availability == .available,
                      let resource = location.resource, let parent = location.parentResource,
                      old[resource]?.count == 1, ids[location.id]?.count == 1,
                      let matches = current[resource], matches.count == 1,
                      // The listing can spell the folder differently, for example through a symlink.
                      matches[0].url.path == location.path
                        || StorageFiles.sameFile(matches[0].url, URL(fileURLWithPath: location.path)),
                      matches[0].parentResource == parent,
                      parentResource == parent else { return nil }
                return location.id
            })
        }
    }

    func candidatesSnapshot(_ folder: URL, failure: NoteOperationError?) async -> Candidates {
        let cancelled = CancelFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.queue.async {
                    continuation.resume(returning: Candidates.capture(folder, failure: failure, check: cancelled.check))
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }

    /// Private and serial, so blocking I/O stays off Swift concurrency threads and
    /// overlapping scans don't multiply disk load.
    private static let queue = DispatchQueue(label: "ramnotes.folder-scanner", qos: .utility)
    let readBody: @Sendable (URL) throws -> Data
    /// Small, so that a file is rarely evicted between the placeholder check and the preparation.
    private static let readBatch = 64

    func scan(_ folder: URL, identities: IdentityMap, cache: [String: CachedBody],
              collectionToken: CollectionToken, custom: [NoteLocationRecord] = [], defaultFailure: NoteOperationError? = nil, candidates: Candidates? = nil) async throws -> Scan {
        let cancelled = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.queue.async {
                    continuation.resume(with: Result {
                        try run(folder, identities: identities, cache: cache, collectionToken: collectionToken, custom: custom, defaultFailure: defaultFailure, prepared: candidates, check: cancelled.check)
                    })
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }

    func run(_ folder: URL, identities: IdentityMap, cache: [String: CachedBody],
                     collectionToken: CollectionToken, custom: [NoteLocationRecord], defaultFailure: NoteOperationError? = nil, prepared: Candidates? = nil, check: () throws -> Void) throws -> Scan {
        var candidates: [FileCandidate] = []
        var unavailable: [NoteLocationRecord] = []
        let key: FolderResourceID
        do {
            if let defaultFailure { throw defaultFailure }
            if let prepared {
                if let failure = prepared.failure { throw failure }
                candidates = prepared.files
                key = try prepared.parentResource ?? StorageFiles.resourceID(folder)
            } else {
                candidates = try Self.candidates(in: folder, check: check)
                key = try StorageFiles.resourceID(folder)
            }
        } catch {
            try check()
            guard !identities.mapping.isEmpty else { throw error }
            key = identities.mapping.first { StorageFiles.sameDirectory(URL(fileURLWithPath: $0.path).deletingLastPathComponent(), folder) }?.parentResource ?? .unavailable(folder.path)
            unavailable = identities.mapping.filter { StorageFiles.sameDirectory(URL(fileURLWithPath: $0.path).deletingLastPathComponent(), folder) }.map {
                var location = $0
                location.availability = .unavailable(reason: NoteFailureMapping.operationError(error).localizedDescription)
                return location
            }
        }
        // An unfinished move owns both its source and destination. Don't list the
        // destination as a second note before the catalog records the move.
        let operations = identities.catalog.operations.values.filter { $0.stage != .complete }
        candidates.removeAll { candidate in operations.contains { LocationFiles.isDestination(candidate, of: $0) } }
        // Many files share a folder, so resolve and identify each folder once.
        var paths = FolderPaths(), parentIDs: [String: FolderResourceID?] = [:]
        var candidatePaths = custom.isEmpty ? [] : Set(candidates.map { paths.comparisonPath($0.url) })
        for location in custom {
            try check()
            let url = URL(fileURLWithPath: location.path)
            let canonicalPath = paths.comparisonPath(url)
            // An unavailable note stays listed even if another note now owns the file at its path.
            if location.availability == .available, candidatePaths.contains(canonicalPath) { continue }
            if location.availability == .available, let file = try? StorageFiles.noteFile(url) {
                candidatePaths.insert(canonicalPath)
                let parent = StorageFiles.parentPath(location.path)
                let parentID = parentIDs[parent] ?? (try? StorageFiles.resourceID(URL(fileURLWithPath: parent, isDirectory: true)))
                parentIDs[parent] = parentID
                candidates.append(FileCandidate(url: url, resource: file.resource, parentResource: parentID))
            } else { unavailable.append(location) }
        }
        var mapping = try IdentityResolution.resolve(candidates, previous: identities.mapping)
        // An unreadable default folder and the custom locations can both report one note, for example
        // when its unfinished move needs review.
        var bound = Set(mapping.map(\.id))
        mapping += unavailable.filter { bound.insert($0.id).inserted }
        let parents = mapping.reduce(into: [String: FolderResourceID]()) { parents, identity in
            if identity.availability == .available, let resource = identity.parentResource {
                parents[StorageFiles.parentPath(identity.path)] = resource
            }
        }
        try Self.checkParents(parents)
        var cache = cache
        func snapshot(_ identity: NoteLocationRecord, with coordinator: NSFileCoordinator? = nil) throws -> NoteSnapshot {
            try check()
            var note: NoteSnapshot
            if identity.availability != .available {
                note = NoteSnapshot(id: identity.id, collectionToken: collectionToken, fileURL: URL(fileURLWithPath: identity.path),
                    fileRevision: nil, text: "", availability: identity.availability, locationRevision: identity.revision)
            } else if let stamp = try? StorageFiles.stamp(URL(fileURLWithPath: identity.path)),
                      let body = Self.cachedBody(identity.path, stamp: stamp, in: cache) {
                // The stamp that proves the text unchanged also has the identity of the file.
                try Self.checkIdentity(identity, current: stamp.fileID)
                note = NoteSnapshot(id: identity.id, collectionToken: collectionToken, fileURL: URL(fileURLWithPath: identity.path),
                    fileRevision: body.revision, text: body.text, availability: .available, locationRevision: identity.revision, createdAt: stamp.created)
            } else {
                // Enumeration is evidence for bookmark reuse, not permission to bind
                // replacement bytes to the enumerated file's identity.
                note = Self.snapshot(id: identity.id, url: URL(fileURLWithPath: identity.path), collectionToken: collectionToken,
                    editRevision: .zero, cache: &cache, readBody: readBody, coordinator: coordinator)
                note.locationRevision = identity.revision
                // The file can change during the read, so take its identity again.
                if note.availability == .available {
                    try Self.checkIdentity(identity, current: try? StorageFiles.fileResourceID(note.fileURL))
                }
            }
            return note
        }
        // A launch reads every note, so prepare those reads in batches. Later scans read few files.
        var loaded: [NoteID: NoteSnapshot] = [:]
        let unread = mapping.filter { $0.availability == .available && cache[$0.path] == nil }
        for start in stride(from: 0, to: unread.count, by: Self.readBatch) {
            // Without a pool, the temporary objects of every read stay in memory until the scan ends.
            try autoreleasepool {
                let batch = unread[start..<min(start + Self.readBatch, unread.count)].filter {
                    (try? StorageFiles.isPlaceholder(URL(fileURLWithPath: $0.path))) == false
                }
                guard !batch.isEmpty else { return }
                try StorageFiles.prepareReading(batch.map { URL(fileURLWithPath: $0.path) }) { coordinator in
                    for identity in batch { loaded[identity.id] = try snapshot(identity, with: coordinator) }
                }
            }
        }
        let snapshots = try mapping.map { try loaded[$0.id] ?? snapshot($0) }
        try Self.checkParents(parents)
        let live = Set(mapping.map(\.path))
        return Scan(discovery: IdentityDiscovery(folderIdentity: key, folderURL: folder, mapping: mapping),
                    snapshots: snapshots, cache: cache.filter { live.contains($0.key) })
    }

    private static func checkIdentity(_ identity: NoteLocationRecord, current: FileResourceID?) throws {
        // Missing or unreadable files still become unavailable snapshots. A readable
        // replacement must instead wait for a new enumeration and identity decision.
        if let expected = identity.resource, let current, expected != .known(current) { throw NoteOperationError.conflict }
    }

    private static func checkParents(_ parents: [String: FolderResourceID]) throws {
        for (path, expected) in parents {
            if let current = try? StorageFiles.resourceID(URL(fileURLWithPath: path, isDirectory: true)), current != expected {
                throw NoteOperationError.conflict
            }
        }
    }

    static func candidates(in folder: URL, check: () throws -> Void) throws -> [FileCandidate] {
        let children = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        StorageFiles.removeStaleTemporaries(among: children)
        let parentResource = try StorageFiles.resourceID(folder)
        var candidates: [FileCandidate] = []
        for url in children {
            try check()
            // On a metadata error, throw. Don't report the note as deleted.
            guard let file = try StorageFiles.noteFile(url) else { continue }
            candidates.append(FileCandidate(url: url, resource: file.resource, parentResource: parentResource))
        }
        return candidates
    }

    static func snapshot(id: NoteID, url: URL, collectionToken: CollectionToken, editRevision: EditRevision,
                         cache: inout [String: CachedBody], readBody: @Sendable (URL) throws -> Data,
                         coordinator: NSFileCoordinator? = nil) -> NoteSnapshot {
        do {
            let value = try read(url, cache: &cache, readBody: readBody, coordinator: coordinator)
            return NoteSnapshot(id: id, collectionToken: collectionToken, fileURL: url, fileRevision: value.revision, text: value.text, availability: .available, editRevision: editRevision, createdAt: value.createdAt)
        } catch {
            return NoteSnapshot(id: id, collectionToken: collectionToken, fileURL: url, fileRevision: nil, text: "", availability: StorageFiles.isMissing(url) ? .missingOriginal : .unavailable(reason: error.localizedDescription), accessFailure: NoteFailureMapping.accessFailure(error), editRevision: editRevision)
        }
    }

    /// The text of a file whose fresh `stamp` shows that it did not change.
    /// A rescan must not undo Remove Download or Optimize Mac Storage, so an evicted file keeps its
    /// cached text and the downloaded stamp. Launch and opening the note still read.
    private static func cachedBody(_ path: String, stamp: StorageFiles.Stamp, in cache: [String: CachedBody]) -> CachedBody? {
        guard stamp.isRegularFile, let cached = cache[path],
              cached.stamp == stamp || stamp.isEvictedCopy(of: cached.stamp) else { return nil }
        return cached
    }

    /// Takes the stamp before the read. If a write races the read, the stamp is old and
    /// mismatches next time. It never marks newer bytes as unchanged.
    static func read(_ url: URL, cache: inout [String: CachedBody],
                     readBody: @Sendable (URL) throws -> Data,
                     coordinator: NSFileCoordinator? = nil) throws -> (text: String, revision: FileRevision, createdAt: Date?) {
        let stamp = try? StorageFiles.stamp(url)
        if let stamp, let cached = cachedBody(url.path, stamp: stamp, in: cache) {
            return (cached.text, cached.revision, stamp.created)
        }
        do {
            let value = try StorageFiles.read(url, readBody: readBody, coordinator: coordinator ?? NSFileCoordinator(filePresenter: nil))
            if let stamp { cache[url.path] = CachedBody(stamp: stamp, text: value.text, revision: value.revision) }
            else { cache[url.path] = nil }
            return (value.text, value.revision, stamp?.created ?? StorageFiles.creationDate(url))
        } catch {
            cache[url.path] = nil
            throw error
        }
    }
}

/// Task cancellation can't reach a GCD block, so scans check this flag between files.
private final class CancelFlag: Sendable {
    private let state = Mutex(false)
    @Sendable func check() throws { if state.withLock({ $0 }) { throw CancellationError() } }
    func set() { state.withLock { $0 = true } }
}
