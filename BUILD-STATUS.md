# Build status — 2026-12-22

- Repository: `mfxsmax/NavitelFix-Build-Temp`
- Latest diagnostic version: `1.0.2`
- The 1.0.1 baseline build succeeded and its DEB was package-validated.
- Version 1.0.2 adds a privacy-scoped export of selected read-only metadata sections from the loaded Navitel executable.

## Analysis completed from the uploaded runtime `__TEXT` dump

- Confirmed ARM64 Mach-O executable; size 17,186,816 bytes.
- Located C++ RTTI names including `FindNearestMenuExecutor`, `InstrFindNearest`, and `InstrFindNearestCursor`.
- Located the existing UI strings `Current location`, `Cursor`, `Near current position`, and `Near cursor`.
- Located code paths that construct the existing search-area choices and nearest-search labels.

## Remaining dependency

Install the 1.0.2 diagnostic package, launch Navitel, then export `NavitelFix-navitel-metadata.bin` from the app's Documents folder. The file contains selected static read-only metadata sections only; mutable application data and BSS are excluded. Use it to resolve C++ vtables/class metadata to exact handler addresses and calling conventions before implementing the shortcuts.