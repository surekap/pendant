#!/usr/bin/env bash
set -euo pipefail

# Build, sign, optionally notarize, and optionally package Pendant.
# Credentials are deliberately supplied through the keychain/arguments, never this file.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Pendant"
EXECUTABLE="LessLimitlessApp"
CLI="lesslimitless"
MCP="chinwaggle-mcp"
CONFIGURATION="release"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
VERSION="${VERSION:-}"
BUILD_NUMBER="${BUILD_NUMBER:-}"
MAKE_DMG=0
NOTARIZE=0
RUN_TESTS=0
SKIP_WHISPER=0
INSTALL=0
# The iCloud link needs a profile of Apple for this app. Without one, the app shows only Tailscale.
CLOUD_PROFILE="${CLOUD_PROFILE:-}"
CLOUD_CONTAINER="iCloud.capital.sureka.chinwaggle"
CLOUD_KEYCHAIN="capital.sureka.chinwaggle.link"
# whisper.cpp is built from source, not taken from Homebrew: Homebrew's build has no Core ML, which runs the encoder
# on the Neural Engine. The tag is what Homebrew shipped when this was written; change it here to update.
# libopus is built from the release tarball for the same reason as whisper.cpp below: Homebrew's build is made for the
# macOS of the build Mac, so on an older macOS the app would not start. Same version as Homebrew's, so the Swift
# binaries (linked against Homebrew's headers and library) find the same compatibility version.
OPUS_VERSION="1.6.1"
OPUS_SHA256="6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1"
HARDENED=0

usage() {
  cat <<'EOF'
Usage: scripts/build-macos.sh [options]

Options:
  --debug                 Build debug instead of release.
  --release               Build release (default).
  --identity IDENTITY     Developer ID Application signing identity. Default: ad-hoc (-).
  --version VERSION       Override CFBundleShortVersionString in the built bundle.
  --build BUILD           Override CFBundleVersion in the built bundle.
  --dmg                   Create dist/Pendant.dmg.
  --notarize              Submit the app/DMG with xcrun notarytool and staple it.
  --notary-profile NAME   notarytool keychain profile (or set NOTARY_PROFILE).
  --test                  Run swift test before building.
  --skip-whisper          Do not build and bundle whisper.cpp (faster local iteration).
  --hardened              Use the hardened runtime also with the ad-hoc identity (a test of the release signature
                          without a certificate). A Developer ID identity always uses it.
  --install               Copy dist/Pendant.app to /Applications/Pendant.app after the signature check.
                          Stops with an error if Pendant is running (checked before the build
                          and again before the copy). Installs after notarization. The copy gets a
                          temporary name and a signature check before it replaces the old app.
  --cloud-profile FILE    Give the app the rights for the iCloud link, from this provisioning profile. Needs a
                          signing identity that the profile has. Without it, the app offers only Tailscale.
  --help                  Show this help.

Environment:
  SIGN_IDENTITY, NOTARY_PROFILE, VERSION, BUILD_NUMBER, CLOUD_PROFILE.

Examples:
  ./scripts/build-macos.sh --debug
  ./scripts/build-macos.sh --identity 'Developer ID Application: Name (TEAMID)' --dmg
  ./scripts/build-macos.sh --identity 'Developer ID Application: Name (TEAMID)' \
      --notary-profile lesslimitless-notary --notarize --dmg
EOF
}

# Stops when the app is running. Called before the build starts and again before the copy, because the user
# can start the app in between (the build takes minutes).
refuse_if_running() {
  if pgrep -x "$EXECUTABLE" >/dev/null; then
    echo "error: $EXECUTABLE is running. Quit $APP_NAME and run the install again." >&2
    return 1
  fi
}

# The check on the copy before it replaces the installed app. A test may define its own.
verify_app() {
  codesign --verify --deep --strict "$1"
}

# install_app SOURCE.app DESTINATION_DIR NAME
# Copies to a temporary name next to the target, verifies the copy, and only then swaps it in. The old app is kept
# until the new one is in place, so a failed copy or a failed check never leaves the user without an app.
install_app() {
  local source="$1" directory="$2" name="$3"
  local final="$directory/$name.app" staged="$directory/.$name.app.installing" previous="$directory/.$name.app.previous"
  # An earlier install was cut short after it moved the old app aside. Put that app back first. If this is not
  # possible, stop and say where it is: the old app must not be deleted.
  if [[ -e "$previous" && ! -e "$final" ]]; then
    if mv "$previous" "$final"; then
      echo "Restored the installed app that an earlier install had moved aside." >&2
    else
      echo "error: an earlier install left the old app at $previous and it could not be moved back to $final." >&2
      return 1
    fi
  fi
  rm -rf "$staged" "$previous"
  if ! ditto "$source" "$staged"; then
    rm -rf "$staged"; echo "error: could not copy the app. The installed app was not changed." >&2; return 1
  fi
  if ! verify_app "$staged"; then
    rm -rf "$staged"; echo "error: the copy failed its signature check. The installed app was not changed." >&2; return 1
  fi
  if [[ -e "$final" ]] && ! mv "$final" "$previous"; then
    rm -rf "$staged"; echo "error: could not move the installed app aside. It was not changed." >&2; return 1
  fi
  if ! mv "$staged" "$final"; then
    rm -rf "$staged"
    if [[ ! -e "$previous" ]]; then
      echo "error: could not put the new app in place." >&2
    elif mv "$previous" "$final"; then
      echo "error: could not put the new app in place. The old app was restored." >&2
    else
      echo "error: could not put the new app in place, and the old app could not be moved back. It is at $previous." >&2
    fi
    return 1
  fi
  rm -rf "$previous"
}

# Sourced by a test: the functions above are defined, and nothing else runs.
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

while (($#)); do
  case "$1" in
    --debug) CONFIGURATION="debug" ;;
    --release) CONFIGURATION="release" ;;
    --identity) SIGN_IDENTITY="${2:?missing signing identity}"; shift ;;
    --version) VERSION="${2:?missing version}"; shift ;;
    --build) BUILD_NUMBER="${2:?missing build number}"; shift ;;
    --dmg) MAKE_DMG=1 ;;
    --notarize) NOTARIZE=1 ;;
    --notary-profile) NOTARY_PROFILE="${2:?missing profile}"; shift ;;
    --test) RUN_TESTS=1 ;;
    --skip-whisper) SKIP_WHISPER=1 ;;
    --hardened) HARDENED=1 ;;
    --install) INSTALL=1 ;;
    --cloud-profile) CLOUD_PROFILE="${2:?missing profile}"; shift ;;
    --help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

[[ "$(uname -s)" == "Darwin" ]] || { echo "This script must run on macOS." >&2; exit 1; }
command -v swift >/dev/null || { echo "Swift/Xcode Command Line Tools are required." >&2; exit 1; }
command -v pkg-config >/dev/null || { echo "pkg-config is required; install libopus with brew install opus." >&2; exit 1; }
command -v install_name_tool >/dev/null || { echo "Xcode Command Line Tools are required." >&2; exit 1; }
command -v codesign >/dev/null || { echo "codesign is required." >&2; exit 1; }
pkg-config --exists opus || { echo "libopus is required: brew install opus" >&2; exit 1; }
if (( ! SKIP_WHISPER )); then
  command -v cmake >/dev/null || { echo "cmake is required to build whisper.cpp: brew install cmake (or pass --skip-whisper)." >&2; exit 1; }
  command -v git >/dev/null || { echo "git is required to fetch whisper.cpp (or pass --skip-whisper)." >&2; exit 1; }
fi

if [[ -n "$CLOUD_PROFILE" ]]; then
  [[ -f "$CLOUD_PROFILE" ]] || { echo "error: the profile for the iCloud link was not found." >&2; exit 1; }
  # macOS ends an app at its start when it has these rights without a real signature.
  [[ "$SIGN_IDENTITY" != "-" ]] || { echo "error: --cloud-profile needs a signing identity." >&2; exit 1; }
fi

if (( NOTARIZE )); then
  [[ "$SIGN_IDENTITY" != "-" ]] || { echo "Notarization requires a Developer ID identity." >&2; exit 1; }
  [[ -n "$NOTARY_PROFILE" ]] || { echo "--notarize requires --notary-profile or NOTARY_PROFILE." >&2; exit 1; }
  command -v xcrun >/dev/null || { echo "xcrun is required for notarization." >&2; exit 1; }
fi

# Every file rewritten here is signed again below, so that one warning is noise. Errors still show and still fail.
install_name_tool() {
  { command install_name_tool "$@" 2>&1 1>&3 | { grep -v 'will invalidate the code signature' >&2 || true; }; } 3>&1
}

if (( INSTALL )); then refuse_if_running || exit 1; fi

cd "$ROOT"
if (( RUN_TESTS )); then swift test --disable-automatic-resolution -c "$CONFIGURATION"; fi
swift build --disable-automatic-resolution -c "$CONFIGURATION" --product "$EXECUTABLE"
swift build --disable-automatic-resolution -c "$CONFIGURATION" --product "$CLI"
swift build --disable-automatic-resolution -c "$CONFIGURATION" --product "$MCP"
BIN_DIR="$(swift build --disable-automatic-resolution -c "$CONFIGURATION" --show-bin-path)"

DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"
CONTENTS="$APP/Contents"
FRAMEWORKS="$CONTENTS/Frameworks"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources" "$FRAMEWORKS"
cp "$BIN_DIR/$EXECUTABLE" "$CONTENTS/MacOS/$EXECUTABLE"
cp "$BIN_DIR/$CLI" "$CONTENTS/MacOS/$CLI"
cp "$BIN_DIR/$MCP" "$CONTENTS/MacOS/$MCP"
cp "$ROOT/Resources/Info.plist" "$CONTENTS/Info.plist"
# Icon Composer bundle -> Assets.car (macOS 26 icon) plus a fallback AppIcon.icns.
xcrun actool "$ROOT/Resources/AppIcon.icon" --compile "$CONTENTS/Resources" \
  --platform macosx --minimum-deployment-target 26.0 --app-icon AppIcon \
  --output-partial-info-plist "$DIST/icon-partial.plist" >/dev/null
rm -f "$DIST/icon-partial.plist"
printf 'APPL????' > "$CONTENTS/PkgInfo"

if [[ -n "$VERSION" ]]; then /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$CONTENTS/Info.plist"; fi
if [[ -n "$BUILD_NUMBER" ]]; then /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$CONTENTS/Info.plist"; fi

# The lowest macOS the app is for. Every binary in the bundle is built for it and checked against it below.
MIN_MACOS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$CONTENTS/Info.plist")"
export MACOSX_DEPLOYMENT_TARGET="$MIN_MACOS"

OPUS_SRC="$ROOT/.build/opus-$OPUS_VERSION"
OPUS_PREFIX="$OPUS_SRC/install-macos$MIN_MACOS"
OPUS_DYLIB="$OPUS_PREFIX/lib/libopus.0.dylib"
if [[ ! -f "$OPUS_DYLIB" ]]; then
  rm -rf "$OPUS_SRC"
  mkdir -p "$OPUS_SRC"
  curl -fsSL "https://downloads.xiph.org/releases/opus/opus-$OPUS_VERSION.tar.gz" -o "$OPUS_SRC.tar.gz"
  echo "$OPUS_SHA256  $OPUS_SRC.tar.gz" | shasum -a 256 -c - >/dev/null \
    || { rm -f "$OPUS_SRC.tar.gz"; echo "error: the libopus download does not have the pinned SHA-256." >&2; exit 1; }
  tar -xzf "$OPUS_SRC.tar.gz" -C "$OPUS_SRC" --strip-components 1
  rm -f "$OPUS_SRC.tar.gz"
  ( cd "$OPUS_SRC" && ./configure --quiet --prefix="$OPUS_PREFIX" --disable-static --disable-doc --disable-extra-programs \
      CFLAGS="-O2 -mmacosx-version-min=$MIN_MACOS" >/dev/null && make -s -j "$(sysctl -n hw.ncpu)" >/dev/null && make -s install >/dev/null )
fi
[[ -f "$OPUS_DYLIB" ]] || { echo "Could not build libopus in $OPUS_SRC" >&2; exit 1; }
OPUS_NAME="$(basename "$OPUS_DYLIB")"
cp "$OPUS_DYLIB" "$FRAMEWORKS/$OPUS_NAME"

# Make the executable self-contained rather than referring to a Homebrew path.
for binary in "$EXECUTABLE" "$CLI" "$MCP"; do
  while IFS= read -r dependency; do
    [[ "$dependency" == *libopus* ]] || continue
    install_name_tool -change "$dependency" "@executable_path/../Frameworks/$OPUS_NAME" "$CONTENTS/MacOS/$binary"
  done < <(otool -L "$CONTENTS/MacOS/$binary" | awk 'NR > 1 {print $1}')
done
install_name_tool -id "@rpath/$OPUS_NAME" "$FRAMEWORKS/$OPUS_NAME"

SIGN_TARGETS=("$FRAMEWORKS/$OPUS_NAME" "$CONTENTS/MacOS/$CLI" "$CONTENTS/MacOS/$MCP")

if (( ! SKIP_WHISPER )); then
  RESOURCES="$CONTENTS/Resources"

  # whisper.cpp with Core ML. The fallback option lets it run on the GPU when a model has no Core ML encoder next to
  # it (without it, whisper-cli refuses to start). The checkout and build are kept in .build and reused.
  source "$ROOT/scripts/whisper-build.sh"
  prepare_whisper

  # whisper-cli and the libraries it loads (found by @rpath), copied as real files under the names it asks for.
  cp "$WHISPER_BUILD/bin/whisper-cli" "$RESOURCES/whisper-cli"
  WHISPER_DYLIBS=()
  for lib in "$WHISPER_BUILD"/bin/lib*.[0-9].dylib "$WHISPER_BUILD"/bin/libwhisper.coreml.dylib; do
    # The versioned files (libggml.0.26.0.dylib) are what the sonames (libggml.0.dylib) point to: only the sonames are copied.
    [[ -L "$lib" || "$lib" == *coreml.dylib ]] || continue
    cp -L "$lib" "$FRAMEWORKS/$(basename "$lib")"
    WHISPER_DYLIBS+=("$FRAMEWORKS/$(basename "$lib")")
  done
  (( ${#WHISPER_DYLIBS[@]} )) || { echo "error: no whisper.cpp libraries found in $WHISPER_BUILD/bin" >&2; exit 1; }

  # Their rpaths point into the build folder. Look next to the file (the libraries) or in Frameworks (the CLI) instead.
  fix_rpaths() {
    local file="$1" rpath="$2" old
    while IFS= read -r old; do install_name_tool -delete_rpath "$old" "$file"; done \
      < <(otool -l "$file" | awk '$1 == "cmd" { rpath = ($2 == "LC_RPATH") } rpath && $1 == "path" { print $2 }')
    install_name_tool -add_rpath "$rpath" "$file"
  }
  fix_rpaths "$RESOURCES/whisper-cli" "@executable_path/../Frameworks"
  for lib in "${WHISPER_DYLIBS[@]}"; do fix_rpaths "$lib" "@loader_path"; done

  # Fail the build rather than ship a bundle that only works on the machine it was built on: nothing may refer to
  # Homebrew or the build folder, and every @rpath library must be in Frameworks.
  for file in "$RESOURCES/whisper-cli" "${WHISPER_DYLIBS[@]}"; do
    if otool -l "$file" | awk '$1 == "cmd" { rpath = ($2 == "LC_RPATH") } rpath && $1 == "path" { print $2 }' | grep -vE '^(@executable_path/\.\./Frameworks|@loader_path)$'; then
      echo "error: $file has an rpath outside the bundle (listed above)." >&2; exit 1
    fi
    while IFS= read -r dep; do
      case "$dep" in
        /opt/homebrew/*|/usr/local/*|"$ROOT"/*|@@HOMEBREW*) echo "error: $file still references $dep." >&2; exit 1 ;;
        @rpath/*) [[ -e "$FRAMEWORKS/$(basename "$dep")" ]] || { echo "error: $file needs $dep, which is not bundled." >&2; exit 1; } ;;
      esac
    done < <(otool -L "$file" | awk 'NR > 1 {print $1}')
  done

  SIGN_TARGETS+=("${WHISPER_DYLIBS[@]}" "$RESOURCES/whisper-cli")
fi

# A bundle that says "macOS $MIN_MACOS" must not hold a binary that needs a newer macOS: dyld refuses to load it, and
# the app stops at launch. Checks every Mach-O file, the main executables too.
too_new=0
while IFS= read -r -d '' file; do
  file -b "$file" | grep -q 'Mach-O' || continue
  minos="$(vtool -show-build "$file" 2>/dev/null | awk '$1 == "minos" { print $2; exit }')"
  if [[ -z "$minos" ]]; then echo "error: $file has no minimum macOS." >&2; too_new=1; continue; fi
  if [[ "$(printf '%s\n%s\n' "$minos" "$MIN_MACOS" | sort -V | tail -1)" != "$MIN_MACOS" ]]; then
    echo "error: $file needs macOS $minos, but the app says macOS $MIN_MACOS." >&2; too_new=1
  fi
done < <(find "$CONTENTS" -type f -print0)
(( ! too_new )) || exit 1

# The licence texts of the code in the bundle. MIT, BSD and Apache-2.0 ask for them in a binary distribution.
LICENSES="$CONTENTS/Resources/Licenses"
mkdir -p "$LICENSES"
cp "$ROOT/LICENSE" "$LICENSES/Chinwaggle-LICENSE.txt"
cp "$OPUS_SRC/COPYING" "$LICENSES/libopus-COPYING.txt"
# Every package in Package.resolved. A checkout folder has the name of the repository, which the identity matches.
while IFS= read -r identity; do
  checkout="$(find "$ROOT/.build/checkouts" -maxdepth 1 -iname "$identity" -print -quit)"
  license="$(find "${checkout:-/nonexistent}" -maxdepth 1 -iname 'LICENSE*' -print -quit 2>/dev/null || true)"
  [[ -n "$license" ]] || { echo "error: no licence file for the package $identity in .build/checkouts." >&2; exit 1; }
  cp "$license" "$LICENSES/$identity-LICENSE.txt"
done < <(grep -o '"identity" *: *"[^"]*"' "$ROOT/Package.resolved" | sed 's/.*"\([^"]*\)"$/\1/')
if (( ! SKIP_WHISPER )); then cp "$WHISPER_SRC/LICENSE" "$LICENSES/whisper.cpp-LICENSE.txt"; fi

ENTITLEMENTS="$ROOT/Resources/LessLimitless.entitlements"
if [[ -n "$CLOUD_PROFILE" ]]; then
  ENTITLEMENTS="$DIST/cloud.entitlements"
  bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$CONTENTS/Info.plist")"
  cloud_group="$("$ROOT/scripts/cloud-rights.sh" "$CLOUD_PROFILE" "$bundle_id" "$CLOUD_CONTAINER" "$CLOUD_KEYCHAIN" "$ROOT/Resources/LessLimitless.entitlements" "$ENTITLEMENTS")"
  cp "$CLOUD_PROFILE" "$CONTENTS/embedded.provisionprofile"
  /usr/libexec/PlistBuddy -c "Add :PendantCloudContainer string $CLOUD_CONTAINER" -c "Add :PendantCloudKeychainGroup string $cloud_group" "$CONTENTS/Info.plist"
fi

if [[ "$SIGN_IDENTITY" == "-" ]] && (( HARDENED )); then
  for target in "${SIGN_TARGETS[@]}"; do codesign --force --options runtime --preserve-metadata=entitlements --sign - "$target"; done
  codesign --force --options runtime --entitlements "$ENTITLEMENTS" --sign - "$APP"
elif [[ "$SIGN_IDENTITY" == "-" ]]; then
  for target in "${SIGN_TARGETS[@]}"; do codesign --force --preserve-metadata=entitlements --sign - "$target"; done
  codesign --force --entitlements "$ENTITLEMENTS" --sign - "$APP"
else
  for target in "${SIGN_TARGETS[@]}"; do codesign --force --options runtime --timestamp --preserve-metadata=entitlements --sign "$SIGN_IDENTITY" "$target"; done
  codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" "$APP"
fi
codesign --verify --deep --strict --verbose=2 "$APP"

OUTPUT="$APP"
if (( MAKE_DMG )); then
  DMG="$DIST/Pendant.dmg"
  STAGE="$DIST/dmg-stage"
  rm -rf "$STAGE" "$DMG"
  mkdir -p "$STAGE"
  cp -R "$APP" "$STAGE/"
  ln -s /Applications "$STAGE/Applications"
  hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
  rm -rf "$STAGE"
  # Gatekeeper checks the disk image's own signature when it is opened, not just the app inside.
  if [[ "$SIGN_IDENTITY" != "-" ]]; then
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
    codesign --verify --verbose=2 "$DMG"
  fi
  OUTPUT="$DMG"
fi

if (( NOTARIZE )); then
  xcrun notarytool submit "$OUTPUT" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$OUTPUT"
  xcrun stapler validate "$OUTPUT"
fi

# After notarization, so that a failed notarization never replaces the installed app.
if (( INSTALL )); then
  refuse_if_running || exit 1
  install_app "$APP" /Applications "$APP_NAME" || exit 1
  echo "Installed: /Applications/$APP_NAME.app"
fi

printf '\nBuilt: %s\n' "$OUTPUT"
printf 'Signing identity: %s\n' "$SIGN_IDENTITY"
