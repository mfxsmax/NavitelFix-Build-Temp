# Main-menu shortcut implementation

## User requirements

- Six equal tiles, 2 columns × 3 rows.
- First row: **Current location** and **Cursor**.
- The two shortcuts open the full nearby-place result list using **All types**, bypassing the category-selection screen.
- The original four tiles and their handlers remain unchanged.
- Preserve touch, drag, scrolling, GPS, coordinate paste, and keyboard fixes.

## Native analysis from uploaded runtime dump

- Main-menu builder: image-relative offset `0x2ab804`.
- `FullScreenMenuDlg` constructor: `0x8dbb0`.
- Main menu creates its list object at dialog offset `0x150`.
- Native menu item insertion is a virtual method at vtable offset `0x148`.
- Existing tile IDs: Find `0x1024`, Route `0x102c`, My Navitel `0x1026`, Settings `0x1027`.
- Existing direct search IDs: Current location `0x103e`, Cursor `0x1043`.
- Existing icons: `sm_find_nearest(.png/_p.png)` and `sm_near_cursor(.png/_p.png)`.

## Version 1.0.3 implementation

The tweak wraps the `FullScreenMenuDlg` constructor only while the verified main-menu builder is executing. It copies the menu-list vtable, wraps slot `0x148`, and after the original Settings item (`0x1027`) appends the two existing native search actions. The original vtable is restored immediately after the main menu builder returns.

## On-device verification still required

Static analysis confirms the menu builder, item insertion method, resource strings, icons, and command IDs. It does not by itself prove that the main-menu listener routes those two IDs correctly. Verify both buttons on device before calling the feature complete.