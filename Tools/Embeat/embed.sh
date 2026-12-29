#!/bin/bash
# Only the build resolves a dependency. The installed helper is self-contained.
set -euo pipefail
cd "$SRCROOT"
dep="$SRCROOT/.build/duckdb-1.4.4"
mkdir -p "$dep"
archive="$dep/library.zip"
digest=5e6d79f5fb86bbd4f24d59cee3bc38f113d1433761df35337e3c01c62eeafe26
if [[ ! -f "$archive" ]]; then
    /usr/bin/curl --fail --silent --show-error --location --retry 2 \
        'https://github.com/duckdb/duckdb/releases/download/v1.4.4/libduckdb-osx-universal.zip' \
        -o "$archive.$$"
    mv "$archive.$$" "$archive"
fi
printf '%s  %s\n' "$digest" "$archive" | /usr/bin/shasum -a 256 -c -
work="$DERIVED_FILE_DIR/Embeat"
contents="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
helpers="$contents/Helpers"
frameworks="$contents/Frameworks"
mkdir -p "$work" "$helpers" "$frameworks" "$contents/Resources"
/usr/bin/unzip -oq "$archive" duckdb.h libduckdb.dylib -d "$work"
echo 'module DuckLocal [system] { header "duckdb.h" link "duckdb" export * }' > "$work/module.modulemap"
binaries=()
libs=()
for arch in $ARCHS; do
    /usr/bin/xcrun lipo "$work/libduckdb.dylib" -thin "$arch" -output "$work/libduckdb-$arch.dylib"
    /usr/bin/xcrun swiftc -O -whole-module-optimization -swift-version 6 -j 1 \
        -sdk "$SDKROOT" -target "$arch-apple-macos$MACOSX_DEPLOYMENT_TARGET" \
        -Xcc -DACCELERATE_NEW_LAPACK -I "$work" -L "$work" \
        -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
        Sources/Spotify/{SoundArchive,PopularityIndex}.swift Tools/Embeat/*.swift -o "$work/helper-$arch"
    binaries+=("$work/helper-$arch")
    libs+=("$work/libduckdb-$arch.dylib")
done
/usr/bin/xcrun lipo -create "${binaries[@]}" -output "$helpers/cadence-embeat"
/usr/bin/xcrun lipo -create "${libs[@]}" -output "$frameworks/libduckdb.dylib"
cp Tools/Embeat/DuckDB-LICENSE "$contents/Resources/DuckDB-LICENSE"
# Match Xcode's ad hoc builds. Only a certificate can give both binaries a common Team ID.
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
sign=(--force --sign "$identity" --timestamp=none)
if [[ "$identity" != "-" ]]; then sign+=(--options runtime); fi
for item in "$frameworks/libduckdb.dylib" "$helpers/cadence-embeat"; do
    /usr/bin/codesign "${sign[@]}" "$item"
done
