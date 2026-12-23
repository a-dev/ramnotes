import ramnotesDomain
import Foundation

enum AppearancePreference: String, Codable, Sendable { case system, light, dark }

/// How long no RAMnotes window can have focus before note windows hide. The raw value is the stored form.
enum AutoHideDelay: Int, CaseIterable, Codable, Sendable {
    case oneMinute = 1, threeMinutes = 3, fiveMinutes = 5, tenMinutes = 10, never = 0

    /// The countdown length, or nil when automatic hiding is off.
    var duration: Duration? {
        switch self {
        case .oneMinute: .seconds(60)
        case .threeMinutes: .seconds(3 * 60)
        case .fiveMinutes: .seconds(5 * 60)
        case .tenMinutes: .seconds(10 * 60)
        case .never: nil
        }
    }
}

/// Where RAMnotes shows its icon while it runs. The default shows both, which App Store review
/// expects on first launch; `hidden` leaves only shortcuts, gestures, and reopening the app.
enum AppPresence: String, Codable, Sendable {
    case dockAndMenuBar, dock, menuBar, hidden

    init(dockIcon: Bool, menuBarIcon: Bool) {
        switch (dockIcon, menuBarIcon) {
        case (true, true): self = .dockAndMenuBar
        case (true, false): self = .dock
        case (false, true): self = .menuBar
        case (false, false): self = .hidden
        }
    }

    var showsDockIcon: Bool { self == .dockAndMenuBar || self == .dock }
    var showsMenuBarIcon: Bool { self == .dockAndMenuBar || self == .menuBar }
}

/// A shortcut as `settings.json` holds it. The string is saved unchanged, even when no chord can be read from it.
struct StoredShortcut: Codable, Equatable, Sendable {
    let string: String
    let chord: ShortcutChord?

    // No default here: the Next Note default reads the keyboard layout, and settings decode off the main thread.
    init(_ string: String) {
        self.string = string
        chord = ShortcutChord(storedValue: string)
    }

    init(_ chord: ShortcutChord) { self.init(chord.storedValue) }

    init(from decoder: Decoder) throws { self.init(try decoder.singleValueContainer().decode(String.self)) }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(string)
    }
}

struct AppSettings: Codable, Equatable, Sendable {
    var appearance: AppearancePreference = .system
    var alwaysOnTop = false
    var autoHideDelay: AutoHideDelay = .threeMinutes
    var launchAtLogin = false
    var fontFamily = "System"
    var fontWeight = "Regular"
    var fontSize = 18.0
    var lineHeight = 27.0
    var menuBarGestureEnabled = false
    var menuBarHorizontalGestureEnabled = false
    var nextNoteShortcut: StoredShortcut? = nil
    var previousNoteShortcut: StoredShortcut? = nil
    var noteListShortcut: StoredShortcut? = nil
    var moveToTrashShortcut: StoredShortcut? = nil
    var increaseFontShortcut: StoredShortcut? = nil
    var decreaseFontShortcut: StoredShortcut? = nil
    var resetFontShortcut: StoredShortcut? = nil
    var shortcut: StoredShortcut? = StoredShortcut(.default)
    var listGlobalShortcut = StoredShortcut(.toggleWithList)
    var bringNotesForwardWhenInactive = true
    var defaultNewFileFormat: NoteFileExtension = .defaultForNewNotes
    var presence: AppPresence = .dockAndMenuBar

    init() {}

    private enum CodingKeys: String, CodingKey {
        case appearance, alwaysOnTop, autoHideDelay, launchAtLogin, fontFamily, fontWeight, fontSize, lineHeight
        case menuBarGestureEnabled, menuBarHorizontalGestureEnabled, nextNoteShortcut, previousNoteShortcut, shortcut
        case noteListShortcut, moveToTrashShortcut, listGlobalShortcut, bringNotesForwardWhenInactive
        case increaseFontShortcut, decreaseFontShortcut, resetFontShortcut
        case defaultNewFileFormat, presence
    }

    // Only a missing key means an older schema. An invalid value blocks overwriting
    // the file. It never resets preferences quietly.
    init(from decoder: Decoder) throws {
        self.init()
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if fields.contains(.appearance) { appearance = try fields.decode(AppearancePreference.self, forKey: .appearance) }
        if fields.contains(.alwaysOnTop) { alwaysOnTop = try fields.decode(Bool.self, forKey: .alwaysOnTop) }
        if fields.contains(.autoHideDelay) { autoHideDelay = try fields.decode(AutoHideDelay.self, forKey: .autoHideDelay) }
        if fields.contains(.launchAtLogin) { launchAtLogin = try fields.decode(Bool.self, forKey: .launchAtLogin) }
        if fields.contains(.fontFamily) { fontFamily = try fields.decode(String.self, forKey: .fontFamily) }
        if fields.contains(.fontWeight) { fontWeight = try fields.decode(String.self, forKey: .fontWeight) }
        if fields.contains(.fontSize) { fontSize = try fields.decode(Double.self, forKey: .fontSize) }
        if fields.contains(.lineHeight) { lineHeight = try fields.decode(Double.self, forKey: .lineHeight) }
        if fields.contains(.menuBarGestureEnabled) { menuBarGestureEnabled = try fields.decode(Bool.self, forKey: .menuBarGestureEnabled) }
        if fields.contains(.bringNotesForwardWhenInactive) { bringNotesForwardWhenInactive = try fields.decode(Bool.self, forKey: .bringNotesForwardWhenInactive) }
        if fields.contains(.menuBarHorizontalGestureEnabled) { menuBarHorizontalGestureEnabled = try fields.decode(Bool.self, forKey: .menuBarHorizontalGestureEnabled) }
        if fields.contains(.nextNoteShortcut) { nextNoteShortcut = try fields.decodeIfPresent(StoredShortcut.self, forKey: .nextNoteShortcut) }
        if fields.contains(.previousNoteShortcut) { previousNoteShortcut = try fields.decodeIfPresent(StoredShortcut.self, forKey: .previousNoteShortcut) }
        if fields.contains(.noteListShortcut) { noteListShortcut = try fields.decodeIfPresent(StoredShortcut.self, forKey: .noteListShortcut) }
        if fields.contains(.moveToTrashShortcut) { moveToTrashShortcut = try fields.decodeIfPresent(StoredShortcut.self, forKey: .moveToTrashShortcut) }
        increaseFontShortcut = try fields.decodeIfPresent(StoredShortcut.self, forKey: .increaseFontShortcut)
        decreaseFontShortcut = try fields.decodeIfPresent(StoredShortcut.self, forKey: .decreaseFontShortcut)
        resetFontShortcut = try fields.decodeIfPresent(StoredShortcut.self, forKey: .resetFontShortcut)
        if fields.contains(.shortcut) { shortcut = try fields.decodeIfPresent(StoredShortcut.self, forKey: .shortcut) }
        if fields.contains(.listGlobalShortcut) { listGlobalShortcut = try fields.decode(StoredShortcut.self, forKey: .listGlobalShortcut) }
        if fields.contains(.defaultNewFileFormat) { defaultNewFileFormat = try fields.decode(NoteFileExtension.self, forKey: .defaultNewFileFormat) }
        if fields.contains(.presence) { presence = try fields.decode(AppPresence.self, forKey: .presence) }
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(appearance, forKey: .appearance)
        try fields.encode(alwaysOnTop, forKey: .alwaysOnTop)
        try fields.encode(autoHideDelay, forKey: .autoHideDelay)
        try fields.encode(launchAtLogin, forKey: .launchAtLogin)
        try fields.encode(fontFamily, forKey: .fontFamily)
        try fields.encode(fontWeight, forKey: .fontWeight)
        try fields.encode(fontSize, forKey: .fontSize)
        try fields.encode(lineHeight, forKey: .lineHeight)
        try fields.encode(menuBarGestureEnabled, forKey: .menuBarGestureEnabled)
        try fields.encode(menuBarHorizontalGestureEnabled, forKey: .menuBarHorizontalGestureEnabled)
        try fields.encode(nextNoteShortcut, forKey: .nextNoteShortcut)
        try fields.encode(previousNoteShortcut, forKey: .previousNoteShortcut)
        try fields.encode(noteListShortcut, forKey: .noteListShortcut)
        try fields.encode(moveToTrashShortcut, forKey: .moveToTrashShortcut)
        try fields.encode(increaseFontShortcut, forKey: .increaseFontShortcut)
        try fields.encode(decreaseFontShortcut, forKey: .decreaseFontShortcut)
        try fields.encode(resetFontShortcut, forKey: .resetFontShortcut)
        // Write nil explicitly. A missing key would restore the default on reload.
        try fields.encode(shortcut, forKey: .shortcut)
        try fields.encode(listGlobalShortcut, forKey: .listGlobalShortcut)
        try fields.encode(bringNotesForwardWhenInactive, forKey: .bringNotesForwardWhenInactive)
        try fields.encode(defaultNewFileFormat, forKey: .defaultNewFileFormat)
        try fields.encode(presence, forKey: .presence)
    }
}
