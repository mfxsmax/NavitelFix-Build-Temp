# NavitelFix — RootHide build workspace

This repository builds NavitelFix for Navitel Navigator 9.10.1715 (`su.navitel.app`) on Dopamine/RootHide iOS 16.

## Version 1.0.3 — native main-menu shortcut test

Static analysis of the uploaded runtime dump identified the original main-menu builder (`image-relative offset 0x2ab804`), the `FullScreenMenuDlg` constructor (`0x8dbb0`), and the native menu-list add-item virtual method (`vtable slot 0x148`).

Version 1.0.3 hooks those native paths and appends two items after the existing Settings tile:

- **Current location** — original command ID `0x103e`, original `sm_find_nearest` icon resources.
- **Cursor** — original command ID `0x1043`, original `sm_near_cursor` icon resources.

The four stock main-menu items and their original handlers are not removed or replaced. The tweak temporarily wraps the native menu-list vtable only while the main menu is being built, then restores it.

## Six-tile layout resource

`NavitelFix-Skin-2x3.ns2` is a patched copy of the user's resource archive. Its `day.skin` and `night.skin` entries set `MainMenuItemsColumnsCount 2` and `MainMenuItemsRowsCount 3` so the six items can use a 2-column × 3-row layout. Back up the original `Navitel.ns2` before replacing it.

## Validation status

GitHub Actions must successfully build and validate the 1.0.3 RootHide DEB before installation. The native menu item injection is a test build; tap routing and visual layout still require on-device confirmation. Do not describe the feature as fully working until the user confirms both shortcuts open the intended nearby-place results.