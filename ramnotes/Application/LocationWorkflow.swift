import ramnotesDomain
import Foundation

/// Live-buffer work stays with the editor. The application owns location requests and sequencing.
@MainActor
protocol LocationEditor: AnyObject {
    var note: NoteSnapshot { get }
    func beginEditingLock(_ token: UUID) -> UUID
    func endEditingLock(_ token: UUID)
    func prepareForTrackingRemoval() async throws
    /// Ends the composition and delivers the text. A first move also saves it. A retry cannot save before
    /// the move ends, so its text stays journaled and follows the note.
    func prepareForMove(retrying: Bool) async throws -> EditRevision
    func acceptLocation(_ note: NoteSnapshot)
}

@MainActor
final class LocationWorkflow {
    private let notes: any NoteLocations
    init(notes: any NoteLocations) { self.notes = notes }

    private func withEditor<T>(_ editor: (any LocationEditor)?,
                               perform: () async throws -> T) async throws -> T {
        let lock = editor?.beginEditingLock(UUID())
        defer { if let lock { editor?.endEditingLock(lock) } }
        return try await perform()
    }

    func move(_ expected: NoteSnapshot, to target: URL, retry: UUID? = nil,
              editor: (any LocationEditor)? = nil) async throws -> NoteMoveResult {
        return try await withEditor(editor) {
            if let retry {
                guard editor.map({ $0.note.collectionToken == expected.collectionToken }) ?? true else { throw NoteOperationError.staleCollection }
                _ = try await editor?.prepareForMove(retrying: true)
                let result = try await notes.retryLocationOperation(retry)
                await acceptLocation(of: result, collectionToken: expected.collectionToken, editor: editor)
                return result
            }
            let current: NoteSnapshot
            // Nil: the unsaved edits of a closed note are only in storage, which saves them before the move.
            var revision: EditRevision?
            if let editor {
                guard editor.note.collectionToken == expected.collectionToken,
                      editor.note.locationRevision == expected.locationRevision else { throw NoteOperationError.staleLocation }
                revision = try await editor.prepareForMove(retrying: false)
                current = editor.note
            } else {
                current = try await notes.read(expected.id, collectionToken: expected.collectionToken)
                guard current.locationRevision == expected.locationRevision else { throw NoteOperationError.staleLocation }
            }
            let result = await notes.moveNote(current.id, to: target, collectionToken: current.collectionToken,
                locationRevision: current.locationRevision, editRevision: revision)
            await acceptLocation(of: result, collectionToken: current.collectionToken, editor: editor)
            return result
        }
    }

    /// The move is durable now, so a failed read cannot fail it. The change event also brings the location.
    private func acceptLocation(of result: NoteMoveResult, collectionToken: CollectionToken,
                                editor: (any LocationEditor)?) async {
        guard case .moved = result.outcome, let editor,
              let moved = try? await notes.read(result.location.id, collectionToken: collectionToken) else { return }
        editor.acceptLocation(moved)
    }

    func renewAccess(_ expected: NoteSnapshot, file: any FileGrant, editor: (any LocationEditor)? = nil) async throws -> NoteSnapshot {
        try await withEditor(editor) {
            if let editor {
                guard editor.note.collectionToken == expected.collectionToken,
                      editor.note.locationRevision == expected.locationRevision else { throw NoteOperationError.staleLocation }
                try await editor.prepareForTrackingRemoval()
            }
            return try await notes.renewFileAccess(expected.id, file: file,
                collectionToken: expected.collectionToken, locationRevision: expected.locationRevision)
        }
    }

    func renewAccess(_ expected: NoteSnapshot, at fileURL: URL, editor: (any LocationEditor)? = nil) async throws -> NoteSnapshot {
        try await renewAccess(expected, file: try await notes.acquireFile(fileURL), editor: editor)
    }

    func relink(_ expected: NoteSnapshot, file: any FileGrant,
                editor: (any LocationEditor)? = nil) async throws -> NoteSnapshot {
        try await withEditor(editor) {
            if let editor {
                guard editor.note.collectionToken == expected.collectionToken,
                      editor.note.locationRevision == expected.locationRevision else { throw NoteOperationError.staleLocation }
                try await editor.prepareForTrackingRemoval()
            }
            return try await notes.relinkNote(expected.id, file: file,
                collectionToken: expected.collectionToken, locationRevision: expected.locationRevision)
        }
    }

    func relink(_ expected: NoteSnapshot, to url: URL,
                editor: (any LocationEditor)? = nil) async throws -> NoteSnapshot {
        try await relink(expected, file: try await notes.acquireFile(url), editor: editor)
    }

    func removeTracking(_ expected: NoteSnapshot, editor: (any LocationEditor)? = nil) async throws {
        try await withEditor(editor) {
            try await editor?.prepareForTrackingRemoval()
            try await notes.removeUnavailableNote(expected.id, collectionToken: expected.collectionToken,
                locationRevision: expected.locationRevision)
        }
    }
}
