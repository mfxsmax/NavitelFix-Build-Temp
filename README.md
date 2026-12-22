# NavitelFix — RootHide build workspace

This repository builds NavitelFix for Navitel Navigator 9.10.1715 (`su.navitel.app`) on Dopamine/RootHide iOS 16.

## Latest diagnostic build — 1.0.2

GitHub Actions run: [#4 — successful build and package validation](https://github.com/mfxsmax/NavitelFix-Build-Temp/actions/runs/50993313761).

Artifact: [NavitelFix-RootHide-1.0.2](https://github.com/mfxsmax/NavitelFix-Build-Temp/actions/runs/50993313761/artifacts/17520086274).

Version 1.0.2 preserves the existing touch/tap/drag, GPS run-loop, coordinate paste, and keyboard compatibility hooks. It captures:

- The decrypted in-memory `__TEXT` segment as `NavitelFix-navitel-text.bin`.
- Selected read-only `__DATA` metadata sections as `NavitelFix-navitel-metadata.bin`.

The metadata export intentionally excludes mutable `__data`, `__bss`, and runtime application state. It is intended to map C++ type metadata and native handler/vtable references without exporting user session data.

## Requested final UI

- Six equal tiles, 2 columns × 3 rows.
- First row: **Current location** and **Cursor**.
- Current location searches around the live GPS position.
- Cursor searches around the current map cursor.
- Both open the full nearby-places result list using **All types**, without the category-selection screen.
- Existing submenu buttons remain unchanged.
- Existing touch, scrolling, GPS, and keyboard behavior must be preserved.

## Status

The runtime `__TEXT` dump has identified nearest-search classes and existing `Current location` / `Cursor` labels. The 1.0.2 metadata dump is the next analysis input needed to map class metadata to exact native handlers. The final shortcuts are not yet implemented.