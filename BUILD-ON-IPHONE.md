# Build NavitelFix on the jailbroken iPhone

This is an alternative to GitHub-hosted runners. It builds locally on the iPhone and does not change GitHub billing, budgets, payment methods, or repository visibility.

## 1. Requirements

- RootHide jailbreak with its package bootstrap working.
- NewTerm 3 (or another terminal that runs as the `mobile` user).
- Network access on the iPhone for the initial Theos/SDK installation.
- The iPhone must not be running the terminal as root.

## 2. Install RootHide Theos

Open NewTerm as the normal `mobile` user and run:

```sh
bash -c "$(curl -fsSL https://raw.githubusercontent.com/roothide/theos/master/bin/install-theos)"
```

Follow the installer prompts. If it asks whether to install the larger Swift toolchain, answer `n`; Swift is not needed for this Objective-C tweak. Allow it to install the required packages and patched iOS SDK.

If the installer reports that the Procursus or Bingner package source is missing, stop and send the exact message; do not add a repository or change bootstrap settings blindly.

## 3. Download the source

While signed in to GitHub, download the ZIP of the private repository:

`https://github.com/mfxsmax/NavitelFix/archive/refs/heads/main.zip`

Extract it in the Files app. Keep `NavitelFix.m`, `NavitelFix.plist`, `Makefile`, and `control` together.

## 4. Build

In NewTerm, change directory to the extracted repository folder and run:

```sh
bash build-on-device.sh
```

A successful build prints `BUILD_OK` and copies the DEB to:

`~/Documents/NavitelFix-build/`

Do not install a package unless the script prints `BUILD_OK`.

## 5. What this diagnostic build is for

The current source is NavitelFix 1.0.1. It preserves the existing touch, drag, GPS, and keyboard compatibility hooks and adds a one-time in-memory Navitel __TEXT capture to the app's Documents folder. This is a diagnostic step for identifying the native menu action handlers; it does not yet add the two main-menu shortcuts.

After installing this diagnostic build, launch Navitel once and wait at least 5 seconds. The tweak copies the already decrypted `__TEXT` segment on a background queue. Locate `NavitelFix-navitel-text.bin` in Navitel's Documents folder and export it from Filza. Keep the existing working package available so you can revert if needed.
