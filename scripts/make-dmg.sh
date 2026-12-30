#!/usr/bin/env bash
set -euo pipefail

# Builds the downloadable Mac app: Developer ID signature, notarized and stapled, inside a signed,
# notarized and stapled disk image. Output: dist/Chinwaggle-<version>.dmg (the app inside keeps the name Pendant.app)
#
#   scripts/make-dmg.sh [--identity 'Developer ID Application: …'] [--notary-profile NAME] [--skip-notarize]
#   scripts/make-dmg.sh --adhoc-test    the same steps with the ad-hoc identity and no notarization: a test of the
#                                       bundle and the disk image without a certificate. Never give this file to anybody.
#
# One-time setup (the account holder does this, never a script):
#   1. A "Developer ID Application" certificate (G2) in the login keychain, made by the Account Holder on
#      developer.apple.com from a request file made in Keychain Access. Xcode's cloud-managed certificate does not
#      work here: its private key stays at Apple.
#   2. A notarytool profile in the keychain, from the team App Store Connect API key:
#        xcrun notarytool store-credentials pendant-notary --key <AuthKey .p8> --key-id <key ID> --issuer <issuer ID>
#
# The script never installs, starts or stops the app, and never touches /Applications.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Pendant"
PRODUCT="Chinwaggle"
ADHOC=0
NOTARY_PROFILE="${NOTARY_PROFILE:-pendant-notary}"
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
NOTARIZE=1

while (($#)); do
  case "$1" in
    --identity) SIGN_IDENTITY="${2:?missing identity}"; shift ;;
    --notary-profile) NOTARY_PROFILE="${2:?missing profile}"; shift ;;
    --skip-notarize) NOTARIZE=0 ;;
    --adhoc-test) ADHOC=1; NOTARIZE=0; SIGN_IDENTITY="-" ;;
    --help) sed -n '4,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

# The identity is found by its kind, so that no team ID has to be written here or printed.
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/{print $2; exit}')"
fi
[[ -n "$SIGN_IDENTITY" ]] || { echo "error: no Developer ID Application certificate in the keychain (see the setup above)." >&2; exit 1; }
# An "Apple Development" or "Apple Distribution" signature opens only on the Macs of the team: never put it in a download.
if (( ! ADHOC )) && [[ "$SIGN_IDENTITY" != "Developer ID Application:"* ]]; then
  echo "error: the identity must be a 'Developer ID Application' certificate (or use --adhoc-test)." >&2; exit 1
fi
if (( NOTARIZE )) && ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
  echo "error: the notarytool profile '$NOTARY_PROFILE' is missing or does not work (see the setup above)." >&2; exit 1
fi
if pgrep -fl "swift-build|xcodebuild" >/dev/null; then
  echo "error: another Swift or Xcode build is running. Wait until it ends." >&2; exit 1
fi

# 1. Build and sign the app with the hardened runtime. build-macos.sh does not install without --install.
"$ROOT/scripts/build-macos.sh" --release --identity "$SIGN_IDENTITY" --hardened
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="$DIST/$PRODUCT-$VERSION.dmg"
(( ! ADHOC )) || DMG="$DIST/$PRODUCT-$VERSION-adhoc-test.dmg"

# Notarization refuses a development entitlement, and the hardened runtime must be on for every binary in the bundle.
check_signatures() {
  # Read each output into a variable first: "grep -q" closes the pipe early, and with pipefail that counts as a failure.
  local file bad=0 kind info ents
  while IFS= read -r -d '' file; do
    kind="$(file -b "$file")"
    [[ "$kind" == *Mach-O* ]] || continue
    info="$(codesign -d --verbose=2 "$file" 2>&1 || true)"
    if [[ ! "$info" =~ flags=[^[:space:]]*runtime ]]; then echo "error: $file has no hardened runtime." >&2; bad=1; fi
    ents="$(codesign -d --entitlements - --xml "$file" 2>/dev/null || true)"
    if [[ "$ents" == *get-task-allow* ]]; then
      echo "error: $file has the development entitlement get-task-allow." >&2; bad=1
    fi
  done < <(find "$APP/Contents" -type f -print0)
  return "$bad"
}
check_signatures

notarize() {
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json > "$DIST/notary.json"
  local status id
  status="$(plutil -extract status raw "$DIST/notary.json")"
  id="$(plutil -extract id raw "$DIST/notary.json")"
  if [[ "$status" != "Accepted" ]]; then
    echo "error: notarization of $(basename "$1") ended with '$status'. Apple's log:" >&2
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
    return 1
  fi
}

# 2. Notarize and staple the app itself, so that a copy taken out of the disk image also opens offline.
if (( NOTARIZE )); then
  ditto -c -k --keepParent "$APP" "$DIST/$APP_NAME-notarize.zip"
  notarize "$DIST/$APP_NAME-notarize.zip"
  rm -f "$DIST/$APP_NAME-notarize.zip"
  xcrun stapler staple "$APP"
fi

# 3. The disk image: the app and a link to /Applications.
STAGE="$DIST/dmg-stage"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "$PRODUCT" -srcfolder "$STAGE" -ov -format UDZO -fs HFS+ "$DMG" >/dev/null
rm -rf "$STAGE"
if (( ADHOC )); then codesign --force --sign - "$DMG"; else codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"; fi

# 4. Notarize and staple the disk image.
if (( NOTARIZE )); then
  notarize "$DMG"
  xcrun stapler staple "$DMG"
fi

# 5. The checks Gatekeeper makes on a downloaded file.
codesign --verify --deep --strict "$APP"
codesign --verify "$DMG"
if (( NOTARIZE )); then
  xcrun stapler validate "$APP"
  xcrun stapler validate "$DMG"
  spctl -a -vv -t exec "$APP"
  spctl -a -vv -t open --context context:primary-signature "$DMG"
fi

shasum -a 256 "$DMG" | tee "$DMG.sha256"
echo "Built: $DMG"
