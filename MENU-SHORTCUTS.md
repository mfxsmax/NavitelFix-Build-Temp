# Main-menu shortcut implementation notes

## Required behavior

1. Expand the main menu to six equal tiles in a 2-column × 3-row grid.
2. Put `Current location` and `Cursor` in the first row.
3. `Current location` searches around the live GPS position.
4. `Cursor` searches around the current map cursor.
5. Both shortcuts must open the complete nearby-places results directly with `All types` selected; skip the category-selection screen.
6. Keep the existing submenu actions and buttons intact.
7. Preserve the existing touch/tap/drag, scrolling, GPS, coordinate-paste, and keyboard fixes.

## Existing native identifiers found

- `FindNearestMenuExecutor`
- `InstrFindNearest`
- `InstrFindNearestCursor`
- Resource icons: `sm_find_nearest` and `sm_near_cursor`
- Skin layout keys: `MainMenuItemsColumnsCount` and `MainMenuItemsRowsCount`

## Reverse-engineering gate

The app-store executable in the supplied IPA is still FairPlay encrypted (`cryptid=1`). Static disassembly of that file does not reveal the original native handler bodies. The exact handler addresses and calling conventions have not yet been verified.

NavitelFix 1.0.1 therefore captures the mapped/decrypted `__TEXT` segment at runtime into `Documents/NavitelFix-navitel-text.bin`. That dump is required before wiring the shortcuts to native handlers. Do not guess function offsets or replace the original handlers with speculative calls.

## Status

The 1.0.1 diagnostic package builds and passes package validation. The two shortcut buttons are not yet implemented.