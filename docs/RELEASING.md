# Releases: what to download, and how to make a release

This file is for people and for AI agents. Follow it every time.

## What to download (install)

- **Use the latest GitHub Release, nothing else.** It is at https://github.com/surekap/pendant/releases/latest. Its tag has the form `vX.Y.Z`, for example `v0.3.0`.
- Get the tag name, then clone that tag:

  ```sh
  TAG="$(gh release view -R surekap/pendant --json tagName -q .tagName)"   # or read it on the releases page
  git clone --depth 1 --branch "$TAG" https://github.com/surekap/pendant.git
  ```

- Then follow "Install with an AI agent" in the README of that tag.
- **Do not use these:**
  - The branch `main`. It is the original Less Limitless app, not Chinwaggle.
  - Other branches, for example `recorder-adapters`. They are work in progress and not tested on real devices.
  - Build files or `.app` files from anywhere other than the assets of a release.
- **Is there a download file?** Only if the release lists a `.dmg` asset. A DMG is attached only when it is signed with a Developer ID certificate, notarized and stapled. Until then, every release is a source release: you build the apps on your own Mac, as the README says.
- The iPhone app has no download file. You build it and sign it with your own Apple account (see the README). When a TestFlight or App Store link exists, the release notes and the website give it.

## Names

The product is **Chinwaggle** (website https://chinwaggle.com). Some technical names stay "Pendant" or "LessLimitless" until a later release changes them. The table "Names: read this first" at the top of the README lists them. Use those names exactly.

## Versions

- One version number for the Mac app and the iPhone app: `CFBundleShortVersionString` in `Resources/Info.plist` and `MARKETING_VERSION` in `ios/Pendant.xcodeproj`.
- Raise `CFBundleVersion` (Mac) with each release. Raise `CURRENT_PROJECT_VERSION` (iPhone) with each TestFlight upload.
- Chinwaggle continues the numbers of Less Limitless 0.2.6, the version it was forked from. The first Chinwaggle release is `v0.3.0`.
- Use semantic versions: a change in the wire contract between the iPhone and the Mac, or in the library format, raises the minor number.

## How to make a release (maintainers and agents)

Ask the owner before each step that is public: the push, the tag, the release and each upload.

1. **Work is merged.** Only the branch `pendant` is released. A feature branch is merged into it first, after its review and its tests.
2. **Tests pass.** `swift test` passes on the Mac. The iPhone app builds (`ios/build-app.sh check`). CI on GitHub is green for the commit.
3. **Versions are set** as described above, in the same commit or just before it.
4. **No private data.** The commit has no recordings, transcripts, keys, team IDs, personal names or private notes. The `.superpowers` folder never goes into git.
   - Run `scripts/check-public-copy.sh <folder of the public copy>`. It must find nothing.
5. **The README is right.** It states what works and what is not tested. The names table matches the code. The install steps work from a fresh clone of the tag.
6. **Push** the branch `pendant`, and wait for CI.
7. **Tag** the tested commit with an annotated tag: `git tag -a vX.Y.Z -m "Chinwaggle X.Y.Z"`, and push the tag.
8. **Create the GitHub Release** from the tag, marked as the latest release. The notes say:
   - what changed,
   - what to download (the tag, and a DMG only if one is attached),
   - what is not tested,
   - the names that are still "Pendant".
9. **DMG (only when Developer ID signing works):** `scripts/make-dmg.sh` makes a signed, notarized and stapled DMG. Check it with `spctl -a -vv -t open` and `xcrun stapler validate`, then attach it to the release. Never attach an unsigned or development-signed app.
10. **Website:** the download buttons on https://chinwaggle.com point to `https://github.com/surekap/pendant/releases/latest`. Change the website only when the download method changes (for example, a DMG or a TestFlight link). The source of the site is in `website/`.

## When the profile of the Mac app ends

Only a Mac app with the iCloud link (`--cloud-profile`) has a profile. A development profile is valid for one year.

- Apple says that an app with a Developer ID profile does not open after the last day of the profile. Expect the same for a development profile.
- The app warns 60 days before, in the menu bar and in Settings > iPhone. `scripts/build-macos.sh` shows the last day in each build.
- To renew: make a new profile for the same App ID, then build and install the app with it. The settings and the library stay.
- If the app does not open any more, install a build without `--cloud-profile`. It has no last day, and it offers only Tailscale. Recordings wait on the iPhone.
- The certificate can end some weeks before the profile. The renewal then needs a new certificate, which the owner must permit.
- A Developer ID profile is valid for 18 years. It is the better way when Developer ID is there.

## Never

- Never move or delete a published tag. Make a new version instead.
- Never publish a release that has not passed step 2.
- Never point users or agents at a branch or a commit instead of a release.
