#!/usr/bin/env bash
set -euo pipefail

# Builds the iPhone app.
#
#   build-app.sh simulator                            builds for the simulator and runs the tests there
#   build-app.sh device <team ID> [xcodebuild args]   builds the Release app for an iPhone, signed for that team
#   build-app.sh check                                builds the Release app for an iPhone without a signature
#
# Another bundle ID: build-app.sh device <team ID> PENDANT_BUNDLE_ID=<ID>
# With the iCloud link: build-app.sh device <team ID> --icloud [xcodebuild args]
#   The App ID needs the rights for iCloud and push. Without this, the app offers only Tailscale.
# Run scripts/build-opus-ios.sh one time first. The team ID is only an argument: do not write it into a file here.
# The script sets PENDANT_IOS itself. Do not export it in a shell (see Package.swift).

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
PROJECT="$HERE/Pendant.xcodeproj"
DERIVED="$ROOT/.build/ios/phone"
LOG="$ROOT/.build/ios/phone.log"
RESOLVED=("$ROOT/Package.resolved" "$PROJECT/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")

usage() { sed -n '4,14p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

if [[ ! -f "$ROOT/.build/ios/COpus.xcframework/Info.plist" ]]; then
  echo "error: COpus.xcframework is missing. Run scripts/build-opus-ios.sh first." >&2
  exit 1
fi

before="$(shasum -a 256 "${RESOLVED[@]}")"
check_resolved() {
  [[ "$(shasum -a 256 "${RESOLVED[@]}")" == "$before" ]] && return 0
  echo "error: the build changed a Package.resolved. Look at 'git diff' and restore it." >&2
  return 1
}

build() {
  local configuration="$1"
  shift
  # Without -onlyUsePackageVersionsFromResolvedFile, xcodebuild may pick newer packages.
  if ! PENDANT_IOS=1 xcodebuild -project "$PROJECT" -scheme Pendant -configuration "$configuration" \
      -derivedDataPath "$DERIVED" -onlyUsePackageVersionsFromResolvedFile "$@" >"$LOG" 2>&1; then
    grep -E '^(/[^ ]*|xcodebuild|error): ?error:|^(xcodebuild|/[^ ]+): error:|^error:|Test Case .* failed' "$LOG" | sort -u | head -30 >&2 || true
    echo "error: the build or a test failed. The full log is $LOG" >&2
    check_resolved || true
    return 1
  fi
  check_resolved
}

case "${1:-}" in
  simulator)
    [[ $# -eq 1 ]] || usage
    # A simulator of its own, so that no other app or test is disturbed. It is removed at the end.
    type="$(xcrun simctl list devicetypes | sed -n 's/.*(\(com\.apple\.CoreSimulator\.SimDeviceType\.iPhone-17\)).*/\1/p' | head -1)"
    runtime="$(xcrun simctl list runtimes available | grep -Eo 'com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9]+-[0-9]+$' | sort -t- -k2,2n -k3,3n | tail -1)"
    [[ -n "$type" && -n "$runtime" ]] || { echo "error: no iPhone 17 simulator or iOS runtime was found." >&2; exit 1; }
    device="$(xcrun simctl create 'Pendant App Test' "$type" "$runtime")"
    trap 'xcrun simctl shutdown "$device" >/dev/null 2>&1 || true; xcrun simctl delete "$device" || true' EXIT
    echo "Building and testing in the simulator"
    build Debug -destination "id=$device" test
    grep -E 'Executed [0-9]+ tests' "$LOG" | tail -1
    echo "App: $DERIVED/Build/Products/Debug-iphonesimulator/Pendant.app"
    ;;
  device)
    [[ $# -ge 2 && "$2" =~ ^[A-Z0-9]{10}$ ]] || usage
    team="$2"
    shift 2
    if [[ "${1:-}" == --icloud ]]; then
      shift
      source "$HERE/cloud-settings.sh"
      set -- "${CLOUD_SETTINGS[@]}" "$@"
    fi
    echo "Building the Release app for an iPhone"
    build Release -destination 'generic/platform=iOS' DEVELOPMENT_TEAM="$team" "$@" build
    echo "App: $DERIVED/Build/Products/Release-iphoneos/Pendant.app"
    ;;
  check)
    [[ $# -eq 1 ]] || usage
    echo "Building the Release app for an iPhone, without a signature"
    build Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
    echo "App: $DERIVED/Build/Products/Release-iphoneos/Pendant.app (not signed)"
    ;;
  *) usage ;;
esac
