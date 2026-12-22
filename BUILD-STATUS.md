# Build status — 2026-12-22

- Repository: `mfxsmax/NavitelFix-Build-Temp`
- Workflow run: [#1 — Build NavitelFix RootHide DEB](https://github.com/mfxsmax/NavitelFix-Build-Temp/actions/runs/50990792240)
- Result: **success**
- Artifact: [NavitelFix-RootHide-1.0.1](https://github.com/mfxsmax/NavitelFix-Build-Temp/actions/runs/50990792240/artifacts/17519011596)
- DEB: `com.mfxsmax.navitelfix_1.0.1_iphoneos-arm64e.deb`
- Package: `com.mfxsmax.navitelfix`
- Version: `1.0.1`
- Architecture: `iphoneos-arm64e`
- Embedded tweak: Mach-O arm64 dylib
- DEB SHA-256: `775b5d7be59a39ba7a070ddf10cd9e4c989e3e4cfcc113db03847597995ca35a`

## Scope

This is the diagnostic baseline only. It retains the existing compatibility hooks and adds runtime extraction of the decrypted Navitel `__TEXT` segment. It does not yet contain the requested Current location and Cursor main-menu shortcuts.

## Remaining dependency

The runtime dump `NavitelFix-navitel-text.bin` must be produced by launching Navitel with the diagnostic package installed and then exported from the app's Documents folder. The dump is not present in the current conversation files. Once it is available, the native handler addresses/calling conventions can be verified, the six-tile menu patch can be implemented, and a final DEB can be built and checked.