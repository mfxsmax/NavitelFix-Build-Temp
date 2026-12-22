# Main-menu shortcut implementation notes

## Required behavior

1. Six equal tiles in a 2-column × 3-row grid.
2. First row: **Current location** and **Cursor**.
3. Current location searches around live GPS position.
4. Cursor searches around the current map cursor.
5. Both open the complete nearby-places result list using **All types**, bypassing the category-selection screen.
6. Preserve existing submenu actions and touch, scrolling, GPS, coordinate-paste, and keyboard behavior.

## Native identifiers found in the runtime `__TEXT` dump

- C++ RTTI: `FindNearestMenuExecutor`.
- Script instruction RTTI: `InstrFindNearest` and `InstrFindNearestCursor`.
- Related UI strings: `Near current position`, `Near cursor`, `Select the search area`, `Current location`, and `Cursor`.
- The existing search-area choice builders are referenced by code around image-relative offsets `0x89f78`–`0x8a138`.

## Reverse-engineering gate

The uploaded runtime dump is the complete mapped/decrypted `__TEXT` segment, but it omits `__DATA` where relocated C++ type metadata and vtable pointers are stored. The exact handler entry points and calling conventions therefore cannot yet be proven from this file alone.

Version 1.0.2 adds `NavitelFix-navitel-metadata.bin`, containing selected read-only metadata sections (`__const` and Objective-C metadata sections) while excluding mutable `__data`, `__bss`, and runtime state.

## Status

The 1.0.1 diagnostic build is verified. The 1.0.2 metadata diagnostic is being built. The two requested main-menu shortcuts are not yet implemented; do not guess function offsets or call conventions.