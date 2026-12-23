# Architecture

RAMnotes uses Swift 6 and AppKit. It runs sandboxed. Its Info.plist omits `LSUIElement`, so launch starts a regular app with a Dock icon and main menu. `AppPresenceController` then applies the saved `AppPresence`: it switches to the accessory activation policy when the Dock icon is off, and it owns the menu bar extra. Because that switch deactivates the app and macOS ignores the request to activate again, the controller waits until RAMnotes resigns active before it removes the Dock icon. Only the login helper keeps `LSUIElement`.
Note files contain the authoritative text. Catalogs track files and operations. Journals preserve unsaved text.

## Code map

Paths start in `ramnotes/`. AppKit controllers run on the main actor.

| Directory | Responsibility |
| --- | --- |
| `Domain/` | Pure rules for identity, revisions, saves, recovery, registration, and location operations. |
| `Application/Notes/` | The `NoteStore` actor serializes collection changes. Its extensions implement each workflow. |
| `Application/Recovery/` | Recovery decisions and the store's recovery workflows. |
| `Application/Discovery/` | Scan results and identity matching. |
| `Application/Ports/` | Capabilities for editors, windows, and recovery controllers. |
| `Infrastructure/Access/` | Bookmarks, security scopes, and leases. |
| `Infrastructure/Files/` | Coordinated file access, scanning, observation, export, and Trash. |
| `Infrastructure/Persistence/` | Catalogs, identity maps, window metadata, and journals. |
| `Presentation/` | Views and feature controllers for editing, the list, windows, recovery, and Settings, plus `NoteFilePanelTypes`, the shared open and save panel configuration. |
| `Editing/`, `Windows/`, `Settings/` | Recovery controllers, window coordination, location dialogs, and settings persistence. |
| `App/` | Service composition, menus, file panels, and platform entry points. |
| `Search/`, `Invocation/` | Background search and app invocation through shortcuts, gestures, or login. |

## Ownership

Only the `ramnotesDomain` static library compiles domain sources. Both apps link it in every configuration.
Domain code uses Foundation values and the Swift standard library. It performs no I/O.
Application, infrastructure, and presentation share the app target.

Application owns transaction order. It uses `StorageFiles`, `LocationFiles`, `RecoveryFiles`, and `FolderAccess` for platform effects.
Save and Trash use `NSFileCoordinator` directly because their claims change store state.
Presentation consumes application capabilities. Views hold no store, catalog, journal, or file grant.

`AppCoordinator` adopts each collection snapshot on the main actor. Presentation formats errors and isolates paths in translated sentences.
`LocationWorkflow` includes live editor text in location actions. `DeletionWorkflow` locks and flushes editors before sequential Trash operations.
`LifecycleController` runs startup, reconnection, folder changes, format conversion, and Quit one at a time. Before format conversion, it locks the open editors, ends composition, and flushes their text; the lock holds until the renames finish. `SettingsCoordinator` owns settings presentation and persistence; `AppCoordinator` implements its `SettingsHost` capability for default-folder format discovery and confirmed conversion. Candidate discovery and conversion delegate to serialized `NoteStore` location workflows. Conversion saves each pending edit before the rename, while location infrastructure performs the coordinated no-overwrite renames and durable checkpoints.

The format conversion confirmation runs on the main actor after candidate discovery finishes.

`ListRefreshSchedule` coalesces note list refreshes, because each one searches every note. A user action refreshes on the next main-queue turn. Typing and note events share one delayed refresh, at most 250 ms ahead, and a later event does not postpone it. Search, sort, and row commands apply a pending refresh before they act. Typing schedules nothing while the list is hidden, and showing the list refreshes it.

## Stored files

These paths are inside the app container's Application Support directory.
AppCoordinator requires a user-selected folder before exposing the collection. NoteStore persists the initial grant or restores legacy notes and moves them through the default-folder batch workflow before editors open.

| Path                       | Contents                                                                                                        |
| -------------------------- | --------------------------------------------------------------------------------------------------------------- |
| `settings.json`            | Versioned settings and global note typography.                                                                  |
| `collection.json`          | The source of truth for which notes exist: bookmarks, locations, pending operations, recovery notices, and folder-change batches. |
| `collection-metadata.json` | Frames, displays, open state, focus order, font sizes, tints, editor positions, and external-change timestamps. |
| `Recovery/`                | Checksummed journals with retained edits, including detached records in `Retained/`.                            |
| `Notes/`                   | Legacy migration source only.                                                                                   |

Removal first commits `CollectionCatalog.forgetting(_:)`, which removes all catalog references to the note.
Without suspending, `NoteStore.forget` clears session state and publishes removal. Journal cleanup failures trigger an error.
Only Discard in a recovery window deletes a detached record. Remove from List deletes the draft in the active slot, after a confirmation, and keeps detached records. Trash, and cleanup after Trash is emptied, remove the session's finished journal and keep detached records and unreplayed drafts. A trashed note with pending text stays registered until that text reaches a recovery note.

### Journal ownership

`Recovery/<NoteID>.json` is the active slot. It holds unsaved text that startup replay may write back.
`Recovery/Retained/<record ID>.json` holds detached text, marked `trackingRemoved`. Replay ignores it.
Edit revisions restart in each session. They compare only within one session or one replayed record.
Before a journal write replaces other text in the slot, such as an earlier session's draft or an old `trackingRemoved` record, `RecoveryStore` detaches that text. A finished save removes only its own journal.
A revision counts as journaled only when the active slot holds that exact revision and text.
Detaching writes the `Retained/` record before it empties the slot.

Startup replays journals before it cleans up unregistered notes. Discovery can drop a missing note whose journal holds the only copy of its text. Replay promotes that text to a recovery note.
Startup cleanup then detaches an unregistered note's journal that has no reserved promotion and names no folder. While the default folder is available, it also detaches one that names another folder. Detached text stays listed in the note list footer until the user discards it, and cleanup never deletes text. All other journals stay in their slots for a later replay.

### Catalog checkpoints

NoteStore reads, saves, and installs a catalog without suspension. A failed save preserves the disk catalog. CatalogPersistence rejects corrupt catalogs. `CatalogFile` keeps the last catalog that it read or wrote, and decodes `collection.json` again only when the file stamp differs. A file that another process changed or damaged is therefore still read and checked before each write. An edit or location revision above `RevisionLimit.maximum` fails to decode, so its catalog, journal, or window metadata counts as corrupt. A window focus order above that limit resets to 0, and the rest of the window metadata stays.

| Path | Starts from | Failure semantics |
| --- | --- | --- |
| `writeIdentities` | `collection.json`, with the given map's notes. Dropped notes go through `forgetting`. A note that vanished from disk keeps the notice of its registered recovery note. Remove from List and Trash in RAMnotes drop the notice too, also when the first catalog write fails | Installs and clears `identitiesDirty` only after the save. |
| `checkpointSavedIdentity` | In-memory map | Keeps the verified identity in memory and marks it dirty before bookmarking, then calls `writeIdentities`. A later failure keeps the newer identity for the next checkpoint. |
| `checkpointDiskCatalog` (`persistLocationOperation`, `forgetRecoveryNotices`) | `collection.json`, with the in-memory notes, so deferred identities are written | Installs only after the save. `identitiesDirty` is unchanged. |
| `checkpointMemoryCatalog` (`persistDefaultBatch`, promotion links, fixture links) | In-memory map | Installs only after the save. |
| Default-folder commit | A catalog the workflow built during the step | Installs only after the save. |
| `FolderAccess.commit` | `collection.json` | Writes the default-folder grant only. Kept separate because its authorization differs. |
| Startup link pruning | `collection.json` | A failure keeps the links for the next pass. |

Each save in the default folder replaces the file, so the file ID and the bookmark of the note change. Only these two changes wait: `rememberIdentity(_:deferred:)` keeps them in memory and schedules one catalog write for all saves of the next 15 seconds (`StoreTiming.catalogDelay`). The write runs earlier when the user closes a note, hides the notes, leaves the app, changes the folder, or quits, and before sleep. Every other catalog write also includes them. A new note, path, or folder, a save outside the default folder, and each move, recovery, or removal step is written at once.
After a crash in that time, launch finds the note by its path and folder and stores the new file ID and bookmark. The text is in the note file or the journal, so it does not depend on the catalog. If the file is also renamed or moved outside RAMnotes before the next launch, RAMnotes cannot connect it to the note and lists it as a new note.

Window metadata never determines collection membership. The coordinator prunes it against the store.
Catalogs and window metadata contain no note bodies. Version-two journals store metadata, a SHA-256 checksum, and UTF-8 text.
The store reads version-one journals and upgrades them on the next write. It preserves corrupt or unsupported journals found on disk. A damaged copy of a journal that the same session wrote does not block newer text.
Invalid settings load defaults without overwriting the file. Catalog decoding checks IDs, path bindings, operations, and batch sources.
Recovery presentation reads summaries. Only the store writes journals and recovery links.
A summary names who still acts on the text: `live` (an edit of this session), `waiting` (a journal for a later replay), or `detached`. The footer lists detached text, text without a row, and a waiting journal whose note is available. A live edit of an available note is a save in progress and gives no warning. The store discards only a record with the shown text, and never a live one. If the active and the detached copy of a record differ, Discard keeps the text that the user did not see.

`CollectionRegistration` checks live registration. The decoder independently checks untrusted records.
`StorageTests` includes literal version-one catalog and journal fixtures.

`MetadataStore` (`Infrastructure/Persistence/`) writes atomically. `MetadataPersistence` (`Application/`) serializes writes and keeps the latest pending snapshot per destination.
Window metadata waits 500 ms, so a burst of moves, resizes, or focus changes makes one write. Hiding the notes, leaving the app, sleep, and a flush end the wait. `MetadataStore` skips a value that the file already holds.
Failures retain that snapshot for retry. An older failure cannot replace a newer snapshot.
A flush waits for earlier submissions. A newer persisted snapshot satisfies an older flush target.

## Identity and access

`NoteID` identifies a tracked note. Paths and matching text do not establish identity.
Verified resource identifiers follow moves and renames. Default-folder replacement requires the same parent identity.
The volume UUID and file ID identify a file across remounts. If either is missing, folders use path keys and files lack resource identities.
`FileResourceID` and `FolderResourceID` are separate types, so a folder ID cannot stand for a file ID. `FileEvidence` is what a record says about a file: `known`, or `noFileID` if the file had no ID. An absent value means that no ID was recorded.
All three are saved as one plain string, and `noFileID` is saved as `no-file-id`. Any other text stays valid and is saved unchanged, also text of an older version.
`NoteLocationRecord.resource` stays absent for a file without an ID. Only the source record and the destination of a location operation use `noFileID`, because an operation needs recorded evidence before it runs.
Compare two optional IDs with `ResourceMatch`. `sameOrBothMissing` lets two missing IDs match, for volumes without file IDs. `provesSameFile` needs two equal IDs. Do not use `==` to match two files or folders where both IDs can be missing. Plain equality may still detect that a stored value changed.
Uncertain default-folder identity produces a removal and an addition. Relinking rejects files tracked by another note.
In the default folder, the scan decides which note owns a file. A bookmark that resolves to another path in that folder is ignored, because bookmarks resolve by path first and can name another note's file after a swap.
One catalog write stores all locations of a swap or rotation. If a rename overwrites another note's file, the moved note takes that path, and the pending text of the overwritten note moves to a recovery note.
A save that finds its file at a path that another note holds does not write. It keeps the pending edit and requests a reconciliation.
A note found at a new path gets a new bookmark.

Compare locations with `StorageFiles.sameFile` and `StorageFiles.sameDirectory`, which resolve symlinks in ancestor folders. Stored paths keep their spelling. For custom notes, a different spelling of the same path is not a move and does not advance the location revision.

`NoteFilename` has two rules. A name that the user types has at most 255 UTF-16 units in decomposed form, as APFS counts, and no `/`, `:`, or control characters. An existing file can have any name that discovery accepts, for example a `:`, which Finder shows as `/`. Such a note can keep its name in moves, format conversion, and default-folder batches. `NumberedNoteFilenames` shortens the stem of a numbered name to that limit. If the volume refuses a name, the move ends.
`StorageFiles.supported` rejects AppleDouble files: the name starts with `._` and the data starts with the AppleDouble magic number. RAMnotes never deletes them. Folder listings from macOS omit all names that start with `._`, so a note cannot get such a name.

Filename generation uses the domain word list. Exclusive creation retries name collisions. See [word list attribution](../ramnotes/App/ThirdPartyNotices.txt).

`registerFile` validates the file, acquires file access, reads UTF-8 under coordination, and checkpoints the catalog before publication.

`FolderAccess` (`Infrastructure/Access/`) owns bookmark creation, security scopes, and lease lifetime.
Each granted or resolved URL starts its own scope, and its lease stops that scope once. An existing lease at the same path stays valid for its holders.
A URL derived from a granted folder has no scope. It shares a live lease at the same path.
Finder drops can provide sandbox-granted URLs without a security scope.
If scope acquisition fails, the adapter creates and resolves a file bookmark to obtain a scoped URL.

Custom notes retain file grants. Default-folder discovery and creation retain a directory grant.
Access renewal verifies the tracked file identity and checkpoints its bookmark and folder identity before replacing leases. It fails if another note is registered at that path.
Background saves never open permission panels. Cancellation and failure release temporary leases, including those of a failed folder open.

Stored parent grants migrate per note to verified file bookmarks without requesting new folder access.
Migration checkpoints the file descriptor before releasing parent access. Failure preserves the original record and retained edits.
At load, `CatalogRetention` removes successful batches and completed operations that no remaining batch references. Failed entries and unfinished operations stay available for retry.
Unfinished location operations retain their grants until reconciliation completes. Default-folder descriptors remain unchanged.

Delayed work checks the collection token, location revision, and edit revision before mutation or publication.
A default-folder change preserves the collection token. Moves and relinks advance the location revision.
Each editor change advances the edit revision.

## Save and recovery transactions

`NoteSaveState`, `NoteSavePolicy`, and `RetainedEditPolicy` own pure save decisions.
`NoteEditorController` owns the live buffer. `Application/Notes/NoteStore+Saving.swift` applies the rules under file coordination.

1. Journal the edit. Within the 250 ms journal debounce, keep the newest revision and write it when the interval ends.
2. Storage debounces the note write for 500 ms. A newer edit cancels the previous debounce.
3. Storage compares the file with the editor's base under coordination.
4. A matching base permits replacement. A conflicting file remains unchanged while retained text becomes a separate recovery note.
5. Storage verifies the written bytes before reporting success. Saving revision N cannot mark revision N+1 as saved.

Default-folder writes use sibling temporary files and directory syncing under their folder grant.
Each folder scan deletes regular temporary files older than 10 minutes, left by a crash. It matches only `.ramnotes-<UUID>` with no extension, so other files with the prefix stay. It ignores symlinks and errors.
Export to a new file and drag copies flush the file only, because their grant does not cover the parent directory. A failed exclusive write removes the file that it created.
Export over an existing file stages and flushes the bytes in the item replacement directory, then replaces the target. A failure before the replacement keeps the old file.
Custom-note writes use `NSDocument.writeSafely` with autosaving and versions disabled.
They do not create arbitrary siblings or sync the parent directory.
Custom saves verify bytes and checkpoint the renewed identity and bookmark under the same coordination.
A failed catalog checkpoint retains the pending edit and journal. Default-folder identity updates become durable as described in [Catalog checkpoints](#catalog-checkpoints).

A promotion also publishes the finished edit revision with the source note, so a later editor starts above it. `submit` refuses text below the store's revision, and other text at that revision. Only the editor then holds the text, so it blocks Close, Quit, Restore File Access, Locate File, and Remove from List. Close Without Saving drops only the refused text and keeps the store's draft. A conflict from the reconcile after an accepted edit blocks nothing. A clean editor that adopts a snapshot continues above the revision of that snapshot.

Recovery promotion records its destination and identity before creation.
It verifies the file, records adoption, and commits the catalog link before journal cleanup.
`RecoveryRecord.promotion` is the typed view of that progress over flat journal keys. Only `NoteRecords.swift` uses the keys. The created file's ID can stay absent after a finished promotion, because a volume can lack file IDs.
Retries reuse completed work only for the same revision and text. Newer text receives a new promotion identity.
Later edits on the same conflicting base can update the recovery note. Verify that write before clearing the source journal.
The update acts like an external change of the recovery note: it takes no edit revision, and an open clean editor reloads. An editor that still holds the previous text conflicts and gets its own recovery note.
A changed base, a missing original, or a recovery note that was edited, moved, or changed on disk ends reuse. So does pending text or composition in the recovery note. Restart also clears this session state.
A retry that finds a finished catalog link publishes the same events as the first attempt.
Composed text stays pending and journaled until the composition ends, even if its file was deleted or trashed. Promotion waits for that end. The end always clears the store's composition entry, so it cannot block a later flush.
If a scan drops the registration of a note with pending text, for example after a symlink or a second hard link in the folder replaces it, the text moves to a recovery note.
A note with a hard link outside its folder stays registered, but saves fail as unavailable because an atomic replacement would split the link. Its text stays journaled and exportable.
Verified relocation updates the journal's original URL and identity without changing an existing recovery reservation.

See [Editing and saving](SPEC.md#editing-and-saving) for recovery options and the limits of crash recovery.

### Checkpoint flush

Before each note write, save the journal. Flush deferred journals before explicit flushes, folder changes, and Quit.
`StorageFiles.barrier` uses `F_BARRIERFSYNC` for files and directories and falls back to `fsync` on failure.
A file system that returns `ENOTSUP` for a directory flush gives no directory durability.
The barrier orders writes. Power loss can still discard the newest checkpoint from the drive cache.

## Location transactions

`NoteStore+LocationMove.swift` records intent before file effects.
`LocationOperationState` defines evidence requirements and stage transitions. Incomplete evidence cannot authorize execution.
Its `completion` tells a finished move from an abandoned one, which has no recorded destination resource. It is absent before the `complete` stage.
`LocationOperation.transfer` is `rename` or `copy`, saved under the `crossVolume` key. A copy can also stay on one volume.
`LocationFiles.coordinate` retains one two-file coordination claim through verification and durable checkpoints.
It checks resource identity, parent identity, revision, and link count before effects.
A file grant can come without access to the source folder. The file ID must then prove the original, and an original without a file ID does not move.
Cross-volume cleanup verifies both copies before source removal. Restart leaves replacements at the old path untouched.

A copy is verified by its content digest and file ID. Its date is not compared, because HFS+, FAT, and ExFAT truncate dates. The source must still match its exact revision before removal.
FAT and ExFAT give no file ID to an empty file. The operation then records `noFileID`, and the digest is the evidence. The catalog keeps no file ID for such a note.
A same-volume rename is verified by the file ID of the original. On a volume without an exclusive rename, such as FAT and ExFAT, the move copies exclusively instead.
A case-only rename changes one folder entry, so it is always a rename. It runs only after both spellings prove to be one file, so it cannot replace a different file.

A move is rejected with `destinationOccupied` when another note is registered at the destination, even if the file of that note is missing. Default-folder reservations skip such names.
A commit after source removal cannot be rejected. If another registration holds the path, the moved note owns the file there. A second registration of the same file, or a missing default-folder note, leaves the catalog. Its unsaved text moves to one recovery note, or stays as one detached record if it was only in the journal of a custom-path note, for example after a crash.
A missing custom-path note, or a note with its own unfinished move, stays in the catalog without its parent identity. The list shows it as unavailable, also after the file of the moved note gets a new file ID. The user can locate it or remove it.

A failure between a copy and its checkpoint leaves both files and a `prepared` operation. Automatic resume never continues from matching text.
Retry by the user continues when the source is intact and the file at the destination has the same bytes and the copied date. The recorded path was free when the operation started.
If the source is missing on a reachable volume, Retry finishes the move when the destination has the same bytes. This also finishes a rename on a volume without file IDs.
If a different file took the source path after a verified copy, Retry finishes the move and does not touch that file. Both the file ID and the digest must differ from the source, and the copy must still match its checkpoint.
Otherwise, Retry ends the operation if it finds other content at the destination, a changed source, a missing destination folder, or a verified copy that was edited or deleted. The note keeps the file at its source path. If the source is missing, the note becomes a missing note. Every file stays. RAMnotes removes a destination file only when it just created that file and the flush failed.
After a verified copy, if the source is gone, Retry binds the note to the note file at the recorded path.

`FolderScanner` hides the destination of an unfinished move, for folder and file grants, before and after the checkpoint. Until the source is removed, it hides a copy only while the source is intact, so the only remaining copy is always listed. When Retry finishes the move, that second registration leaves the catalog as described above. A different file at that path is a normal note.
A scan reports each NoteID once, also when the default folder is unreadable.

Resume and Retry restore the grants of both files. `LocationWorkflow` locks the open editor for Retry as for a first move, but only journals its text, because no save can run before the move ends. The text then follows the note.
A closed note has no editor revision. Storage flushes its pending edits before the move.

Move To uses this transaction with a destination-file grant from the Save panel.
File-only moves copy before removing the source, even on the same volume. A case-only rename is the exception.
The transaction checkpoints the new file bookmark after destination verification and before source removal.
A crash before that checkpoint can require selecting the destination again. The recorded operation remains available for verified retry.
Access leases remain active through effects, persistence, and observer updates.
After catalog commit, the workflow rebinds journals and pending edits before completion. It publishes the moved note as an own write if its bytes are the expected ones, so a new file date is no external change and the saved position stays. A journal keeps its reserved recovery file.
The committed location is final. An outside edit, a deletion, or a lost disk does not stop completion. A moved note keeps only its file grant.

Moves flush destination files. Parent syncing requires folder access, so file-only moves cannot promise directory durability across power loss.
Identity checks and catalog checkpoints still precede source removal.

A default-folder change flushes edits and then captures the old folder's membership. Notes created or recovered there after the preparation are members too.
A prepared member that moved before the commit stops the change.
One catalog write commits the new default and batch intent. Retries use that membership and skip completed moves.
Reservations ignore case and include the names of missing registered notes. Exclusive creation protects files that appear during a move.

A different-resource relink copies the old retained text to a detached record, then commits the new binding, then empties the active journal. A failed relink leaves the journal and the pending edit in use.
The committed location names the detached journal, so a journal left behind by a crash is detached at the next launch and never replayed onto the new file.
The relink also clears the retained buffer and the write history of the old file. The revision of the detached edit stays used.
The editor receives `rebound`, installs a clean session, and clears Undo and queued old-binding deliveries.
Revision guards reject stale submissions. Matching text never authorizes replay onto the selected resource.

Save a Copy completes composition and locks editing without flushing or resolving the original.
`createCopy` rejects tracked destinations, writes through the selected file grant, and verifies bytes before registration with a new NoteID.
The original binding, retained edits, and conflict state remain intact.

`NoteTrackingRemovalPolicy` checks availability before removal. For a missing original, storage rechecks the bookmark and path. It commits catalog removal before clearing journals and releasing grants.
An unfinished move is settled first, as Retry does, and the note stays if its file is found. Removal is refused while the original is in place or while Retry can still finish the move. If a disk, folder, or file of the move is lost, removal forgets the move and leaves every remaining file.

## Trash and export

`TrashService` uses coordinated deletion and a verified file grant.
Storage checks pending edits, collection identity, location operations, file identity, and base revision before Trash.
A failed catalog write after successful Trash leaves a dirty catalog for retry.

External Trash publishes a tracked `.trashed` state without reading the file body. `TrashService` recognizes the Trash of each volume: `~/.Trash`, and `.Trashes` on other disks.
Pending text moves to a recovery note first. A note in Trash stays registered, so this publishes no `.removed` event. Startup does the same for the journal of a note already in Trash.
Before disposal, a dirty or composing editor drains deliveries and submits its latest buffer through `retainForExternalTrash`.
Recovery durably detaches that buffer without writing to Trash, then releases the pending edit and composition. It makes no second copy of text that a recovery note already holds. Changed composition requires another acknowledgement.
The editor closes only after it releases the retained buffer safely. Closing clears open state and preserves window metadata.

Drag export uses `NSFilePromiseProvider` with current editor text.
`writeDragCopy` checks collection and location revisions and retains access through writing.
The promise retains its producer until the write completes.

## Lifecycle and presentation

Operation-specific lock tokens control editor changes. Releasing one lock recomputes editability.
Folder-change locks also cover editors opened during the transaction.
While an editor is locked, Undo and Redo are disabled, also when a header button has the focus. The history stays for the end of the lock.
Startup callers share one load task. Failed loads permit retry on activation or volume mount.
Startup loads settings, recovery links, storage, recovery, and window metadata before reveal.
Window metadata is loaded before note events can change it, so an early event cannot save partial window state over the file.
`WindowCoordinator` applies the file facts of a batch of notes and reports at most one metadata change. Startup passes all notes as one batch.
One transaction at a time owns the store and the editors: a reconnection, a folder change (from its preparation on), a format conversion, or Quit. Others are rejected, and a reveal waits for the end. Hiding notes needs no transaction and cancels a waiting reveal. A recovery notice opens the note list during any transaction except Quit.
Quit waits until startup and the running transaction end. From the request until a failure, no other transaction can start. A failed Quit can be requested again.
Folder changes and Quit lock editors and flush edits. They wait for consumers to apply all published store events. Then they capture positions and persist metadata before commit.
Failure releases only that transaction's lock. Successful Quit retains its lock until termination.

Group reveal flushes dirty editors and verifies all open notes with one reconciliation pass.
Per-note guards still apply. Hide or newer navigation cancels remaining presentation.
Before a closed note opens, the coordinator reads the store's unsaved text again, because a renewal, a move, or a late save changes it. A note whose text continues its current snapshot (same location revision, later edit revision) skips verification, because verification refuses pending edits. Its new editor takes that text. Any other note is verified. Move to Trash, Open Original, and Open Recovery skip verification but read the unsaved text in the same way. They open nothing if the note is gone, or if Hide or newer navigation came during the read.
A note that leaves the Dock during a reveal can become key. `WindowCoordinator` does not record that handoff as focus and returns the keyboard to the selected note.
Batch Open uses one presentation generation and focuses the last selected note.
`NoteListController` preserves selection by NoteID across updates and defers sorting while hidden.
`NoteListController` sends actions through `NoteListDelegate`. Each row uses a verified snapshot and any unsaved editor text.
`SearchIndex` reads application search documents, including file creation dates. Presentation formats results and availability messages.

Editor metadata contains UTF-16 selection ranges, the first visible line, viewport coordinates, the text height if the selection was scrolled away, caret state, and accepted file timestamps, without note text.
Restoration keeps whole characters and separate ranges. It reveals the selection unless the user had scrolled it away and the layout (view width, font, and line height) is unchanged. Focus order is independent of the last edit.

The first visible line is the UTF-16 offset of its first character, the distance from the top of the line to the visible top, and the layout. Restoration lays out only that paragraph and the viewport, so the time to open a note does not depend on its length. The heights of other text are then estimates, and a pixel offset or a text height from one opening means nothing in the next.
A position from an older version has no first line. Restoration then lays out all text once, uses the pixel offset, and compares the text height. The next capture saves the first line. An older version ignores the first line and uses the pixel offset, which can be inexact in a long note.
### Reveal verification

Before a note opens or reappears, and when the app opens the notes folder, `NoteStore` restores default-folder access. Then `FolderScanner` lists the supported files with their paths, file identities, and folder identity.
The scan in `openSelectedFolder` runs on the `NoteStore` actor. Later scans run outside it, so saves continue. `NoteStore` uses the same list for bookmark checks and discovery.

`NoteStore` does not resolve the bookmark of a default-folder note when all these conditions are true:

- The note is available and has no unfinished location operation.
- The file remains at the stored path.
- The file identity and folder identity exist and match the stored identities.
- The file identity occurs once in the stored notes and once in the current file list.
- The note ID occurs once in the stored notes.

All other notes resolve their bookmarks. This includes custom-path notes and notes with missing or duplicate file identities.

`StorageFiles.readNote` reads note bodies for scans, saves, moves, and registration. It opens the file once without following a symlink, checks the type and the size on that descriptor, and reads at most `noteSizeLimit` plus one byte. `requireNoteSize` applies the same limit before a write. Do not read note files with `Data(contentsOf:)`.

Each file is read under its own coordinated claim. For files without cached text, for example at launch, the scanner first calls `StorageFiles.prepareReading` with batches of 64 files. This replaces most of the separate requests to the coordination service. The preparation gives no claim. The scanner leaves out files that are not downloaded, because the preparation would download them.

After `openSelectedFolder`, the app reconciles once. This pass finds changes made before the folder observer started, and records the file dates for the editors. It uses the cached text of unchanged files.

An unchanged file costs two metadata reads. The first, during listing, gives the type and the identity. The second gives a fresh `Stamp`. If the stamp matches the cached one, the scanner uses the cached text and compares the file identity in that stamp with the listed identity.
After the scanner reads text from a file, it reads the file identity again. It checks the folder identity before and after the scan.
`NoteStore` advances `scanEpoch` when the records, identities, default folder, or access failures change.
If a file identity or the epoch changes during the scan, `NoteStore` discards the results and scans again. After three discarded scans, the last attempt runs on the actor, so continuous changes cannot postpone it. Saves wait during that attempt. Text that a discarded scan read is kept for the next attempt, which checks its stamp again.

One reconciliation pass runs at a time, and at most one waits for each collection. File events, activation, a volume mount, and a reveal join the waiting pass. It starts after the request, so it sees every earlier change. If a pass is running, a direct `reconcile` call also refreshes the default folder at once, so that a scan of a moved folder is discarded. Activation always requests a pass, because file events can be late or missing.

### Folder observation

`ExternalEventAdapter` presents the default folder or one custom-path file and reports events. `NSFileCoordinator` retains a registered presenter, so `NoteStore` cancels each one.
Before iCloud evicts an item, its presenter unregisters and then reports an event. The next pass registers a new presenter.

### Editor events

Verified writes advance the editor's timestamp baseline. `PlainTextView` shares URL detection across pointer, menu, and accessibility actions.
Detection keeps only `http`, `https`, and `mailto` links, so no action can open another scheme.
Each paragraph is scanned alone. Pointer and selection checks scan only the paragraphs they need.
Accessibility actions scan again only the paragraphs that changed since the last request. If these exceed 100,000 UTF-16 units, the scan runs in the background: the actions are missing until it ends, and then the view posts a layout change.
Accessibility actions check the current text before opening a link.
The view uses TextKit 2. Reading `layoutManager` switches it to TextKit 1 for good, so read it only when `textLayoutManager` is nil.
A rebinding ends the composition without a capture. The editor ignores results of edits sent for an earlier location revision.
Decisions about edits, saves, and recovery compare text with `hasSameBytes(as:)`. Swift `==` treats canonically equivalent text as equal, so it can miss an edit.
The editor reads the view through `PlainTextView.nativeString`, so other threads never read AppKit's text storage.
`PlainTextView` refuses automatic focus after an external reset. `GroupWindow` marks Tab, and `focusForUser` serves other direct user actions.

## Logging

`Infrastructure/Log.swift` defines categories for saves, reconciliation, moves, recovery, and access. Logs include note IDs and stages. Paths and system errors are private. Logs exclude note text.

The subsystem is the bundle ID: `com.ramnotes.RAMnotes.dev` in Debug and `com.ramnotes.RAMnotes` in Release.

```sh
log stream --predicate 'subsystem == "com.ramnotes.RAMnotes.dev"'
```

## Platform and distribution

Carbon registers global shortcuts.
An `NSEvent` monitor handles menu-bar scroll events. `GestureService` reads the on-screen menu bar windows from the window list, which needs no permission.
The scroll monitors exist only while the gesture is on.
The window list is read only when a scroll near the top of a screen has enough travel to trigger.
The direct login helper opens `ramnotes-login://login` without activation.
AppKit delivers that URL at launch, so the app waits only 150 ms for a late delivery before revealing notes on a normal launch.

Only the direct app links Sparkle. `RAMnotesMAS` defines `APP_STORE` and omits update services.
Both targets share app sources, the domain library, and bundle identity.
`AppCoordinator` retains the direct updater and starts it only with validated feed metadata.
Settings accepts an optional native update view without depending on Sparkle.
Update relaunch uses the existing save-and-quit transaction.
CI inspects built bundles. See [build and release](build.md) for commands.
