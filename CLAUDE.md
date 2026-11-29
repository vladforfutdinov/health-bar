# health-bar

## macOS menu pitfalls

Detail and evidence: `docs/HISTORY.md` (2026-11 entries on the menu).

- macOS 27.2 draws no `NSMenuItem.image` (bitmap or SF Symbol). Put the glyph into `attributedTitle` as an `NSTextAttachment`.
- While the menu is open, key equivalents reach only ordinary `NSMenuItem`s, not `NSMenuDelegate.menuHasKeyEquivalent` and not view items. ⌘R, ⌘, and ⌘Q live on hidden twin items with an empty title; a non-empty "Settings…" gets the system icon and a blank column on the right. Verify any change with live modifier-key presses (VM).
- NSMenu counts the `title` of a custom-view item (normal font) toward menu width and sends no action on Return or VoiceOver press. Give every such title an `attributedTitle` at 0.1 pt, and after menu edits compare `NSMenu.size` with the list width.
