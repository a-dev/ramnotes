import ramnotesDomain
import Foundation

enum StorageStage: Sendable, CaseIterable { case journal, beforeReplacement, destination, afterReplacement, promotion, promotionCreated, promotionCatalog, trash, folderAccess, movePrepared, moveFilesystem, moveAfterFilesystem, moveAfterSourceRemoval, moveVerified, moveSourceRemoval, moveSourceRemoved, moveCatalog, moveComplete, defaultPrepared, defaultCommit, defaultCommitted, defaultEntry, defaultAfterMove, defaultCheckpoint, defaultComplete, copyVerification, copyCatalog, accessMigrationCatalog }
typealias StorageFault = @Sendable (StorageStage) throws -> Void

/// NoteStore calls this synchronously, so a journal and its save never interleave.
///
/// `<noteID>.json` is the note's active slot: unsaved text that replay may write back.
/// `Retained/<record ID>.json` holds detached text. Replay ignores it, and only the user's Discard
/// deletes it.
struct RecoveryStore: Sendable {
    let root: URL
    let fault: StorageFault

    /// Writes the active slot, or throws. Text on disk that `record` does not supersede, such as a
    /// draft from an earlier session, is detached first.
    func persist(_ record: RecoveryRecord) throws {
        try fault(.journal)
        if FileManager.default.fileExists(atPath: url(record.noteID).path) {
            guard let previous = try Self.decode(Data(contentsOf: url(record.noteID))) else {
                throw NoteOperationError.inputOutput(LocalizedStringResource("Existing recovery record needs review", comment: "Error when a recovery journal conflicts with an existing record"))
            }
            guard previous.noteID == record.noteID else { throw NoteOperationError.inputOutput(LocalizedStringResource("Existing recovery identity mismatch", comment: "Error when a recovery journal belongs to a different note")) }
            if !record.supersedes(previous) { try retain(previous) }
        }
        try store(record)
    }

    /// Replaces the record without reading it first. Use only if the caller wrote that record.
    func write(_ record: RecoveryRecord) throws {
        try fault(.journal)
        try store(record)
    }

    private func store(_ record: RecoveryRecord) throws {
        let data = try Self.encode(record)
        try StorageFiles.atomic(data, at: url(record.noteID))
    }

    /// Makes the text durable as a detached record, then empties the active slot.
    /// A damaged slot stays for review.
    func detach(_ record: RecoveryRecord) throws {
        try copyDetached(record)
        guard active(record.noteID) != nil else { return }
        try removeActive(record.noteID)
    }

    /// Makes the same detached records as `detach`, but keeps the active slot.
    func copyDetached(_ record: RecoveryRecord) throws {
        try fault(.journal)
        try retain(record)
        if let previous = active(record.noteID), !record.supersedes(previous) { try retain(previous) }
    }

    /// Drops the detached copy of a record that the active slot still holds in full.
    func dropCopy(ofActive record: RecoveryRecord) {
        let copy = retainedURL(record.id)
        guard active(record.noteID) == record, let data = try? Data(contentsOf: copy),
              (try? Self.decode(data))?.text.hasSameBytes(as: record.text) == true else { return }
        try? FileManager.default.removeItem(at: copy)
    }

    private func retainedURL(_ id: UUID) -> URL {
        root.appendingPathComponent("Retained", isDirectory: true).appendingPathComponent(id.uuidString + ".json")
    }

    /// The readable record in the active slot.
    func active(_ id: NoteID) -> RecoveryRecord? {
        guard let data = try? Data(contentsOf: url(id)) else { return nil }
        return try? Self.decode(data)
    }

    /// True only if the active slot holds this exact revision and text.
    func holds(_ edit: EditSnapshot) -> Bool {
        guard let record = active(edit.id) else { return false }
        return !record.trackingRemoved && record.editRevision == edit.revision && record.text.hasSameBytes(as: edit.text)
    }

    private func removeActive(_ id: NoteID) throws {
        try FileManager.default.removeItem(at: url(id))
        try StorageFiles.syncDirectory(root)
    }

    /// Writes a detached copy, unless it already holds later text of this record. Does not touch the active slot.
    func retain(_ record: RecoveryRecord) throws {
        if let data = try? Data(contentsOf: retainedURL(record.id)), let kept = try? Self.decode(data),
           kept.editRevision > record.editRevision { return }
        var record = record
        record.trackingRemoved = true
        let directory = root.appendingPathComponent("Retained", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try Self.encode(record)
        try StorageFiles.atomic(data, at: directory.appendingPathComponent(record.id.uuidString + ".json"))
        try StorageFiles.syncDirectory(root)
    }

    func load() -> (records: [RecoveryRecord], diagnostics: [String]) {
        var records: [RecoveryRecord] = []
        var diagnostics: [String] = []
        do {
            let retained = root.appendingPathComponent("Retained", isDirectory: true)
            let activeFiles = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            let retainedFiles = FileManager.default.fileExists(atPath: retained.path)
                ? try FileManager.default.contentsOfDirectory(at: retained, includingPropertiesForKeys: nil) : []
            // Compare names, not URLs: the listing can spell the same directory differently.
            let files = activeFiles.map { ($0, detached: false) } + retainedFiles.map { ($0, detached: true) }
            for (file, detached) in files where file.pathExtension == "json" {
                do {
                    guard let record = try Self.decode(Data(contentsOf: file)) else {
                        throw NoteOperationError.inputOutput(LocalizedStringResource("Invalid recovery checksum or version", comment: "Error when a recovery journal file is damaged or from an unsupported version"))
                    }
                    guard detached ? record.trackingRemoved && file.lastPathComponent == record.id.uuidString + ".json"
                        : file.lastPathComponent == url(record.noteID).lastPathComponent else { throw NoteOperationError.inputOutput(LocalizedStringResource("Recovery identity mismatch", comment: "Error when a recovery journal file belongs to a different note")) }
                    if !records.contains(where: { $0.id == record.id }) { records.append(record) }
                } catch { diagnostics.append(String(localized: "Recovery record preserved at \(file.path): \(error.localizedDescription)", comment: "Diagnostic in the note list. The first value is a file path, the second is the system error")) }
            }
        } catch { diagnostics.append(String(localized: "Recovery directory unavailable: \(error.localizedDescription)", comment: "Diagnostic in the note list. The value is the system error")) }
        return (records, diagnostics)
    }

    /// Removes a finished journal from the active slot. Text of another session stays unless it is
    /// `recordID`, the record this session replayed.
    func remove(_ id: NoteID, through revision: EditRevision, session: CollectionToken, recordID: UUID?) throws {
        let file = url(id)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        guard let record = try Self.decode(Data(contentsOf: file)) else { throw NoteOperationError.unavailable }
        guard !record.trackingRemoved, record.editRevision <= revision,
              record.collectionToken == session || record.id == recordID else { return }
        try removeActive(id)
    }

    /// Deletes the draft in the note's active slot. Only for text the user discards.
    func forget(_ id: NoteID) throws {
        try forget([id]).first.map { throw $0.value }
    }

    /// Deletes the draft in the active slot of each note and keeps detached text.
    /// Returns the failure of each note whose slot could not be emptied; the others are still cleaned.
    @discardableResult
    func forget(_ ids: Set<NoteID>) throws -> [NoteID: Error] {
        var failures: [NoteID: Error] = [:]
        for id in ids {
            // A damaged slot stays for review.
            guard let record = active(id) else { continue }
            do {
                if record.trackingRemoved { try retain(record) }
                try FileManager.default.removeItem(at: url(id))
            } catch { failures[id] = error }
        }
        try StorageFiles.syncDirectory(root)
        return failures
    }

    /// Deletes the copies of one record that hold `text`, which the user saw and discards.
    /// The active and the detached copy can differ. The other text stays.
    func discard(_ id: UUID, of noteID: NoteID, text: String) throws {
        if let record = active(noteID), record.id == id, record.text.hasSameBytes(as: text) { try removeActive(noteID) }
        let copy = retainedURL(id)
        guard let data = try? Data(contentsOf: copy), (try? Self.decode(data))?.text.hasSameBytes(as: text) == true else { return }
        try FileManager.default.removeItem(at: copy)
        try StorageFiles.syncDirectory(copy.deletingLastPathComponent())
    }

    /// Version-two wire format: three header lines, then the raw UTF-8 note text.
    ///
    ///     RAMNOTES-JOURNAL 2\n
    ///     <record metadata as one-line JSON, without "text">\n
    ///     <SHA-256 hex of metadata line + "\n" + body>\n
    ///     <body>
    ///
    /// The body is never escaped or base64-encoded, so a journal costs about the note size.
    static let magic = Data("RAMNOTES-JOURNAL 2\n".utf8)
    private static let magicPrefix = Data("RAMNOTES-JOURNAL ".utf8)

    static func encode(_ record: RecoveryRecord) throws -> Data {
        guard var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any] else {
            throw CocoaError(.coderInvalidValue)
        }
        fields["text"] = nil
        let metadata = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        let body = Data(record.text.utf8)
        var data = magic
        data.reserveCapacity(magic.count + metadata.count + body.count + 66)
        data.append(metadata)
        data.append(0x0a)
        data.append(Data(StorageFiles.digest(metadata + [0x0a] + body).utf8))
        data.append(0x0a)
        data.append(body)
        return data
    }

    /// Returns nil for an unsupported version or a bad checksum. Each caller reports its own error.
    /// Malformed content still throws its decoding error. Reads the version-one JSON envelope too.
    static func decode(_ data: Data) throws -> RecoveryRecord? {
        guard data.starts(with: magic) else {
            return data.starts(with: magicPrefix) ? nil : try decodeLegacy(data)
        }
        let rest = data.dropFirst(magic.count)
        guard let metadataEnd = rest.firstIndex(of: 0x0a),
              let checksumEnd = rest[(metadataEnd + 1)...].firstIndex(of: 0x0a) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let metadata = Data(rest[..<metadataEnd])
        let checksum = String(decoding: rest[(metadataEnd + 1)..<checksumEnd], as: UTF8.self)
        let body = Data(rest[(checksumEnd + 1)...])
        guard StorageFiles.digest(metadata + [0x0a] + body) == checksum else { return nil }
        guard var fields = try JSONSerialization.jsonObject(with: metadata) as? [String: Any],
              let text = String(data: body, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        fields["text"] = text
        return try JSONDecoder().decode(RecoveryRecord.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    /// Version one: a JSON envelope around the JSON record (base64) and its digest.
    struct LegacyEnvelope: Codable {
        let version: Int
        let payload: Data
        let checksum: String
    }

    private static func decodeLegacy(_ data: Data) throws -> RecoveryRecord? {
        let envelope = try JSONDecoder().decode(LegacyEnvelope.self, from: data)
        guard envelope.version == 1, StorageFiles.digest(envelope.payload) == envelope.checksum else { return nil }
        return try JSONDecoder().decode(RecoveryRecord.self, from: envelope.payload)
    }

    func url(_ id: NoteID) -> URL { root.appendingPathComponent(id.rawValue.uuidString + ".json") }
}

extension RecoveryRecord {
    /// Replacing `other` with this record loses no text: it is a later state of the same edits.
    /// Revisions restart in each session, so they compare only within one session or one record.
    func supersedes(_ other: RecoveryRecord) -> Bool {
        !other.trackingRemoved && (other.id == id || other.collectionToken == collectionToken)
            && (other.editRevision < editRevision || other.editRevision == editRevision && other.text.hasSameBytes(as: text))
    }
}

/// The only way to write journals. Remembers the last record written per note, so a known
/// record needs no re-read and an unchanged one needs no write. After a failed write, the
/// next write checks the disk again.
struct JournalWriter: Sendable {
    private struct Written {
        let record: RecoveryRecord
        let stamp: StorageFiles.Stamp
    }

    let store: RecoveryStore
    private var written: [NoteID: Written] = [:]

    init(store: RecoveryStore) { self.store = store }

    /// Returns only when the active slot durably holds `record`.
    mutating func persist(_ record: RecoveryRecord) throws {
        let id = record.noteID
        let last = written.removeValue(forKey: id)
        let intact = last != nil && last?.stamp == stamp(id)
        if intact, last?.record == record { written[id] = last; return }
        // A lost or damaged copy of our own older text must not block the newer text.
        if let last, record.supersedes(last.record), intact || store.active(id) == nil {
            try store.write(record)
        } else {
            try store.persist(record)
        }
        written[id] = stamp(id).map { Written(record: record, stamp: $0) }
    }

    private func stamp(_ id: NoteID) -> StorageFiles.Stamp? { try? StorageFiles.stamp(store.url(id)) }

    mutating func detach(_ record: RecoveryRecord) throws {
        written[record.noteID] = nil
        try store.detach(record)
    }

    mutating func remove(_ id: NoteID, through revision: EditRevision, session: CollectionToken, recordID: UUID?) throws {
        written[id] = nil
        try store.remove(id, through: revision, session: session, recordID: recordID)
    }

    mutating func forget(_ id: NoteID) throws {
        written[id] = nil
        try store.forget(id)
    }

    mutating func discard(_ id: UUID, of noteID: NoteID, text: String) throws {
        written[noteID] = nil
        try store.discard(id, of: noteID, text: text)
    }
}
