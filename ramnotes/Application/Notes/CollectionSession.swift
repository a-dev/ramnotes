import ramnotesDomain
import Foundation

/// Per-note state for one collection token. Moves and default-folder changes keep
/// the highest edit revisions.
struct CollectionSession {
    var saveTasks: [NoteID: Task<Void, Never>] = [:]
    var writing: Set<NoteID> = []
    var lastWritten: [NoteID: FileRevision] = [:]
    var ownBases: [NoteID: Set<String>] = [:]
    struct Completion {
        let revision: EditRevision
        /// The text of the edit. The file can hold it with other line endings.
        let text: String
        let result: SaveResult
    }
    private(set) var completions: [NoteID: Completion] = [:]
    /// The latest finished edit, or `.zero` before the first one.
    func completedRevision(of id: NoteID) -> EditRevision { completions[id]?.revision ?? .zero }

    mutating func complete(_ edit: EditSnapshot, result: SaveResult) {
        completions[edit.id] = Completion(revision: edit.revision, text: edit.text, result: result)
    }
    /// Our bytes for `edit` are in the file. A later edit from the same base is then our own
    /// advance, even if the save failed after the write.
    mutating func recordWrite(_ edit: EditSnapshot, fileRevision: FileRevision) {
        lastWritten[edit.id] = fileRevision
        if let base = edit.baseRevision { ownBases[edit.id, default: []].insert(base.fingerprint) }
    }
    var retryCounts: [NoteID: Int] = [:]
    var journalRecords: [NoteID: RecoveryRecord] = [:]
    /// The pacing of one note's journal writes (see `StoreTiming.journalDebounce`).
    struct JournalTimer {
        /// The last write, by the store clock.
        var writtenAt: Date
        /// A typing journal not yet on disk.
        var waiting: RecoveryRecord?
        var task: Task<Void, Never>?

        /// Drops the waiting record and its task. The last write time still paces the next one.
        mutating func stop() {
            waiting = nil
            task?.cancel()
            task = nil
        }
    }
    var journalTimers: [NoteID: JournalTimer] = [:]
    var knownLocations: [NoteID: URL] = [:]
    /// The open conflict window of each source note: later edits on the same stale base
    /// update this recovery note instead of creating another one.
    var conflictRecoveries: [NoteID: ConflictRecovery] = [:]

    /// Drops every per-note entry of `id`, including conflict windows where it is the source or the recovery note.
    mutating func forget(_ id: NoteID) {
        saveTasks.removeValue(forKey: id)?.cancel()
        writing.remove(id)
        lastWritten[id] = nil
        ownBases[id] = nil
        completions[id] = nil
        retryCounts[id] = nil
        journalRecords[id] = nil
        journalTimers.removeValue(forKey: id)?.task?.cancel()
        knownLocations[id] = nil
        conflictRecoveries[id] = nil
        conflictRecoveries = conflictRecoveries.filter { $0.value.recoveryNoteID != id }
    }

    /// The note now has a different file. What this session wrote to the old file proves nothing about it.
    mutating func rebind(_ id: NoteID) {
        saveTasks.removeValue(forKey: id)?.cancel()
        lastWritten[id] = nil
        ownBases[id] = nil
        retryCounts[id] = nil
        journalRecords[id] = nil
        conflictRecoveries[id] = nil
    }

    func cancelSaves() { for task in Array(saveTasks.values) + journalTimers.values.compactMap(\.task) { task.cancel() } }
}
