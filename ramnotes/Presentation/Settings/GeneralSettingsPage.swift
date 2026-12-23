import ramnotesDomain
import AppKit

/// General settings: default folder, app icons, launch at login, and debug-only controls.
/// It displays values and emits edits. `SettingsCoordinator` owns the accepted settings.
@MainActor
final class GeneralSettingsPage {
    let folderStatus = NSTextField(wrappingLabelWithString: String(localized: "Loading folder…", comment: "Settings status while the default notes folder is loading"))
    let missingFolderStatus: NSTextField = {
        let label = NSTextField(wrappingLabelWithString: String(localized: "Default folder is missing. Choose a default folder below.", comment: "Settings warning when the default notes folder no longer exists"))
        label.isHidden = true
        return label
    }()
    let fileFormat = NSPopUpButton(frame: .zero, pullsDown: false)
    var fileFormatChanged: ((NoteFileExtension) -> Void)?
    let loginStatus = NSTextField(wrappingLabelWithString: String(localized: "Launch at login is not configured yet.", comment: "Settings status before the login item state is known"))
    let login = NSButton(checkboxWithTitle: String(localized: "Launch at login", comment: "Settings checkbox that starts the app when the user logs in"), target: nil, action: nil)
    let dockIcon = NSButton(checkboxWithTitle: String(localized: "Show icon in Dock", comment: "Settings checkbox that shows the app icon in the Dock"), target: nil, action: nil)
    let menuBarIcon = NSButton(checkboxWithTitle: String(localized: "Show icon in menu bar", comment: "Settings checkbox that shows the app icon and its menu in the menu bar"), target: nil, action: nil)
    var presenceChanged: ((AppPresence) -> Void)?
    private(set) var hiddenIconsWarning: NSView!
    let folderProgress = NSProgressIndicator()
    let folderActivityLabel = NSTextField(labelWithString: String(localized: "Changing default notes folder…", comment: "Settings status while the default folder is being moved"))
    private var folderActions: [NSButton] = []
    private var refreshLoginButton: NSButton!
    private var folderBusy = false
    private(set) var view: NSView!

    var showNotesFolder: (() -> Void)?
    var chooseFolder: (() -> Void)?
    var loginChanged: ((Bool) -> Void)?
    var openLoginSettings: (() -> Void)?
    var refreshLogin: (() -> Void)?

    init(layout: SettingsPageLayout) {
        fileFormat.addItem(withTitle: String(localized: "Markdown (.md)", comment: "New note format choice"))
        fileFormat.lastItem?.representedObject = NoteFileExtension.markdown.rawValue
        fileFormat.addItem(withTitle: String(localized: "Text (.txt)", comment: "New note format choice"))
        fileFormat.lastItem?.representedObject = NoteFileExtension.text.rawValue
        fileFormat.setAccessibilityIdentifier("Default new file format")
        fileFormat.target = self; fileFormat.action = #selector(changeFileFormat)
        login.target = self; login.action = #selector(changeLogin)
        for icon in [dockIcon, menuBarIcon] { icon.target = self; icon.action = #selector(changePresence) }
        layout.wraps(login, dockIcon, menuBarIcon)
        hiddenIconsWarning = Self.warning(alignedWith: menuBarIcon)
        let folderButtons = NSStackView(views: [ActionButton(String(localized: "Choose Default Folder…", comment: "Settings button that opens a folder chooser")) { [weak self] in self?.chooseFolder?() }])
        folderButtons.addArrangedSubview(ActionButton(String(localized: "Show Notes Folder in Finder", comment: "Opens the default notes folder in Finder")) { [weak self] in self?.showNotesFolder?() })
        folderActions = folderButtons.arrangedSubviews.compactMap { $0 as? NSButton }
        layout.adaptive(folderButtons)
        folderProgress.style = .spinning
        folderProgress.controlSize = .small
        folderProgress.isHidden = true
        folderActivityLabel.isHidden = true
        folderProgress.setAccessibilityLabel(String(localized: "Changing default notes folder", comment: "Accessibility label for the progress spinner"))
        let refreshLoginButton = ActionButton(String(localized: "Refresh Login Status", comment: "Settings button that rechecks the login item state")) { [weak self] in self?.refreshLogin?() }
        refreshLoginButton.isHidden = true
        self.refreshLoginButton = refreshLoginButton
        let loginButtons = NSStackView(views: [refreshLoginButton,
                                              ActionButton(String(localized: "Open Login Settings", comment: "Settings button that opens the Login Items pane of System Settings")) { [weak self] in self?.openLoginSettings?() }])
        layout.adaptive(loginButtons)
        view = layout.page(String(localized: "General", comment: "Settings category and page title"), sections: [
            layout.section(String(localized: "Default notes folder", comment: "Settings section title"), [folderStatus, missingFolderStatus, folderProgress, folderActivityLabel, folderButtons]),
            layout.section(String(localized: "Dock and menu bar", comment: "Settings section title for the Dock and menu bar icons"), [dockIcon, menuBarIcon, hiddenIconsWarning]),
            layout.section(String(localized: "Startup", comment: "Settings section title for launch at login"), [login, loginStatus, loginButtons]),
            layout.section(String(localized: "Default new file format", comment: "Settings section title for the format of new notes"), [fileFormat])
        ] + Self.debugSections(layout))
    }

    func showMissingDefaultFolder(_ missing: Bool) {
        missingFolderStatus.textColor = .systemRed
        missingFolderStatus.isHidden = !missing
    }
    func showLoginRefresh(_ visible: Bool) { refreshLoginButton.isHidden = !visible }
    func showFolderActivity(busy: Bool, reduceMotion: Bool) {
        folderActions.forEach { $0.isEnabled = !busy }
        folderBusy = busy
        applyDisplayPreferences(reduceMotion: reduceMotion)
    }
    func applyDisplayPreferences(reduceMotion: Bool) {
        folderProgress.isHidden = !folderBusy || reduceMotion
        folderActivityLabel.isHidden = !folderBusy || !reduceMotion
        if folderBusy && !reduceMotion { folderProgress.startAnimation(nil) }
        else { folderProgress.stopAnimation(nil) }
    }

    func showPresence(_ presence: AppPresence) {
        dockIcon.state = presence.showsDockIcon ? .on : .off
        menuBarIcon.state = presence.showsMenuBarIcon ? .on : .off
        hiddenIconsWarning.isHidden = presence != .hidden
    }
    @objc private func changePresence() {
        let presence = AppPresence(dockIcon: dockIcon.state == .on, menuBarIcon: menuBarIcon.state == .on)
        showPresence(presence)
        presenceChanged?(presence)
    }

    /// A warning row laid out like `checkbox`: the icon is centered on the check box, the text
    /// starts where the checkbox title starts, and the icon is centered on the first text line.
    static func warning(alignedWith checkbox: NSButton) -> NSView {
        let icon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: String(localized: "Warning", comment: "Accessibility description of the yellow warning icon in Settings"))!)
        icon.contentTintColor = .systemYellow
        let text = NSTextField(wrappingLabelWithString: String(localized: "To show RAMnotes, use the global shortcut or open the app again.", comment: "Settings warning shown when both the Dock and menu bar icons are off. Keep the product name RAMnotes unchanged."))
        let font = checkbox.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        text.font = font
        let row = NSView()
        for view in [icon, text] {
            view.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(view)
        }
        // Cell rects are in the checkbox's frame; the stack lines rows up by alignment rect.
        let bounds = NSRect(origin: .zero, size: checkbox.cell?.cellSize ?? checkbox.fittingSize)
        // Cell rects are physical, but the constraints measure from the leading edge.
        let rightToLeft = checkbox.userInterfaceLayoutDirection == .rightToLeft
        let inset = rightToLeft ? checkbox.alignmentRectInsets.right : checkbox.alignmentRectInsets.left
        let box = checkbox.cell?.imageRect(forBounds: bounds) ?? .zero
        let title = checkbox.cell?.titleRect(forBounds: bounds)
        let boxX = rightToLeft ? bounds.width - box.midX : box.midX
        let titleX = title.map { rightToLeft ? bounds.width - $0.maxX : $0.minX } ?? box.width + 6
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: row.leadingAnchor, constant: boxX - inset),
            icon.centerYAnchor.constraint(equalTo: text.firstBaselineAnchor, constant: -font.capHeight / 2),
            text.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: titleX - inset),
            text.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            text.topAnchor.constraint(equalTo: row.topAnchor),
            text.bottomAnchor.constraint(equalTo: row.bottomAnchor)
        ])
        row.isHidden = true
        return row
    }

    func showFileFormat(_ format: NoteFileExtension) { fileFormat.selectRawValue(format.rawValue) }
    @objc private func changeFileFormat() {
        guard let raw = fileFormat.selectedRawValue, let format = NoteFileExtension(rawValue: raw) else { return }
        fileFormatChanged?(format)
    }
    @objc private func changeLogin() { loginChanged?(login.state == .on) }

    private static func debugSections(_ layout: SettingsPageLayout) -> [NSView] {
        #if DEBUG
        return [layout.section("Developer", [layout.row("Language", DebugLanguageControl.makePopup()), layout.caption("Debug builds only. Relaunches RAMnotes.")])]
        #else
        return []
        #endif
    }
}

#if DEBUG
/// Developer-only language override for checking translations. Deliberately unlocalized.
@MainActor
private enum DebugLanguageControl {
    private static let languages = ["en", "es", "pt", "de", "fr", "ar", "ja", "zh-Hans"]
    private static var isTestSession: Bool { ProcessInfo.processInfo.arguments.contains("--test-session") }
    private static let target = Target()

    static func makePopup() -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItem(withTitle: "System")
        for code in languages {
            popup.addItem(withTitle: Locale(identifier: code).localizedString(forIdentifier: code)?.localizedCapitalized ?? code)
        }
        let current = (UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLanguages"] as? [String])?.first
        popup.selectItem(at: current.flatMap { languages.firstIndex(of: $0) }.map { $0 + 1 } ?? 0)
        popup.target = target
        popup.action = #selector(Target.chosen(_:))
        popup.setAccessibilityIdentifier("Debug language")
        popup.setAccessibilityLabel("Language")
        return popup
    }

    @MainActor private final class Target: NSObject {
        @objc func chosen(_ sender: NSPopUpButton) {
            // An isolated test session must not touch the user's real defaults or restart.
            guard !DebugLanguageControl.isTestSession else { return }
            let index = sender.indexOfSelectedItem
            if index == 0 { UserDefaults.standard.removeObject(forKey: "AppleLanguages") }
            else { UserDefaults.standard.set([DebugLanguageControl.languages[index - 1]], forKey: "AppleLanguages") }
            UserDefaults.standard.synchronize()
            // The new instance waits in main.swift until this one has flushed notes and exited.
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.arguments = ["--debug-relaunch-after", String(ProcessInfo.processInfo.processIdentifier)]
            // Don't wait for the completion: the new instance blocks before checking in, so the
            // completion would wait for this instance to exit.
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
                if let error { NSLog("Debug language relaunch failed: \(error)") }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
        }
    }
}
#endif
