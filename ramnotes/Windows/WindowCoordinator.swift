import ramnotesDomain
import AppKit
import CoreFoundation

@MainActor
final class WindowCoordinator: LifecycleEditors {
    private(set) var windows: [NoteID: NoteWindowController] = [:]
    enum Action { case reveal, hide, toggle, escape(transientActive: Bool) }
    /// Setting metadata only clears a flag. The O(N) seed runs once, on the next focus.
    var metadata = CollectionMetadata() { didSet { focusSeeded = false } }
    private var focusSeeded = false
    /// Shared with the app layer, so storage events reach reveal and tone inheritance directly.
    let folderState: FolderState
    var notes: [NoteID: NoteSnapshot] { folderState.notes }
    var defaultFolder: URL? {
        didSet { for controller in windows.values { controller.defaultFolder = defaultFolder } }
    }
    /// A one-shot handoff of the store's unsaved text: an editor takes its buffer once, at creation.
    /// Replaced whole through `adoptRetainedEdits(_:)` after every reload, and read again before a closed
    /// note opens, because a renewal, a move, or a late save changes it. Never persisted. The store's
    /// journals stay the durable copy.
    private(set) var retainedEdits: [NoteID: EditSnapshot] = [:]
    /// The one entry point that replaces the handoff, always with the store's whole map.
    func adoptRetainedEdits(_ edits: [NoteID: EditSnapshot]) {
        retainedEdits = edits
        // A reconnection can replay a draft of a note that is already open.
        for (id, edit) in edits { windows[id]?.editor.adoptReplayedEdit(edit) }
    }
    private func refreshRetainedEdits() async {
        let edits = await store.restorableEdits(known: Set(retainedEdits.keys))
        retainedEdits = edits.filter { windows[$0.key] == nil }
    }
    var listVisible: () -> Bool = { false }
    var hideList: (() -> Void)?
    private(set) var requestedFocus: NoteID?
    private var editingLocks: Set<UUID> = []
    private var focusCounter: UInt64 = 0
    private var hidingGroup = false
    private var autoHideTask: Task<Void, Never>?
    /// Reads the focus and window state that decides whether the auto-hide countdown runs.
    lazy var autoHideCondition: () -> AutoHideCondition = { [unowned self] in AutoHideCondition(noteWindows: windows.values.compactMap(\.window)) }
    var autoHideCountdownRunning: Bool { autoHideTask != nil }
    private var geometryTasks: [NoteID: Task<Void, Never>] = [:]
    private(set) var closing: Set<NoteID> = []
    var settings = AppSettings() {
        didSet {
            for controller in windows.values {
                controller.window?.level = settings.alwaysOnTop ? .floating : .normal
                controller.editor.apply(settings)
                controller.applyInterfaceScale(1.0)
            }
            if settings.autoHideDelay != oldValue.autoHideDelay {
                cancelAutoHideTimer()
                updateAutoHideTimer()
            }
        }
    }
    var openStateChanged: (() -> Void)?
    var toneChanged: (() -> Void)?
    var changed: (() -> Void)?
    /// Note text changed without a store event, so the note list must read `folderState` again.
    var notesChanged: (() -> Void)?
    var showList: (() -> Void)?
    var showSettings: (() -> Void)?
    var createNote: (() -> Void)?
    var deleteNote: ((NoteID) -> Void)?
    var configureRecovery: ((NoteWindowController) -> Void)?
    let store: any EditorNotes

    init(store: any EditorNotes, folderState: FolderState = FolderState()) {
        self.store = store
        self.folderState = folderState
    }
    private var presentationGeneration = UUID()
    private var noticeEdits: [NoteID: (revision: EditRevision, token: CollectionToken, location: LocationRevision)] = [:]

    /// Applies the file facts of each note, then reports the changes once, or not at all. `changed` keeps a
    /// copy of `metadata`, so a report per note would copy the whole dictionary per note.
    func acceptFileObservations(_ observed: some Sequence<NoteSnapshot>) {
        var metadataChanged = false, openStateDirty = false
        for note in observed {
            guard note.availability == .trashed else {
                if recordFileObservation(note) { metadataChanged = true }
                continue
            }
            if let controller = windows[note.id],
               controller.editor.state.hasUnsavedEdits || controller.editor.textView.hasMarkedText() ||
                controller.editor.textView.isWritingToolsActive || !controller.editor.textView.nativeString.hasSameBytes(as: controller.editor.note.text) {
                retainThenCloseTrashedWindow(note.id, controller)
            } else if closeTrashedWindow(note.id) {
                metadataChanged = true
                openStateDirty = true
            }
        }
        if openStateDirty { openStateChanged?() }
        if metadataChanged { changed?() }
    }

    private func retainThenCloseTrashedWindow(_ id: NoteID, _ controller: NoteWindowController) {
        guard closing.insert(id).inserted else { return }
        Task {
            defer { closing.remove(id) }
            do {
                try await controller.editor.retainForExternalTrash()
                guard windows[id] === controller, notes[id]?.availability == .trashed else { return }
                if closeTrashedWindow(id) {
                    openStateChanged?()
                    changed?()
                }
                // The text is now only in recovery, so the note list must show it there.
                notesChanged?()
            } catch { controller.showBlocker(error) }
        }
    }

    /// Returns true if the saved window state changed.
    private func recordFileObservation(_ note: NoteSnapshot) -> Bool {
        guard let provenance = note.fileObservation, note.availability == .available,
              let timestamp = note.fileRevision?.modifiedAt else { return false }
        let saved = metadata.notes[note.id]
        var value = saved ?? NoteWindowMetadata(isOpen: false)
        if let baseline = value.acceptedFileModifiedAt, baseline != timestamp, provenance == .disk {
            value.editorPosition = EditorPosition(selections: [], scrollX: 0, scrollY: 0,
                hasActiveCaret: false, fileModifiedAt: timestamp)
            value.externalChangeNoticeAt = timestamp
            noticeEdits[note.id] = nil
        }
        // Our write or move only gave the same text a new date.
        if provenance == .ownWrite, let accepted = value.acceptedFileModifiedAt, value.editorPosition?.fileModifiedAt == accepted {
            value.editorPosition?.fileModifiedAt = timestamp
        }
        if provenance == .ownWrite, let edit = noticeEdits[note.id],
           edit.token == note.collectionToken, edit.location == note.locationRevision,
           note.editRevision >= edit.revision {
            value.externalChangeNoticeAt = nil
            noticeEdits[note.id] = nil
        }
        value.acceptedFileModifiedAt = timestamp
        windows[note.id]?.setExternalChangeNotice(value.externalChangeNoticeAt)
        guard saved != value else { return false }
        metadata.notes[note.id] = value
        return true
    }

    func openVerified(_ note: NoteSnapshot, focus: Bool = true) async {
        let generation = UUID()
        presentationGeneration = generation
        await verifyAndOpen(note, focus: focus, generation: generation)
    }

    /// One selection is one presentation operation; Hide or newer navigation cancels the remainder.
    func openBatchVerified(_ selected: [NoteSnapshot]) async {
        guard let last = selected.last else { return }
        let generation = UUID()
        presentationGeneration = generation
        requestedFocus = nil
        for note in selected {
            guard presentationGeneration == generation else { return }
            await verifyAndOpen(note, focus: note.id == last.id, generation: generation)
        }
    }

    private func verifyAndOpen(_ note: NoteSnapshot, focus: Bool, generation: UUID) async {
        if windows[note.id] == nil {
            await refreshRetainedEdits()
            guard presentationGeneration == generation else { return }
            let current = notes[note.id] ?? note
            if hasRestoredEdit(current) {
                present(current, focus: focus)
                return
            }
        }
        let editor = windows[note.id]?.editor
        let revision = editor?.state.currentRevision
        let positionRevision = editor?.positionRevision
        let result: Result<NoteSnapshot, Error>
        do {
            if editor?.state.hasUnsavedEdits == true { try await editor?.flush() }
            result = .success(try await store.verifyForPresentation(note))
        } catch { result = .failure(error) }
        presentVerified(note, result: result, focus: focus, generation: generation, revision: revision, positionRevision: positionRevision)
    }

    /// Applies one verified result only if the editor and location did not move during verification.
    @discardableResult private func presentVerified(_ note: NoteSnapshot, result: Result<NoteSnapshot, Error>, focus: Bool,
                                 generation: UUID, revision: EditRevision?, positionRevision: UInt64?) -> Bool {
        guard presentationGeneration == generation else {
            Log.windows.notice("dropped open: newer navigation")
            return false
        }
        let editor = windows[note.id]?.editor
        switch result {
        case .success(let verified):
            guard editor?.state.currentRevision == revision,
                  editor?.positionRevision == positionRevision,
                  verified.collectionToken == notes[note.id]?.collectionToken,
                  verified.locationRevision == notes[note.id]?.locationRevision else {
                Log.windows.notice("dropped open: the note changed during verification")
                return false
            }
            acceptFileObservations([verified])
            windows[note.id]?.editor.applyExternal(verified)
            present(verified, focus: focus)
            return true
        case .failure(let error):
            guard let controller = windows[note.id] else { showList?(); return false }
            // A hidden window still holds the unsaved text. Show it with the error, so a failed
            // flush (for example a locked file) never leaves the open request with no result.
            controller.showBlocker(error)
            metadata.notes[note.id]?.isOpen = true
            show(controller, note.id, focus: focus)
            openStateChanged?()
            return false
        }
    }

    /// Shows the open notes, or the note list if none can be shown.
    /// Returns false if Hide or newer navigation cancelled the reveal.
    @discardableResult
    func revealVerified() async -> Bool {
        let generation = UUID()
        presentationGeneration = generation
        let eligible = notes.values.filter { metadata.notes[$0.id]?.isOpen == true }.sorted {
            let lhs = metadata.notes[$0.id]?.focusOrder ?? 0
            let rhs = metadata.notes[$1.id]?.focusOrder ?? 0
            return lhs == rhs ? $0.id.rawValue.uuidString < $1.id.rawValue.uuidString : lhs > rhs
        }
        guard !eligible.isEmpty else { showList?(); return true }
        let ordered = Array(eligible.reversed())
        let guards = ordered.map { note in
            let editor = windows[note.id]?.editor
            return (note, editor?.state.currentRevision, editor?.positionRevision)
        }
        var flushFailures: [NoteID: Error] = [:]
        for note in ordered {
            guard let editor = windows[note.id]?.editor, editor.state.hasUnsavedEdits else { continue }
            do { try await editor.flush() } catch { flushFailures[note.id] = error }
        }
        await refreshRetainedEdits()
        guard presentationGeneration == generation else { return false }
        // Decide once. A save during verification makes the text of the note current instead.
        let restored = Set(ordered.map(\.id).filter { hasRestoredEdit(notes[$0]) })
        let results: [NoteID: Result<NoteSnapshot, Error>]
        do {
            results = try await store.verifyForPresentation(ordered.filter { flushFailures[$0.id] == nil && !restored.contains($0.id) })
        } catch {
            guard presentationGeneration == generation else { return false }
            results = Dictionary(ordered.map { ($0.id, .failure(error)) }, uniquingKeysWith: { lhs, _ in lhs })
        }
        guard presentationGeneration == generation else { return false }
        var rejected: [NoteSnapshot] = []
        let presentable = guards.filter { note, _, _ in
            if restored.contains(note.id) { return canPresent(notes[note.id] ?? note) }
            if flushFailures[note.id] != nil { return windows[note.id] != nil }
            switch results[note.id] {
            case .success(let verified):
                if canPresent(verified) { return true }
                rejected.append(verified)
                return false
            case .failure: return windows[note.id] != nil
            case nil: return false
            }
        }
        acceptFileObservations(rejected)
        guard let selected = presentable.last?.0 else { showList?(); return true }
        requestedFocus = nil
        for (note, revision, positionRevision) in presentable {
            guard presentationGeneration == generation else { return false }
            if restored.contains(note.id) {
                present(notes[note.id] ?? note, focus: note.id == selected.id)
                continue
            }
            let result = flushFailures[note.id].map { .failure($0) } ?? results[note.id]
            guard let result else { continue }
            presentVerified(note, result: result, focus: note.id == selected.id, generation: generation,
                            revision: revision, positionRevision: positionRevision)
        }
        if !presentable.contains(where: { windows[$0.0.id]?.window?.isVisible == true }) { showList?() }
        return true
    }

    /// A journal restored at launch is a pending edit with no editor yet. Verification refuses
    /// pending edits, so the editor takes the retained text first.
    private func hasRestoredEdit(_ note: NoteSnapshot?) -> Bool {
        guard let note, windows[note.id] == nil else { return false }
        return retainedEdits[note.id]?.continues(note) == true
    }

    /// Opens a note without verifying its file, but with its unsaved text. Returns false if the note is
    /// gone, or if Hide or newer navigation cancelled the request.
    @discardableResult
    func openCurrent(_ note: NoteSnapshot) async -> Bool {
        let generation = UUID()
        presentationGeneration = generation
        if windows[note.id] == nil { await refreshRetainedEdits() }
        guard presentationGeneration == generation, let current = notes[note.id],
              current.collectionToken == note.collectionToken else { return false }
        open(current)
        return true
    }

    func open(_ note: NoteSnapshot, new: Bool = false, focus: Bool = true) {
        presentationGeneration = UUID()
        present(note, new: new, focus: focus)
    }

    private func canPresent(_ note: NoteSnapshot) -> Bool {
        note.availability != .trashed && (note.availability == .available || hasRestoredEdit(note))
    }

    private func present(_ note: NoteSnapshot, new: Bool = false, focus: Bool = true) {
        guard canPresent(note) else { showList?(); return }
        folderState.apply(.changed(note))
        if metadata.notes[note.id] == nil { metadata.notes[note.id] = NoteWindowMetadata(isOpen: new) }
        metadata.notes[note.id]?.isOpen = true
        let controller: NoteWindowController
        if let existing = windows[note.id] { controller = existing }
        else {
            // The editor takes a retained buffer once. Later opens read the store's snapshot.
            controller = NoteWindowController(editor: NoteEditorController(note: note, store: store, settings: settings, restoredEdit: retainedEdits.removeValue(forKey: note.id)))
            for token in editingLocks { controller.editor.beginEditingLock(token) }
            controller.setBackgroundTone(metadata.notes[note.id]?.backgroundTone)
            controller.backgroundToneChanged = { [weak self] tone in
                self?.metadata.notes[note.id]?.backgroundTone = tone
                self?.toneChanged?()
            }
            controller.editor.setFontSize(metadata.notes[note.id]?.fontSize)
            controller.editor.fontSizeChanged = { [weak self] size in
                self?.metadata.notes[note.id]?.fontSize = size
                self?.changed?()
            }
            if let window = controller.window {
                let saved = metadata.notes[note.id]
                let initial = saved?.frame ?? CGRect(x: 180 + windows.count * 24, y: 180 + windows.count * 24, width: 560, height: 460)
                window.setFrame(placement(initial, displayID: saved?.displayID), display: false)
                window.level = settings.alwaysOnTop ? .floating : .normal
            }
            if let position = metadata.notes[note.id]?.editorPosition {
                controller.editor.restorePosition(position)
            }
            windows[note.id] = controller
            controller.hideRequested = { [weak self] in self?.closeNote(note.id) }
            controller.deleteRequested = { [weak self] in self?.deleteNote?(note.id) }
            controller.newRequested = { [weak self] in self?.createNote?() }
            controller.listRequested = { [weak self] in self?.showList?() }
            controller.geometryChanged = { [weak self] in self?.scheduleGeometry(note.id) }
            controller.editor.localTextEdited = { [weak self, weak controller] revision in
                guard let self, let note = controller?.editor.note,
                      self.metadata.notes[note.id]?.externalChangeNoticeAt != nil else { return }
                if self.noticeEdits[note.id]?.token != note.collectionToken ||
                    self.noticeEdits[note.id]?.location != note.locationRevision {
                    self.noticeEdits[note.id] = (revision, note.collectionToken, note.locationRevision)
                }
            }
            controller.editor.positionChanged = { [weak self] in self?.scheduleGeometry(note.id) }
            controller.focusLost = { [weak self] in self?.captureGeometry(note.id) }
            controller.focused = { [weak self, weak controller] in
                if controller?.restoringWithoutFocus == true { self?.returnFocusToRequestedNote() }
                else { self?.recordFocus(note.id) }
            }
            controller.editor.textView.escape = { [weak self] in self?.perform(.escape(transientActive: false)) }
            (controller.window as? GroupWindow)?.escape = { [weak self, weak controller] in
                if controller?.editor.textView.closeFindBar() != true { self?.perform(.escape(transientActive: false)) }
            }
            configureRecovery?(controller)
        }
        if let window = controller.window {
            let reachable = placement(window.frame, displayID: displayID(window.screen))
            if window.frame != reachable { window.setFrame(reachable, display: true) }
        }
        controller.setExternalChangeNotice(metadata.notes[note.id]?.externalChangeNoticeAt)
        controller.defaultFolder = defaultFolder
        controller.applyInterfaceScale(1.0)
        show(controller, note.id, focus: focus)
        openStateChanged?()
        changed?()
    }
    private func show(_ controller: NoteWindowController, _ id: NoteID, focus: Bool) {
        if focus { controller.restoringWithoutFocus = false }
        if controller.window?.isMiniaturized == true {
            controller.restoringWithoutFocus = !focus
            controller.window?.deminiaturize(nil)
        }
        if focus {
            requestedFocus = id
            NSApp.activate(ignoringOtherApps: true)
            controller.window?.makeKeyAndOrderFront(nil)
            recordFocus(id)
        } else { controller.window?.orderFront(nil) }
    }
    /// AppKit can make a window key when it leaves the Dock, during or after the reveal.
    /// That handoff is not a user focus change. While a reveal still runs, no note is requested yet.
    private func returnFocusToRequestedNote() {
        guard let requestedFocus else { return }
        let generation = presentationGeneration
        Task { [weak self] in
            guard let self, presentationGeneration == generation else { return }
            windows[requestedFocus]?.window?.makeKeyAndOrderFront(nil)
        }
    }
    func focusAdjacentNote(backward: Bool, from currentWindow: NSWindow?) {
        // Window number is creation order, which focus changes don't affect.
        let candidates = windows.values.compactMap(\.window)
            .filter { $0.isVisible && !$0.isMiniaturized }
            .sorted { $0.windowNumber < $1.windowNumber }
        guard !candidates.isEmpty, !candidates.contains(where: { $0.attachedSheet != nil }) else { return }
        let current = candidates.firstIndex { $0 === currentWindow }
        let target = current.map { ($0 + (backward ? candidates.count - 1 : 1)) % candidates.count }
            ?? (backward ? candidates.count - 1 : 0)
        let window = candidates[target]
        window.makeKeyAndOrderFront(nil)
        if let id = windows.first(where: { $0.value.window === window })?.key {
            requestedFocus = id
            recordFocus(id)
        }
    }
    func inheritRecoveryTone(_ notice: RecoveryNotice) {
        guard metadata.notes[notice.recoveryNoteID] == nil else { return }
        let source = notice.sourceNoteID
            ?? notes.values.first(where: { $0.fileURL == notice.originalURL })?.id
            ?? metadata.notes.first(where: { $0.value.lastKnownPath == notice.originalURL.path })?.key
        var value = NoteWindowMetadata(isOpen: true)
        value.backgroundTone = source.flatMap { metadata.notes[$0]?.backgroundTone }
        metadata.notes[notice.recoveryNoteID] = value
    }

    /// Undoes `inheritRecoveryTone` for a notice the store no longer holds.
    func releaseRecoveryTone(_ notice: RecoveryNotice) {
        metadata.notes[notice.recoveryNoteID]?.backgroundTone = nil
    }

    private func displayID(_ screen: NSScreen?) -> UInt32? {
        (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
    private func placement(_ frame: CGRect?, displayID: UInt32?) -> CGRect {
        let displays = NSScreen.screens.compactMap { screen -> WindowDisplay? in
            guard let id = self.displayID(screen) else { return nil }
            return WindowDisplay(id: id, visibleFrame: screen.visibleFrame)
        }
        return WindowPlacement.restore(frame: frame, displayID: displayID, displays: displays, currentDisplayID: self.displayID(NSScreen.main))
    }
    private func scheduleGeometry(_ id: NoteID) {
        geometryTasks[id]?.cancel()
        geometryTasks[id] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            self?.captureGeometry(id)
        }
    }
    func captureGeometry(_ id: NoteID) {
        if recordGeometry(id) { changed?() }
    }
    @discardableResult private func recordGeometry(_ id: NoteID) -> Bool {
        // A window kept for unsaved edits after `.removed` must not write its entry back.
        guard notes[id] != nil, let window = windows[id]?.window else { return false }
        if let position = windows[id]?.editor.editorPosition,
           metadata.notes[id]?.acceptedFileModifiedAt == nil || position.fileModifiedAt == metadata.notes[id]?.acceptedFileModifiedAt {
            metadata.notes[id]?.editorPosition = position
        }
        metadata.notes[id]?.frame = window.frame
        metadata.notes[id]?.displayID = displayID(window.screen)
        return true
    }
    func captureAllGeometry() { for id in windows.keys { geometryTasks[id]?.cancel(); captureGeometry(id) } }
    func displaysChanged() {
        for (id, controller) in windows {
            guard let window = controller.window else { continue }
            let frame = placement(window.frame, displayID: metadata.notes[id]?.displayID)
            if window.frame != frame { window.setFrame(frame, display: true) }
            captureGeometry(id)
        }
    }
    var anyGroupVisible: Bool {
        listVisible() || windows.values.contains { $0.window?.isVisible == true }
    }
    /// Starts, keeps, or cancels the auto-hide countdown. AppCoordinator calls it after every focus or window-visibility change.
    func updateAutoHideTimer() {
        guard let duration = settings.autoHideDelay.duration, autoHideCondition().countdownRuns else {
            cancelAutoHideTimer()
            return
        }
        guard autoHideTask == nil else { return }
        autoHideTask = Task { [weak self] in
            do { try await Task.sleep(for: duration) }
            catch { return }
            guard let self else { return }
            autoHideTask = nil
            if autoHideCondition().countdownRuns { perform(.hide) }
        }
    }

    private func cancelAutoHideTimer() {
        autoHideTask?.cancel()
        autoHideTask = nil
    }

    func perform(_ action: Action) {
        switch action {
        case .toggle: perform(anyGroupVisible ? .hide : .reveal)
        case .hide:
            cancelAutoHideTimer()
            presentationGeneration = UUID()
            captureAllGeometry()
            // Ordering out the key window can briefly make another note key.
            // That platform handoff must not replace the user’s last focused note.
            hidingGroup = true
            defer { hidingGroup = false }
            for controller in windows.values {
                controller.restoringWithoutFocus = false
                controller.window?.orderOut(nil)
            }
            hideList?()
        case let .escape(transientActive):
            guard !transientActive, NSApp.modalWindow == nil,
                  !windows.values.contains(where: { $0.window?.attachedSheet != nil }) else { return }
            perform(.hide)
        case .reveal:
            let eligible = notes.values.filter { metadata.notes[$0.id]?.isOpen == true }.sorted {
                let lhs = metadata.notes[$0.id]?.focusOrder ?? 0
                let rhs = metadata.notes[$1.id]?.focusOrder ?? 0
                return lhs == rhs ? $0.id.rawValue.uuidString < $1.id.rawValue.uuidString : lhs > rhs
            }
            guard let selected = eligible.first else { showList?(); return }
            for note in eligible { open(note, focus: false) }
            open(selected)
        }
    }
    private func recordFocus(_ id: NoteID) {
        guard !hidingGroup else { return }
        // A window that we opened can become key late, while the next note opens. Only the user's
        // move to another note is newer navigation.
        if id != requestedFocus { presentationGeneration = UUID() }
        captureGeometry(id)
        if !focusSeeded {
            // A damaged file can hold a value that overflows below. Only the order of that window is lost.
            for (note, state) in metadata.notes where state.focusOrder > RevisionLimit.maximum { metadata.notes[note]?.focusOrder = 0 }
            focusCounter = max(focusCounter, metadata.notes.values.map(\.focusOrder).max() ?? 0)
        }
        focusCounter += 1
        metadata.notes[id]?.focusOrder = focusCounter
        focusSeeded = true
        changed?()
    }
    func closeNote(_ id: NoteID) {
        presentationGeneration = UUID()
        // A repeated ⌘W, Escape, or click must not start a second flush.
        guard let controller = windows[id], closing.insert(id).inserted else { return }
        Task {
            defer { closing.remove(id) }
            do {
                try await controller.editor.flush()
                await finishClose(id, controller)
            } catch { controller.showBlocker(error) }
        }
    }
    /// The user confirmed losing the text that could not be saved.
    func closeWithoutSaving(_ id: NoteID) {
        presentationGeneration = UUID()
        guard let controller = windows[id], closing.insert(id).inserted else { return }
        Task {
            defer { closing.remove(id) }
            do {
                let saved = try await controller.editor.discardUnsavedEdits()
                retainedEdits[id] = nil
                if saved.collectionToken == notes[id]?.collectionToken {
                    folderState.apply(.changed(saved))
                    if saved.availability == .available { acceptFileObservations([saved]) }
                }
                await finishClose(id, controller)
                notesChanged?()
            } catch { controller.showBlocker(error) }
        }
    }
    private func finishClose(_ id: NoteID, _ controller: NoteWindowController) async {
        captureGeometry(id)
        metadata.notes[id]?.isOpen = false
        controller.window?.close()
        windows[id] = nil
        // The note can reopen during the await. Its new window then owns the geometry task.
        geometryTasks[id]?.cancel()
        geometryTasks[id] = nil
        await store.pruneStatus(id)
        openStateChanged?()
        changed?()
    }
    /// Returns true if a window closed or the saved open state changed. The caller reports it.
    private func closeTrashedWindow(_ id: NoteID) -> Bool {
        let hadWindow = windows[id] != nil, wasOpen = metadata.notes[id]?.isOpen == true
        recordGeometry(id)
        geometryTasks[id]?.cancel()
        geometryTasks[id] = nil
        windows[id]?.window?.orderOut(nil)
        windows[id] = nil
        if wasOpen { metadata.notes[id]?.isOpen = false }
        retainedEdits[id] = nil
        noticeEdits[id] = nil
        return hadWindow || wasOpen
    }

    /// Handles the store's `.removed`. Window state always goes; a window with unsaved edits
    /// stays open until recovery finishes.
    func noteRemoved(_ id: NoteID) {
        guard windows[id]?.editor.state.hasUnsavedEdits == true else { remove(id); return }
        metadata.notes[id] = nil
        changed?()
    }
    func remove(_ id: NoteID) { geometryTasks[id]?.cancel(); geometryTasks[id] = nil; windows[id]?.window?.orderOut(nil); windows[id] = nil; if let token = notes[id]?.collectionToken { folderState.apply(.removed(id, token)) }; metadata.notes[id] = nil; retainedEdits[id] = nil; noticeEdits[id] = nil; openStateChanged?(); changed?() }
    func reset() {
        cancelAutoHideTimer()
        presentationGeneration = UUID()
        for task in geometryTasks.values { task.cancel() }
        geometryTasks.removeAll()
        for controller in windows.values { controller.window?.orderOut(nil) }
        windows.removeAll()
        folderState.replace(with: [:])
        retainedEdits.removeAll()
        noticeEdits.removeAll()
        metadata = CollectionMetadata()
    }
    /// Locks outlive reset, so editors opened during a folder change get them too.
    @discardableResult
    func beginEditingLock() -> UUID {
        let token = UUID()
        editingLocks.insert(token)
        for controller in windows.values { controller.editor.beginEditingLock(token) }
        return token
    }
    func endEditingLock(_ token: UUID) {
        editingLocks.remove(token)
        for controller in windows.values { controller.editor.endEditingLock(token) }
    }
    func flushForDefaultFolderChange() async throws {
        let lock = beginEditingLock()
        defer { endEditingLock(lock) }
        for editor in windows.values.map(\.editor) { try await editor.flushForDefaultFolderChange() }
        try await store.flush()
    }
    func flush() async throws {
        let lock = beginEditingLock()
        defer { endEditingLock(lock) }
        let editors = windows.values.map(\.editor)
        for editor in editors { try await editor.flush() }
        try await store.flush()
    }

    /// Delivers every editor buffer, then saves. A journaled edit that cannot be saved does not block Quit.
    func flushForQuit() async throws {
        let lock = beginEditingLock()
        defer { endEditingLock(lock) }
        for editor in windows.values.map(\.editor) { try await editor.deliverForQuit() }
        try await store.flushForQuit()
    }
}

/// A snapshot of the state that decides whether the auto-hide countdown runs.
struct AutoHideCondition: Equatable {
    /// AppKit posts one of these at every change of the condition.
    static let changeNotifications = [
        NSApplication.didResignActiveNotification, NSApplication.didBecomeActiveNotification,
        NSApplication.didHideNotification, NSApplication.didUnhideNotification,
        NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification,
        NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
        NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
        NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification
    ]
    /// A note window is on screen and not minimized.
    var noteWindowShown: Bool
    var appHidden: Bool
    /// A modal window or a sheet is open.
    var dialogOpen: Bool
    /// RAMnotes is active and one of its windows (a note window, the note list, or Settings) is key.
    var appHasFocus: Bool

    /// The countdown runs only while notes are on screen and no RAMnotes window has focus.
    var countdownRuns: Bool { noteWindowShown && !appHidden && !dialogOpen && !appHasFocus }
}

extension AutoHideCondition {
    @MainActor init(noteWindows: [NSWindow]) {
        self.init(noteWindowShown: noteWindows.contains { $0.isVisible && !$0.isMiniaturized },
                  appHidden: NSApp.isHidden,
                  dialogOpen: NSApp.modalWindow != nil || NSApp.windows.contains { $0.isVisible && $0.attachedSheet != nil },
                  appHasFocus: NSApp.isActive && NSApp.keyWindow != nil)
    }
}
