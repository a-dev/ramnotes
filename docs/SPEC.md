# Product spec

RAMnotes edits local UTF-8 `.md` and `.txt` files on Apple Silicon Macs running macOS 27 or later. Both are plain text; Markdown punctuation remains literal in the editor and in saved files. By default it shows a Dock icon with the app menu and a menu bar icon. Settings > General can hide either icon or both. The direct and App Store builds have the same editing features. See [Build and release](build.md) for update channels.

## Languages

RAMnotes supports English, Spanish, Brazilian Portuguese, German, French, Arabic, Japanese, and Simplified Chinese. Brazilian Portuguese uses the base `pt` locale. The app uses the system or per-app language after relaunch. Missing translations use English. Dates and numbers use the current locale.

The product name, generated filenames, default folder name, and stored keys stay the same in all languages. See [Localization terms](localization-terms.md) for translations.

## Reveal and windows

Manual launch and reopen show the open notes. If none are open, the note list appears. Login launch stays hidden. Closing a note removes it from the open group. Hiding the group preserves its windows and focus order. An open note with text that could not be saved appears with that text. During group reveal, an open note that cannot be shown does not open the note list, unless no open note can be shown. Focus goes to the most recently focused note that can be shown, also when other notes were minimized.

Control-Backslash toggles the group. Control-Command-Backslash includes the list and focuses search. Either toggle hides a visible group, also while a folder change or a format conversion runs. A reveal waits until that work ends. Hiding the group cancels a reveal that still waits or runs. By default, a global shortcut or gesture from another active app always reveals its target. Change this behavior in Settings > Windows.

In Settings > Windows, **Hide notes after inactivity** offers 1, 3, 5, or 10 minutes, or Never. The default is 3 minutes. The countdown starts when no RAMnotes window has focus: not a note window, the note list, or Settings. It needs a note window on screen, because otherwise there is nothing to hide. Minimized note windows do not count. Hiding RAMnotes, opening a sheet or modal dialog, or focusing any RAMnotes window stops the countdown. It starts again from the full delay when none of these apply. When it expires, RAMnotes hides the group just as the toggle shortcut does.

If a new global shortcut fails to register, the previous shortcut stays active. Menu-bar gestures require precise scrolling and ignore momentum. They work only over a menu bar that is on screen. They work without Accessibility or Input Monitoring permission.

Windows appear on the current Space. RAMnotes restores each frame on a connected display. macOS can require a normal Space when another app uses fullscreen.

## Editing and saving

RAMnotes saves automatically. Only a verified save to the original file clears its edited marker. Blank notes remain until deletion. The editor supports native text Undo, spelling, and Writing Tools. Undo is unavailable while the text cannot be edited.

The editor restores its selection and scroll position when the accepted modification timestamp matches. If the selection was scrolled out of view, it stays out of view while the text layout is the same. After a change of width or type size, the selection scrolls into view. Any timestamp change can indicate an external edit, even if the text matches. Changes that preserve the timestamp can escape detection.

An external change preserves pending text and waits for composition to finish. The editor then clears Undo and resets to the beginning. Focus the editor before typing again: click it, press Tab until the text has focus, or use an assistive app. If the composition is cancelled and no other edit waits, the external text appears without a conflict. Font, size, and text color changes also wait until composition or Writing Tools ends. The footer shows the change time until RAMnotes verifies a later local edit. The footer refreshes at midnight, on activation, and when the locale or time zone changes.

Only `http`, `https`, and `mailto` links open. Opening a link preserves the selection and Undo history. Recovery text uses note typography and supports a local size override. Repeated accessibility notices preserve focus and announce each change once.

A conflict preserves the file on disk and places local text in a recovery note. Further edits on the same conflicting base can update that recovery note. A missing file stays missing. RAMnotes never selects a replacement folder automatically. If storage is unavailable, the window offers Export. A permission error or text over the size limit suspends automatic retries until another edit. If saving and journaling both fail, the editor can hold the only copy. Force quitting can lose that text.

Close, Trash, and folder changes require preservation of pending text. Quit also accepts an exact journaled revision if saving fails. The next launch restores that text. Close Without Saving explicitly discards pending text after confirmation. The note list and search then show the text of the file.

### Known limit: background file replacement

Saving a custom-path note, Save a Copy, and exporting over an existing file use Apple's `NSDocument` to replace the file safely. Apple marks the creation of an `NSDocument` as main-thread only, but RAMnotes creates it on the storage actor. The build therefore reports one accepted actor-isolation warning, in `StorageFiles.saveAuthorizedFile`. Each document serves one synchronous save and is never shared.

This is a deliberate choice. A note save checks the file, writes it, and verifies it inside one synchronous file-coordination block. An asynchronous write would have to leave that block, so another app could change the file between the check and the write. A custom replacement for `NSDocument` is too much code for this app. Do not hide the warning. Review this choice if a macOS or Xcode release enforces the main-thread rule.

## Collection and locations

The collection includes direct `.md` and `.txt` files in the default notes folder and individually registered custom-path notes. Before creating notes, users choose a folder in the macOS folder picker. The picker opens in Documents and lets users create a folder or select an existing one. RAMnotes remembers the notes folder with a security-scoped bookmark. Existing installations using the original container folder move their notes to the selected folder through the normal resumable move workflow. Cancelling the picker returns to setup. Missing folders never trigger a fallback to container storage. Discovery accepts either extension in any letter case and skips packages, subfolders, symlinks, and invalid UTF-8. A note file can have at most 20 MB. RAMnotes lists a larger file as unavailable and does not load it. It also never writes a larger note, recovery note, or copy: the file on disk keeps its text, the unsaved text stays in the recovery journal, and Export still writes it. Custom-path notes are individually registered notes whose files are outside the default notes folder; they do not bring sibling files into the collection.

New notes use `rn-word-word-word.md` by default, or `.txt` when Text is selected in Settings. Recovery notes use the source note’s extension when known and Markdown otherwise. Each generated word has at most five letters; words can repeat. Titles use the first nonempty line or, for empty notes, the filename. A new name has at most 255 characters, including the extension. An accented letter can count as more than one. It cannot start with `._` or contain `/`, `:`, or control characters. Existing files with such names stay usable, but macOS hides names that start with `._`, so moving such a note requires a new name. Renaming a note keeps its extension. If the typed name ends in a supported extension, RAMnotes drops it and keeps the note’s own, so `foo.txt` on a Markdown note becomes `foo.md`.

Drop files from Finder or choose File > Add Existing Files to register originals in place. A drop needs at least one `.md` or `.txt` file. RAMnotes rejects folders, symlinks, unsupported encodings, files larger than 20 MB, the `._` metadata files that macOS writes on FAT and ExFAT disks, and duplicate file identities. A batch keeps its successful additions.

| Action | Result |
| --- | --- |
| Move To | Moves the original to an unused path. The path of a missing note counts as used. Changing only the letter case is allowed. A verified move preserves the note ID and window state. |
| Save a Copy | Verifies a separate file and registers it as a new note. An exact copy of the pending text allows the original window to close. |
| Restore File Access | Requires the original file identity. |
| Locate File | Binds the note to the selected file. A different identity keeps old retained text separate. |
| Remove from List | Forgets an unavailable note and its unsaved draft, after a confirmation if there is a draft. The file stays on disk. Save a Copy first to keep the draft. Text of an earlier file or of a trashed note stays in the note list footer until you discard it. |

Removal rechecks a missing original. If the file has returned, the note stays registered. For a note with an interrupted move, removal first tries to finish the move. If that finds the file, the note stays. If Move To can still finish the move, choose it first.

Changing the default folder offers to move its notes. If you decline, the old notes become custom-path notes. Existing custom-path notes stay in place. When a name already exists, the move adds a numbered suffix starting at ` (2)` and preserves the extension case. A long name is shortened to make room for the suffix. Launch, activation, and volume mounts can resume interrupted moves. Choose Move To again to retry one. If the note is unavailable, click its location in the list instead. If the original is gone and the copy is unchanged, the retry finishes the move. If the move cannot finish safely, it ends, and every remaining file stays. The note stays at its old location, and is a missing note if the original is gone.

Settings starts new installations with Markdown (`.md`); older settings without a saved choice also default to Markdown. Changing **Default new file format** applies to future notes immediately. If the default folder contains eligible direct-child notes in the other format, RAMnotes asks whether to convert them. If the default folder is missing or busy (for example during a folder switch), RAMnotes skips the prompt without an error. A discovery failure is reported separately. Declining keeps the new preference. If the folder becomes busy or Quit starts before confirmation, the conversion fails safely. Accepting renames eligible files in place, preserving their stems and bytes. Open editors finish text composition first, and unsaved edits are saved before the rename, so a converted note keeps its latest text. Files already in the selected format stay as they are. Nested files, packages, symlinks, invalid UTF-8 files, and individually registered notes outside the default folder are not converted. A destination conflict leaves both files in place and is reported; other files continue to convert.

## Trash

Moving notes to Trash requires confirmation. Successful moves remove their rows. Failed moves keep their rows and recoverable edits. A batch reports partial success.

If Finder moves a file to Trash, RAMnotes preserves pending text and closes the editor. If RAMnotes cannot preserve the text, the editor stays open. The row stays until Finder restores the file or RAMnotes confirms its disappearance. Use Finder to restore a file. Add it again if RAMnotes removed its row.

## Search and export

Search matches every query word against filenames and text. It ignores case. An empty query lists all notes, most recently edited first by default. Unavailable files can leave results incomplete.

Discovery and opening can request an iCloud download. After eviction, search can reuse cached text if the file identity, size, and modification date still match. Opening the note requests its download again.

Saving to a file that is not downloaded requests the download. The text stays in recovery, and the save retries until the file is available. RAMnotes treats undownloaded files of other cloud providers in the same way. Opening, linking, moving, or converting such a file also starts the download and reports it. Repeat the action when the download ends.

Dragging an available row exports the current editor text, including unsaved edits. The drag provides a copy and keeps the original path private. Active composition prevents drag export. A note window can export retained text even when the original is unavailable. Export verifies the destination after writing.
