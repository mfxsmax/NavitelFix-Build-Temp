# NavitelFix — RootHide build workspace

This repository is a build workspace for the NavitelFix tweak targeting Navitel Navigator 9.10.1715 (`su.navitel.app`) on Dopamine/RootHide iOS 16.

## Baseline included

The source is copied from the user's private NavitelFix repository at version 1.0.1. It preserves the existing touch/tap/drag, GPS run-loop, coordinate paste, and keyboard diagnostics/fixes.

Version 1.0.1 is a diagnostic build: it copies the already-decrypted in-memory Navitel `__TEXT` segment to the app's Documents folder as:

`NavitelFix-navitel-text.bin`

That runtime dump is required to identify the exact native action entry points safely. The source does **not** yet implement the two requested main-menu shortcuts.

## Requested final UI

- Six equal tiles, 2 columns × 3 rows.
- First row: **Current location** and **Cursor**.
- Current location searches around the live GPS position.
- Cursor searches around the current map cursor.
- Both open the full nearby-places result list using **All types**, without the category-selection screen.
- Existing submenu buttons remain unchanged.
- Existing touch, scrolling, GPS, and keyboard behavior must be preserved.

## Build

GitHub Actions uses a macOS hosted runner and RootHide Theos. A successful workflow validates the DEB package name, version, architecture, embedded tweak binary, and SHA-256 before uploading the artifact.

Do not install a package unless the workflow reports success and the artifact is present.

## Important status

This workspace currently contains the 1.0.1 diagnostic baseline. It is not the final shortcut build until the native menu handlers have been identified from the runtime dump, implemented, and verified.