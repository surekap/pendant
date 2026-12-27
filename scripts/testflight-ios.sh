#!/usr/bin/env bash
set -euo pipefail

# Archives the iPhone app and uploads it to App Store Connect (TestFlight).
#
#   scripts/testflight-ios.sh [--bundle-id ID] [--build NUMBER] [--no-upload]
#                             [--key FILE.p8 --key-id ID --issuer ID --team ID]
#
# With --key it signs in with an App Store Connect API key (role Admin), and Xcode needs no account.
# It signs for the paid team that Xcode knows (never the free Personal Team) and prints no team ID.
# --no-upload stops after the export: the .ipa stays in .build/ios/testflight.
# Needs: an Apple account with a paid membership in Xcode > Settings > Accounts, the app record in
# App Store Connect, and scripts/build-opus-ios.sh run one time.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE_ID="capital.sureka.pendant.phonetest" # the ID of the app record; Apple locked it with the first upload
BUILD_NUMBER="$(date -u +%Y%m%d%H%M)"
UPLOAD=1
KEY="" KEY_ID="" ISSUER="" TEAM=""
while (($#)); do
  case "$1" in
    --bundle-id) BUNDLE_ID="${2:?}"; shift ;;
    --build) BUILD_NUMBER="${2:?}"; shift ;;
    --no-upload) UPLOAD=0 ;;
    --key) KEY="${2:?}"; shift ;;
    --key-id) KEY_ID="${2:?}"; shift ;;
    --issuer) ISSUER="${2:?}"; shift ;;
    --team) TEAM="${2:?}"; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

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
if pgrep -fl "swift-build|xcodebuild" >/dev/null; then echo "error: another Swift or Xcode build is running." >&2; exit 1; fi
[[ -f "$ROOT/.build/ios/COpus.xcframework/Info.plist" ]] || { echo "error: run scripts/build-opus-ios.sh first." >&2; exit 1; }

OUT="$ROOT/.build/ios/testflight"
ARCHIVE="$OUT/Pendant.xcarchive"
LOG="$OUT/archive.log"
rm -rf "$OUT"; mkdir -p "$OUT"
hide() { sed "s/$TEAM/<team>/g"; }

echo "Archiving $BUNDLE_ID, build $BUILD_NUMBER"
if ! PENDANT_IOS=1 xcodebuild -project "$ROOT/ios/Pendant.xcodeproj" -scheme Pendant -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$ROOT/.build/ios/phone-archive" \
    -onlyUsePackageVersionsFromResolvedFile -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} \
    -archivePath "$ARCHIVE" DEVELOPMENT_TEAM="$TEAM" PENDANT_BUNDLE_ID="$BUNDLE_ID" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" archive > "$LOG" 2>&1; then
  grep -E 'error:' "$LOG" | hide | sort -u | head -20 >&2; echo "error: archive failed ($LOG)" >&2; exit 1
fi
git -C "$ROOT" checkout -- Package.resolved ios/Pendant.xcodeproj/project.xcworkspace 2>/dev/null || true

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

if ! xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/export" \
    -exportOptionsPlist "$OUT/ExportOptions.plist" -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} > "$OUT/export.log" 2>&1; then
  grep -E 'error|Error' "$OUT/export.log" | hide | sort -u | head -20 >&2; echo "error: export or upload failed ($OUT/export.log)" >&2; exit 1
fi
rm -f "$OUT/ExportOptions.plist"
if ((UPLOAD)); then echo "Uploaded build $BUILD_NUMBER. Apple processes it in 5–30 minutes, then TestFlight shows it."
else echo "Exported: $OUT/export"; fi
