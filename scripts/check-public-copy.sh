#!/usr/bin/env bash
set -euo pipefail

# check-public-copy.sh DIR: fails when a source tree for other people has a part of the direct access to the glasses, or of the
# special build that can change their owner. It stays private until the owner decides. Only this script may be there.

[[ -d "${1:-}" ]] || { echo "error: give the folder of the public copy." >&2; exit 2; }
DIR="$(cd "$1" && pwd -P)"
files="$(cd "$DIR" && find . \( -name .git -o -name .build \) -prune -o \
  \( -path './Sources/MetaGlasses*' -o -path './Tests/MetaGlasses*' -o -path './tools/glasses-test*' -o -path './docs/protocols/meta-glasses*' \
     -o -path './docs/superpowers*' -o -name 'GlassesAccess*.swift' -o -name 'GlassesHello*.swift' -o -name 'GlassesOwner*.swift' \
     -o -name 'GlassesSignIn*.swift' -o -name 'GlassesCopy*.swift' -o -name 'GlassesKeychain*.swift' -o -name 'glasses-settings.sh' \) -type f -print)"
status=0
texts="$(cd "$DIR" && grep -rlIiE --exclude-dir=.git --exclude-dir=.build --exclude=check-public-copy.sh \
  'MetaGlasses|GLASSES_SETUP|glasses-setup|GlassesSetup|HotspotConfiguration|\bFD5F\b|accounts\.meta\.com|graph\.meta\.com|facebook-hardware' .)" || status=$?
((status <= 1)) || { echo "error: the files could not be read." >&2; exit 2; }
if [[ -n "$files$texts" ]]; then
  [[ -z "$files" ]] || sed 's|^\./|file: |' <<<"$files"
  [[ -z "$texts" ]] || sed 's|^\./|text: |' <<<"$texts"
  echo "error: these parts must not be in the public copy." >&2
  exit 1
fi
echo "Nothing of the direct access to the glasses is in $DIR"
