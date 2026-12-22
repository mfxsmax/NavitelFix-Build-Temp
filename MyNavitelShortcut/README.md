# MyNavitel Shortcut

A separate RootHide tweak project. It does not modify or depend on the NavitelFix 0.6.0 source or package.

## Agreed target

Repurpose the existing **My Navitel** main-menu button to run the native flow:

`Main menu → Find → Nearest Places → Current location → All types`

No new buttons. No changes to Find, Route, Settings, or original submenu actions.

## Current stage: read-only metadata probe

The first package is deliberately diagnostic-only. It:
- loads only in `su.navitel.app` version `9.10.1715`;
- verifies the main executable UUID;
- exports read-only Objective-C metadata plus initialized data, C++ RTTI, and string sections;
- writes `MyNavitelProbe-metadata.bin` and `MyNavitelProbe.log` to Navitel's Documents directory;
- does not hook UI actions, synthesize taps, change GPS, or modify application state.

The runtime action for My Navitel and the native All types selection path must be proven from the metadata before implementing the actual shortcut. Do not add speculative function offsets.

## Build

Run the GitHub Actions workflow `Build MyNavitel Shortcut Probe`. The artifact is an independent RootHide DEB package with its own package ID and dylib.
