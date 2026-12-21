# App Store listings (draft)

The app name is **Chinwaggle**. The icon is in `Resources/AppIcon.icon` (Mac) and `ios/App/Assets.xcassets/AppIcon.appiconset` (iPhone). The bundle IDs do not change with the name.

Both apps are free. There are no in-app purchases.

## Records in App Store Connect

| | iPhone | Mac |
|---|---|---|
| Platform | iOS | macOS |
| Bundle ID | `capital.sureka.pendant.phone` (new app; see the checklist) | `capital.sureka.pendant` |
| SKU | `pendant-ios` | `pendant-macos` |
| App name | Chinwaggle | Chinwaggle |
| Primary category | Productivity | Productivity |
| Secondary category | Utilities | Utilities |
| Price | Free | Free |
| Age rating | 4+ (no objectionable content) | 4+ |
| Copyright | 2026, the name of the Apple Developer account | the same |

Do not use the word "Limitless" in the app name or the subtitle. It is the trademark of another company (guideline 5.2.1). The description can say "works with the Limitless Pendant", once, as a fact.

## iPhone listing

**Subtitle (30 characters at most):** Your pendant, no cloud

**Promotional text:** Keep using your Pendant after the cloud shut down. Your recordings go from the Pendant to your own Mac, and nowhere else.

**Description:**

The Limitless cloud is gone, but your Pendant still records. This app collects the recordings from the Pendant over Bluetooth, also in the background, and sends them to the free Chinwaggle Mac app on your own network.

- No account, no cloud, no subscription.
- Recordings go only to your own Mac, through your private Tailscale network.
- The Pendant erases a recording only after your Mac has a verified copy.
- Listen to recent recordings on the iPhone.
- Notices when the Pendant is nearly full or the Mac is out of reach.

You need the free Mac app and Tailscale on both devices.

**Keywords (100 characters at most):** pendant,recorder,wearable,transcript,meeting,notes,offline,private,local,voice memo,bluetooth

**Support URL:** https://chinwaggle.com
**Privacy policy URL:** https://chinwaggle.com/privacy (text below).

## Mac listing

**Subtitle:** Private library for your pendant

**Description:**

A local library for the recordings of your Pendant. The app copies the recordings over Bluetooth or from the iPhone app, transcribes them on your Mac with whisper.cpp, finds the speakers, and writes summaries with Apple Intelligence. Nothing leaves your Mac unless you choose an online provider yourself.

- Transcripts in several languages, on your Mac.
- Speaker names that you give, remembered by voice.
- Summaries and action items with Apple Intelligence.
- A day timeline, search and export.
- Free and open source.

**Keywords:** pendant,transcription,whisper,meeting notes,recorder,speaker,offline,private,summary,library

## App privacy answers (both apps)

- Data collection: **Data Not Collected.**
- Tracking: **No.**
- Reason: the apps have no server. Recordings go only from the iPhone to the person's own Mac. The Mac app sends data to another service only when the person sets up their own provider (for example their own OpenAI key). That is a service of the person, not of the developer.

## Privacy policy (text for the website)

> This app does not collect any data. It has no account and no server. Recordings stay on your Pendant, your iPhone and your Mac. If you set up an online transcription or summary service, the app sends the recording or text to that service under your own account. The developer never receives it. Contact: the support page.

## Export compliance

The apps use no encryption of their own (Tailscale encrypts the link). `ITSAppUsesNonExemptEncryption` is `NO` in both Info.plist files, so App Store Connect does not ask at each upload.

## Notes for App Review

The reviewer has no Pendant. Give these notes and a short video:

> This app works with the Limitless Pendant, a Bluetooth recorder whose maker closed its cloud service. The app needs the Pendant and a Mac with our free Mac app. A video of the full flow is at <URL>. The app has no account and no login.

The video (1–2 minutes, recorded on the iPhone): pair with the Pendant, show the collected recordings, the link to the Mac, and playback. Use made-up recordings only.

## Screenshots needed

- iPhone: 6.9-inch display (1320 × 2868), 3 to 10 images. The simulator can make these with the made-up pages (`MadeUpPagesForTheSimulator`).
- Mac: 2880 × 1800 (or 1440 × 900), 1 to 10 images. Use the made-up library of the README.
- Make them after the icon exists.
