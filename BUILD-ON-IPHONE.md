# Build and diagnostic export on iPhone

## Install the diagnostic package

1. Install `NavitelFix-RootHide-1.0.2` through Sileo. It updates the same package identifier (`com.mfxsmax.navitelfix`) used by 1.0.1.
2. Force-close Navitel, then launch Navitel Navigator 9.10.1715.
3. Wait at least 5 seconds after the map opens.
4. In Filza, open the Navitel app's Documents directory.
5. Export only `NavitelFix-navitel-metadata.bin` and attach it to the project conversation.

The package also creates `NavitelFix-navitel-text.bin`, but that file has already been received and analyzed; do not send it again.

## Data scope

The metadata file contains selected static read-only sections used for C++ class metadata, vtables, and Objective-C metadata. The exporter explicitly excludes mutable `__data`, `__bss`, and runtime application state.

## Build validation

Do not install a package unless the GitHub Actions run succeeds and the artifact is present. Latest verified run: https://github.com/mfxsmax/NavitelFix-Build-Temp/actions/runs/50993313761