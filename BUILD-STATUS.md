# Build status — 2026-12-22

- Repository: `mfxsmax/NavitelFix-Build-Temp`
- Latest diagnostic version: `1.0.2`
- Workflow run: [#4 — Build NavitelFix RootHide DEB](https://github.com/mfxsmax/NavitelFix-Build-Temp/actions/runs/50993313761)
- Result: **success**
- Artifact: [NavitelFix-RootHide-1.0.2](https://github.com/mfxsmax/NavitelFix-Build-Temp/actions/runs/50993313761/artifacts/17520086274)
- DEB: `com.mfxsmax.navitelfix_1.0.2_iphoneos-arm64e.deb`
- Package: `com.mfxsmax.navitelfix`
- Version: `1.0.2`
- Architecture: `iphoneos-arm64e`
- Embedded tweak: Mach-O arm64 dylib
- DEB SHA-256: `129e32d728df3c932d3ad8b806351a2a4ab7a33777576013abf7236f16824e56`

## Analysis completed from the uploaded runtime `__TEXT` dump

- Confirmed ARM64 Mach-O executable; size 17,186,816 bytes.
- Located C++ RTTI names `FindNearestMenuExecutor`, `InstrFindNearest`, and `InstrFindNearestCursor`.
- Located existing UI strings `Current location`, `Cursor`, `Near current position`, `Near cursor`, and `All types`.
- Located code paths that construct the existing search-area choices and nearest-search labels.

## Next diagnostic input

Version 1.0.2 adds `NavitelFix-navitel-metadata.bin`, an export of selected static read-only metadata sections. It intentionally excludes mutable `__data`, `__bss`, and runtime application state. Install 1.0.2, launch Navitel, and export this one metadata file from the app's Documents folder. It is needed to resolve C++ type metadata/vtables to exact native handler addresses and calling conventions.

## Final feature status

The requested Current location and Cursor main-menu shortcuts are not yet implemented. No native offsets or calling conventions have been guessed.