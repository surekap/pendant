#!/usr/bin/env bash
set -euo pipefail

# Check that PendantKit still builds for iOS: the device and the simulator. No signing, no account, no device.
# Run scripts/build-opus-ios.sh one time first. This script sets PENDANT_IOS itself. Do not export that variable in a
# shell: `swift test` and the Mac build there would then get the iOS package.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IOS="$ROOT/.build/ios"
RESOLVED="$ROOT/Package.resolved"
cd "$ROOT"

if [[ ! -f "$IOS/COpus.xcframework/Info.plist" ]]; then
  echo "error: $IOS/COpus.xcframework is missing. Run scripts/build-opus-ios.sh first." >&2
  exit 1
fi

before="$(shasum -a 256 "$RESOLVED")"

# Not only the exit code of a build counts. Package.resolved must stay the same, or the next Mac build can get other
# versions of its packages. Checked after a failed build too.
check_resolved() {
  [[ "$(shasum -a 256 "$RESOLVED")" == "$before" ]] && return 0
  echo "error: the iOS build changed Package.resolved. Look at 'git diff Package.resolved' and restore it." >&2
  return 1
}

build() {
  local destination="$1" log="$2"
  echo "Building PendantKit for $destination"
  # Without -onlyUsePackageVersionsFromResolvedFile, xcodebuild takes FluidAudio out of Package.resolved.
  if ! PENDANT_IOS=1 xcodebuild -scheme PendantKit -destination "$destination" -derivedDataPath "$IOS/derived" \
      -onlyUsePackageVersionsFromResolvedFile build >"$log" 2>&1; then
    grep -E '(^|[^|]) ?error:' "$log" | sort -u | head -20 >&2 || true
    echo "error: PendantKit does not build for $destination. The full log is $log" >&2
    check_resolved || true
    return 1
  fi
  check_resolved
}

build 'generic/platform=iOS' "$IOS/build-device.log"
build 'generic/platform=iOS Simulator' "$IOS/build-simulator.log"
echo "PendantKit builds for iOS and the iOS Simulator."
