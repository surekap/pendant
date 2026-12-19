#!/usr/bin/env bash
# Tests `install_app` from build-macos.sh in a temporary folder. It never touches /Applications.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
source "$ROOT/scripts/build-macos.sh"
set +e

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
check() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: expected '$3', got '$2'"; fail=1; fi; }
make_app() { mkdir -p "$1/Contents"; echo "$2" > "$1/Contents/version"; }
version() { cat "$1/Pendant.app/Contents/version" 2>/dev/null || echo "none"; }

verify_app() { [[ "$(cat "$1/Contents/version")" != "broken" ]]; }  # stands in for codesign

make_app "$work/new.app" "2"

mkdir "$work/fresh"
install_app "$work/new.app" "$work/fresh" Pendant 2>/dev/null
check "fresh install" "$(version "$work/fresh")" "2"

mkdir "$work/replace"; make_app "$work/replace/Pendant.app" "1"
install_app "$work/new.app" "$work/replace" Pendant 2>/dev/null
check "replaces the old app" "$(version "$work/replace")" "2"
check "leaves no temporary folders" "$(ls -A "$work/replace")" "Pendant.app"

mkdir "$work/badsig"; make_app "$work/badsig/Pendant.app" "1"; make_app "$work/broken.app" "broken"
install_app "$work/broken.app" "$work/badsig" Pendant 2>/dev/null
check "a failed signature check keeps the old app" "$(version "$work/badsig")" "1"
check "and leaves no temporary folders" "$(ls -A "$work/badsig")" "Pendant.app"

mkdir "$work/nocopy"; make_app "$work/nocopy/Pendant.app" "1"
install_app "$work/missing.app" "$work/nocopy" Pendant 2>/dev/null
check "a failed copy keeps the old app" "$(version "$work/nocopy")" "1"

# A leftover from an install that was cut short: the old app is under the temporary name and none is installed.
mkdir "$work/leftover"; make_app "$work/leftover/.Pendant.app.previous" "1"
install_app "$work/broken.app" "$work/leftover" Pendant 2>/dev/null
check "a leftover old app is put back before anything else" "$(version "$work/leftover")" "1"

mkdir "$work/leftover2"; make_app "$work/leftover2/.Pendant.app.previous" "1"
install_app "$work/new.app" "$work/leftover2" Pendant 2>/dev/null
check "and the install then goes on" "$(version "$work/leftover2")" "2"

# The old app cannot be put back (a file is in the way): the message says where it is, never "restored".
mkdir "$work/stuck"; make_app "$work/stuck/.Pendant.app.previous" "1"
mv() { return 1; }
message="$(install_app "$work/new.app" "$work/stuck" Pendant 2>&1)"
unset -f mv
case "$message" in *restored*) check "no false 'restored'" "said restored" "silent" ;; *) check "no false 'restored'" "ok" "ok" ;; esac
case "$message" in *".Pendant.app.previous"*) check "says where the old app is" "ok" "ok" ;; *) check "says where the old app is" "$message" "a path" ;; esac
check "the old app is still there" "$(cat "$work/stuck/.Pendant.app.previous/Contents/version")" "1"

exit "$fail"
