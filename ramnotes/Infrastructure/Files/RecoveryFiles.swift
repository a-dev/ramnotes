import ramnotesDomain
import Foundation
import Darwin

/// Exclusive recovery-file creation and verification, separate from the journal /
/// catalog checkpoints sequenced by the serialized recovery workflow.
enum RecoveryFiles {
    static func createOrVerify(_ record: RecoveryRecord) throws -> FileResourceID? {
        guard let promotion = record.promotion else { throw NoteOperationError.unavailable }
        let data = Data(record.text.utf8)
        try StorageFiles.requireNoteSize(data)
        var occupied = false
        if promotion.createdResource == nil {
            do { try StorageFiles.create(data, at: promotion.url) }
            catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST) { occupied = true }
        }
        // Check the bytes and take the identity under one claim, so both describe the same file.
        return try StorageFiles.coordinateReading(promotion.url) { claimed in
            let resource = try StorageFiles.fileResourceID(claimed)
            // Once creation is checkpointed, matching bytes cannot substitute for identity.
            if let recorded = promotion.createdResource, resource != recorded { throw NoteOperationError.conflict }
            let found: Data?
            do { found = try StorageFiles.readNote(claimed) }
            catch NoteOperationError.fileTooLarge { found = nil }
            guard found == data else {
                if occupied { throw NoteOperationError.destinationOccupied }
                throw NoteOperationError.inputOutput(LocalizedStringResource("Recovery verification failed", comment: "Error when a recovery file does not match the saved text"))
            }
            return resource
        }
    }
}

/// Export recovery text off the main actor and verify the written bytes.
struct VerifiedRecoveryExporter: RecoveryTextExporting {
    func exportRecoveryText(_ data: Data, to url: URL) async throws {
        try await Task.detached(priority: .utility) {
            try StorageFiles.export(data, to: url)
        }.value
    }
}
