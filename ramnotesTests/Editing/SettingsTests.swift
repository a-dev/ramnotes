import ramnotesDomain
import AppKit
import Carbon
import XCTest
import UniformTypeIdentifiers
@testable import ramnotes

@MainActor
final class SettingsTests: XCTestCase {
    func testNewFileFormatDefaultsToMarkdownAndPersistsTextSelection() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(AppSettings.self, from: Data("{}".utf8)).defaultNewFileFormat, .markdown)
        var settings = AppSettings()
        settings.defaultNewFileFormat = .text
        XCTAssertEqual(try decoder.decode(AppSettings.self, from: JSONEncoder().encode(settings)).defaultNewFileFormat, .text)
    }

    func testFileFormatPickerFollowsDefaultFolderAndDoesNotEmitOnOpening() {
        let controller = SettingsController(settings: AppSettings())
        defer { controller.close() }
        var selections: [NoteFileExtension] = []
        controller.fileFormatChanged = { selections.append($0) }
        let popup = controller.fileFormatPopUp
        XCTAssertEqual(popup.itemArray.map(\.title), ["Markdown (.md)", "Text (.txt)"])
        XCTAssertEqual(popup.selectedRawValue, NoteFileExtension.markdown.rawValue)
        XCTAssertTrue(selections.isEmpty)
        popup.selectRawValue(NoteFileExtension.text.rawValue)
        _ = popup.target?.perform(popup.action, with: popup)
        XCTAssertEqual(selections, [.text])
        XCTAssertEqual(controller.fileFormatPopUp.selectedRawValue, NoteFileExtension.text.rawValue)
    }

    func testFormatConversionPromptsUseExactCopyAndOfferDecline() {
        let markdown = SettingsCoordinator.conversionAlert(for: .markdown)
        let text = SettingsCoordinator.conversionAlert(for: .text)
        XCTAssertEqual(markdown.messageText, "Convert all current files in the default folder to Markdown (.md)?")
        XCTAssertEqual(text.messageText, "Convert all current files in the default folder to Text (.txt)?")
        for alert in [markdown, text] {
            XCTAssertEqual(alert.buttons.map(\.title), ["Convert", "Keep Current Files"])
        }
    }

    func testEmptyCandidatesDoNotPromptAndDeclineKeepsPreference() async throws {
        let host = FormatSettingsHost()
        let coordinator = SettingsCoordinator()
        coordinator.host = host
        coordinator.show()
        defer { coordinator.fileFormatPopUp?.window?.close() }
        var prompts = 0
        coordinator.presentFormatAlert = { _, _ in prompts += 1; return .alertSecondButtonReturn }
        host.candidateNames = []
        try selectFormat(.text, in: coordinator)
        try await waitUntil { host.finishedDiscoveries == 1 }
        XCTAssertEqual(prompts, 0)
        XCTAssertEqual(coordinator.settings.defaultNewFileFormat, .text)
        host.candidateNames = ["a.txt"]
        try selectFormat(.markdown, in: coordinator)
        try await waitUntil { prompts == 1 }
        XCTAssertEqual(host.convertCount, 0)
        XCTAssertEqual(coordinator.settings.defaultNewFileFormat, .markdown)
    }

    func testSelectingTextShowsConversionSheetOnSettingsWindow() async throws {
        let host = FormatSettingsHost()
        host.candidateNames = ["a.md"]
        let coordinator = SettingsCoordinator()
        coordinator.host = host
        coordinator.show()
        let window = try XCTUnwrap(coordinator.fileFormatPopUp?.window)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }

        try selectFormat(.text, in: coordinator)
        try await waitUntil { window.attachedSheet != nil }
        window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertFirstButtonReturn)
        try await waitUntil { host.convertCount == 1 }
        XCTAssertEqual(coordinator.settings.defaultNewFileFormat, .text)
    }

    func testConversionPromptsDoNotAttachToAClosedSettingsWindow() async throws {
        let host = FormatSettingsHost()
        host.candidateNames = ["a.md"]
        host.suspendFirstDiscovery = true
        let coordinator = SettingsCoordinator()
        coordinator.host = host
        coordinator.show()
        let window = try XCTUnwrap(coordinator.fileFormatPopUp?.window)
        var parents: [NSWindow?] = []
        coordinator.presentFormatAlert = { _, parent in parents.append(parent); return .alertFirstButtonReturn }
        host.conversionError = .conflict
        try selectFormat(.text, in: coordinator)
        try await waitUntil { host.firstDiscoveryWaiting }
        window.close()
        host.finishFirstDiscovery()
        try await waitUntil { parents.count == 2 }
        XCTAssertTrue(parents.allSatisfy { $0 == nil }, "The prompt and the failure alert need a visible parent")
    }

    func testSettingsAndRecoveryWindowsMoveToTheActiveSpace() async throws {
        let prepared = try await makeRecoveryNote()
        let record = RetainedEditSummary(RecoveryRecord(id: UUID(), noteID: prepared.note.id, collectionToken: prepared.collectionToken,
            originalURL: prepared.note.fileURL, baseRevision: nil, editRevision: EditRevision(rawValue: 1),
            text: "text", createdAt: Date(), reason: .saveFailure))
        let list = ListWindowController()
        list.showFailure("message") {}
        defer { list.hide() }
        for window in [SettingsController(settings: AppSettings()).window, RecoveryWindowController(record: record).window, list.window] {
            XCTAssertEqual(window?.collectionBehavior.contains(.moveToActiveSpace), true)
        }
    }

    func testUnavailableFolderSkipsPromptWithoutError() async throws {
        let app = AppCoordinator()
        let prepared = try await app.prepareFormatConversion(to: .markdown)
        XCTAssertNil(prepared)

        let host = FormatSettingsHost()
        host.skipDiscovery = true
        let coordinator = SettingsCoordinator()
        coordinator.host = host
        coordinator.show()
        defer { coordinator.fileFormatPopUp?.window?.close() }
        var prompts = 0
        coordinator.presentFormatAlert = { _, _ in prompts += 1; return .alertSecondButtonReturn }
        // Markdown is the default, so only a change to Text starts the discovery.
        try selectFormat(.text, in: coordinator)
        try await waitUntil { host.finishedDiscoveries == 1 }
        XCTAssertEqual(prompts, 0)
        XCTAssertNil(coordinator.fileFormatPopUp?.window?.attachedSheet)
        XCTAssertEqual(coordinator.settings.defaultNewFileFormat, .text)
    }

    func testSupersededDiscoveryDoesNotPrompt() async throws {
        let host = FormatSettingsHost()
        host.candidateNames = ["a.txt"]
        host.suspendFirstDiscovery = true
        let coordinator = SettingsCoordinator()
        coordinator.host = host
        coordinator.show()
        defer { coordinator.fileFormatPopUp?.window?.close() }
        var prompts = 0
        coordinator.presentFormatAlert = { _, _ in prompts += 1; return .alertSecondButtonReturn }
        try selectFormat(.text, in: coordinator)
        try await waitUntil { host.firstDiscoveryWaiting }
        try selectFormat(.markdown, in: coordinator)
        try await waitUntil { prompts == 1 }
        host.finishFirstDiscovery()
        try await waitUntil { host.finishedDiscoveries == 2 }
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(host.convertCount, 0)
    }

    private func selectFormat(_ format: NoteFileExtension, in coordinator: SettingsCoordinator) throws {
        let popup = try XCTUnwrap(coordinator.fileFormatPopUp)
        popup.selectRawValue(format.rawValue)
        _ = popup.target?.perform(popup.action, with: popup)
    }

    func testDisplayedPathsPreferCloudThenHomeAndRespectDirectoryBoundaries() {
        let home = URL(fileURLWithPath: "/Users/example")
        let cases = [
            ("/Users/example/notes/a.txt", "~/notes/a.txt"),
            ("/Users/example/Library/Mobile Documents/com~apple~CloudDocs/notes/a.txt", "iCloud/notes/a.txt"),
            ("/Users/example/Library/Mobile Documents/com~apple~CloudDocs", "iCloud/"),
            ("/Users/example", "~/"),
            ("/Users/example-other/a.txt", "/Users/example-other/a.txt"),
            ("/Users/example/Library/Mobile Documents/com~apple~CloudDocs-other/a.txt",
             "~/Library/Mobile Documents/com~apple~CloudDocs-other/a.txt"),
            ("/Volumes/Notes/a.txt", "/Volumes/Notes/a.txt")
        ]
        for (input, expected) in cases {
            XCTAssertEqual(NoteLocationPresentation.path(URL(fileURLWithPath: input), home: home), expected)
        }
    }

    private func descendants(of view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants(of: $0) } }

    /// The Appearance page with its fields and steppers: font size first, then line spacing.
    private func typographyPage(_ settings: AppSettings = AppSettings(), locale: String = "en_US") throws
        -> (page: EditorSettingsPage, fields: [NSTextField], steppers: [NSStepper], popups: [NSPopUpButton]) {
        let page = EditorSettingsPage(settings: settings, layout: SettingsPageLayout(), locale: Locale(identifier: locale))
        let views = descendants(of: try XCTUnwrap((page.view as? NSScrollView)?.documentView))
        return (page, views.compactMap { $0 as? NSTextField }.filter(\.isEditable),
                views.compactMap { $0 as? NSStepper }, views.compactMap { $0 as? NSPopUpButton })
    }

    private func click(_ stepper: NSStepper, by step: Double) {
        stepper.doubleValue += step
        _ = stepper.sendAction(stepper.action, to: stepper.target)
    }

    private func type(_ text: String, in field: NSTextField) {
        field.stringValue = text
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    func testSteppersKeepTheirValueWithArabicDigits() throws {
        let typography = try typographyPage(locale: "ar_EG")
        XCTAssertEqual(typography.fields.map(\.stringValue), ["١٨", "٢٧"])
        XCTAssertEqual(typography.steppers.map(\.doubleValue), [18, 27])
        var edit: EditorTypographyEdit?
        typography.page.typographyChanged = { edit = $0 }
        click(typography.steppers[0], by: 1)
        XCTAssertEqual(edit?.fontSize, 19)
        XCTAssertEqual(edit?.lineHeight, 27)
    }

    func testStoredFractionIsDisplayedAndSavedUnrounded() throws {
        var settings = AppSettings()
        settings.fontSize = 18.5
        settings.lineHeight = 27.25
        for (locale, shown) in [("en_US", ["18.5", "27.25"]), ("de_DE", ["18,5", "27,25"])] {
            let typography = try typographyPage(settings, locale: locale)
            XCTAssertEqual(typography.fields.map(\.stringValue), shown)
            XCTAssertEqual(typography.steppers.map(\.doubleValue), [18.5, 27.25])
            var edit: EditorTypographyEdit?
            typography.page.typographyChanged = { edit = $0 }
            typography.page.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification))
            XCTAssertEqual(edit?.fontSize, 18.5)
            XCTAssertEqual(edit?.lineHeight, 27.25)
        }
    }

    func testStepperStepsFromTheTypedValue() throws {
        var settings = AppSettings()
        settings.lineHeight = 100
        let typography = try typographyPage(settings)
        XCTAssertEqual(typography.steppers.map(\.doubleValue), [18, 100])
        var edit: EditorTypographyEdit?
        typography.page.typographyChanged = { edit = $0 }
        type("30", in: typography.fields[0])
        click(typography.steppers[0], by: 1)
        XCTAssertEqual(edit?.fontSize, 31)
        type("120", in: typography.fields[1])
        click(typography.steppers[1], by: -1)
        XCTAssertEqual(edit?.lineHeight, 119)
    }

    func testInvalidSizeKeepsWeightListWithFamilyAndShowClearsError() throws {
        let family = try XCTUnwrap(NSFontManager.shared.availableFontFamilies.first {
            EditorTypography.weights(for: $0) != EditorTypography.weights(for: "System")
        })
        let typography = try typographyPage()
        let popup = try XCTUnwrap(typography.popups.first { $0.rawItem("System") != nil })
        let weight = try XCTUnwrap(typography.popups.first { $0.rawItem("System") == nil && $0.rawItem("Regular") != nil })
        typography.fields[0].stringValue = "1"
        popup.selectRawValue(family)
        _ = popup.sendAction(popup.action, to: popup.target)
        XCTAssertFalse(typography.page.error.isHidden)
        XCTAssertEqual(weight.itemArray.map { $0.representedObject as? String }, EditorTypography.weights(for: family))
        typography.page.show(AppSettings())
        XCTAssertTrue(typography.page.error.isHidden)
        XCTAssertEqual(typography.fields[0].stringValue, "18")
    }

    func testHiddenIconsWarningMirrorsInRightToLeft() throws {
        let checkbox = NSButton(checkboxWithTitle: "Show icon in menu bar", target: nil, action: nil)
        checkbox.userInterfaceLayoutDirection = .rightToLeft
        let warning = GeneralSettingsPage.warning(alignedWith: checkbox)
        warning.isHidden = false
        warning.userInterfaceLayoutDirection = .rightToLeft
        warning.frame = NSRect(x: 0, y: 0, width: 400, height: 60)
        warning.layoutSubtreeIfNeeded()
        let cell = try XCTUnwrap(checkbox.cell)
        let bounds = NSRect(origin: .zero, size: cell.cellSize)
        let icon = try XCTUnwrap(warning.subviews.first { $0 is NSImageView })
        let text = try XCTUnwrap(warning.subviews.first { $0 is NSTextField })
        // Both rows start at the same trailing edge, so compare distances from the right.
        XCTAssertEqual(400 - icon.frame.midX, bounds.width - cell.imageRect(forBounds: bounds).midX, accuracy: 1)
        XCTAssertEqual(400 - text.frame.maxX, bounds.width - cell.titleRect(forBounds: bounds).maxX, accuracy: 3)
        XCTAssertLessThanOrEqual(text.frame.maxX, icon.frame.minX + 1)
    }

    func testSettingsRowsShownLaterTakeTheSectionWidth() throws {
        let controller = SettingsController(settings: AppSettings())
        defer { controller.close() }
        controller.showWindow(nil)
        controller.showMissingDefaultFolder(true)
        try XCTUnwrap(controller.window?.contentView).layoutSubtreeIfNeeded()
        let status = controller.missingFolderStatus
        XCTAssertEqual(status.frame.width, try XCTUnwrap(status.superview).bounds.width - 32, accuracy: 5)
    }

    func testRecoveryActionsMirrorInRightToLeft() {
        let actions = RecoveryActionsView()
        actions.userInterfaceLayoutDirection = .rightToLeft
        let first = NSButton(title: "First", target: nil, action: nil)
        let second = NSButton(title: "Second", target: nil, action: nil)
        let last = NSButton(title: "Discard", target: nil, action: nil)
        for button in [first, second, last] { actions.addSubview(button) }
        actions.trailing = last
        actions.frame = NSRect(x: 0, y: 0, width: 400, height: 40)
        actions.layoutSubtreeIfNeeded()
        XCTAssertEqual(first.frame.maxX, 400, accuracy: 0.5)
        XCTAssertLessThan(second.frame.maxX, first.frame.minX)
        XCTAssertEqual(last.frame.minX, 0, accuracy: 0.5)
    }

    func testShowingDismissLaysOutTheRecoveryButtonsAgain() throws {
        let banner = RecoveryBannerView()
        banner.actionsVisible = true
        banner.frame = NSRect(x: 0, y: 0, width: 420, height: 200)
        banner.layoutSubtreeIfNeeded()
        banner.dismissVisible = true
        banner.layoutSubtreeIfNeeded()
        let dismiss = try XCTUnwrap(descendants(of: banner).compactMap { $0 as? NSButton }.first { $0.title == "Dismiss" })
        let export = try XCTUnwrap(banner.actionButtons[.export])
        XCTAssertGreaterThan(dismiss.frame.width, 0)
        XCTAssertFalse(dismiss.frame.intersects(export.frame))
    }

    func testPathIsolationReplacesControlsAndLineSeparatorsWithSpaces() {
        XCTAssertEqual(PathIsolation.isolate("a\nSaved safely.txt"), "\u{2068}a Saved safely.txt\u{2069}")
        XCTAssertEqual(PathIsolation.isolate("a\r\n\tb\u{85}c"), "\u{2068}a   b c\u{2069}")
        XCTAssertEqual(PathIsolation.isolate("a\u{2028}b\u{2029}c"), "\u{2068}a b c\u{2069}")
        XCTAssertEqual(PathIsolation.isolate("a\u{202E}txt.md"), "\u{2068}atxt.md\u{2069}")
        XCTAssertEqual(PathIsolation.isolate("👩\u{200D}💻 notes.txt"), "\u{2068}👩\u{200D}💻 notes.txt\u{2069}")
    }

    func testPathIsolationDropsDirectionControlsFromNames() {
        XCTAssertEqual(PathIsolation.isolate("a\u{2069}b\u{202E}txt.\u{2066}md\u{202C}"), "\u{2068}abtxt.md\u{2069}")
        XCTAssertEqual(PathIsolation.isolate("ملف\u{200F}.txt"), "\u{2068}ملف\u{200F}.txt\u{2069}")
    }

    func testSymlinkedDefaultFolderStillCountsAsDefault() throws {
        let fixture = try TestFixture()
        let real = fixture.root.appendingPathComponent("real", isDirectory: true)
        let link = fixture.root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        for _ in 0..<2 {
            XCTAssertTrue(NoteLocationPresentation.isDefault(real.appendingPathComponent("a.txt"), folder: link))
            XCTAssertFalse(NoteLocationPresentation.isDefault(fixture.root.appendingPathComponent("a.txt"), folder: link))
        }
    }

    func testMissingDefaultFolderWarningClearsAfterRecovery() {
        let controller = SettingsController(settings: AppSettings())
        defer { controller.close() }
        controller.showMissingDefaultFolder(true)
        XCTAssertFalse(controller.missingFolderStatus.isHidden)
        XCTAssertEqual(controller.missingFolderStatus.textColor, .systemRed)
        XCTAssertEqual(controller.missingFolderStatus.stringValue,
                       "Default folder is missing. Choose a default folder below.")
        controller.showMissingDefaultFolder(false)
        XCTAssertTrue(controller.missingFolderStatus.isHidden)
    }

    func testSettingsRestoresFreshStoredFrameWithoutProcessCache() async throws {
        let name = "RAMnotes.Settings.test." + UUID().uuidString
        let key = "NSWindow Frame " + name
        UserDefaults.standard.set("396 183 848 588 0 0 1470 922 ", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let controller = SettingsController(settings: AppSettings(), frameAutosaveName: name)
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        controller.showWindow(nil)
        try await waitUntil { abs(window.frame.width - 848) <= 2 }
        XCTAssertEqual(window.frame.width, 848, accuracy: 2)
    }

    func testReducedMotionKeepsFolderActivityVisibleWithoutSpinner() {
        let controller = SettingsController(settings: AppSettings())
        defer { controller.close() }
        controller.showFolderActivity(busy: true)
        controller.applyDisplayPreferences(reduceMotion: true)
        XCTAssertTrue(controller.folderProgress.isHidden)
        XCTAssertFalse(controller.folderActivityLabel.isHidden)
        XCTAssertEqual(controller.folderActivityLabel.stringValue, "Changing default notes folder…")
        controller.applyDisplayPreferences(reduceMotion: false)
        XCTAssertFalse(controller.folderProgress.isHidden)
        XCTAssertTrue(controller.folderActivityLabel.isHidden)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        XCTAssertEqual(controller.folderProgress.isHidden, NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        controller.showFolderActivity(busy: false)
        XCTAssertTrue(controller.folderProgress.isHidden)
        XCTAssertTrue(controller.folderActivityLabel.isHidden)
    }

    func testNavigationShortcutChangesPersistAndRejectConflicts() {
        let controller = SettingsController(settings: AppSettings())
        defer { controller.close() }
        var saved: AppSettings?
        controller.changed = { saved = $0 }
        let custom = ShortcutChord(keyCode: 124, modifiers: UInt32(cmdKey | optionKey))
        controller.nextNoteRecorder.recorded?(custom)
        XCTAssertEqual(saved?.nextNoteChord, custom)
        XCTAssertEqual(controller.nextNoteRecorder.chord, custom)

        saved = nil
        controller.previousNoteRecorder.recorded?(custom)
        controller.previousNoteRecorder.recorded?(controller.recorder.chord)
        controller.previousNoteRecorder.recorded?(ShortcutChord(keyCode: 37, modifiers: UInt32(cmdKey)))
        XCTAssertNil(saved)
        XCTAssertEqual(controller.previousNoteRecorder.chord, .previousNote)
    }

    func testAutoHideDelayDefaultsForOlderSettingsAndPersistsEveryChoice() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(AppSettings.self, from: Data("{}".utf8)).autoHideDelay, .threeMinutes)
        for delay in AutoHideDelay.allCases {
            var settings = AppSettings()
            settings.autoHideDelay = delay
            let saved = try JSONEncoder().encode(settings)
            XCTAssertEqual(try decoder.decode(AppSettings.self, from: saved).autoHideDelay, delay)
        }
    }

    func testPresenceShowsBothIconsByDefaultAndPersistsEveryChoice() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(AppSettings.self, from: Data("{}".utf8)).presence, .dockAndMenuBar)
        for presence in [AppPresence.dockAndMenuBar, .dock, .menuBar, .hidden] {
            var settings = AppSettings()
            settings.presence = presence
            XCTAssertEqual(try decoder.decode(AppSettings.self, from: JSONEncoder().encode(settings)).presence, presence)
        }
    }

    func testIconCheckboxesSaveEachChoiceIncludingBothOff() throws {
        let controller = SettingsController(settings: AppSettings())
        var saved: AppSettings?
        controller.changed = { saved = $0 }
        XCTAssertEqual([controller.dockIcon.state, controller.menuBarIcon.state], [.on, .on])
        controller.dockIcon.performClick(nil)
        XCTAssertEqual(saved?.presence, .menuBar)
        XCTAssertTrue(controller.hiddenIconsWarning.isHidden)
        controller.menuBarIcon.performClick(nil)
        XCTAssertEqual(saved?.presence, .hidden)
        XCTAssertFalse(controller.hiddenIconsWarning.isHidden, "Hiding both icons warns how to reach RAMnotes")
        controller.close()

        let reopened = try SettingsController(settings: XCTUnwrap(saved))
        defer { reopened.close() }
        XCTAssertEqual([reopened.dockIcon.state, reopened.menuBarIcon.state], [.off, .off])
        XCTAssertFalse(reopened.hiddenIconsWarning.isHidden)
    }

    func testHiddenIconsWarningLinesUpWithTheCheckboxAboveIt() throws {
        var settings = AppSettings()
        settings.presence = .hidden
        let controller = SettingsController(settings: settings)
        defer { controller.close() }
        controller.showWindow(nil)
        let window = try XCTUnwrap(controller.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let checkbox = controller.menuBarIcon
        let cell = try XCTUnwrap(checkbox.cell)
        let warning = controller.hiddenIconsWarning
        let icon = try XCTUnwrap(warning.subviews.first { $0 is NSImageView })
        let text = try XCTUnwrap(warning.subviews.first { $0 is NSTextField } as? NSTextField)
        let box = checkbox.convert(cell.imageRect(forBounds: checkbox.bounds), to: nil)
        let title = checkbox.convert(cell.titleRect(forBounds: checkbox.bounds), to: nil)
        XCTAssertEqual(icon.convert(icon.bounds, to: nil).midX, box.midX, accuracy: 1, "The warning icon sits over the check box")
        // A label's frame starts 2 pt before its first glyph; a rendered snapshot showed both texts
        // starting at the same x.
        XCTAssertEqual(text.convert(text.bounds, to: nil).minX, title.minX - 2, accuracy: 1, "The warning text starts where the checkbox title starts")
        XCTAssertEqual(text.font, checkbox.font)
    }

    func testMenuBarExtraMenuReachesNotesSettingsAndQuit() throws {
        let app = AppCoordinator()
        let oldMenu = NSApp.mainMenu
        defer { NSApp.mainMenu = oldMenu }
        app.installMenu()
        let menu = try XCTUnwrap(app.menu).makeStatusMenu()
        XCTAssertEqual(menu.items.map(\.title), ["New Note", "Show Notes", "Show Note List", "", "Settings…", "About RAMnotes", "", "Quit RAMnotes"])
    }

    func testMenuKeepsAppCommandsEnabledAndShortcutHintsAfterValidation() throws {
        let oldMenu = NSApp.mainMenu
        defer { NSApp.mainMenu = oldMenu }
        var settings = AppSettings()
        settings.setChord(ShortcutChord(keyCode: UInt32(kVK_UpArrow), modifiers: UInt32(cmdKey)), for: .moveToTrash)
        // A sheet or a shortcut recording stops note commands, but not the app's own commands.
        var state = AppMenuState(commandsAllowed: false, appCommandsAllowed: true, canAddNotes: true)
        let menu = makeMenuController(state: { state }, settings: { settings })
        menu.install()
        defer { menu.stop() }
        func items(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) } }
        let all = items(try XCTUnwrap(NSApp.mainMenu)) + menu.makeStatusMenu().items
        for title in ["Settings…", "Quit RAMnotes", "About RAMnotes", "Show Notes", "Show Note List", "New Note"] {
            let matches = all.filter { $0.title == title }
            XCTAssertFalse(matches.isEmpty, title)
            for item in matches { XCTAssertTrue(menu.validateMenuItem(item), title) }
        }
        let addFiles = try XCTUnwrap(all.first { $0.title == "Add Existing Files…" })
        XCTAssertFalse(menu.validateMenuItem(addFiles))
        state.appCommandsAllowed = false
        XCTAssertFalse(menu.validateMenuItem(try XCTUnwrap(all.first { $0.title == "Quit RAMnotes" })))

        let trash = try XCTUnwrap(all.first { $0.title.hasPrefix("Move to Trash…") })
        XCTAssertEqual(trash.title, "Move to Trash… (⌘↑)")
        _ = menu.validateMenuItem(trash)
        XCTAssertEqual(trash.title, "Move to Trash… (⌘↑)")
        state.selectedListNotes = 3
        _ = menu.validateMenuItem(trash)
        XCTAssertTrue(trash.title.hasSuffix("(⌘↑)"), trash.title)
    }

    func testKeyMonitorRoutesReboundFontShortcutsAndCommandsByCharacter() throws {
        var settings = AppSettings()
        var steps: [Int] = []
        var commandsShown = 0
        let menu = makeMenuController(state: { AppMenuState(commandsAllowed: true, activeNote: .init(tone: nil)) },
            settings: { settings }, showCommands: { commandsShown += 1 }, changeFontSize: { steps.append($0) })

        // German layout: the default physical key types an accent, and Plus is on the Next Note key.
        // The test Mac may use a US layout, so set the German default for Next Note.
        settings.setChord(ShortcutChord.nextNote { code, _ in code == 30 ? "+" : "ü" }, for: .nextNote)
        XCTAssertTrue(menu.handle(try keyDown("´", code: 24, modifiers: .command)))
        XCTAssertTrue(menu.handle(try keyDown("+", code: 30, modifiers: .command)))
        XCTAssertEqual(steps, [1, 1])

        // Swedish types Plus on the US minus key, and French types minus on the US equal key.
        steps = []
        XCTAssertTrue(menu.handle(try keyDown("+", code: 27, modifiers: .command)))
        XCTAssertTrue(menu.handle(try keyDown("-", code: 24, modifiers: .command)))
        XCTAssertTrue(menu.handle(try keyDown("à", code: 29, modifiers: .command)))
        XCTAssertEqual(steps, [1, -1, 0])
        XCTAssertEqual(AppMenuController.menuKey(for: .decreaseFont, typed: "+", settings: settings), "-")
        XCTAssertEqual(AppMenuController.menuKey(for: .increaseFont, typed: "-", settings: settings), "+")
        XCTAssertEqual(AppMenuController.menuKey(for: .increaseFont, typed: "=", settings: settings), "=")

        // Commands follows the "?" character. On Dvorak, the US "/" key types Z, which belongs to Redo.
        XCTAssertFalse(menu.handle(try keyDown("Z", code: 44, modifiers: [.command, .shift])))
        XCTAssertTrue(menu.handle(try keyDown("?", code: 27, modifiers: [.command, .shift])))
        XCTAssertEqual(commandsShown, 1)

        steps = []
        for (index, command) in [AppShortcut.increaseFont, .decreaseFont, .resetFont].enumerated() {
            let code = [kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow][index]
            settings.setChord(ShortcutChord(keyCode: UInt32(code), modifiers: UInt32(cmdKey)), for: command)
            XCTAssertTrue(menu.handle(try keyDown("", code: UInt16(code), modifiers: .command)))
        }
        XCTAssertEqual(steps, [1, -1, 0])
        for (key, code) in [("=", UInt16(24)), ("+", 69), ("-", 27), ("0", 29)] {
            XCTAssertFalse(menu.handle(try keyDown(key, code: code, modifiers: .command)), "\(key) is free after rebinding")
        }
    }

    func testRecordingStaysActiveWhenFocusMovesBetweenRecorders() throws {
        let coordinator = SettingsCoordinator()
        coordinator.show()
        let window = try XCTUnwrap(coordinator.fileFormatPopUp?.window)
        let controller = try XCTUnwrap(window.windowController as? SettingsController)
        defer { controller.close() }
        func views<T: NSView>(_ v: NSView, _ t: T.Type) -> [T] { ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { views($0, t) } }
        let table = try XCTUnwrap(views(try XCTUnwrap(window.contentView), NSTableView.self).first)

        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        controller.recorder.performClick(nil)
        controller.listGlobalRecorder.performClick(nil)
        XCTAssertTrue(coordinator.recordingShortcut)
        XCTAssertNotNil(coordinator.shortcut.recordPressed)
        controller.listGlobalRecorder.cancel()
        XCTAssertFalse(coordinator.recordingShortcut)
        XCTAssertNil(coordinator.shortcut.recordPressed)

        table.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
        controller.nextNoteRecorder.performClick(nil)
        XCTAssertNotNil(coordinator.shortcut.recordPressed, "A global shortcut pressed now is recorded")
        XCTAssertNotNil(coordinator.listShortcut.recordPressed)
        controller.previousNoteRecorder.performClick(nil)
        XCTAssertTrue(coordinator.recordingShortcut)
        XCTAssertNotNil(coordinator.shortcut.recordPressed)
        controller.previousNoteRecorder.cancel()
    }

    func testRecorderThatCannotTakeFocusDoesNotStartRecording() throws {
        final class Stubborn: NSView {
            override var acceptsFirstResponder: Bool { true }
            override func resignFirstResponder() -> Bool { false }
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let stubborn = Stubborn()
        let recorder = ShortcutRecorder()
        window.contentView?.addSubview(stubborn)
        window.contentView?.addSubview(recorder)
        window.orderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(stubborn))
        var states: [Bool] = []
        recorder.recordingChanged = { states.append($0) }
        recorder.performClick(nil)
        XCTAssertEqual(states, [])
        recorder.cancel()
    }

    func testPendingLoginApprovalCanBeTurnedOff() {
        let controller = SettingsController(settings: AppSettings())
        defer { controller.close() }
        var requested: [Bool] = []
        controller.loginChanged = { requested.append($0) }
        controller.login.state = .mixed
        controller.login.performClick(nil)
        XCTAssertEqual(requested, [false])
    }

    func testAutoHideDelayPopUpListsEveryChoiceSavesAndReopensWithSavedState() throws {
        let controller = SettingsController(settings: AppSettings())
        var saved: AppSettings?
        controller.changed = { saved = $0 }
        let popUp = controller.autoHideDelayPopUp
        XCTAssertEqual(popUp.itemArray.map(\.tag), AutoHideDelay.allCases.map(\.rawValue))
        XCTAssertEqual(popUp.selectedTag(), AutoHideDelay.threeMinutes.rawValue)
        popUp.selectItem(withTag: AutoHideDelay.never.rawValue)
        _ = popUp.target?.perform(popUp.action, with: popUp)
        XCTAssertEqual(saved?.autoHideDelay, .never)
        controller.close()

        let reopened = try SettingsController(settings: XCTUnwrap(saved))
        defer { reopened.close() }
        XCTAssertEqual(reopened.autoHideDelayPopUp.selectedTag(), AutoHideDelay.never.rawValue)
    }

    func testAutoHideCountdownRunsOnlyWhileNotesShowAndNoAppWindowHasFocus() {
        let idle = AutoHideCondition(noteWindowShown: true, appHidden: false, dialogOpen: false, appHasFocus: false)
        XCTAssertTrue(idle.countdownRuns, "notes on screen and no RAMnotes window focused")
        var focused = idle; focused.appHasFocus = true
        XCTAssertFalse(focused.countdownRuns, "a note window, the list, or Settings has focus")
        var noNotes = idle; noNotes.noteWindowShown = false
        XCTAssertFalse(noNotes.countdownRuns, "nothing to hide")
        var hidden = idle; hidden.appHidden = true
        XCTAssertFalse(hidden.countdownRuns)
        var dialog = idle; dialog.dialogOpen = true
        XCTAssertFalse(dialog.countdownRuns, "a sheet or modal dialog is open")
    }

    func testBringForwardCheckboxSavesAndReopensWithSavedState() throws {
        let controller = SettingsController(settings: AppSettings())
        var saved: AppSettings?
        controller.changed = { saved = $0 }
        XCTAssertEqual(controller.bringForwardCheckbox.state, .on)
        controller.bringForwardCheckbox.performClick(nil)
        XCTAssertEqual(saved?.bringNotesForwardWhenInactive, false)
        controller.close()

        let reopened = try SettingsController(settings: XCTUnwrap(saved))
        defer { reopened.close() }
        XCTAssertEqual(reopened.bringForwardCheckbox.state, .off)
    }

    func testGlobalShortcutRequestFollowsDecisionTable() {
        let inactive = ToggleRequest(bringForwardWhenInactive: true, appActive: false)
        XCTAssertFalse(inactive.hides(groupVisible: true), "inactive app with visible windows comes forward")
        XCTAssertFalse(inactive.hides(groupVisible: false))
        let active = ToggleRequest(bringForwardWhenInactive: true, appActive: true)
        XCTAssertTrue(active.hides(groupVisible: true), "active app, e.g. Settings focused, hides a visible group")
        XCTAssertFalse(active.hides(groupVisible: false))
        for appActive in [true, false] {
            let off = ToggleRequest(bringForwardWhenInactive: false, appActive: appActive)
            XCTAssertTrue(off.hides(groupVisible: true), "preference off hides a covered note")
            XCTAssertFalse(off.hides(groupVisible: false), "empty group reveals")
        }
        XCTAssertTrue(ToggleRequest.toggle.hides(groupVisible: true), "gesture and menu callers keep toggling")
    }

    func testNoteCommandShortcutsPersistAndRejectConflicts() throws {
        let controller = SettingsController(settings: AppSettings())
        defer { controller.close() }
        var saved: AppSettings?
        controller.changed = { saved = $0 }
        let custom = ShortcutChord(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey | optionKey))
        controller.appShortcutRecorders[.noteList]?.recorded?(custom)
        XCTAssertEqual(saved?.chord(for: .noteList), custom)

        saved = nil
        controller.appShortcutRecorders[.moveToTrash]?.recorded?(custom)
        controller.appShortcutRecorders[.previousNote]?.recorded?(.nextNote)
        XCTAssertNil(saved)
        XCTAssertEqual(controller.appShortcutRecorders[.moveToTrash]?.chord, .moveToTrash)
        XCTAssertEqual(controller.appShortcutRecorders[.previousNote]?.chord, .previousNote)

        var settings = AppSettings()
        settings.setChord(custom, for: .noteList)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.chord(for: .noteList), custom)
        XCTAssertEqual(decoded.chord(for: .moveToTrash), .moveToTrash)
    }

    func testBackgroundToneDecodingAndRoundTrips() throws {
        let legacy = Data(#"{"isOpen":true,"fontSize":18,"focusOrder":7}"#.utf8)
        let decoder = JSONDecoder()
        let old = try decoder.decode(NoteWindowMetadata.self, from: legacy)
        XCTAssertNil(old.backgroundTone)
        for tone in [nil] + NoteBackgroundTone.allCases.map({ Optional($0) }) {
            var value = old
            value.backgroundTone = tone
            let data = try JSONEncoder().encode(value)
            XCTAssertEqual(try decoder.decode(NoteWindowMetadata.self, from: data), value)
            if tone == nil { XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("backgroundTone")) }
        }
        let future = Data(#"{"isOpen":true,"fontSize":18,"focusOrder":7,"backgroundTone":"orange"}"#.utf8)
        XCTAssertEqual(try decoder.decode(NoteWindowMetadata.self, from: future), old)
    }

    func testUnknownTonePreservesFolderAndOtherNotes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MetadataStore(root: root)
        let first = NoteID()
        let second = NoteID()
        var folder = CollectionMetadata()
        folder.notes[first] = NoteWindowMetadata(isOpen: true, fontSize: 19, backgroundTone: .blue)
        folder.notes[second] = NoteWindowMetadata(isOpen: false, backgroundTone: .red)
        try await store.saveCollection(folder)
        let file = root.appendingPathComponent("collection-metadata.json")
        let json = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "blue", with: "future-tone")
        try Data(json.utf8).write(to: file)
        let loaded = await store.loadCollection()
        XCTAssertNil(loaded.diagnostic)
        XCTAssertNil(loaded.value.notes[first]?.backgroundTone)
        XCTAssertEqual(loaded.value.notes[first]?.fontSize, 19)
        XCTAssertEqual(loaded.value.notes[second], folder.notes[second])
        try await store.saveCollection(loaded.value)
    }

    func testTypographyNormalizationClampsNonfiniteAndOutOfRangeNumbers() {
        var settings = AppSettings()
        settings.fontSize = .nan
        settings.lineHeight = .infinity

        let nonfinite = EditorTypography.normalized(settings)
        XCTAssertEqual(nonfinite.fontSize, 18)
        XCTAssertEqual(nonfinite.lineHeight, 18)

        settings.fontSize = -100
        settings.lineHeight = -1
        let belowRange = EditorTypography.normalized(settings)
        XCTAssertEqual(belowRange.fontSize, 8)
        XCTAssertEqual(belowRange.lineHeight, 8)

        settings.fontSize = 240
        settings.lineHeight = 400
        let aboveRange = EditorTypography.normalized(settings)
        XCTAssertEqual(aboveRange.fontSize, 192)
        XCTAssertEqual(aboveRange.lineHeight, 384)
    }

    func testMissingFamilyFallsBackToSystemAndSupportedFaceIsRetained() throws {
        var missing = AppSettings()
        missing.fontFamily = "ramnotes missing font family"
        missing.fontWeight = "Bold"

        let fallback = EditorTypography.normalized(missing)
        XCTAssertEqual(fallback.fontFamily, "System")
        XCTAssertEqual(fallback.fontWeight, "Bold")

        let family = try XCTUnwrap(
            NSFontManager.shared.availableFontFamilies.first {
                $0 != "System" && !EditorTypography.weights(for: $0).isEmpty
            },
            "At least one supported non-system font family should be available"
        )
        let face = try XCTUnwrap(EditorTypography.weights(for: family).first)
        var supported = AppSettings()
        supported.fontFamily = family
        supported.fontWeight = face

        let retained = EditorTypography.normalized(supported)
        XCTAssertEqual(retained.fontFamily, family)
        XCTAssertEqual(retained.fontWeight, face)
    }

    func testNormalizationPreservesSelectedColorTheme() {
        for appearance in [AppearancePreference.system, .light, .dark] {
            var settings = AppSettings()
            settings.appearance = appearance
            XCTAssertEqual(EditorTypography.normalized(settings).appearance, appearance)
        }
    }

    func testSystemFontsHonorSelectedWeightAndPointSize() {
        let weights: [(String, NSFont.Weight)] = [
            ("Regular", .regular),
            ("Medium", .medium),
            ("Semibold", .semibold),
            ("Bold", .bold)
        ]

        for (name, weight) in weights {
            var settings = AppSettings()
            settings.fontFamily = "System"
            settings.fontWeight = name
            settings.fontSize = 18.5

            let actual = EditorTypography.font(for: settings)
            let expected = NSFont.systemFont(ofSize: 18.5, weight: weight)
            XCTAssertEqual(actual.pointSize, 18.5)
            XCTAssertTrue(actual.fontDescriptor.isEqual(expected.fontDescriptor), "Unexpected system font for \(name)")
        }
    }

    func testLoadedPresentationPreferencesPreserveEditorStateAndDiskText() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        let url = folder.appendingPathComponent("Presentation.txt")
        let originalBytes = Data("saved text".utf8)
        try originalBytes.write(to: url)
        let collectionToken = CollectionToken()
        let notes = try await store.discover(in: folder, collectionToken: collectionToken)
        let note = try XCTUnwrap(notes.first)

        var preferences = AppSettings()
        preferences.fontFamily = "System"
        preferences.fontWeight = "Bold"
        preferences.fontSize = 23
        preferences.lineHeight = 31
        let metadata = MetadataStore(root: fixture.root.appendingPathComponent("Metadata", isDirectory: true))
        try await metadata.saveSettings(preferences)
        let loaded = await metadata.loadSettings()
        XCTAssertNil(loaded.diagnostic)
        XCTAssertEqual(loaded.value, preferences)

        let editor = NoteEditorController(note: note, store: store)
        editor.textView.string = "local draft with selection"
        editor.textView.setSelectedRange(NSRange(location: 6, length: 5))
        editor.capture()
        let textBeforeApply = editor.textView.string
        let selectionBeforeApply = editor.textView.selectedRange()
        let revisionBeforeApply = editor.state.currentRevision

        editor.apply(loaded.value)

        XCTAssertEqual(editor.textView.string, textBeforeApply)
        XCTAssertEqual(editor.textView.selectedRange(), selectionBeforeApply)
        XCTAssertEqual(editor.state.currentRevision, revisionBeforeApply)
        XCTAssertEqual(try Data(contentsOf: url), originalBytes)

        let futureEditor = NoteEditorController(note: note, store: store, settings: loaded.value)
        XCTAssertEqual(futureEditor.textView.font?.pointSize, 23)
        XCTAssertTrue(futureEditor.textView.font?.fontDescriptor.isEqual(NSFont.systemFont(ofSize: 23, weight: .bold).fontDescriptor) == true)
        XCTAssertEqual(futureEditor.textView.defaultParagraphStyle?.minimumLineHeight, 31)
    }
    func testTabReachesControlsOfEveryPageAfterSwitchingCategories() throws {
        let controller = SettingsController(settings: AppSettings())
        defer { controller.close() }
        controller.showWindow(nil)
        let window = try XCTUnwrap(controller.window)
        window.makeKeyAndOrderFront(nil)
        func views<T: NSView>(_ v: NSView, _ t: T.Type) -> [T] { ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { views($0, t) } }
        let content = try XCTUnwrap(window.contentView)
        let table = try XCTUnwrap(views(content, NSTableView.self).first)
        for row in 0..<table.numberOfRows {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            window.makeFirstResponder(table)
            var reached: [NSView] = []
            for _ in 0..<8 {
                window.selectNextKeyView(nil)
                if let view = window.firstResponder as? NSView { reached.append(view) }
            }
            let quit = reached.first { ($0 as? NSButton)?.title == "Quit RAMnotes" }
            XCTAssertTrue(reached.contains { $0 !== table && $0 !== quit && !(($0 as? NSTextView)?.isFieldEditor == true && $0.superview == nil) },
                          "Category \(row): Tab must reach the page's controls, not only the list and Quit")
        }
    }

    func testIdleShortcutRecorderPassesKeysOnSoTabCanMoveFocus() throws {
        final class Spy: NSResponder { var keys: [UInt16] = []; override func keyDown(with event: NSEvent) { keys.append(event.keyCode) } }
        let recorder = ShortcutRecorder()
        let spy = Spy()
        recorder.nextResponder = spy
        let tab = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        recorder.keyDown(with: tab)
        XCTAssertEqual(spy.keys, [48], "An idle recorder swallowed Tab, which trapped keyboard focus in Settings")
    }

    func testFocusingAHiddenControlScrollsItIntoView() throws {
        let controller = SettingsController(settings: AppSettings())
        defer { controller.close() }
        controller.showWindow(nil)
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(NSSize(width: window.frame.width, height: 540))
        func views<T: NSView>(_ v: NSView, _ t: T.Type) -> [T] { ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { views($0, t) } }
        let table = try XCTUnwrap(views(try XCTUnwrap(window.contentView), NSTableView.self).first)
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        window.contentView?.layoutSubtreeIfNeeded()
        // No page overflows at the minimum height, so scroll Windows to its end and focus its first control.
        let last = try XCTUnwrap(views(try XCTUnwrap(window.contentView), NSButton.self).first { $0.title == "Keep note windows on top" })
        let scroll = try XCTUnwrap(last.enclosingScrollView)
        let clip = scroll.contentView
        try XCTUnwrap(scroll.documentView).frame.size.height += 400
        clip.scroll(to: NSPoint(x: 0, y: try XCTUnwrap(scroll.documentView).frame.height - clip.bounds.height))
        XCTAssertFalse(clip.documentVisibleRect.contains(last.convert(last.bounds, to: clip.documentView)), "The control starts outside the visible area")
        window.makeFirstResponder(last)
        XCTAssertTrue(clip.documentVisibleRect.contains(last.convert(last.bounds, to: clip.documentView)), "Keyboard focus scrolls the page")
    }

    func testRejectedShortcutIsAnnouncedToVoiceOver() throws {
        let controller = SettingsController(settings: AppSettings())
        defer { controller.close() }
        controller.showWindow(nil)
        let window = try XCTUnwrap(controller.window)
        let recorder = controller.nextNoteRecorder
        var spoken: [String] = []
        recorder.announce = { spoken.append($0) }
        func views<T: NSView>(_ v: NSView, _ t: T.Type) -> [T] { ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { views($0, t) } }
        let table = try XCTUnwrap(views(try XCTUnwrap(window.contentView), NSTableView.self).first)
        table.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
        recorder.performClick(nil)
        let k = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40))
        recorder.keyDown(with: k)
        XCTAssertEqual(spoken, ["Include Command, Option, or Control."], "VoiceOver skips the symbols ⌘ ⌥ ⌃, so the announcement names the keys")
        recorder.cancel()
    }

    func testSettingsOpensWithTheCategoryListFocused() throws {
        let controller = SettingsController(settings: AppSettings())
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        window.makeKeyAndOrderFront(nil)
        controller.focusCategories()
        XCTAssertTrue(window.firstResponder is NSTableView, "First open must focus General in the category list, not Quit")
        XCTAssertEqual((window.firstResponder as? NSTableView)?.selectedRow, 0)
    }

    func testSettingsExposesNoInertSplitterAndPageControlsAreReachable() throws {
        let controller = SettingsController(settings: AppSettings())
        defer { controller.close() }
        controller.showWindow(nil)
        let window = try XCTUnwrap(controller.window)
        var roles: [NSAccessibility.Role] = []
        var scrollContents: [[Any]] = []
        func walk(_ element: Any) {
            let object = element as AnyObject
            if let role = object.accessibilityRole?() ?? nil { roles.append(role) }
            if let scroll = element as? NSScrollView { scrollContents.append(scroll.accessibilityContents() ?? []) }
            for child in (object.accessibilityChildren?() ?? nil) ?? [] { walk(child) }
        }
        walk(window)
        XCTAssertFalse(roles.contains(.splitGroup))
        XCTAssertFalse(roles.contains(.splitter))
        let pageContents = scrollContents.flatMap { $0 }.map { $0 as AnyObject }
        XCTAssertTrue(pageContents.contains { ($0.accessibilityRole?() ?? nil) == .group },
                      "VoiceOver must be able to enter the page scroll area and reach its sections")
    }
}

@MainActor
final class NoteLocationControllerTests: XCTestCase {
    func testSavePanelsKeepSourceFormatWhenPreferenceOpposesIt() throws {
        for (source, preference, expectedName, fileExtension) in [
            ("/tmp/original.MD", NoteFileExtension.text, "Moved.MD", "md"),
            ("/tmp/original.TXT", NoteFileExtension.markdown, "Copy.TXT", "txt"),
            ("/tmp/unknown", NoteFileExtension.markdown, "Recovered.md", "md")
        ] {
            let panel = NSSavePanel()
            NoteFilePanelTypes.configureSavePanel(panel, sourceURL: URL(fileURLWithPath: source),
                defaultFormat: preference,
                suggestedBaseName: URL(fileURLWithPath: expectedName).deletingPathExtension().lastPathComponent)
            XCTAssertEqual(panel.nameFieldStringValue, expectedName)
            let expectedType = try XCTUnwrap(UTType(filenameExtension: fileExtension)?.identifier)
            XCTAssertEqual(panel.allowedContentTypes.map(\.identifier), [expectedType])
        }
    }

    func testUnavailableRecoveryActionsDismissBeforeCallingOwner() throws {
        for title in ["Locate File…", "Remove from List"] {
            var dismissed = false
            var actions: [String] = []
            let record: (String) -> Void = { action in
                XCTAssertTrue(dismissed)
                actions.append(action)
            }
            let controller = NoteLocationController(
                file: URL(fileURLWithPath: "/tmp/missing.txt"),
                defaultFolder: URL(fileURLWithPath: "/tmp"), available: false, removable: true,
                accessFailure: NoteAccessFailure(reason: .missingFile, domain: "test", code: 1, message: "Missing"),
                submit: { _ in XCTFail("Unavailable notes cannot be moved") },
                locate: { record("Locate File…") },
                remove: { record("Remove from List") }, dismissed: { dismissed = true })
            controller.showWindow(nil)
            func buttons(in view: NSView) -> [NSButton] {
                (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { buttons(in: $0) }
            }
            let allButtons = buttons(in: try XCTUnwrap(controller.window?.contentView))
            XCTAssertFalse(controller.basename.isEnabled)
            XCTAssertTrue(allButtons.first { $0.title == "Save" }?.isHidden == true)
            let button = try XCTUnwrap(allButtons.first { $0.title == title })
            XCTAssertTrue(button.isEnabled)
            button.performClick(nil)
            XCTAssertEqual(actions, [title])
        }
    }
    func testLocationPanelSwitchesToTheRequestedNote() async throws {
        let fixture = try TestFixture()
        let store = try NoteStore(support: fixture.root, clock: fixture.clock)
        let folder = await store.defaultFolder()
        for name in ["First.txt", "Second.txt"] { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        let token = CollectionToken()
        let notes = try await store.discover(in: folder, collectionToken: token)
        for note in notes { try FileManager.default.removeItem(at: note.fileURL) }
        let host = LocationActionsHost(store: store, folder: FolderSelection(url: folder, collectionToken: token, notes: notes, recoveryDiagnostics: []))
        let actions = NoteFileActions(discovery: NoteListController())
        actions.host = host
        var dismissed: [String] = []
        actions.showLocation(notes[0]) { dismissed.append("first") }
        try await waitUntil { actions.locationController != nil }
        let first = try XCTUnwrap(actions.locationController)

        first.window?.orderOut(nil)
        actions.showLocation(notes[0])
        try await waitUntil { first.window?.isVisible == true }
        XCTAssertTrue(actions.locationController === first, "The same note keeps its panel")

        actions.showLocation(notes[1]) { dismissed.append("second") }
        try await waitUntil { actions.locationController !== first }
        let second = try XCTUnwrap(actions.locationController)
        XCTAssertEqual(first.window?.isVisible, false)
        XCTAssertEqual(second.basename.stringValue, notes[1].fileURL.deletingPathExtension().lastPathComponent)
        XCTAssertEqual(dismissed, [])
        second.close()
        XCTAssertEqual(dismissed, ["second"])
        XCTAssertNil(actions.locationController)

        actions.showLocation(notes[0]) { dismissed.append("first") }
        try await waitUntil { actions.locationController != nil }
        actions.locationController?.window?.orderOut(nil)
        actions.showLocation(notes[0])
        try await waitUntil { actions.locationController?.window?.isVisible == true }
        actions.locationController?.close()
        XCTAssertEqual(dismissed, ["second", "first"], "A second request from the list keeps the note window's callback")
    }

    func testAccessRepairLabelAndMissingFileRemovalExplanation() throws {
        func buttons(_ controller: NoteLocationController) throws -> [NSButton] {
            func collect(_ view: NSView) -> [NSButton] {
                (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(collect)
            }
            return collect(try XCTUnwrap(controller.window?.contentView))
        }
        let file = URL(fileURLWithPath: "/tmp/missing.txt")
        let stale = NoteAccessFailure(reason: .staleBookmark, domain: "test", code: 1, message: "Stale access")
        let fileAccess = NoteLocationController(file: file, defaultFolder: URL(fileURLWithPath: "/tmp"), available: false,
            accessFailure: stale, submit: { _ in }, dismissed: {})
        defer { fileAccess.close() }
        fileAccess.showWindow(nil)
        let fileButtons = try buttons(fileAccess)
        XCTAssertTrue(fileButtons.contains { $0.title == "Restore File Access…" })
        XCTAssertFalse(fileButtons.contains { $0.title == "Allow Folder Access…" })

        let volume = NoteAccessFailure(reason: .unavailableVolume, domain: "test", code: 2, message: "Volume unavailable")
        let unavailable = NoteLocationController(file: file, defaultFolder: URL(fileURLWithPath: "/tmp"), available: false,
            accessFailure: volume, submit: { _ in }, dismissed: {})
        defer { unavailable.close() }
        unavailable.showWindow(nil)
        let volumeButtons = try buttons(unavailable)
        XCTAssertFalse(volumeButtons.contains { $0.title == "Restore File Access…" })
        XCTAssertTrue(unavailable.message.stringValue.contains("Volume unavailable"))

        let missing = NoteLocationController(file: file, defaultFolder: URL(fileURLWithPath: "/tmp"), available: false,
            removable: true, accessFailure: NoteAccessFailure(reason: .missingFile, domain: "test", code: 3, message: "Missing"),
            submit: { _ in }, dismissed: {})
        defer { missing.close() }
        missing.showWindow(nil)
        XCTAssertEqual(missing.message.stringValue, "RAMnotes cannot find this file. Removing this entry does not delete any files.")
        XCTAssertTrue(try buttons(missing).contains { $0.title == "Locate File…" })
    }

    func testDefaultChangeConfirmationStartsCheckedWithExactExplanation() {
        let alert = DefaultFolderConfirmation.make(destination: URL(fileURLWithPath: "/tmp/destination"))
        XCTAssertEqual(alert.suppressionButton?.state, .on)
        XCTAssertEqual(alert.suppressionButton?.title, "Move existing notes to the new location")
        XCTAssertTrue(alert.informativeText.contains("Notes with custom paths won’t be moved."))
        XCTAssertEqual(alert.buttons.map(\.title), ["Change Folder", "Cancel"])
    }
    func testCancelDiscardsDraftAndReturnsFocusWithoutSubmission() {
        var submitted = false
        var returned = false
        let controller = NoteLocationController(file: URL(fileURLWithPath: "/tmp/a.txt"), defaultFolder: URL(fileURLWithPath: "/tmp"), submit: { _ in submitted = true }, dismissed: { returned = true })
        controller.showWindow(nil)
        controller.basename.stringValue = "draft"
        controller.close()
        XCTAssertFalse(submitted)
        XCTAssertTrue(returned)
    }
    func testFailureKeepsDraftAndRepeatedSubmissionsAreBlocked() async throws {
        var calls = 0
        var target: URL?
        var returned = false
        let controller = NoteLocationController(file: URL(fileURLWithPath: "/tmp/a.txt"), defaultFolder: URL(fileURLWithPath: "/tmp"), submit: { url in
            calls += 1; target = url
            try await Task.sleep(for: .milliseconds(40))
            throw NoteOperationError.destinationOccupied
        }, dismissed: { returned = true })
        defer { controller.close() }
        controller.basename.stringValue = "occupied"
        controller.save()
        controller.save()
        try await waitUntil { calls == 1 && controller.basename.isEnabled && !controller.message.stringValue.isEmpty }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(target?.lastPathComponent, "occupied.txt")
        XCTAssertFalse(controller.message.stringValue.isEmpty)
        XCTAssertFalse(returned)
        XCTAssertTrue(controller.basename.isEnabled)
    }
    func testCustomLocationShowsPathFinderAndSaveCopyWithoutMoveControls() throws {
        let file = URL(fileURLWithPath: "/tmp/custom/Original.txt")
        var finder = false
        var copy = false
        let controller = NoteLocationController(file: file, defaultFolder: URL(fileURLWithPath: "/tmp/default"),
            showInFinder: { finder = true }, saveCopy: { copy = true }, submit: { _ in XCTFail("Custom location must not be moved") }, dismissed: {})
        controller.showWindow(nil)
        defer { controller.close() }
        func buttons(in view: NSView) -> [NSButton] {
            (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { buttons(in: $0) }
        }
        let allButtons = buttons(in: try XCTUnwrap(controller.window?.contentView))
        XCTAssertTrue(allButtons.contains { $0.title == "Show in Finder" })
        XCTAssertTrue(allButtons.contains { $0.title == "Save a Copy…" })
        XCTAssertFalse(allButtons.contains { ["Choose custom folder…", "Move to default", "Save"].contains($0.title) && !$0.isHiddenOrHasHiddenAncestor })
        XCTAssertEqual(controller.folderLabel.stringValue, "/tmp/custom/Original.txt")
        try XCTUnwrap(allButtons.first { $0.title == "Show in Finder" }).performClick(nil)
        try XCTUnwrap(allButtons.first { $0.title == "Save a Copy…" }).performClick(nil)
        XCTAssertTrue(finder)
        XCTAssertTrue(copy)
    }
    func testDefaultLocationCanRenameOnlyWithinDefaultFolder() async throws {
        var target: URL?
        let controller = NoteLocationController(file: URL(fileURLWithPath: "/tmp/default/Original.txt"), defaultFolder: URL(fileURLWithPath: "/tmp/default"), submit: { target = $0 }, dismissed: {})
        controller.basename.stringValue = "Renamed"
        controller.save()
        try await waitUntil { target != nil }
        XCTAssertEqual(target?.path, "/tmp/default/Renamed.txt")
    }
    func testFixedExtensionAndCanonicalDefaultPresentation() {
        var submitted = false
        let controller = NoteLocationController(file: URL(fileURLWithPath: "/tmp/a.txt"), defaultFolder: URL(fileURLWithPath: "/tmp"), submit: { _ in submitted = true }, dismissed: {})
        defer { controller.close() }
        controller.basename.stringValue = "invalid/name"
        controller.save()
        XCTAssertFalse(submitted)
        XCTAssertTrue(controller.message.stringValue.contains("without separators"))
        XCTAssertEqual(NoteLocationController.filename(draft: "pasted.txt", original: URL(fileURLWithPath: "/tmp/a.txt")), "pasted.txt")
        XCTAssertEqual(NoteLocationController.filename(draft: "a.txt", original: URL(fileURLWithPath: "/tmp/a.txt.txt")), "a.txt.txt")
        XCTAssertEqual(NoteLocationController.filename(draft: "renamed", original: URL(fileURLWithPath: "/tmp/a.MD")), "renamed.MD")
        XCTAssertEqual(NoteLocationController.filename(draft: "pasted.MD", original: URL(fileURLWithPath: "/tmp/a.MD")), "pasted.MD")
        XCTAssertEqual(NoteLocationController.filename(draft: "foo.txt", original: URL(fileURLWithPath: "/tmp/a.md")), "foo.md")
        XCTAssertEqual(NoteLocationController.filename(draft: "foo.TXT", original: URL(fileURLWithPath: "/tmp/a.MD")), "foo.MD")
        XCTAssertEqual(NoteLocationController.filename(draft: "foo.md", original: URL(fileURLWithPath: "/tmp/a.txt")), "foo.txt")
        XCTAssertEqual(NoteLocationController.filename(draft: "v1.2", original: URL(fileURLWithPath: "/tmp/a.md")), "v1.2.md")
        XCTAssertEqual(NoteLocationPresentation.label(URL(fileURLWithPath: "/tmp/child/../a.txt"), defaultFolder: URL(fileURLWithPath: "/tmp/")), "default")
        XCTAssertEqual(NoteLocationPresentation.label(URL(fileURLWithPath: "/tmp/custom/a.txt"), defaultFolder: URL(fileURLWithPath: "/tmp")), "/tmp/custom/a.txt")
    }
}

@MainActor
final class DisplayNameTests: XCTestCase {
    func testTintAndShortcutNamesAreDisplayOnlyAndRawValuesStayStored() throws {
        XCTAssertEqual(NoteBackgroundTone.allCases.map(\.rawValue), ["gray", "blue", "green", "yellow", "red", "purple"])
        for tone in NoteBackgroundTone.allCases { XCTAssertFalse(tone.localizedName.isEmpty, tone.rawValue) }
        XCTAssertFalse(NoteBackgroundTone.noColorName.isEmpty)
        XCTAssertEqual(NoteBackgroundTone.localizedName(nil), NoteBackgroundTone.noColorName)
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(NoteBackgroundTone.green), as: UTF8.self), "\"green\"")
        for shortcut in AppShortcut.allCases { XCTAssertFalse(shortcut.title.isEmpty) }
    }

    // MARK: Per-locale lookups against the app bundle's compiled catalog

    private static let allLocales = ["es", "pt", "de", "fr", "ar", "ja", "zh-Hans"]

    private func bundle(for language: String) throws -> Bundle {
        let path = try XCTUnwrap(Bundle(for: NoteWindowController.self).path(forResource: language, ofType: "lproj"), language)
        return try XCTUnwrap(Bundle(path: path), language)
    }

    private func lookup(_ key: String, _ language: String) throws -> String {
        try bundle(for: language).localizedString(forKey: key, value: "\u{1}missing", table: nil)
    }

    func testTintAndSortNamesAreTranslatedInEveryLocale() throws {
        let tints = ["Gray", "Blue", "Green", "Yellow", "Red", "Purple", "No color"]
        let sorts = ["Recently updated", "Oldest updated first", "Recently created", "Oldest created first", "A–Z", "Z–A"]
        for language in Self.allLocales {
            for key in tints + sorts {
                let value = try lookup(key, language)
                XCTAssertNotEqual(value, "\u{1}missing", "\(language): \(key)")
                XCTAssertFalse(value.isEmpty, "\(language): \(key)")
            }
            // Tint names must stay distinct inside one menu.
            XCTAssertEqual(Set(try tints.map { try lookup($0, language) }).count, tints.count, language)
            XCTAssertEqual(Set(try sorts.map { try lookup($0, language) }).count, sorts.count, language)
        }
        XCTAssertEqual(try lookup("Gray", "de"), "Grau")
        XCTAssertEqual(try lookup("Recently updated", "fr").isEmpty, false)
    }

    func testPathIsolationKeepsLatinPathsIntactInsideArabicSentences() throws {
        let isolated = PathIsolation.isolate("~/Documents/ملاحظات/a.txt")
        XCTAssertTrue(isolated.hasPrefix("\u{2068}") && isolated.hasSuffix("\u{2069}"))
        XCTAssertEqual(isolated.unicodeScalars.filter { $0 == "\u{2068}" || $0 == "\u{2069}" }.count, 2)
        // The wrapped text is the original plus exactly two marks.
        XCTAssertEqual(String(isolated.unicodeScalars.dropFirst().dropLast()), "~/Documents/ملاحظات/a.txt")
    }

    func testArabicPluralCategoriesForNoteCounts() throws {
        let arabic = try bundle(for: "ar")
        let format = arabic.localizedString(forKey: "%lld notes", value: nil, table: nil)
        let locale = Locale(identifier: "ar")
        func text(_ count: Int) -> String { String(format: format, locale: locale, count) }
        // CLDR Arabic: 0 zero, 1 one, 2 two, 3..10 few, 11..99 many, 100 other.
        XCTAssertEqual(text(0), "0 ملاحظة".replacingDigits(locale: locale, for: 0))
        XCTAssertTrue(text(1).contains("ملاحظة") && !text(1).contains("ملاحظات") && !text(1).contains("ملاحظتان"), text(1))
        XCTAssertTrue(text(2).contains("ملاحظتان"), text(2))
        XCTAssertTrue(text(3).contains("ملاحظات"), text(3))
        XCTAssertTrue(text(11).hasSuffix("ملاحظة"), text(11))
        XCTAssertTrue(text(100).hasSuffix("ملاحظة"), text(100))
        XCTAssertEqual(Set([0, 1, 2, 3, 11, 100].map(text)).count, 6)
    }

    func testBundleInfoStringsAreRealValuesNotCatalogKeys() {
        // An InfoPlist catalog entry without a value compiles to "key = key" and shows the key in the UI.
        let bundle = Bundle(for: NoteWindowController.self)
        XCTAssertEqual(bundle.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String, "© 2026 a-dev")
        let expectedDisplayName = bundle.bundleIdentifier == "com.ramnotes.RAMnotes.dev" ? "RAMnotes Dev" : "RAMnotes"
        XCTAssertEqual(bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, expectedDisplayName)
    }

    func testPathIsolationWrapsTextInFirstStrongIsolates() {
        XCTAssertEqual(PathIsolation.isolate("~/Documents/a.txt"), "\u{2068}~/Documents/a.txt\u{2069}")
    }

    func testOperationErrorsFormatTypedCasesInPresentation() {
        let url = URL(fileURLWithPath: "/tmp/a.txt")
        XCTAssertEqual(NoteOperationError.unfinishedMove(destination: url).localizedDescription,
                       "Finish the interrupted move to \u{2068}/tmp/a.txt\u{2069} before choosing another location.")
        XCTAssertEqual(NoteOperationError.moveInterrupted(underlying: nil).localizedDescription,
                       "The move was interrupted. Choose Move To… again to retry.")
        XCTAssertEqual(NoteOperationError.inputOutput("Save verification failed").localizedDescription, "Save verification failed")
    }

    func testNoteListStatusUsesOneFormatPerCase() {
        XCTAssertEqual(NoteListController.statusText(indexing: false, added: nil, resultCount: 4, unavailable: 0, hasNotes: true), "4 notes")
        XCTAssertEqual(NoteListController.statusText(indexing: false, added: nil, resultCount: 3, unavailable: 2, hasNotes: true), "3 results · 2 unavailable files")
        XCTAssertEqual(NoteListController.statusText(indexing: false, added: (2, 1), resultCount: 3, unavailable: 0, hasNotes: true), "Added 2 files. 1 hidden by the current search.")
        XCTAssertEqual(NoteListController.statusText(indexing: false, added: nil, resultCount: 0, unavailable: 0, hasNotes: true), "No matching notes.")
        XCTAssertEqual(NoteListController.statusText(indexing: false, added: nil, resultCount: 0, unavailable: 0, hasNotes: false), "")
    }

    func testTypographyNumbersParseDigitsEachLocaleDisplays() {
        for identifier in ["en_US", "de_DE", "fr_FR", "ar", "ar_EG", "ja_JP", "zh_Hans_CN"] {
            let locale = Locale(identifier: identifier)
            let displayed = 144.0.formatted(.number.precision(.fractionLength(0)).grouping(.never).locale(locale))
            XCTAssertEqual(TypographyNumber.parse(displayed, locale: locale), 144, identifier)
            XCTAssertEqual(TypographyNumber.parse("144", locale: locale), 144, identifier)
        }
        XCTAssertEqual(TypographyNumber.parse("١٤٤", locale: Locale(identifier: "ar")), 144)
        XCTAssertEqual(TypographyNumber.parse("  18,5  ", locale: Locale(identifier: "de_DE")), 18.5)
        XCTAssertEqual(TypographyNumber.parse("18,5", locale: Locale(identifier: "fr_FR")), 18.5)
        XCTAssertEqual(TypographyNumber.parse("١٨٫٥", locale: Locale(identifier: "ar")), 18.5)
        XCTAssertNil(TypographyNumber.parse("", locale: Locale(identifier: "en_US")))
        XCTAssertNil(TypographyNumber.parse("abc", locale: Locale(identifier: "ar")))
        // Each separator works in every locale. A partly read value must not pass as a smaller number.
        for identifier in ["en_US", "de_DE", "es_ES", "pt_BR", "ar", "ar_EG"] {
            let locale = Locale(identifier: identifier)
            for text in ["18.5", "18,5", "١٨٫٥"] {
                XCTAssertEqual(TypographyNumber.parse(text, locale: locale), 18.5, "\(text) in \(identifier)")
            }
            for text in ["18.5abc", "18 5", "1.8.5", "1e2", "18pt"] {
                XCTAssertNil(TypographyNumber.parse(text, locale: locale), "\(text) in \(identifier)")
            }
        }
        // Grouped thousands are outside every field's range, so they must not become small fractions.
        XCTAssertNil(TypographyNumber.parse("10,000", locale: Locale(identifier: "en_US")))
        XCTAssertNil(TypographyNumber.parse("10.000", locale: Locale(identifier: "de_DE")))
    }

    func testOperationErrorsFormatAllRemainingTypedCases() {
        let cases: [NoteOperationError] = [
            .accessFailure(NoteAccessFailure(reason: .staleBookmark, domain: "test", code: 1, message: "Bookmark stale")),
            .destinationOccupied, .invalidFilename, .locationOperationPending, .conflict,
            .notOriginalFile, .originalNotMissing, .permissionDenied, .unavailable,
            .unsupportedEncoding, .fileTooLarge, .moveInterrupted(underlying: "Disk full"),
            .locationChangeInterrupted(underlying: nil),
            .locationChangeInterrupted(underlying: "Read-only"),
            .cancelled, .staleLocation, .staleCollection,
        ]
        for error in cases {
            XCTAssertFalse(error.localizedDescription.isEmpty, "\(error)")
        }
        XCTAssertTrue(NoteOperationError.moveInterrupted(underlying: "Disk full").localizedDescription.contains("Disk full"))
        XCTAssertTrue(NoteOperationError.locationChangeInterrupted(underlying: "Read-only").localizedDescription.contains("Read-only"))
    }

    func testShortcutRecorderRejectsModifierlessKeyCancelsOnEscapeAndAcceptsChord() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let recorder = ShortcutRecorder()
        // Recording anchors a popover to the button, which needs a window as in Settings.
        window.contentView?.addSubview(recorder)
        window.orderFront(nil)
        var states: [Bool] = []
        var recorded: [ShortcutChord] = []
        recorder.recordingChanged = { states.append($0) }
        recorder.recorded = { recorded.append($0) }

        recorder.performClick(nil)
        XCTAssertEqual(states, [true])

        // A plain letter without modifiers must keep recording and reject the chord.
        let plainKey = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        recorder.keyDown(with: plainKey)
        XCTAssertTrue(recorded.isEmpty)
        XCTAssertEqual(states, [true])

        // Escape cancels recording without delivering a chord.
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        recorder.keyDown(with: escape)
        XCTAssertTrue(recorded.isEmpty)
        XCTAssertEqual(states, [true, false])

        // Starting again and pressing a valid modified chord completes recording.
        recorder.performClick(nil)
        let valid = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
            windowNumber: 0, context: nil, characters: "K", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40))
        recorder.keyDown(with: valid)
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded.first?.keyCode, 40)
        XCTAssertEqual(states, [true, false, true, false])
    }
}

@MainActor
func makeMenuController(state: @escaping () -> AppMenuState, settings: @escaping () -> AppSettings = { AppSettings() },
                        showCommands: @escaping () -> Void = {}, changeFontSize: @escaping (Int) -> Void = { _ in }) -> AppMenuController {
    AppMenuController(commands: AppMenuCommands(showSettings: {}, quit: {}, searchNotes: {}, newNote: {}, showNotesFolder: {},
        addExistingFiles: {}, trashActiveNote: {}, deleteSearchText: { false }, toggleList: {}, nextNote: {}, previousNote: {},
        toggleNotes: {}, revealNotes: {}, showList: {}, showCommands: showCommands, changeFontSize: changeFontSize, changeTint: { _ in }),
        state: state, settings: settings, updateTarget: nil)
}

@MainActor
func keyDown(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags, window: Int = 0) throws -> NSEvent {
    try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window,
        context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
}

private extension String {
    /// Formats the expected Arabic text with the locale's own digits for `count`.
    func replacingDigits(locale: Locale, for count: Int) -> String {
        let number = count.formatted(.number.locale(locale))
        return replacingOccurrences(of: String(count), with: number)
    }
}

@MainActor
private final class LocationActionsHost: NoteFileActionsHost {
    let store: NoteStore?
    let folder: FolderSelection?
    let folderState = FolderState()
    var windows: WindowCoordinator? { nil }
    var defaultNewFileFormat: NoteFileExtension { .text }
    var locationWorkflow: LocationWorkflow? { nil }
    var noteListWindow: NSWindow? { nil }
    var fileActionsBlocked: Bool { false }
    init(store: NoteStore, folder: FolderSelection) { self.store = store; self.folder = folder }
    func refreshList() {}
    func refreshListNow() {}
    func adoptRetainedRecovery(_ edits: [RetainedEditSummary]) {}
}

@MainActor
private final class FormatSettingsHost: SettingsHost {
    var candidateNames: [String] = []
    var suspendFirstDiscovery = false
    var firstDiscoveryWaiting = false
    private var firstDiscovery: CheckedContinuation<Void, Never>?
    var convertCount = 0
    var conversionError: NoteOperationError?
    var skipDiscovery = false
    var finishedDiscoveries = 0
    var defaultFolderBusy: Bool { false }
    var folderStatus: String { "Folder" }
    var defaultFolderMissing: Bool { false }
    func settingsDidChange(_ settings: AppSettings) {}
    func shortcutMessageChanged(_ message: String) {}
    func showNotesFolder() {}
    func chooseFolder() {}
    func prepareFormatConversion(to format: NoteFileExtension) async throws -> PreparedFormatConversion? {
        if suspendFirstDiscovery {
            suspendFirstDiscovery = false
            firstDiscoveryWaiting = true
            await withCheckedContinuation { firstDiscovery = $0 }
        }
        // Both sides run on the main actor, so a test that sees this count also sees what
        // the caller did with the result.
        defer { finishedDiscoveries += 1 }
        if skipDiscovery { return nil }
        return PreparedFormatConversion(format: format, folder: URL(fileURLWithPath: "/tmp"),
            folderResource: "folder", defaultDecision: UUID(), collectionToken: CollectionToken(),
            candidates: candidateNames.map { name in
                .init(id: NoteID(), name: name, locationRevision: LocationRevision())
            })
    }
    func finishFirstDiscovery() { firstDiscovery?.resume(); firstDiscovery = nil }
    func convertFormat(_ prepared: PreparedFormatConversion) async throws -> FormatConversionResult {
        convertCount += 1
        if let conversionError { throw conversionError }
        return FormatConversionResult(entries: [])
    }
}
