# The build settings for an iPhone app with the iCloud link. Used by build-app.sh and scripts/testflight-ios.sh.
# Without them, the app has no rights for iCloud and shows only Tailscale.
CLOUD_CONTAINER="iCloud.capital.sureka.chinwaggle"
CLOUD_SETTINGS=(PENDANT_ENTITLEMENTS=Cloud.entitlements "PENDANT_CLOUD_CONTAINER=$CLOUD_CONTAINER"
  'PENDANT_CLOUD_KEYCHAIN_GROUP=$(AppIdentifierPrefix)capital.sureka.chinwaggle.link')

# check_cloud APP yes|no: the signature and Info.plist must both have the container, or both not.
check_cloud() {
  local signed=no named=no
  if codesign -d --entitlements - --xml "$1" 2>/dev/null | grep -qF "<string>$CLOUD_CONTAINER</string>"; then signed=yes; fi
  if [[ "$(/usr/libexec/PlistBuddy -c 'Print :PendantCloudContainer' "$1/Info.plist" 2>/dev/null)" == "$CLOUD_CONTAINER" ]]; then named=yes; fi
  [[ "$signed" == "$2" && "$named" == "$2" ]] && return 0
  echo "error: iCloud in this build: signature $signed, Info.plist $named, wanted $2." >&2
  return 1
}
