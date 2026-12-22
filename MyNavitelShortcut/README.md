# MyNavitel Shortcut

A separate RootHide tweak project. It does not modify or depend on the NavitelFix 0.6.0 source or package.

## Agreed target

Repurpose the existing **My Navitel** main-menu button to run the native flow:

`Main menu → Find → Nearest Places → Current location → All types`

No new buttons. No changes to Find, Route, Settings, or original submenu actions.

## Current stage: passive native-event diagnostic probe

The diagnostic package also captures initialized BSS/common data and logs the constructors for My Navitel, Nearest Places, Current location, and POI filter dialogs.\n\nThe diagnostic package:
- loads only in `su.navitel.app` version `9.10.1715`;
- verifies the main executable UUID;
- exports read-only Objective-C metadata plus initialized data, C++ RTTI, and string sections;
- writes `MyNavitelProbe-metadata.bin` and `MyNavitelProbe.log` to Navitel's Documents directory;
- logs native menu and POI-filter event IDs while always calling the original handlers unchanged; it does not synthesize taps, change GPS, or alter selections.

The runtime action for My Navitel and the native All types selection path must be proven from the metadata before implementing the actual shortcut. Do not add speculative function offsets.

## Build

Run the GitHub Actions workflow `Build MyNavitel Shortcut Probe`. The artifact is an independent RootHide DEB package with its own package ID and dylib.
