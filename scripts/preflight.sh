#!/usr/bin/env bash
# Report local capabilities without installing, signing, pairing or contacting an account.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
failed=0
check() {
  local label="$1"
  shift
  if "$@" >/dev/null 2>&1; then echo "OK       $label"
  else echo "Missing  $label"; failed=1; fi
}
version_at_least() { awk -v v="$1" -v major="$2" -v minor="$3" 'BEGIN {split(v,a,"."); exit !(a[1]+0>major || (a[1]+0==major && a[2]+0>=minor))}'; }
check "macOS 26+" version_at_least "$(sw_vers -productVersion 2>/dev/null || true)" 26 0
check "Xcode 26.4+" version_at_least "$(xcodebuild -version 2>/dev/null | awk '/^Xcode / {print $2}')" 26 4
check "Mac SDK" xcrun --sdk macosx --show-sdk-path
check "CMake" command -v cmake
check "pkg-config and libopus" pkg-config --exists opus
if [[ "$#" -gt 0 ]]; then
  [[ "$*" == --ios ]] || { echo "Usage: scripts/preflight.sh [--ios]" >&2; exit 2; }
  check "iOS SDK" xcrun --sdk iphoneos --show-sdk-path
  check "Opus framework (scripts/build-opus-ios.sh)" test -f "$ROOT/.build/ios/COpus.xcframework/Info.plist"
  check "iPhone 17 simulator device type" grep -q 'SimDeviceType.iPhone-17)' <<< "$(xcrun simctl list devicetypes 2>/dev/null || true)"
  check "iOS 26+ simulator runtime" grep -Eq 'SimRuntime.iOS-(2[6-9]|[3-9][0-9])-' <<< "$(xcrun simctl list runtimes available 2>/dev/null || true)"
fi
for file in "$ROOT/ios/Cloud.entitlements" "$ROOT/scripts/cloud-rights.sh"; do
  if [[ -f "$file" ]] && grep -q 'icloud-container-identifiers' "$file"; then echo "Optional iCloud configuration found in $(basename "$file")"; fi
done
echo "iCloud also needs signed entitlements and an eligible account. This check does not inspect accounts."
exit "$failed"
