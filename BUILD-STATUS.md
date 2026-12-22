# Build status — 2026-12-22

- Repository: `mfxsmax/NavitelFix-Build-Temp`
- Candidate version: `1.0.3`
- Native main-menu builder: image-relative offset `0x2ab804`.
- `FullScreenMenuDlg` constructor: image-relative offset `0x8dbb0`.
- Menu-list add-item method: virtual slot `0x148`.
- Existing command IDs: Current location `0x103e`; Cursor `0x1043`.
- Existing icon globals: `sm_find_nearest(.png/_p.png)` and `sm_near_cursor(.png/_p.png)`.

Version 1.0.3 appends the two native menu items after Settings while preserving the four existing items. The hook restores the original menu-list vtable after the menu is built.

## Layout resource

The patched `NavitelFix-Skin-2x3.ns2` archive changes the day/night skin rows and columns to 3 and 2 respectively. It is a separate resource file; the original archive should be backed up before replacement.

## Verification gate

Do not install or report success until the GitHub Actions build is green and the artifact exists. After installation, verify that six equal tiles appear and that both new buttons open the intended All types nearby results directly.