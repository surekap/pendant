#!/usr/bin/env bash
set -euo pipefail

# Build libopus for iOS as .build/ios/COpus.xcframework, which Package.swift uses when PENDANT_IOS=1.
# The Mac build does not use this: it takes libopus from Homebrew through pkg-config.
# The script deletes nothing. It works in a new temporary folder, and an older xcframework is moved there.

VERSION="1.6.1"
URL="https://ftp.osuosl.org/pub/xiph/releases/opus/opus-$VERSION.tar.gz"
SHA256="6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1"
DEPLOYMENT_TARGET="26.0"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="$ROOT/.build/ios/COpus.xcframework"

[[ "$(uname -s)" == "Darwin" ]] || { echo "This script must run on macOS." >&2; exit 1; }
command -v cmake >/dev/null || { echo "cmake is required: brew install cmake" >&2; exit 1; }
for sdk in iphoneos iphonesimulator; do
  xcrun --sdk "$sdk" --show-sdk-path >/dev/null || { echo "The $sdk SDK is required: install Xcode with iOS support." >&2; exit 1; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/pendant-opus.XXXXXXXX")"
WORK="$(cd "$WORK" && pwd)" # TMPDIR ends in a slash: take the second one out, so that the path matches below
echo "Working in $WORK"

ARCHIVE="$WORK/opus-$VERSION.tar.gz"
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --output "$ARCHIVE" "$URL"
ACTUAL="$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
if [[ "$ACTUAL" != "$SHA256" ]]; then
  echo "error: the SHA-256 of $URL is $ACTUAL, not $SHA256. Nothing was unpacked." >&2
  exit 1
fi

mkdir "$WORK/source"
tar -xzf "$ARCHIVE" -C "$WORK/source" --strip-components 1

# libopus keeps its safety checks in a release build, and these hold the path of each source file. The prefix map
# replaces the path of the temporary folder.
for sdk in iphoneos iphonesimulator; do
  cmake -S "$WORK/source" -B "$WORK/$sdk" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sdk" -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS="-ffile-prefix-map=$WORK/source=opus-$VERSION" \
    -DBUILD_SHARED_LIBS=OFF -DOPUS_BUILD_TESTING=OFF -DOPUS_BUILD_PROGRAMS=OFF >/dev/null
  cmake --build "$WORK/$sdk" --target opus -j "$(sysctl -n hw.ncpu)"
done

HEADERS="$WORK/include"
mkdir "$HEADERS"
cp "$WORK"/source/include/{opus,opus_defines,opus_types}.h "$HEADERS/"
cat > "$HEADERS/module.modulemap" <<'EOF'
module COpus [system] {
  header "opus.h"
  export *
}
EOF

xcodebuild -create-xcframework \
  -library "$WORK/iphoneos/libopus.a" -headers "$HEADERS" \
  -library "$WORK/iphonesimulator/libopus.a" -headers "$HEADERS" \
  -output "$WORK/COpus.xcframework"

# The old xcframework stays in place until the new one is complete.
mkdir -p "$(dirname "$OUTPUT")"
if [[ -e "$OUTPUT" ]]; then mv "$OUTPUT" "$WORK/previous.xcframework"; fi
if ! mv "$WORK/COpus.xcframework" "$OUTPUT"; then
  echo "error: could not put the new xcframework in place. An older one, if any, is at $WORK/previous.xcframework." >&2
  exit 1
fi

echo "Built: $OUTPUT"
echo "The temporary folder $WORK is not needed any more. macOS removes it in time."
