#!/usr/bin/env bash
set -euo pipefail

# Archives the iPhone app and optionally uploads it to App Store Connect (TestFlight).
#
#   scripts/testflight-ios.sh [--icloud] [--bundle-id ID] [--build NUMBER] [--upload]
#                             [--key FILE.p8 --key-id ID --issuer ID --team ID]
#
# With --key it signs in with an App Store Connect API key (role Admin), and Xcode needs no account.
# It signs for the paid team that Xcode knows (never the free Personal Team) and prints no team ID.
# --icloud adds the iCloud link. Its container must be selected for the App ID, and its record type must be in Production.
# Without it, the app offers only Tailscale. The script checks the archive for this before the upload.
# Export first (the default). it also checks the exported app, which has the final signature.
# Only --upload sends the build. Exports stay in a new folder under .build/ios/testflight.
# Needs: an Apple account with a paid membership in Xcode > Settings > Accounts, the app record in
# App Store Connect, and scripts/build-opus-ios.sh run one time.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE_ID="capital.sureka.pendant.phonetest" # the ID of the app record; Apple locked it with the first upload
BUILD_NUMBER="$(date -u +%Y%m%d%H%M)"
UPLOAD=0
CLOUD=no
source "$ROOT/ios/cloud-settings.sh"
KEY="" KEY_ID="" ISSUER="" TEAM=""
while (($#)); do
  case "$1" in
    --bundle-id) BUNDLE_ID="${2:?}"; shift ;;
    --build) BUILD_NUMBER="${2:?}"; shift ;;
    --upload) UPLOAD=1 ;;
    --no-upload) UPLOAD=0 ;;
    --icloud) CLOUD=yes ;;
    --key) KEY="${2:?}"; shift ;;
    --key-id) KEY_ID="${2:?}"; shift ;;
    --issuer) ISSUER="${2:?}"; shift ;;
    --team) TEAM="${2:?}"; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

SETTINGS=()
if [[ "$CLOUD" == yes ]]; then SETTINGS=("${CLOUD_SETTINGS[@]}"); fi

AUTH=()
if [[ -n "$KEY" ]]; then
  [[ -f "$KEY" && -n "$KEY_ID" && -n "$ISSUER" && -n "$TEAM" ]] || { echo "error: --key needs an existing file, --key-id, --issuer and --team." >&2; exit 2; }
  KEY="$(cd "$(dirname "$KEY")" && pwd)/$(basename "$KEY")" # xcodebuild wants the full path
  AUTH=(-authenticationKeyPath "$KEY" -authenticationKeyID "$KEY_ID" -authenticationKeyIssuerID "$ISSUER")
fi

[[ -n "$TEAM" ]] || TEAM="$(defaults export com.apple.dt.Xcode - | python3 -I -c '
import plistlib, sys
d = plistlib.loads(sys.stdin.buffer.read()).get("IDEProvisioningTeamByIdentifier", {})
ids = sorted({t["teamID"] for teams in d.values() for t in teams if not t.get("isFreeProvisioningTeam")})
print(ids[0] if len(ids) == 1 else "")')"
[[ -n "$TEAM" ]] || { echo "error: Xcode knows no paid team, or more than one. Is the membership active and the account refreshed in Xcode?" >&2; exit 1; }
if pgrep -x 'swift-build|swift-test|xcodebuild' >/dev/null; then echo "error: another Swift or Xcode build is running." >&2; exit 1; fi
[[ -f "$ROOT/.build/ios/COpus.xcframework/Info.plist" ]] || { echo "error: run scripts/build-opus-ios.sh first." >&2; exit 1; }

mkdir -p "$ROOT/.build/ios/testflight"
OUT="$(mktemp -d "$ROOT/.build/ios/testflight/run.XXXXXXXX")"
# Xcode may rewrite the project's workspace or either dependency lock even on failure.
# Resolve the local package and framework entirely inside this disposable copy.
STAGE="$(mktemp -d "$OUT/source.XXXXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/.build/ios"
cp -R "$ROOT/Sources" "$ROOT/Package.swift" "$ROOT/Package.resolved" "$ROOT/ios" "$STAGE/"
cp -R "$ROOT/.build/ios/COpus.xcframework" "$STAGE/.build/ios/"
cd "$STAGE"
ARCHIVE="$OUT/Pendant.xcarchive"
LOG="$OUT/archive.log"
hide() { sed "s/$TEAM/<team>/g"; }

echo "Archiving $BUNDLE_ID, build $BUILD_NUMBER, iCloud: $CLOUD"
if ! PENDANT_IOS=1 xcodebuild -project "$STAGE/ios/Pendant.xcodeproj" -scheme Pendant -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$STAGE/derived" \
    -onlyUsePackageVersionsFromResolvedFile -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} \
    -archivePath "$ARCHIVE" DEVELOPMENT_TEAM="$TEAM" PENDANT_BUNDLE_ID="$BUNDLE_ID" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" ${SETTINGS[@]+"${SETTINGS[@]}"} archive > "$LOG" 2>&1; then
  grep -E 'error:' "$LOG" | hide | sort -u | head -20 >&2; echo "error: archive failed ($LOG)" >&2; exit 1
fi
for lock in Package.resolved ios/Pendant.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved; do
  cmp -s "$ROOT/$lock" "$STAGE/$lock" || { echo "error: $lock changed during archive. Export stopped." >&2; exit 1; }
done
check_cloud "$ARCHIVE/Products/Applications/Pendant.app" "$CLOUD"

cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$( ((UPLOAD)) && echo upload || echo export )</string>
  <key>teamID</key><string>$TEAM</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>testFlightInternalTestingOnly</key><true/>
</dict></plist>
EOF
if [[ "$CLOUD" == yes ]]; then
  /usr/libexec/PlistBuddy -c 'Add :iCloudContainerEnvironment string Production' "$OUT/ExportOptions.plist"
fi

if ! xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/export" \
    -exportOptionsPlist "$OUT/ExportOptions.plist" -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} > "$OUT/export.log" 2>&1; then
  grep -E 'error|Error' "$OUT/export.log" | hide | sort -u | head -20 >&2; echo "error: export or upload failed ($OUT/export.log)" >&2; exit 1
fi
rm -f "$OUT/ExportOptions.plist"
if ((UPLOAD)); then echo "Uploaded build $BUILD_NUMBER. Apple processes it in 5–30 minutes, then TestFlight shows it."
else
  # The export signs the app again, so look at the result too.
  mkdir "$OUT/look"; unzip -q "$OUT/export/Pendant.ipa" -d "$OUT/look"
  check_cloud "$OUT/look/Payload/Pendant.app" "$CLOUD"
  if [[ "$CLOUD" == yes ]]; then
    RIGHTS="$(codesign -d --entitlements - --xml "$OUT/look/Payload/Pendant.app" 2>/dev/null | plutil -convert xml1 -o - -- -)"
    for right in com.apple.developer.icloud-container-environment:Production aps-environment:production; do
      [[ "$(/usr/libexec/PlistBuddy -c "Print :${right%%:*}" /dev/stdin <<< "$RIGHTS" 2>/dev/null)" == "${right#*:}" ]] ||
        { echo "error: the exported app has not $right." >&2; exit 1; }
    done
  fi
  echo "Exported: $OUT/export"
fi
