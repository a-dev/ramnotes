import ramnotesDomain
import AppKit
import Darwin

enum NoteLocationPresentation {
    /// The user's home folder, not the sandbox container. Read once with the reentrant call.
    private static let userHome: URL = {
        var entry = passwd()
        var found: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 4096)
        return buffer.withUnsafeMutableBufferPointer { buffer in
            guard getpwuid_r(getuid(), &entry, buffer.baseAddress, buffer.count, &found) == 0, found != nil else {
                return FileManager.default.homeDirectoryForCurrentUser
            }
            return URL(fileURLWithPath: String(cString: entry.pw_dir))
        }
    }()

    static func path(_ file: URL) -> String { path(file, home: userHome) }

    static func path(_ file: URL, home: URL) -> String {
        let path = file.standardizedFileURL.path
        let homePath = home.standardizedFileURL.path
        let cloudPath = homePath + "/Library/Mobile Documents/com~apple~CloudDocs"
        for (root, label) in [(cloudPath, "iCloud"), (homePath, "~")] {
            if path == root { return label + "/" }
            if path.hasPrefix(root + "/") { return label + String(path.dropFirst(root.count)) }
        }
        return path
    }

    static func failureTitle(_ failure: NoteAccessFailure?) -> String {
        switch failure?.reason {
        case .folderAuthorization: String(localized: "File access required", comment: "Row title for a note whose folder access must be granted again")
        case .staleBookmark: String(localized: "File access required", comment: "Row title for a note whose folder access must be granted again")
        case .missingFile: String(localized: "File not located…", comment: "Row title for a note whose file could not be found")
        case .cloudPlaceholder: String(localized: "Download required", comment: "Row title for a note stored in iCloud that has not been downloaded")
        case .unsupportedEncoding: String(localized: "Unsupported text encoding", comment: "Row title for a note whose text is not valid UTF-8")
        case .fileTooLarge: String(localized: "File too large", comment: "Row title for a note whose file is over the size limit")
        case .unavailableVolume: String(localized: "Storage unavailable", comment: "Row title for a note on a disk or volume that is not connected")
        case .permission: String(localized: "File permission denied", comment: "Row title for a note the app is not allowed to read")
        default: String(localized: "File unavailable…", comment: "Row title for a note whose file cannot be used")
        }
    }

    // Every row render and keystroke asks, and resolving symlinks reads the disk. Links can
    // change while another app is active, so activation clears the answers.
    @MainActor private static var resolved: [String: String] = [:]
    @MainActor private static let activationObserver = NotificationCenter.default.addObserver(
        forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { resolved = [:] }
        }
    @MainActor private static func resolvedPath(_ directory: URL) -> String {
        _ = activationObserver
        if let known = resolved[directory.path] { return known }
        let path = directory.standardizedFileURL.resolvingSymlinksInPath().path
        resolved[directory.path] = path
        return path
    }

    @MainActor static func isDefault(_ file: URL, folder: URL) -> Bool {
        resolvedPath(file.deletingLastPathComponent()) == resolvedPath(folder)
    }
    @MainActor static func label(_ file: URL, defaultFolder: URL?) -> String {
        if let defaultFolder, isDefault(file, folder: defaultFolder) { return "default" }
        return path(file)
    }
}
