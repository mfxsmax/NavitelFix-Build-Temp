# Install and test NavitelFix 1.0.3

1. Confirm the GitHub Actions workflow for 1.0.3 succeeded and the artifact is present.
2. In Sileo, upgrade `com.mfxsmax.navitelfix` to 1.0.3.
3. Back up the current `Navitel.ns2` resource archive in Filza.
4. Replace it with `NavitelFix-Skin-2x3.ns2` (rename the patched file to `Navitel.ns2` if the app expects that exact filename).
5. Force-close Navitel and relaunch it.
6. Open the main menu. Confirm six equal tiles appear in two columns and three rows, with Current location and Cursor in the first row.
7. Tap Current location and Cursor separately. Each should open the nearby results directly with All types, without the category-selection screen.

If the six tiles appear but either new tile does not navigate correctly, report which tile failed and attach the current `NavitelFix.log` from the app's Documents folder. Do not remove the original four tiles or restore the old touch fixes.