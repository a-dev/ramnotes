import ramnotesDomain
import Foundation
import AppKit
import CryptoKit
import Darwin
import Synchronization

/// Synchronous file operations. Call blocking operations outside the main actor.
enum StorageFiles {
    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// The path to use when two locations are compared. It resolves symlinks in the parent folder, so
    /// `/alias/Notes/a.md` and `/real/Notes/a.md` match. Stored paths keep the spelling they have.
    /// The last component stays as it is: a symlink is not the file that it points to.
    static func comparisonPath(_ url: URL) -> String {
        url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
    }

    static func sameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        // Different names never match. Checking them first avoids disk access for unrelated locations.
        lhs.standardizedFileURL.path == rhs.standardizedFileURL.path
            || lhs.lastPathComponent == rhs.lastPathComponent && comparisonPath(lhs) == comparisonPath(rhs)
    }

    /// The same rule for folders. A folder that is itself a symlink matches its target.
    static func sameDirectory(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL.path == rhs.standardizedFileURL.path
            || lhs.resolvingSymlinksInPath().path == rhs.resolvingSymlinksInPath().path
    }

    /// The folder part of a file path. Cheaper than a URL when a scan asks for every note.
    static func parentPath(_ path: String) -> String {
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    static func createDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static func childNames(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
    }

    /// The hard-link count, or nil when the file system does not report one.
    static func linkCount(_ url: URL) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.referenceCount] as? NSNumber)?.intValue
    }

    static func startDownloading(_ url: URL) throws {
        do { try FileManager.default.startDownloadingUbiquitousItem(at: url) }
        catch {
            guard isDatalessOutsideCloud(url) else { throw error }
            DatalessDownloads.start(url)
        }
    }

    /// Another file provider, for example Dropbox, holds the content. iCloud state does not describe it.
    private static func isDatalessOutsideCloud(_ url: URL) -> Bool {
        isDataless(url) && !FileManager.default.isUbiquitousItem(at: url)
    }

    /// The content is not on this Mac. A read, or a coordinated claim, would wait for the download.
    static func isPlaceholder(_ url: URL) throws -> Bool {
        var url = url
        url.removeAllCachedResourceValues()
        return try isDataless(url)
            || url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus == .notDownloaded
    }

    /// Requests the download of a placeholder and throws a failure that a save retries.
    static func requireDownloaded(_ url: URL, startDownload: (URL) throws -> Void = startDownloading,
                                  isPlaceholder: (URL) throws -> Bool = isPlaceholder) throws {
        // File events and app activation reconcile availability after the request.
        if try isPlaceholder(url) { throw cloudPlaceholderFailure(at: url, startDownload: startDownload) }
    }

    static func digest(_ data: Data) -> String {
        let hex = Array("0123456789abcdef".utf8)
        var out = [UInt8](); out.reserveCapacity(64)
        for byte in SHA256.hash(data: data) { out.append(hex[Int(byte >> 4)]); out.append(hex[Int(byte & 0x0f)]) }
        return String(decoding: out, as: UTF8.self)
    }

    /// The key of a folder. Without a stable ID it is the path.
    static func resourceID(_ folder: URL) throws -> FolderResourceID {
        try stableFolderID(folder) ?? .path(folder.standardizedFileURL.path)
    }

    /// Nil when the volume gives the folder no stable ID.
    static func stableFolderID(_ folder: URL) throws -> FolderResourceID? {
        try stableID(folder).map { FolderResourceID(volumeUUID: $0.volume, fileID: $0.file) }
    }

    /// Nil when there is no file ID. Note identities keep the nil.
    static func fileResourceID(_ file: URL) throws -> FileResourceID? {
        try stableID(file).map { FileResourceID(volumeUUID: $0.volume, fileID: $0.file) }
    }

    private static func fileResourceID(_ values: URLResourceValues) -> FileResourceID? {
        stableID(values).map { FileResourceID(volumeUUID: $0.volume, fileID: $0.file) }
    }

    /// Volume UUID plus file ID. Both stay the same when the volume is ejected and mounted again,
    /// unlike volumeIdentifier and fileResourceIdentifier, which change on every mount.
    /// Nil when the file system gives no volume UUID or file ID (for example, some FAT and network volumes).
    private static func stableID(_ url: URL) throws -> (volume: String, file: UInt64)? {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        return stableID(try fresh.resourceValues(forKeys: [.volumeUUIDStringKey, .fileIdentifierKey]))
    }

    private static func stableID(_ values: URLResourceValues) -> (volume: String, file: UInt64)? {
        guard let volume = values.volumeUUIDString, let file = values.fileIdentifier else { return nil }
        return (volume, file)
    }

    /// Cheap check that a file is unchanged. ctime catches a same-size rewrite that restores
    /// an old mtime. The resource ID catches atomic replacement.
    struct Stamp: Equatable {
        let resource: String
        let size: Int
        let modified: Date
        let changed: Date
        let created: Date?
        /// Whether the file has the filesystem's dataless flag. An eviction or a download changes it. The
        /// iCloud download status costs more than all other fields together and says nothing more here.
        var dataless = false
        /// False for a symlink, which can otherwise have the stamp of the file that it replaced.
        var isRegularFile = true
        /// The identity that `fileResourceID` returns, read together with the other fields.
        var fileID: FileResourceID? = nil

        /// Eviction keeps the file ID, size, and content date, and changes only ctime and
        /// the dataless flag. A match means the evicted file holds the cached bytes.
        func isEvictedCopy(of downloaded: Stamp) -> Bool {
            isRegularFile && dataless && !downloaded.dataless && resource == downloaded.resource
                && size == downloaded.size && modified == downloaded.modified
        }
    }

    /// The value that a file held at its last read or write, valid while the stamp of the file is unchanged.
    struct KnownContent<Value> {
        private var entry: (stamp: Stamp, value: Value)?

        func value(at url: URL) -> Value? {
            guard let entry, let current = try? stamp(url), current == entry.stamp else { return nil }
            return entry.value
        }
        /// Take the stamp before a read. A write by another process then invalidates the value.
        mutating func record(_ value: Value, stamp: Stamp?) { entry = stamp.map { ($0, value) } }
    }

    static func isDataless(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_flags & UInt32(SF_DATALESS) != 0
    }

    /// Nil when the file system can't give every field. The caller must then read the file.
    static func stamp(_ url: URL) throws -> Stamp? {
        var url = url
        url.removeAllCachedResourceValues()
        let values = try url.resourceValues(forKeys: [.fileResourceIdentifierKey, .fileSizeKey, .contentModificationDateKey,
                                                      .attributeModificationDateKey, .creationDateKey,
                                                      .isRegularFileKey, .isSymbolicLinkKey, .volumeUUIDStringKey, .fileIdentifierKey])
        guard let resource = values.fileResourceIdentifier, let size = values.fileSize,
              let modified = values.contentModificationDate, let changed = values.attributeModificationDate else { return nil }
        return Stamp(resource: String(describing: resource), size: size, modified: modified, changed: changed,
                     created: values.creationDate, dataless: isDataless(url),
                     isRegularFile: values.isRegularFile == true && values.isSymbolicLink != true, fileID: fileResourceID(values))
    }

    static func supported(_ url: URL) throws -> Bool { try noteFile(url) != nil }

    struct NoteFile {
        /// The same value as `fileResourceID`.
        let resource: FileResourceID?
    }

    /// Nil when the item is not a supported note file. One metadata read gives the type and the identity.
    static func noteFile(_ url: URL) throws -> NoteFile? {
        guard NoteFileExtension(urlPathExtension: url.pathExtension) != nil else { return nil }
        // Only a folder can be a package, and the package lookup is slow, so the file type is enough.
        let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                                                                                .volumeUUIDStringKey, .fileIdentifierKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, !isAppleDouble(url) else { return nil }
        return NoteFile(resource: fileResourceID(values))
    }

    /// The metadata file `._name` that macOS writes next to `name` on FAT and ExFAT. The magic number must
    /// match too, because a user's note can have such a name.
    private static func isAppleDouble(_ url: URL) -> Bool {
        guard url.lastPathComponent.utf8.starts(with: "._".utf8), !isDataless(url),
              let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        return (try? file.read(upToCount: 4)) == Data([0x00, 0x05, 0x16, 0x07])
    }

    /// The largest note file that the app reads or writes, in bytes. A sparse file can claim any size, and
    /// the scan at launch reads every note, so a larger file must never reach memory.
    static let noteSizeLimit = 20_000_000

    /// Refuses bytes that `readNote` could not read back. Call before the app writes a note file.
    static func requireNoteSize(_ data: Data) throws {
        guard data.count <= noteSizeLimit else { throw NoteOperationError.fileTooLarge }
    }

    /// The bytes of a note file. One descriptor gives the type, the size, and the bytes, so a symlink or
    /// another file swapped in at the path cannot pass the checks of the first one. Does not coordinate.
    static func readNote(_ url: URL) throws -> Data {
        var descriptor: Int32
        // O_NONBLOCK: opening a FIFO without a writer would never return.
        repeat { descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { throw readFailure(errno, at: url) }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw readFailure(errno, at: url) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw NoteOperationError.unavailable }
        guard info.st_size <= noteSizeLimit else { throw NoteOperationError.fileTooLarge }
        // A regular file is read with normal blocking, as a file provider can still have to supply bytes.
        guard fcntl(descriptor, F_SETFL, 0) == 0 else { throw readFailure(errno, at: url) }
        // One spare byte finds the end of the file, or shows that the file grew.
        var data = Data(count: Int(info.st_size) + 1), count = 0
        while true {
            if count == data.count {
                guard count <= noteSizeLimit else { throw NoteOperationError.fileTooLarge }
                data.count = min(count * 2, noteSizeLimit + 1)
            }
            let received = data.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress!.advanced(by: count), $0.count - count)
            }
            if received < 0, errno == EINTR { continue }
            guard received >= 0 else { throw readFailure(errno, at: url) }
            if received == 0 { break }
            count += received
        }
        data.count = count
        return data
    }

    /// The same errors as `Data(contentsOf:)` for a missing file and for denied access.
    private static func readFailure(_ code: Int32, at url: URL) -> Error {
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        let cocoa: Int
        switch code {
        case ELOOP: return NoteOperationError.unavailable
        case ENOENT: cocoa = NSFileReadNoSuchFileError
        case EACCES, EPERM: cocoa = NSFileReadNoPermissionError
        default: return underlying
        }
        return NSError(domain: NSCocoaErrorDomain, code: cocoa,
                       userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: underlying])
    }

    static func read(_ url: URL, readBody: @Sendable (URL) throws -> Data = readNote,
                     startDownload: (URL) throws -> Void = startDownloading,
                     isPlaceholder: (URL) throws -> Bool = isPlaceholder,
                     coordinator: NSFileCoordinator = NSFileCoordinator(filePresenter: nil)) throws -> (text: String, revision: FileRevision) {
        guard try supported(url) else { throw NoteOperationError.unavailable }
        // Uncoordinated: a coordinated read of a placeholder would wait for the download.
        try requireDownloaded(url, startDownload: startDownload, isPlaceholder: isPlaceholder)
        // One claim, so that the date and the bytes describe the same write.
        let (data, modified) = try coordinateReading(url, with: coordinator) { claimed in
            let data = try readBody(claimed)
            var claimed = claimed
            claimed.removeAllCachedResourceValues()
            return (data, try claimed.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        }
        let body = data.starts(with: [0xef, 0xbb, 0xbf]) ? data.dropFirst(3) : data[...]
        guard let text = String(data: body, encoding: .utf8) else { throw NoteOperationError.unsupportedEncoding }
        return (text, FileRevision(fingerprint: digest(data), modifiedAt: modified ?? .distantPast))
    }

    private static func cloudPlaceholderFailure(at url: URL, startDownload: (URL) throws -> Void) -> NoteOperationError {
        do {
            try startDownload(url)
            return .accessFailure(NoteAccessFailure(reason: .cloudPlaceholder, domain: NSCocoaErrorDomain, code: 0,
                message: isDatalessOutsideCloud(url)
                    ? LocalizedStringResource("Download required", comment: "Row title for a note stored in iCloud that has not been downloaded")
                    : LocalizedStringResource("iCloud download requested…", comment: "Note unavailable: the iCloud download was started")))
        } catch {
            let failure = error as NSError, reason = error.localizedDescription
            return .accessFailure(NoteAccessFailure(reason: .cloudPlaceholder, domain: failure.domain, code: failure.code,
                message: LocalizedStringResource("Could not request the iCloud download: \(reason). Open the note again to retry.", comment: "Note unavailable; value is the system error")))
        }
    }

    static func creationDate(_ url: URL) -> Date? {
        var url = url
        url.removeAllCachedResourceValues()
        return try? url.resourceValues(forKeys: [.creationDateKey]).creationDate
    }

    static func coordinatedRead(_ url: URL) throws -> Data {
        try coordinateReading(url, work: readNote)
    }

    /// Runs `work` on a supported file under one coordinated read claim.
    static func coordinateReading<T>(_ url: URL, with coordinator: NSFileCoordinator = NSFileCoordinator(filePresenter: nil),
                                     work: (URL) throws -> T) throws -> T {
        var failure: NSError?
        var result: Result<T, Error>?
        coordinator.coordinate(readingItemAt: url, options: [], error: &failure) { safeURL in
            result = Result {
                guard try supported(safeURL) else { throw NoteOperationError.unavailable }
                return try work(safeURL)
            }
        }
        if let failure { throw failure }
        guard let result else { throw NoteOperationError.unavailable }
        return try result.get()
    }

    /// Prepares many reads with one request to the coordination service, which otherwise costs about 1 ms per file.
    /// This claims nothing: `work` still coordinates each read, with the coordinator that it receives.
    /// Pass only downloaded files, because preparing a placeholder downloads it.
    static func prepareReading(_ urls: [URL], work: (NSFileCoordinator) throws -> Void) throws {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var result: Result<Void, Error>?
        coordinator.prepare(forReadingItemsAt: urls, options: [], writingItemsAt: [], options: [], error: nil) { finished in
            result = Result { try work(coordinator) }
            finished()
        }
        // Preparation is only a speedup. Without it, each read makes its own request.
        try result?.get() ?? work(NSFileCoordinator(filePresenter: nil))
    }

    /// Export targets come from a Save panel. When the file exists, the user has already
    /// confirmed Replace. The sandbox grants only that URL, so the new bytes are staged in the item
    /// replacement directory and not beside the target. A failure before the replacement keeps the old file.
    static func export(_ data: Data, to url: URL, afterStaging: @escaping @Sendable (URL) throws -> Void = { _ in }) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            // Write through a symlink. Replacing it would leave the file that it points to unchanged.
            let target = url.resolvingSymlinksInPath()
            // A replacement would delete a folder and its content.
            guard try FileManager.default.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType == .typeRegular else {
                throw NoteOperationError.unavailable
            }
            try saveAuthorizedFile(data, at: target) { staged in
                try syncFile(staged)
                try afterStaging(staged)
            }
        } else { try create(data, at: url, syncParentDirectory: false) }
        guard try Data(contentsOf: url) == data else {
            throw NoteOperationError.inputOutput(LocalizedStringResource("Export verification failed", comment: "Error when an exported file does not match the text"))
        }
    }

    /// O_EXCL decides name clashes. An existence check first would race.
    /// Pass `syncParentDirectory: false` without a folder grant: a Save panel or a drag promise
    /// authorizes the file, and the sandbox refuses to open its parent.
    static func create(_ data: Data, at url: URL, syncParentDirectory: Bool = true) throws {
        var descriptor: Int32
        repeat { descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR) }
        while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }
        // The file is ours (O_EXCL). A partial file would block every retry with EEXIST.
        do {
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                    offset += count
                }
            }
            try barrier(descriptor)
            if syncParentDirectory { try syncDirectory(url.deletingLastPathComponent()) }
        } catch {
            unlink(url.path)
            throw error
        }
    }

    /// Prefix of our temporary files. Events for them are never external edits.
    static let temporaryPrefix = ".ramnotes-"

    /// The exact name `atomic` gives its temporary files. A user's note can share the prefix.
    static func isTemporaryName(_ name: String) -> Bool {
        name.hasPrefix(temporaryPrefix) && UUID(uuidString: String(name.dropFirst(temporaryPrefix.count))) != nil
    }

    /// Best effort. Removes regular temporary files that a crash left behind and that nothing
    /// has written for `age` seconds. `lstat` means a symlink is never followed or removed.
    static func removeStaleTemporaries(among children: [URL], olderThan age: TimeInterval = 600, now: Date = Date()) {
        for url in children where isTemporaryName(url.lastPathComponent) {
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            if now.timeIntervalSince(modified) > age { unlink(url.path) }
        }
    }

    static func atomic(_ data: Data, at url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(temporaryPrefix + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try create(data, at: temporary)
        if FileManager.default.fileExists(atPath: url.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let permissions = attributes[.posixPermissions] {
                try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: temporary.path)
            }
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
        try syncDirectory(url.deletingLastPathComponent())
    }

    static func encoded(_ text: String, preserving original: Data) -> Data {
        let bom = original.starts(with: [0xef, 0xbb, 0xbf])
        // Take the newline style from the first line break in the bytes. No full decode.
        let newline: String
        if let cr = original.firstIndex(where: { $0 == 0x0d || $0 == 0x0a }), original[cr] == 0x0d {
            newline = original.index(after: cr) < original.endIndex && original[original.index(after: cr)] == 0x0a ? "\r\n" : "\r"
        } else { newline = "\n" }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var data = bom ? Data([0xef, 0xbb, 0xbf]) : Data()
        data.append(Data(normalized.replacingOccurrences(of: "\n", with: newline).utf8))
        return data
    }

    /// Checkpoint flush. `F_BARRIERFSYNC` orders this write before later ones on the drive,
    /// so checkpoint ordering survives power loss. It does not flush the drive cache
    /// (`F_FULLFSYNC` does, at a high cost). Falls back to `fsync` where unsupported.
    static func barrier(_ descriptor: Int32) throws {
        if fcntl(descriptor, F_BARRIERFSYNC) == -1, fsync(descriptor) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func syncFile(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }
        try barrier(descriptor)
    }

    static func syncDirectory(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }
        do { try barrier(descriptor) }
        // Some file systems cannot flush a directory. Retrying would never succeed there.
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOTSUP) {}
    }

    /// A deleted ancestor also makes the selected folder missing. Stop at the
    /// volume boundary so an unmounted external disk is not treated as deletion.
    static func isFolderMissing(_ url: URL) -> Bool {
        var candidate = url.standardizedFileURL
        while candidate.path != "/" {
            if candidate.deletingLastPathComponent().path == "/Volumes" { return false }
            do {
                _ = try FileManager.default.attributesOfItem(atPath: candidate.path)
                return false
            } catch {
                let error = error as NSError
                guard error.domain == NSCocoaErrorDomain,
                      error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError else { return false }
                if isMissing(candidate) { return true }
                candidate = candidate.deletingLastPathComponent()
            }
        }
        return false
    }

    static func isMissing(_ url: URL) -> Bool {
        do { _ = try FileManager.default.attributesOfItem(atPath: url.path); return false }
        catch {
            let ns = error as NSError
            // Access denied or a lost volume is never a deletion.
            guard ns.domain == NSCocoaErrorDomain && ns.code == NSFileNoSuchFileError ||
                    ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError else { return false }
            // If the parent is reachable, the volume is present. One stat, no folder listing.
            return (try? url.deletingLastPathComponent().checkResourceIsReachable()) == true
        }
    }

}

/// Compares the locations of many files. Notes share folders, so it resolves each folder once.
/// Use one value for one synchronous step only, because a folder can change later.
struct FolderPaths {
    private var resolved: [String: String] = [:]
    private var matches: [String: Bool] = [:]

    /// The same path as `StorageFiles.comparisonPath`.
    mutating func comparisonPath(_ url: URL) -> String {
        let path = url.path, parent = StorageFiles.parentPath(path)
        let folder = resolved[parent] ?? URL(fileURLWithPath: parent, isDirectory: true).resolvingSymlinksInPath().path
        resolved[parent] = folder
        return (folder == "/" ? "" : folder) + "/" + url.lastPathComponent
    }

    /// Whether the parent folder of `path` is `folder`. Pass the same `folder` each time.
    mutating func isFile(_ path: String, in folder: URL) -> Bool {
        let parent = StorageFiles.parentPath(path)
        let match = matches[parent] ?? StorageFiles.sameDirectory(URL(fileURLWithPath: parent, isDirectory: true), folder)
        matches[parent] = match
        return match
    }
}

/// Downloads files of providers that have no download request. Reading one byte makes the system fetch
/// the file and blocks the thread until then, so this never runs on the storage actor or the scan queue.
private enum DatalessDownloads {
    private static let active = Mutex<Set<String>>([])
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    static func start(_ url: URL) {
        guard active.withLock({ $0.insert(url.path).inserted }) else { return }
        queue.addOperation {
            defer { active.withLock { _ = $0.remove(url.path) } }
            guard let file = try? FileHandle(forReadingFrom: url) else { return }
            defer { try? file.close() }
            _ = try? file.read(upToCount: 1)
        }
    }
}

/// Explicit safe saving only. NoteStore owns coordination, journaling, and autosave scheduling.
/// Each instance is confined to one synchronous call on the storage actor.
private final class FileSaveDocument: NSDocument {
    nonisolated let bytes: Data
    nonisolated let afterStaging: @Sendable (URL) throws -> Void
    init(bytes: Data, afterStaging: @escaping @Sendable (URL) throws -> Void) {
        self.bytes = bytes
        self.afterStaging = afterStaging
        super.init()
    }
    override func write(to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType, originalContentsURL: URL?) throws {
        try super.write(to: url, ofType: typeName, for: saveOperation, originalContentsURL: originalContentsURL)
        try afterStaging(url)
    }
    nonisolated override class var autosavesInPlace: Bool { false }
    nonisolated override class var preservesVersions: Bool { false }
    nonisolated override func data(ofType typeName: String) throws -> Data { bytes }
}

extension StorageFiles {
    static func saveAuthorizedFile(_ data: Data, at url: URL, afterStaging: @escaping @Sendable (URL) throws -> Void = { _ in }) throws {
        let document = FileSaveDocument(bytes: data, afterStaging: afterStaging)
        document.fileURL = url
        document.fileType = "public.plain-text"
        try document.writeSafely(to: url, ofType: "public.plain-text", for: .saveOperation)
    }
}
