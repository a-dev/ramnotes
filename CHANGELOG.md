# Changelog

User-visible changes in each RAMnotes release, newest first. The number in parentheses is the build.
Downloads are on [GitHub Releases](https://github.com/a-dev/ramnotes/releases).

## 1.3.0 (5) - 2026-12-23

### Before you update

If you never chose a default notes folder, RAMnotes asks you to choose one when you first open this version. It then moves the notes from its original built-in folder there. If you already chose a folder, it stays the same.

### New

- **Dock and menu bar icons.** RAMnotes now appears in the Dock and the menu bar. You can hide either icon or both in **Settings → General**.
- **Choose your notes folder.** A welcome window helps you select or create a folder for your notes. You can open that folder in Finder from the File menu or Settings.
- **Links survive a paste.** When you paste or drop formatted text, RAMnotes removes the formatting but keeps web and mail links as `[words](address)`.
- **Clearer links.** Hold Command over a link to underline it, then click to open it.

### Improved

- Typing, launch, and the note list do less work, especially with long notes or many notes.
- Shortcuts follow your keyboard layout. On German and similar layouts, Command-Plus now makes the text larger, and the default shortcut for the next note is Shift-Command-Ü. Shortcuts that you set yourself do not change.
- The note list shows unsaved text that no longer belongs to a note, so you can open, export, or discard it.
- RAMnotes now accepts only updates and update information signed with its release key.

### Fixed

- Unsaved text is kept more reliably after a crash, a failed save, or a change made by another app.
- Interrupted moves between folders and disks can finish or be retried safely.
- Quit, folder changes, and format conversion no longer interfere with each other.
- Focus, scroll position, and text typed with an input method stay correct when a note changes or returns.
- Exporting over an existing file replaces it only after the new file is complete.
- Sorting, drag and drop, and right-to-left layouts in the note list work correctly.
- Files larger than 20 MB no longer load as notes, because they could use up memory at launch.

## 1.2.0 (4) - 2026-12-01

- **Markdown support.** New notes are saved as Markdown (`.md`) by default. You can open and edit both `.md` and `.txt` files directly in RAMnotes. Markdown syntax stays visible as you edit.
- **Choose your note format.** In **Settings → General**, choose Markdown or Text for new notes. When you switch formats, RAMnotes can offer to convert eligible notes in your default folder.
- **Toggle the note list.** Use the same keyboard shortcut to show and hide the note list.
- **Smoother note switching.** RAMnotes skips unavailable notes when revealing your notes, so the note list stays closed.

## 1.1.0 (2) - 2026-11-22

- RAMnotes can now hide note windows after a period of inactivity. Choose the delay in Settings → Windows.
- Improved translations across the app.

## 1.0.0 (1) - 2026-11-16

First direct release of RAMnotes.
