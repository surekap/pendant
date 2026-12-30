# Release checklist

Everything here that needs the paid Apple Developer team waits until that team is active and Xcode knows it.

## The iPhone app and its bundle ID

The app record in App Store Connect uses the bundle ID `capital.sureka.pendant.phonetest`. The first iPhone app, signed with a free Personal Team, had the same bundle ID. Apple locks the bundle ID after the first upload.

When Apple approved the membership (22 December 2026), the free team became the paid team and kept its team ID. Thus a TestFlight build has the same bundle ID and the same team ID as the old app. iOS can install it as an update.

An update keeps the data of the app: unsent pages, pairing and the link to the Mac. This was tested on 27 December 2026. If the key for the Mac is lost, scan the QR code on the Mac again.

The safe order:

1. Open the old app. Wait until it has sent its pages to the Mac.
2. Install the TestFlight build. Do not delete the old app first, because that erases its data.
3. Open the new build. Make sure that it shows the Pendant and the Mac.

An app signed with a free Personal Team stops 7 days after signing. Install the update before that time.

## What the owner of the Apple account must do (in this order)

1. Check that the membership is active: developer.apple.com/account shows "Apple Developer Program" (not only "Account").
2. Accept the Program License Agreement in App Store Connect (appstoreconnect.apple.com > Business). Free apps need no other agreement.
3. On the Mac, in Xcode > Settings > Accounts: select the account and click "Download Manual Profiles" or sign in again. The paid team must show without "(Personal Team)". (Screen Sharing over Tailscale works for this.) As an alternative, make an App Store Connect API key (role Admin) and use `scripts/testflight-ios.sh --key`. Then Xcode needs no account. Keep the key file out of git.
4. Create the two app records in App Store Connect (Apps > + > New App), with the bundle IDs and texts in `store-listings.md`. An agent can do this in the browser when the owner is signed in.
5. For the DMG: the Account Holder makes a "Developer ID Application" certificate (G2) on the developer website, with a request file made in Keychain Access on the build Mac. Then `notarytool` gets the team API key. An agent never types a password.

## What an agent may do after that

| Step | Needs | Yes from the owner |
|---|---|---|
| iPhone TestFlight upload (`scripts/testflight-ios.sh --upload`, omit the flag to export locally) | items 1–4 | ask |
| Signed, notarized DMG (`scripts/make-dmg.sh`) | items 1, 3, 5 | no upload; ask before a GitHub Release |
| GitHub Release on github.com/surekap/pendant with the DMG | DMG | ask |
| Mac App Store build (sandbox changes, see `mac-sandbox.md`) | items 1–4 | ask before code changes and before upload |
| App Review submission (iPhone, Mac) | screenshots, final name, video | ask for each |
