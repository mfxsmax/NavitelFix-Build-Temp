# NavitelFix — RootHide build workspace

This repository builds NavitelFix for Navitel Navigator 9.10.1715 (`su.navitel.app`) on Dopamine/RootHide iOS 16.

## Current diagnostic build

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

## Build

GitHub Actions builds on a macOS runner using RootHide Theos and validates package metadata, the embedded arm64 dylib, and the DEB SHA-256.

Do not install a package unless the workflow succeeds and its artifact is present.

## Status

The runtime `__TEXT` dump has identified the nearest-search classes and the existing `Current location` / `Cursor` labels. The read-only metadata dump from 1.0.2 is the next analysis input needed to map class metadata to exact native handlers. The final shortcuts are not yet implemented.