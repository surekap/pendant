#!/usr/bin/env bash
set -euo pipefail

# Writes the entitlements of the Mac app with the rights for the iCloud link.
#
#   cloud-rights.sh PROFILE.provisionprofile BUNDLE_ID CONTAINER KEYCHAIN_NAME BASE.entitlements OUT.entitlements
#
# It prints the keychain group on the last line, for Info.plist. It stops when the profile does not give all the rights:
# macOS does not start an app that claims more than its profile permits. The team ID comes from the profile and is never
# written into a file of the repository.

[[ $# -eq 6 ]] || { sed -n '4,10p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
PROFILE="$1" BUNDLE_ID="$2" CONTAINER="$3" KEYCHAIN_NAME="$4" BASE="$5" OUT="$6"
fail() { echo "error: $1" >&2; exit 1; }

plist="$(mktemp)"
trap 'rm -f "$plist"' EXIT
security cms -D -i "$PROFILE" -o "$plist" 2>/dev/null || fail "the profile cannot be read."
value() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null; }

team="$(value 'TeamIdentifier:0')" || fail "the profile has no team."
[[ "$(value 'Entitlements:com.apple.application-identifier')" == "$team.$BUNDLE_ID" ]] || fail "the profile is not for $BUNDLE_ID."
expires="$(date -j -f '%a %b %d %T %Z %Y' "$(value ExpirationDate)" +%s)" || fail "the end date of the profile cannot be read."
(( expires > $(date +%s) )) || fail "the profile has expired."
# macOS does not open the app after this day.
echo "The app opens until $(date -r "$expires" '+%d %B %Y'), the last day of the profile." >&2
(( expires > $(date +%s) + 90 * 86400 )) || echo "warning: this is soon. Make a new profile first (docs/RELEASING.md)." >&2
value 'Entitlements:com.apple.developer.icloud-container-identifiers' | grep -qxE "[[:space:]]*${CONTAINER//./\\.}" || fail "the profile does not permit the container $CONTAINER."
# Both apps must use the same iCloud, and TestFlight always uses Production.
value 'Entitlements:com.apple.developer.icloud-container-environment' | grep -qE '^[[:space:]]*Production$' || fail "the profile does not permit the Production iCloud."
push="$(value 'Entitlements:com.apple.developer.aps-environment')" || fail "the profile does not permit push notifications."
group="$team.$KEYCHAIN_NAME"
value 'Entitlements:keychain-access-groups' | grep -qxE "[[:space:]]*($team\.\*|${group//./\\.})" || fail "the profile does not permit the keychain group."

cp "$BASE" "$OUT"
add() { /usr/libexec/PlistBuddy -c "Add :$1 $2 ${3:-}" "$OUT" >/dev/null; }
add com.apple.application-identifier string "$team.$BUNDLE_ID"
add com.apple.developer.team-identifier string "$team"
add com.apple.developer.aps-environment string "$push"
add com.apple.developer.icloud-container-environment string Production
add com.apple.developer.icloud-container-identifiers array
add com.apple.developer.icloud-container-identifiers:0 string "$CONTAINER"
add com.apple.developer.icloud-services array
add com.apple.developer.icloud-services:0 string CloudKit
add keychain-access-groups array
add keychain-access-groups:0 string "$group"
echo "$group"
