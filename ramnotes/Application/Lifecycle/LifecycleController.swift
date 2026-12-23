import ramnotesDomain
import Foundation

/// Runs startup, folder changes, format conversion, and Quit one at a time.
/// Only the current token can publish results.
@MainActor
final class LifecycleController {
    enum State: Equatable {
        case idle, loading, ready, retrying, switching, converting, quitting, failed

        /// A transaction owns the store and the editors until it ends.
        var isTransaction: Bool {
            switch self {
            case .retrying, .switching, .converting, .quitting: true
            case .idle, .loading, .ready, .failed: false
            }
        }
    }
    /// An unfinished load has no notes to show, and Quit must not open windows.
    var canPresentList: Bool {
        switch state {
        case .ready, .failed, .retrying, .switching, .converting: true
        case .idle, .loading, .quitting: false
        }
    }
    private var observed: (any NoteNotifications)?
    /// Advances when an observation starts or stops. Work suspended under an older value must not install its result.
    private var observation = 0
    private var eventTask: Task<Void, Never>?
    private(set) var state: State = .idle
    private(set) var token = UUID()
    private var operation: Task<Void, Never>?
    private var pendingReveal = false
    /// Set from the Quit request until Quit fails. No other transaction or reveal can start then.
    private var quitRequested = false
    private var transactionWaiters: [CheckedContinuation<Void, Never>] = []
    var reveal: () -> Void = {}
    var busy: Bool { operation != nil || state.isTransaction }

    /// Events published before the current subscription, and events received since.
    private var publishedBeforeObservation = 0
    private var receivedEvents = 0
    private var deliveryWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    deinit { eventTask?.cancel() }

    func stopObservation() {
        observation &+= 1
        eventTask?.cancel()
        eventTask = nil
        releaseDeliveryWaiters(all: true)
    }

    func observe(_ store: any NoteNotifications, receive: @escaping (NoteEvent) -> Void) async {
        stopObservation()
        let current = observation
        observed = store
        let subscription = await store.subscribe()
        guard current == observation else { return }
        publishedBeforeObservation = subscription.published
        receivedEvents = 0
        eventTask = Task { [weak self] in
            for await event in subscription.events {
                guard let self, current == self.observation else { return }
                receive(event)
                receivedEvents += 1
                releaseDeliveryWaiters(all: false)
            }
            // The stream ended, so nobody else can release the waiters.
            guard let self, current == self.observation else { return }
            stopObservation()
        }
    }

    /// Waits until every event the store has published so far has been received.
    /// A flush publishes `.saved` asynchronously; state captured before it arrives is stale.
    func awaitPublishedEvents() async {
        guard let store = observed, eventTask != nil else { return }
        let current = observation
        let published = await store.publishedEventCount()
        guard current == observation else { return }
        let target = published - publishedBeforeObservation
        guard receivedEvents < target else { return }
        await withCheckedContinuation { deliveryWaiters.append((target, $0)) }
    }

    private func releaseDeliveryWaiters(all: Bool) {
        let ready = deliveryWaiters.filter { all || $0.target <= receivedEvents }
        deliveryWaiters.removeAll { all || $0.target <= receivedEvents }
        for waiter in ready { waiter.continuation.resume() }
    }

    func requestReveal() {
        guard !quitRequested else { return }
        guard state == .ready || state == .failed else { pendingReveal = true; return }
        reveal()
    }

    /// The user hid the notes after asking for them.
    func cancelPendingReveal() { pendingReveal = false }

    func initialize(_ load: @escaping (UUID) async -> Bool) async {
        if let operation { await operation.value; return }
        guard !busy, state != .ready else { return }
        state = .loading
        let current = UUID()
        token = current
        let task = Task { [weak self] in
            let success = await load(current)
            guard let self, self.token == current else { return }
            self.state = success ? .ready : .failed
            self.operation = nil
            if self.pendingReveal && !self.quitRequested { self.pendingReveal = false; self.reveal() }
        }
        operation = task
        await task.value
    }

    func isCurrent(_ candidate: UUID) -> Bool { token == candidate && state != .quitting }

    /// Another operation can start before this resumes, so check again.
    private func waitUntilIdle() async {
        while busy {
            if let operation { await operation.value }
            else { await withCheckedContinuation { transactionWaiters.append($0) } }
        }
    }

    /// Rejects a transaction while another one runs or Quit waits. Quit waits for the running
    /// change before it takes its lock, so no store is replaced during the quit flush.
    /// `prepare` runs before the editors lock. On failure, releases only this operation's lock.
    @discardableResult
    func transact<T>(_ next: State, editors: @escaping () -> (any LifecycleEditors)?,
                  prepare: () async throws -> Void = {},
                  captureGeometry: @escaping () -> Void = {},
                  flushMetadata: @escaping () async throws -> Void,
                  commit: () async throws -> T) async throws -> T {
        // An earlier Quit request owns `quitRequested` and clears it if it fails.
        guard !quitRequested else { throw CancellationError() }
        if next == .quitting {
            quitRequested = true
            pendingReveal = false
            await waitUntilIdle()
        } else if busy { throw CancellationError() }
        defer {
            let waiters = transactionWaiters
            transactionWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        let previous = state
        state = next
        let current = UUID()
        token = current
        var locked: (any LifecycleEditors)?
        var lock: UUID?
        let result: T
        do {
            try await prepare()
            locked = editors()
            lock = locked?.beginEditingLock()
            if next != .retrying {
                if next == .switching || next == .converting { try await locked?.flushForDefaultFolderChange() }
                else if next == .quitting { try await locked?.flushForQuit() }
                else { try await locked?.flush() }
                // Positions must describe the saved file, so apply the flush's events first.
                await awaitPublishedEvents()
                captureGeometry()
                try await flushMetadata()
            }
            try Task.checkCancellation()
            result = try await commit()
            // A conversion does not repair a failed load.
            if next != .quitting { state = next == .converting ? previous : .ready }
        } catch {
            if next == .quitting { quitRequested = false }
            state = previous
            if let lock { locked?.endEditingLock(lock) }
            if pendingReveal && !quitRequested { pendingReveal = false; reveal() }
            throw error
        }
        if next != .quitting {
            if let lock { locked?.endEditingLock(lock) }
            if pendingReveal && !quitRequested { pendingReveal = false; reveal() }
        }
        return result
    }

    /// Format conversion renames notes that editors may show. As in Move To, editors end
    /// composition and deliver their text first, and stay locked until the renames finish.
    func withFlushedEditors<T>(_ editors: (any LifecycleEditors)?,
                               perform: () async throws -> T) async throws -> T {
        try await transact(.converting, editors: { editors }, flushMetadata: {}, commit: perform)
    }
}


/// Locks and flushes live editor buffers; geometry persistence is supplied separately.
@MainActor
protocol LifecycleEditors: AnyObject {
    func beginEditingLock() -> UUID
    func endEditingLock(_ token: UUID)
    func flush() async throws
    func flushForDefaultFolderChange() async throws
    func flushForQuit() async throws
}

protocol DefaultFolderChanging: Sendable {
    var collectionToken: CollectionToken { get async }
    func prepareDefaultFolder(to url: URL, moveExisting: Bool, from token: CollectionToken) async throws -> PreparedDefaultFolderChange
    func commitDefaultFolder(_ prepared: PreparedDefaultFolderChange) async throws -> DefaultFolderChangeResult
    func retryDefaultFolderChange(_ id: UUID, from token: CollectionToken) async throws -> DefaultFolderChangeResult
}

extension LifecycleController {
    func changeDefaultFolder(to url: URL, moveExisting: Bool, using storage: any DefaultFolderChanging,
                             editors: @escaping () -> (any LifecycleEditors)?,
                             captureGeometry: @escaping () -> Void,
                             flushMetadata: @escaping () async throws -> Void,
                             willCommit: @escaping () -> Void,
                             didCommit: @escaping (DefaultFolderChangeResult) async -> Void) async throws {
        var prepared: PreparedDefaultFolderChange?
        try await transact(.switching, editors: editors, prepare: {
            prepared = try await storage.prepareDefaultFolder(to: url, moveExisting: moveExisting, from: await storage.collectionToken)
        }, captureGeometry: captureGeometry, flushMetadata: flushMetadata) {
            guard let prepared else { throw NoteOperationError.unavailable }
            willCommit()
            let result = try await storage.commitDefaultFolder(prepared)
            await didCommit(result)
        }
    }

    func retryDefaultFolder(_ id: UUID, from token: CollectionToken, using storage: any DefaultFolderChanging,
                            editors: @escaping () -> (any LifecycleEditors)?,
                            captureGeometry: @escaping () -> Void,
                            flushMetadata: @escaping () async throws -> Void,
                            willCommit: @escaping () -> Void,
                            didCommit: @escaping (DefaultFolderChangeResult) async -> Void) async throws {
        try await transact(.switching, editors: editors, captureGeometry: captureGeometry, flushMetadata: flushMetadata) {
            willCommit()
            let result = try await storage.retryDefaultFolderChange(id, from: token)
            await didCommit(result)
        }
    }
}
