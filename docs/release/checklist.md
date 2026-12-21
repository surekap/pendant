# Release checklist

Everything here that needs the paid Apple Developer team waits until that team is active and Xcode knows it.

## The problem with the iPhone app

An app built from source and signed with a free Personal Team (bundle ID `capital.sureka.pendant.phonetest`) has a signature that ends 7 days after signing.

A TestFlight build has a signature of the paid team. The paid team has a different team ID. iOS does not install an update when the team ID changes ("application-identifier does not match"). Thus a TestFlight build cannot replace the app that is on the iPhone now, with the same bundle ID or with a new one.

The data of the old app (unsent pages, pairing, link key) stays in the old app. The new app starts empty and needs one new pairing with the Pendant and one new link to the Mac.

The safe order:

1. Install the TestFlight app next to the old app. It uses a new bundle ID (`capital.sureka.pendant.phone`), so both apps can stay on the iPhone.
2. In the old app, make sure that it has no unsent pages (it sends them to the Mac).
3. Stop the old app, then pair the new app with the Pendant and link it to the Mac (scan the QR code on the Mac, by Screen Sharing).
4. Keep the old app until the Mac has all its pages. Do not delete it.

Do this before the old signature ends. After that time the old app does not start, and its unsent pages stay locked in it until a new signature from the same free team (which needs the iPhone at the Mac).

## What the owner of the Apple account must do (in this order)

1. Check that the membership is active: developer.apple.com/account shows "Apple Developer Program" (not only "Account").
2. Accept the Program License Agreement in App Store Connect (appstoreconnect.apple.com > Business). Free apps need no other agreement.
3. On the Mac, in Xcode > Settings > Accounts: select the account and click "Download Manual Profiles" or sign in again. The paid team must show without "(Personal Team)". (Screen Sharing over Tailscale works for this.)
4. Create the two app records in App Store Connect (Apps > + > New App), with the bundle IDs and texts in `store-listings.md`. An agent can do this in the browser when the owner is signed in.
5. For the DMG: create a "Developer ID Application" certificate (Xcode > Settings > Accounts > Manage Certificates > +). Then make an app-specific password (account.apple.com) and run `xcrun notarytool store-credentials pendant-notary` on the Mac. An agent must never type the password.

## What an agent may do after that

| Step | Needs | Yes from the owner |
|---|---|---|
| iPhone TestFlight upload (`scripts/testflight-ios.sh`) | items 1–4 | ask |
| Signed, notarized DMG (`scripts/make-dmg.sh`) | items 1, 3, 5 | no upload; ask before a GitHub Release |
| GitHub Release on github.com/surekap/pendant with the DMG | DMG | ask |
| Mac App Store build (sandbox changes, see `mac-sandbox.md`) | items 1–4 | ask before code changes and before upload |
| App Review submission (iPhone, Mac) | screenshots, final name, video | ask for each |
