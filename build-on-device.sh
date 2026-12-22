#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
THEOS="${THEOS:-$HOME/theos}"
export THEOS

if [[ "$(uname)" != "Darwin" ]]; then
  echo "ERROR: Run this script on the jailbroken iPhone, not on Linux."
  exit 1
fi
if [[ "$EUID" -eq 0 ]]; then
  echo "ERROR: Run as the mobile user in NewTerm, not as root."
  exit 1
fi
if [[ ! -d "$THEOS/makefiles" ]]; then
  echo "ERROR: Theos is not installed at $THEOS."
  echo "Install RootHide Theos first, then run this script again."
  exit 1
fi
for tool in make ldid dpkg-deb; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "ERROR: Required tool is missing: $tool"
    exit 1
  }
done

cd "$ROOT"
make clean
make package THEOS_PACKAGE_SCHEME=roothide FINALPACKAGE=1

shopt -s nullglob
packages=(packages/*.deb)
if [[ "${#packages[@]}" -ne 1 ]]; then
  echo "ERROR: Expected exactly one DEB in packages/; found ${#packages[@]}."
  exit 1
fi

deb="${packages[0]}"
echo
echo "=== Package metadata ==="
dpkg-deb -I "$deb"
arch="$(dpkg-deb -f "$deb" Architecture)"
if [[ "$arch" != "iphoneos-arm64e" && "$arch" != "iphoneos-arm64" ]]; then
  echo "ERROR: Unexpected package architecture: $arch"
  exit 1
fi

out="$HOME/Documents/NavitelFix-build"
mkdir -p "$out"
cp -f "$deb" "$out/"
echo
echo "BUILD_OK"
echo "Package: $out/$(basename "$deb")"
echo "Architecture: $arch"
