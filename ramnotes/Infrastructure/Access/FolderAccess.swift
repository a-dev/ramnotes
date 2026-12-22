import ramnotesDomain
import Foundation
import os
import AppKit
import Synchronization

struct FolderAccessHooks: Sendable {
    var bookmark: @Sendable (URL) throws -> Data = { url in
        var fresh = url
        fresh.removeAllCachedResourceValues()
        return try fresh.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }
    var resolve: @Sendable (Data) throws -> (url: URL, stale: Bool) = { data in
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: FolderAccessHooks.resolveOptions,
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            return (url, stale)
        } catch {
            if let volume = FolderAccessHooks.unmountedVolume(of: data) {
                throw NoteOperationError.accessFailure(NoteAccessFailure(reason: .unavailableVolume, domain: NSPOSIXErrorDomain,
                    code: Int(ENODEV), message: "The disk “\(volume.lastPathComponent)” is not connected."))
            }
            throw error
        }
    }

    /// Resolution mounts an ejected volume again, so a note on it becomes available without user action.
    /// Debug builds launched with `--no-volume-mount` keep the volume ejected for disconnected-volume checks.
    static let resolveOptions: URL.BookmarkResolutionOptions = {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--no-volume-mount") { return [.withSecurityScope, .withoutMounting, .withoutUI] }
        #endif
        return .withSecurityScope
    }()

    /// Read the unmounted volume from the bookmark without resolving it.
    static func unmountedVolume(of data: Data) -> URL? {
        guard let values = URL.resourceValues(forKeys: [.volumeURLKey], fromBookmarkData: data),
              let volume = values.volume else { return nil }
        return FileManager.default.fileExists(atPath: volume.path) ? nil : volume
    }
    var start: @Sendable (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }
    var stop: @Sendable (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
}

/// Holds one security-scoped access. Each start has exactly one matching stop.
final class FolderLease: FolderGrant {
    let url: URL
    private let stop: @Sendable (URL) -> Void
    init(url: URL, stop: @escaping @Sendable (URL) -> Void) { self.url = url; self.stop = stop }
    deinit { stop(url) }
}

private final class WeakLease: @unchecked Sendable {
    weak var value: FolderLease?
    init(_ value: FolderLease) { self.value = value }
}

/// Finds a live lease for a URL that carries no security scope of its own.
struct LeaseRegistry: Sendable {
    private var leases: [String: [WeakLease]] = [:]
    private var sweepLimit = 32
    var pathCount: Int { leases.count }

    func live(at path: String) -> FolderLease? { leases[path]?.lazy.compactMap(\.value).last }

    mutating func add(_ lease: FolderLease) {
        // Sweep only after the table doubles, so a pass over many notes stays linear.
        if leases.count >= sweepLimit {
            leases = leases.filter { $0.value.contains { $0.value != nil } }
            sweepLimit = max(32, leases.count * 2)
        }
        leases[lease.url.path, default: []].removeAll { $0.value == nil }
        leases[lease.url.path, default: []].append(WeakLease(lease))
    }
}

final class FolderAccess: Sendable {
    private let leases = Mutex(LeaseRegistry())
    let support: URL
    let hooks: FolderAccessHooks
    var defaultURL: URL { support.appendingPathComponent("Notes", isDirectory: true) }
    let catalog: CatalogFile

    init(support: URL, hooks: FolderAccessHooks = FolderAccessHooks()) {
        self.support = support
        self.hooks = hooks
        catalog = CatalogFile(url: support.appendingPathComponent("collection.json"))
    }

    func acquire(_ url: URL) throws -> FolderLease {
        let canonical = url.standardizedFileURL
        guard !isInsideRecovery(canonical),
              !Self.foldedComponents(recoveryURL).starts(with: Self.foldedComponents(canonical)) else {
            throw NoteOperationError.inputOutput(LocalizedStringResource("The recovery journal directory cannot be the notes folder", comment: "Error when the user picks the recovery journal folder as the notes folder"))
        }
        let lease = try startLease(canonical)
        let values = try canonical.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey])
        guard values.isDirectory == true, values.isSymbolicLink != true, values.isPackage != true else { throw NoteOperationError.unavailable }
        // Open the directory to check access. The scanner lists its contents.
        guard let directory = opendir(canonical.path) else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        closedir(directory)
        return lease
    }

    private var recoveryURL: URL { support.appendingPathComponent("Recovery") }

    /// App volumes usually ignore case, so `recovery` names the same directory as `Recovery`.
    private static func foldedComponents(_ url: URL) -> [String] {
        url.resolvingSymlinksInPath().pathComponents.map { $0.lowercased() }
    }

    private func isInsideRecovery(_ url: URL) -> Bool {
        let recovery = Self.foldedComponents(recoveryURL)
        // The parent also counts, because a new file has no path to resolve yet.
        return [url, url.deletingLastPathComponent()].contains { Self.foldedComponents($0).starts(with: recovery) }
    }

    private func isDefaultURL(_ url: URL) -> Bool { StorageFiles.sameDirectory(url, defaultURL) }

    /// The app container needs no security scope.
    private func isLocal(_ url: URL) -> Bool {
        isDefaultURL(url) || StorageFiles.comparisonPath(url).hasPrefix(StorageFiles.comparisonPath(defaultURL) + "/")
    }

    /// The scope belongs to this URL value, not to its path. Each grant starts its own scope, so a new
    /// Open panel or bookmark grant never depends on an older lease that may no longer work.
    /// A URL derived from a granted folder has no scope. It shares a live lease at the same path.
    private func startLease(_ url: URL, sharing: Bool = true) throws -> FolderLease {
        let local = isLocal(url)
        guard local || hooks.start(url) else {
            guard sharing, let existing = liveLease(at: url) else { throw NoteOperationError.permissionDenied }
            return existing
        }
        let release: @Sendable (URL) -> Void
        if local { release = { _ in } } else { release = hooks.stop }
        let lease = FolderLease(url: url, stop: release)
        leases.withLock { $0.add(lease) }
        return lease
    }

    private func liveLease(at url: URL) -> FolderLease? { leases.withLock { $0.live(at: url.path) } }

    func descriptor(for lease: FolderLease, scope: NoteAccessDescriptor.Scope = .folder) throws -> NoteAccessDescriptor {
        let local = isLocal(lease.url)
        return NoteAccessDescriptor(url: lease.url, bookmark: local && scope != .file ? nil : try hooks.bookmark(lease.url),
                                    scope: local && scope != .file ? .appContainer : scope)
    }

    /// One bookmark per URL in the same order, or nil where macOS refuses. A first launch needs one for each
    /// note, so a few threads share the work. Blocks until all are done.
    func bookmarks(for urls: [URL]) -> [Data?] {
        let results = Mutex([Data?](repeating: nil, count: urls.count)), workers = min(4, urls.count)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for index in stride(from: worker, to: urls.count, by: workers) {
                let bookmark = try? hooks.bookmark(urls[index])
                results.withLock { $0[index] = bookmark }
            }
        }
        return results.withLock { $0 }
    }

    /// Resolves the bookmark, starts access, then renews a stale bookmark. The caller saves the result.
    func restore(_ descriptor: NoteAccessDescriptor) throws -> (FolderLease, NoteAccessDescriptor) {
        let resolved: (url: URL, stale: Bool)?
        do { resolved = try descriptor.bookmark.map(hooks.resolve) }
        catch {
            let failure = NoteFailureMapping.accessFailure(error, bookmark: true)
            Log.access.error("bookmark resolve failed scope=\(String(describing: descriptor.scope), privacy: .public) error=\(error.localizedDescription, privacy: .private)")
            let reason = failure.reason == .unavailableVolume ? .unavailableVolume : descriptor.scope == .file ? .staleBookmark : failure.reason
            throw NoteOperationError.accessFailure(NoteAccessFailure(reason: reason,
                domain: failure.domain, code: failure.code, message: failure.message))
        }
        let url = (resolved?.url ?? descriptor.url).standardizedFileURL
        let lease: FolderLease
        do { lease = try startLease(url) }
        catch {
            Log.access.error("access start failed path=\(url.path, privacy: .private) error=\(error.localizedDescription, privacy: .private)")
            throw NoteOperationError.accessFailure(NoteFailureMapping.accessFailure(error, bookmark: true))
        }
        var updated = descriptor
        updated.url = url
        if resolved?.stale == true { updated.bookmark = try hooks.bookmark(url) }
        return (lease, updated)
    }

    /// Retains the URL grant returned by NSSavePanel, including for a not-yet-created file.
    func acquireDestinationFile(_ url: URL) throws -> FolderLease {
        let canonical = url.standardizedFileURL
        guard canonical.isFileURL, NoteFileExtension(urlPathExtension: canonical.pathExtension) != nil,
              !isInsideRecovery(canonical) else {
            throw NoteOperationError.invalidFilename
        }
        return try startLease(canonical)
    }

    func acquireFile(_ url: URL) throws -> FolderLease {
        let lease: FolderLease
        do { lease = try startLease(url.standardizedFileURL, sharing: false) }
        catch NoteOperationError.permissionDenied {
            // A dropped URL can have a sandbox grant without a security scope. Resolve its bookmark to obtain the scope.
            let scoped = (try? hooks.resolve(hooks.bookmark(url)).url) ?? url
            lease = try startLease(scoped.standardizedFileURL)
        }
        let canonical = lease.url
        guard !isInsideRecovery(canonical),
              try StorageFiles.supported(canonical) else { throw NoteOperationError.unavailable }
        // Scope remains active through validation, bookmark creation, and all later file work.
        _ = try hooks.bookmark(canonical)
        return lease
    }

    func restore() throws -> FolderLease {
        try restore(from: self.catalog.load()).lease
    }

    /// Resolves the default folder from an already-loaded catalog. `current` is true when the
    /// stored descriptor still names this folder with a fresh bookmark, so no rewrite is needed.
    func restore(from catalog: CollectionCatalog) throws -> (lease: FolderLease, current: Bool) {
        guard let stored = catalog.defaultFolder, let bookmark = stored.bookmark else {
            let lease = try acquire(defaultURL)
            return (lease, catalog.defaultFolder == NoteAccessDescriptor(url: lease.url, bookmark: nil, scope: .appContainer))
        }
        let resolved = try hooks.resolve(bookmark)
        let lease = try acquire(resolved.url)
        return (lease, !resolved.stale && stored.url.path == lease.url.path && !isDefaultURL(lease.url))
    }

    /// Saves the descriptor into `catalog`, which the caller loaded during this actor turn.
    func commit(_ lease: FolderLease, into catalog: inout CollectionCatalog) throws {
        let bookmark = isDefaultURL(lease.url) ? nil : try hooks.bookmark(lease.url)
        let descriptor = NoteAccessDescriptor(url: lease.url, bookmark: bookmark,
            scope: bookmark == nil ? .appContainer : .folder)
        guard catalog.defaultFolder != descriptor else { return }
        catalog.defaultFolder = descriptor
        try self.catalog.save(catalog)
    }

    @MainActor static func chooseFolder(startInDocuments: Bool = false) -> URL? {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.canCreateDirectories = true
        if startInDocuments, let account = getpwuid(getuid()) {
            // The sandbox's Documents URL points inside the app container.
            picker.directoryURL = URL(fileURLWithPath: String(cString: account.pointee.pw_dir))
                .appendingPathComponent("Documents", isDirectory: true)
        }
        picker.prompt = String(localized: "Choose Notes Folder", comment: "Button of the folder panel that selects the default notes folder")
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
        while picker.runModal() == .OK, let url = picker.url {
            let path = url.resolvingSymlinksInPath().pathComponents
            if !path.starts(with: home.pathComponents) || !home.pathComponents.contains("Containers") {
                return url
            }
            NSAlert(error: NoteOperationError.permissionDenied).runModal()
        }
        return nil
    }
}
