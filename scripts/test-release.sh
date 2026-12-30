#!/usr/bin/env bash
# Synthetic builds only. The test operates in a disposable copy with no signing credentials.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fixture="$work/project"
lock=ios/Pendant.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
mkdir -p "$work/bin" "$fixture/scripts" "$fixture/Sources" "$fixture/.build/ios/COpus.xcframework" "$fixture/$(dirname "$lock")"
cp "$ROOT/scripts/testflight-ios.sh" "$fixture/scripts/"
cp "$ROOT/ios/cloud-settings.sh" "$fixture/ios/"
touch "$fixture/.build/ios/COpus.xcframework/Info.plist" "$fixture/Package.swift"
printf 'local edit\n' > "$fixture/Package.resolved"
printf 'workspace edit\n' > "$fixture/$lock"
export PATH="$work/bin:$PATH" TEST_OUTPUT="$work/destination" TEST_LOCK="$lock"
printf '#!/bin/bash\nexit 1\n' > "$work/bin/pgrep"
printf '#!/bin/bash\nexit 0\n' > "$work/bin/unzip"
cat > "$work/bin/xcodebuild" <<'MOCK'
#!/bin/bash
set -eu
if [[ "$1" == -version ]]; then echo "Xcode 26.4.1"; exit; fi
if [[ "$1" == -project ]]; then
  cd "$(dirname "$2")/.."
  case "$MODE" in
    fail) echo edit > Package.resolved; echo 'error: simulated failure'; exit 1 ;;
    lock) echo edit > "$TEST_LOCK" ;;
    success) echo change > ios/Pendant.xcodeproj/project.xcworkspace/edited ;;
  esac
else
  while [[ "$1" != -exportOptionsPlist ]]; do shift; done
  grep 'key>destination' "$2" > "$TEST_OUTPUT"
fi
MOCK
chmod +x "$work/bin/"*
run_archive() { "$fixture/scripts/testflight-ios.sh" --team FAKE "$@" > "$work/log" 2>&1; }
for mode in fail lock; do
  if MODE="$mode" run_archive; then echo "unexpected archive success"; exit 1; fi
  [[ ! -e "$TEST_OUTPUT" ]]
done
MODE=success run_archive
grep -q '>export<' "$TEST_OUTPUT"
MODE=success run_archive --upload
grep -q '>upload<' "$TEST_OUTPUT"
[[ "$(cat "$fixture/Package.resolved")" == "local edit" && "$(cat "$fixture/$lock")" == "workspace edit" ]]
[[ ! -e "$fixture/ios/Pendant.xcodeproj/project.xcworkspace/edited" ]]
echo "Passed archive isolation, lock drift, failure, local export and explicit upload"

source "$ROOT/scripts/whisper-build.sh"
MIN_MACOS=26.0
uname() { echo arm64; }
xcrun() { echo sdk1; }
cmake() { echo cmake; }
first="$(whisper_cache_key)"
uname() { echo x86_64; }
[[ "$first" != "$(whisper_cache_key)" ]]
uname() { echo arm64; }
xcrun() { echo sdk2; }
[[ "$first" != "$(whisper_cache_key)" ]]
xcrun() { echo sdk1; }
WHISPER_REVISION=other
[[ "$first" != "$(whisper_cache_key)" ]]
cache="$work/test-cache"
mkdir -p "$cache/source" "$cache/build/bin"
touch "$cache/source/LICENSE" "$cache/build/bin/libtest.dylib" "$cache/build/bin/whisper-cli"
chmod +x "$cache/build/bin/whisper-cli"
whisper_manifest "$cache" > "$work/good"
echo changed > "$cache/build/bin/libtest.dylib"
if whisper_manifest "$cache" | cmp -s "$work/good" -; then exit 1; fi
echo "Passed revision, architecture, SDK and artifact cache checks"

workflow="$ROOT/.github/workflows/ci.yml"
[[ "$(grep -Fc 'branches: [main, pendant]' "$workflow")" == 2 ]]
for required in Xcode_26.4.1 --disable-automatic-resolution test_server.py test_private.py test-install-app.sh test-release.sh 'build-app.sh simulator' "$lock"; do
  grep -Fq -- "$required" "$workflow"
done
grep -q '"Mac", "PhoneLinkRouter.swift"' "$ROOT/Package.swift"
[[ -f "$ROOT/Sources/PendantKit/Mac/DirectLinkRouter.swift" ]]
echo "Passed CI and platform directory checks"

# Use only fixture tools for the read-only preflight, including the SDK inventory.
cp "$ROOT/scripts/preflight.sh" "$fixture/scripts/"
printf '#!/bin/bash\necho 26.0\n' > "$work/bin/sw_vers"
printf '#!/bin/bash\nexit 0\n' > "$work/bin/pkg-config"
printf '#!/bin/bash\nexit 0\n' > "$work/bin/cmake"
cat > "$work/bin/xcrun" <<'MOCK'
#!/bin/bash
case "$*" in
  *devicetypes*) echo 'iPhone 17 (com.apple.CoreSimulator.SimDeviceType.iPhone-17)' ;;
  *runtimes*) echo "com.apple.CoreSimulator.SimRuntime.iOS-$RUNTIME-0" ;;
esac
MOCK
chmod +x "$work/bin/"*
RUNTIME=26 "$fixture/scripts/preflight.sh" --ios > "$work/preflight"
if RUNTIME=18 "$fixture/scripts/preflight.sh" --ios > "$work/preflight"; then exit 1; fi
grep -q 'Missing  iOS 26+' "$work/preflight"
echo "Passed preflight with supported and unsupported simulator versions"
