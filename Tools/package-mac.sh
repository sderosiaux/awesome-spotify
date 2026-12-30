#!/bin/bash
# Build the same universal, ad hoc signed disk image used for the personal release.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/.build/distribution"
mkdir -p "$out"
work=$(mktemp -d "$out/package.XXXXXXXX")
trap 'rm -rf "$work"' EXIT

nice -n 15 xcodebuild archive -project Cadence.xcodeproj -scheme Cadence \
    -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$PWD/.build/xcode-release" -archivePath "$out/Cadence.xcarchive" \
    -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates -jobs 2 \
    ONLY_ACTIVE_ARCH=NO ARCHS='arm64 x86_64'

app="$out/Cadence.xcarchive/Products/Applications/Cadence.app"
for binary in MacOS/Cadence Helpers/cadence-embeat Frameworks/libduckdb.dylib; do
    for arch in arm64 x86_64; do
        xcrun lipo "$app/Contents/$binary" -verify_arch "$arch"
    done
done
codesign --verify --deep --strict --all-architectures "$app"
cmp App/GRDB-LICENSE "$PWD/.build/xcode-release/SourcePackages/checkouts/GRDB.swift/LICENSE"

mkdir "$work/volume"
ditto "$app" "$work/volume/Cadence.app"
ln -s /Applications "$work/volume/Applications"
hdiutil create -volname Cadence -fs HFS+ -srcfolder "$work/volume" \
    -format UDZO -o "$work/Cadence.dmg"
hdiutil verify "$work/Cadence.dmg"
(cd "$work" && shasum -a 256 Cadence.dmg > Cadence.dmg.sha256)
mv "$work/Cadence.dmg" "$work/Cadence.dmg.sha256" "$out/"
echo "$out/Cadence.dmg"
