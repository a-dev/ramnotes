import ramnotesDomain
import Foundation

/// A value that replaces any earlier value with the same key.
protocol LatestWinsKeyed: Sendable {
    associatedtype Key: Hashable & Sendable
    var key: Key { get }
}

/// Writes one value at a time and keeps only the latest pending value per key.
/// A failed value waits for a retry. A newer value for that key replaces it and retries.
/// A key with a delay collects a burst of values into one write.
@MainActor
final class LatestWinsQueue<Value: LatestWinsKeyed> {
    typealias Key = Value.Key
    private struct Submission {
        let sequence: UInt64
        let value: Value
    }
    private let write: @Sendable (Value) async throws -> Void
    private let delay: (Key) -> Duration
    /// Keys that still collect values. The timer of the first value ends the wait, so a steady stream is written too.
    private var delays: [Key: Task<Void, Never>] = [:]
    var failed: ((Key, Error) -> Void)?
    private var sequence: UInt64 = 0
    private var submitted: [Key: UInt64] = [:]
    private var persisted: [Key: UInt64] = [:]
    private var pending: [Key: Submission] = [:]
    private var failures: [Key: Error] = [:]
    private var worker: Task<Void, Never>?
    var pendingCount: Int { pending.count }

    init(delay: @escaping (Key) -> Duration = { _ in .zero }, write: @escaping @Sendable (Value) async throws -> Void) {
        self.delay = delay
        self.write = write
    }

    func submit(_ value: Value) {
        sequence += 1
        submitted[value.key] = sequence
        pending[value.key] = Submission(sequence: sequence, value: value)
        // A new value counts as a retry. Otherwise one brief failure blocks the key until flush.
        failures.removeValue(forKey: value.key)
        collect(value.key)
        start()
    }
    private func collect(_ key: Key) {
        let delay = delay(key)
        guard delay > .zero, delays[key] == nil else { return }
        delays[key] = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.delays[key] = nil
            self?.start()
        }
    }
    /// Writes collected values now. Does not wait for the writes.
    func writeNow() {
        for task in delays.values { task.cancel() }
        delays.removeAll()
        start()
    }
    private func start() {
        guard worker == nil,
              let (key, submission) = pending
                .filter({ failures[$0.key] == nil && delays[$0.key] == nil })
                .min(by: { $0.value.sequence < $1.value.sequence }) else { return }
        pending.removeValue(forKey: key)
        worker = Task { [self] in
            do {
                try await write(submission.value)
                persisted[key] = submission.sequence
                failures.removeValue(forKey: key)
            } catch {
                if pending[key] == nil {
                    pending[key] = submission
                    failures[key] = error
                    failed?(key, error)
                }
            }
            worker = nil
            start()
        }
    }
    /// Waits for the values submitted before this call. A newer saved value also counts.
    /// Does not wait for later writes. Cancelling stops only this caller's wait, not the writer.
    func flush() async throws {
        try Task.checkCancellation()
        let targets = submitted
        failures.removeAll() // A flush retries earlier failures once.
        writeNow()
        while targets.contains(where: { persisted[$0.key, default: 0] < $0.value }) {
            if let worker { await worker.value }
            try Task.checkCancellation()
            for (key, target) in targets where persisted[key, default: 0] < target {
                if let error = failures[key] { throw error }
            }
            writeNow()
        }
    }
}

/// Metadata snapshots, one destination file each.
enum MetadataSnapshot: LatestWinsKeyed {
    enum Destination: Hashable, Sendable {
        case settings, collection
    }
    case settings(AppSettings), collection(CollectionMetadata)
    var key: Destination {
        switch self {
        case .settings: .settings
        case .collection: .collection
        }
    }
}

typealias MetadataPersistence = LatestWinsQueue<MetadataSnapshot>

extension LatestWinsQueue where Value == MetadataSnapshot {
    convenience init(store: MetadataStore) {
        // One focus change reports several times, and a reveal reports once for each window.
        self.init(delay: { $0 == .collection ? .milliseconds(500) : .zero }) { value in
            switch value {
            case let .settings(value): try await store.saveSettings(value)
            case let .collection(value): try await store.saveCollection(value)
            }
        }
    }
}
