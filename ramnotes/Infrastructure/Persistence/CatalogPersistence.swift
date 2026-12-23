import Foundation
import Synchronization

/// Version-one catalog codec and corruption-preserving atomic persistence.
enum CatalogPersistence {
    static func load(at url: URL) throws -> CollectionCatalog {
        guard FileManager.default.fileExists(atPath: url.path) else { return CollectionCatalog() }
        let value = try JSONDecoder().decode(CollectionCatalog.self, from: Data(contentsOf: url))
        try validate(value)
        return value
    }
    static func validate(_ value: CollectionCatalog) throws {
        let version = value.version, notes = value.notes, operations = value.operations, defaultBatches = value.defaultBatches
        guard version == 1, notes.allSatisfy({ $0.key == $0.value.id }),
              Set(notes.values.map { RegistrationKey(parentResource: $0.parentResource, path: $0.path) }).count == notes.count,
              operations.allSatisfy({ $0.key == $0.value.id && $0.value.noteID == $0.value.source.id }),
              defaultBatches.allSatisfy({ $0.key == $0.value.id && Set($0.value.entries.map { $0.source.id }).count == $0.value.entries.count }) else {
            throw NoteOperationError.inputOutput(LocalizedStringResource("The collection catalog is invalid or unsupported. Its original file was preserved.", comment: "Error when the catalog file of tracked notes cannot be read"))
        }
    }
    static func save(_ value: CollectionCatalog, at url: URL) throws {
        try CatalogFile(url: url).save(value)
    }
}

/// `collection.json` of one store. Decodes the file only when it differs from the last read or write.
final class CatalogFile: Sendable {
    let url: URL
    private let known = Mutex(StorageFiles.KnownContent<CollectionCatalog>())

    init(url: URL) { self.url = url }

    func load() throws -> CollectionCatalog {
        try known.withLock { known in
            if let value = known.value(at: url) { return value }
            let stamp = try? StorageFiles.stamp(url)
            let value = try CatalogPersistence.load(at: url)
            known.record(value, stamp: stamp)
            return value
        }
    }

    func save(_ value: CollectionCatalog) throws {
        try CatalogPersistence.validate(value)
        // Never overwrite a corrupt file, even one that became corrupt after startup.
        _ = try load()
        let data = try JSONEncoder().encode(value)
        try known.withLock { known in
            try StorageFiles.atomic(data, at: url)
            known.record(value, stamp: try? StorageFiles.stamp(url))
        }
    }
}
