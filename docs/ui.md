# User interface

## Commands

The Commands button in the note list opens the app menus. Shift-Command-? opens them from an app window. The keyboard layout decides which key types `?`.

Settings…, About RAMnotes, Help, Quit RAMnotes, New Note, and the menu bar icon's commands stay available while a sheet is open or a shortcut is being recorded. Only an app-modal dialog disables them.

| Default shortcut | Action |
| --- | --- |
| Command-N | Create a note |
| Command-L | Show or focus the note list. Hide it if it already has focus. |
| Command-F | Find text in the current note |
| Shift-Command-F | Search the collection |
| Command-] or Command-[ | Open the next or previous note |
| Command-Delete | Move the note to Trash. While you edit text in the note list search field, delete back to the start of that text. |
| Command-=, Command-minus, Command-0 | Increase, decrease, or reset the note font size |
| Command-Comma | Open Settings |
| Escape | Dismiss the current control or the Find bar, then hide the group on the next press |

The font size shortcuts follow Settings > Shortcuts. While a font command keeps its default, Command with a key that types `+` or `=`, `-`, or `0` also works, including Shift-Command-Plus and the numeric keypad. A configured command on the same physical key wins.

On layouts where the US `]` key types `+`, such as German, the default for Next Note is the Previous Note key with Shift (Shift-Command-Ü), so Command-Plus increases the font size. If that combination is reserved on the layout, as on Spanish ISO, Next Note keeps the `+` key. A shortcut set in Settings always wins.

A menu title shows its shortcut in parentheses when the menu cannot show it as a key equivalent.

## Dock and menu bar

RAMnotes shows a Dock icon and a menu bar icon by default. The menu bar icon's menu has New Note, Show Notes, Show Note List, Settings…, About RAMnotes, and Quit RAMnotes. Settings > General can turn off either icon or both. Turning off the Dock icon while RAMnotes is active removes it when another app becomes active, so Settings keeps focus. Without the Dock icon, macOS shows no app menu, so the menu bar icon's menu reaches Settings and Quit. With both icons off, a yellow warning in Settings, aligned with the checkbox titles, says to use the global shortcut or open the app again to show RAMnotes. The global shortcuts, menu-bar gestures, and opening RAMnotes again still show the notes, and the note list's Commands button reaches Settings and Quit.

## Note window

Choose Notes Folder… or Return opens the macOS picker in Documents. Select an existing folder or click New Folder to create one. Escape or closing the welcome window quits RAMnotes. The setup prompt mentions moving notes only when the original folder contains notes. Cancelling the picker returns to setup. File > Show Notes Folder in Finder and Settings > General open the current folder.

The header contains New Note, Note list, Trash, Background tint, and font size. A blue folder marks a custom-path note. The edited marker indicates unsaved revisions. Tints and font settings stay outside the text file.

Paste and drop remove formatting but keep links. Words that hide an `http`, `https`, or `mailto` address become `[words](address)`, in `.md` and `.txt` notes. A backslash goes before each `\`, `[`, and `]` in these words, so they cannot add a second link. An address that is already visible does not repeat. The rest of the text and its line breaks come from the plain-text version on the clipboard. If the words of a link cannot be matched there, the text comes from the formatted version. An image link without words is not kept.

RAMnotes does not import HTML or RTF data larger than 1 MB. If no smaller formatted version has links, or if the text has more than 2,000 links, the plain text is inserted without added links. If data over 1 MB has no plain-text version, RAMnotes beeps and inserts nothing.

Command-click opens a detected link. While Command is down, a link under the pointer is underlined and the pointer becomes a pointing hand. Open Link and Option-Command-Return also work when the caret is inside a link. A selection can lie inside one link or contain exactly one whole link. A selection that crosses a link boundary partway does not qualify. In the context menu, Open Link opens the link under the pointer first. Only `http`, `https`, and `mailto` links open. RAMnotes does not highlight or offer other links. Composition and Writing Tools disable activation.

After an external change, the footer shows the modification time. VoiceOver reads the full date and time. To resume typing, click the editor, press Tab until the text has focus, or move the VoiceOver keyboard focus to it. Find also works before that. If the change arrives during composition or Writing Tools, the footer waits until they end. See [Editing and saving](SPEC.md#editing-and-saving) for recovery behavior.

When saving fails, the warning shows the actions available for that note. Export writes the displayed text to a file you choose. Restore File Access requires the original file. Locate File lets you select a new binding. Open Original and Open Recovery navigate between related notes. Close Without Saving asks before it discards the text of the window and its journal.

Recovery windows show selectable, read-only text with an Export button. Discard… deletes the text after a confirmation. It is hidden while the note itself can still save or discard the text. Open Preserved Text loads the newest preserved text, also into a window that is already open. Warnings wrap at narrow widths. VoiceOver waits for a pause in typing before announcing a warning.

## Note list

Search and sort controls stay above the rows. Sort by update time, file creation time, or title in either direction. Notes without text come first from A to Z, and last from Z to A. Unknown creation dates sort as oldest. An unsaved edit uses its edit time. Each row shows a preview or search match, location, date, and any tint. While you type in a note, the open list updates a few times a second and once more when you stop. Searching, sorting, and row commands use the latest text.

Arrow keys select rows. Command-click toggles a row. Shift-click or Shift-arrow extends a range. Return opens available notes in list order and focuses the last one. Right-click opens actions for that row. Shift-F10 opens actions for the selection.

A row with a file problem shows its warning and an Actions button. Use Open Preserved Text or Save a Copy for retained text. Save a Copy is dimmed when the note has no preserved text and no window. Remove from List applies to the unavailable notes in a selection. It asks first if it would delete unsaved text. A missing default folder directs you to Settings.

The footer shows counts, shortcut status, and results that concern the collection. Individual file problems appear on their rows. The footer also lists each preserved text that no longer belongs to a note, for example after Locate File selects a different file or Trash is emptied. Click the line to open the text. Hiding or reopening the list clears temporary action results.

### File panels and Finder

Choose File > Add Existing Files or drop files onto the list. Both actions register the originals. A result sheet lists failures and duplicates. Visible additions become selected. The search query stays in place.

Move To opens a Save panel with the current filename and folder. Keep the note’s `.md` or `.txt` extension. Save a Copy opens the new note after verification. Drag a row to Finder to export its current text. See [Collection and locations](SPEC.md#collection-and-locations) for the effect on the original.

## Settings

| Page | Controls |
| --- | --- |
| General | Default notes folder, Show Notes Folder in Finder, Dock and menu bar icons, launch at login, default new file format (Markdown or Text), and the Debug language selector. |
| Windows | Keep windows on top, hide notes after inactivity, reveal from another active app, global shortcuts, and menu-bar scroll gestures. |
| Appearance | Note typography. The defaults are 18 pt type and 27 pt line height. |
| Shortcuts | In-app command shortcuts. A conflict with another command or global shortcut prevents registration. |
| About | Version and copyright. The direct build also has update controls. |

Quit sits below the sidebar. Tab moves from the selected category to its controls. Changing the default new file format affects future notes immediately. Settings can offer to convert eligible files directly inside the default folder. Changing pages or closing Settings cancels shortcut recording. The horizontal gesture requires the main gesture. Disabling the main gesture preserves the horizontal choice.

## Right-to-left and writing direction

Arabic mirrors window controls, list rows, and directional icons. Paths and filenames keep their character order inside translated sentences. The editor follows the note's writing direction independently of the interface language. Numeric settings accept local digits and ASCII digits. Recovery buttons, the hidden-icons warning, and note locations start at the right edge in Arabic.
