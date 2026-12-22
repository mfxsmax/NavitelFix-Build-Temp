# MyNavitel Shortcut

A separate RootHide tweak project. It does not modify or depend on the NavitelFix compatibility package.

## Agreed target

Repurpose the existing **My Navitel** main-menu button to run the native flow:

`Main menu → Find → Nearest Places → Current location → All types`

No new buttons. No changes to Find, Route, Settings, or original submenu actions.

## Current stage: passive native-event probe 0.1.4

The previous runtime trace proved the `FindNearestMenuExecutor` action (`0x103e`) and the constructors for `FindPOIDlg` and `FindNearestDlg`. Static analysis also located the `FindNearestDlg` event handler at image-relative offset `0x8bfdc`.

Version 0.1.4 adds one read-only event hook at that handler. It records the native event type and selected item index so we can identify the exact **All types** selection path. It always calls the original handler unchanged. It does not synthesize taps, alter menu items, change GPS, or change filter selections.

The probe still verifies the Navitel executable UUID and writes its diagnostic log and metadata to Navitel's Documents directory. It loads only in `su.navitel.app` version `9.10.1715`.

## Why this extra probe is necessary

The menu command `0x103e` is confirmed as the Current location action, but the available trace does not yet identify the final All types event. We should not claim that a direct shortcut bypasses the category step until that event is known.

## Build

Run the GitHub Actions workflow `Build MyNavitel Shortcut Probe`. The artifact is an independent RootHide DEB package with its own package ID and dylib.
