<div align="center">

# 🎙️ Chinwaggle

**A private, local-first Mac and iPhone app for wearable recorders, starting with the Limitless Pendant. No account, no cloud.**

**Website: [chinwaggle.com](https://chinwaggle.com)**

![Xcode](https://img.shields.io/badge/Xcode-26.4%2B-orange)
![Platform](https://img.shields.io/badge/platform-macOS%2026%2B-blue)
![Transcription](https://img.shields.io/badge/transcription-whisper.cpp-green)
![Status](https://img.shields.io/badge/status-active%20development-yellow)

</div>

Chinwaggle (until December 2026 called "Pendant") is a fork of [Less Limitless](https://github.com/Shadester/lesslimitless) by Erik Lindberg. It has its own name, bundle identifier and library folder, so it can be installed next to the original app.

### Names: read this first (for people and agents)

The new name is **Chinwaggle**. The code does not use it everywhere yet. Until the rename in the code is complete, these names stay as they are:

| Thing | Name now | Note |
|---|---|---|
| Product, website | Chinwaggle, [chinwaggle.com](https://chinwaggle.com) | |
| This repository | `surekap/pendant`. Install from the latest release tag, see [docs/RELEASING.md](docs/RELEASING.md). | The branch `main` is the original Less Limitless app. Do not use it. |
| Mac app that the build makes | `/Applications/Pendant.app` | The file keeps this name. The app shows the name Chinwaggle and the Chinwaggle icon. |
| Mac process | `LessLimitlessApp` | |
| Mac bundle identifier | `capital.sureka.pendant` | Do not change it: macOS ties the permissions and the firewall rule to it. |
| Library folder | `~/Library/Application Support/Pendant` | Holds the recordings. Do not rename or move it. |
| iPhone app | built from `ios`; the Xcode project and target are still called Pendant | The home screen shows Chinwaggle. |
| Command-line tool | `lesslimitless` | |

When this README says "Pendant" for an app, a folder or a command, use that name exactly. "The Pendant" alone is the Limitless device.

## What's new

These changes are in the branch `pendant`. They come after release 0.3.0 and are not in a release yet. Some of them were not tested on real devices: see [What was not tested](#what-was-not-tested).

**New on the iPhone**

- **Drafts.** Apple's speech engine makes a quick text on the iPhone while you wait for the Mac. The text has the mark DRAFT, and the text of the Mac replaces it. Hindi and Telugu are in Latin letters. This is off until you turn it on.
- **Personal notes with glasses.** Record your own voice with Bluetooth glasses, such as Ray-Ban Meta, also with the iPhone locked. Each recording says if speech was heard. The recordings stay on the iPhone.
- **Go live.** The iPhone sends new audio to the Mac, and the Mac shows the text on its **Live** page while people speak.
- **The progress of a copy.** The State screen shows how far a copy from the Pendant is, and if the last one stopped early.
- **An interrupted copy can keep its progress.** The iPhone can erase confirmed pages while the copy goes on. This is off until its own test goes well.

**New on the Mac**

- **Ask ChatGPT desktop or Codex about your transcripts.** A read-only helper (MCP) finds the original lines and their times. It is off until you allow it. See [Connect ChatGPT desktop or Codex](#connect-chatgpt-desktop-or-codex).
- **Connected Apps.** Other apps on the same Mac can read the library through a local gateway. You allow each app yourself. It is off at first. See [the Mac gateway](docs/GATEWAY.md).
- **Start skipped transcriptions.** `lesslimitless transcribe <id>...` puts recordings that the app skipped back in its queue.

**On both**

- **Private recordings.** Mark a recording **Private** on the Mac or on the iPhone. It then never goes to an assistant, to another app or into an export.

**Fixed**

- The length of a recording ends at its last sound. Before, a recording of one minute could show as one hour.

## What is different from Less Limitless

This list compares Pendant with Less Limitless 0.2.6, the version it was forked from. See also [every change in the code](https://github.com/surekap/pendant/compare/main...pendant).

**New**

- **An iPhone app.** The iPhone can collect the recordings in place of the Mac and send them to the Mac over Tailscale. You can read, play, change and delete recordings on the iPhone. See [The iPhone app](#the-iphone-app).
- **Automatic sync.** The app reconnects to your pendant when it is in range and syncs in the background, also with the window closed.
- **Menu bar status.** The icon shows if the pendant is connected, syncing, out of range or has a problem. The app can start at login, and it can alert you when syncing has stopped.
- **"This is me".** Mark your own voice once. The app then knows which lines are yours, also after you change the name.
- **More careful voice guesses.** The export marks a name that the app only guessed. If two known voices are too much alike, the app leaves the name empty.
- **Several languages in one recording.** Each part is transcribed in the language spoken there, all on your Mac. The app starts with the languages set on your Mac. If you speak others too, tick them in Settings, or unclear speech can be written in the wrong language. Short Tamil and Telugu sentences can still get the wrong language, and transcribing takes longer than with one language.
- **Drafts, live text and personal notes with glasses.** See [What's new](#whats-new).
- **Read-only access for assistants and other apps.** You allow each one, and recordings that you mark Private stay out.
- **Transcript export for other programs.** `lesslimitless export` gives finished pendant transcripts as JSON.

**Safer with your recordings**

- The pendant is told to free storage only up to the pages that are checked and fully written to the Mac's disk. Encrypted or missing pages stop it. The setting is off at first, and the app asks before it turns on. With the iPhone app, the iPhone does this, and only after the Mac has confirmed each page.
- Silent or encrypted audio is never deleted automatically.
- A delete removes only the audio that you saw. New speech that arrives meanwhile stays as its own recording.
- You can delete a part of a recording. The app first says exactly which time goes, how much sound and how many transcript lines. The title, notes, tasks and tags stay with what is left.
- A cut or a merge keeps names and hidden lines with the correct words.
- Only one copy of the app can use a library at a time.

**Fixed**

- A conversation that grows while it is transcribed is now transcribed to its end.
- A long backlog on the pendant is read to its end.
- A recording starts at its first sound, and the language of short clips is detected better.
- "Last sync" and sync problems are reported correctly, also when pages are missing.
- A broken pairing gets an explanation.

**Removed or changed**

- The in-app updater and the release process are removed. You build the app yourself.
- The app has its own name, bundle identifier and library folder.

> [!IMPORTANT]
> This is an unofficial, personal project. It has no connection to Limitless, and it comes with no warranty and no promise of support. Keep your own backup of `~/Library/Application Support/Pendant`. Leave **Free pendant storage after syncing** off until you have checked that your recordings are complete on the Mac. A reset of the pendant erases all recordings on it.
>
> Ask the people around you before you record them. The law on this differs between places.

<div align="center">

<img src="docs/screenshot.png" alt="The Library: recordings in Swedish and English, each with its summary" width="820">

<img src="docs/screenshot-recording.png" alt="A recording: summary, decisions, action items with owners and open questions" width="820">

</div>

The screenshots are from the original app.

Pendant talks to the Limitless Pendant over Bluetooth Low Energy, keeps every recording on your Mac, and transcribes, labels speakers and summarizes it there. It is built with SwiftUI, SwiftPM, libopus, whisper.cpp and FluidAudio. It needs no Limitless account or API.

**Setting it up with an AI agent?** Go to [Install with an AI agent](#install-with-an-ai-agent).

## Install with an AI agent

Give your agent the address of this repository. It can be Claude Code, Codex or another agent that can run commands on your Mac. Say: *"Install this app for me. Follow 'Install with an AI agent' in the README."*

| App | State |
|---|---|
| Mac app | Ready. Install it first. |
| iPhone app | Ready, and optional. It needs the Mac app. There is no App Store version: you build and sign it yourself. |

### Rules for the agent

- Ask the person before you install software, quit a running app or change a pairing.
- Never reset the Pendant. A reset erases every recording on it.
- Never turn on a switch that frees the space of the Pendant, and never start the test for it. Only the person decides that.
- Do not delete or move `~/Library/Application Support/Pendant`. It holds the recordings.
- Never delete the Pendant app from an iPhone. It can hold the only copy of a recording.
- Do not show the link code or the key in the chat, and do not write them into a file.
- Do not write the team ID into a file of this repository.
- If a step fails, show the error and stop. Do not work around it.

### The Mac app: steps for the agent

1. **Check the Mac.** This needs macOS 26 or later, Xcode 26.4 or later and [Homebrew](https://brew.sh). If one is missing, tell the person what to install. Only they can accept the Xcode license or type a password.

   ```sh
   sw_vers -productVersion
   xcodebuild -version
   brew --version
   ```

2. **Install the build tools.**

   ```sh
   brew install opus pkg-config cmake
   ```

3. **Get the source of the latest release.** Use the tag of the latest GitHub Release, never the branch `main` (the original app) or another branch. [docs/RELEASING.md](docs/RELEASING.md) explains why. If the folder is already there, run `git fetch --tags` in it and `git checkout` the new tag instead.

   ```sh
   TAG="$(gh release view -R surekap/pendant --json tagName -q .tagName)"   # without gh: read the tag on https://github.com/surekap/pendant/releases/latest
   git clone --depth 1 --branch "$TAG" https://github.com/surekap/pendant.git
   cd pendant
   ```

4. **Check if the app is running.** The process is named `LessLimitlessApp`. If this prints a number, ask the person to quit Pendant. If it prints nothing, go on. The exit code is then 1, which is not an error.

   ```sh
   pgrep -x LessLimitlessApp
   ```

5. **Build and install.** The first build also compiles whisper.cpp and takes several minutes. The app goes to `/Applications/Pendant.app`.

   ```sh
   SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')" ./scripts/build-macos.sh --install
   ```

   Without an Apple Development certificate, the app gets a local signature. It works, but macOS can ask for the permissions again after each update. A free Apple Account is enough for a certificate. The person adds it in Xcode > Settings > Accounts.

6. **Check and open it.**

   ```sh
   codesign --verify --deep --strict /Applications/Pendant.app && open /Applications/Pendant.app
   ```

7. **Hand over to the person.** These steps need them:
   - Download a transcription model, and choose **Languages you speak** in Settings.
   - If the iPhone will collect, go on with the iPhone app below. Do not pair the Pendant with the Mac.
   - If the Mac will collect, allow Bluetooth when macOS asks. Then connect the Pendant on the Pendant page.

A Pendant keeps only one pairing. If it was used with a phone, first turn off Bluetooth for the Limitless app. Then forget the Pendant in the Bluetooth settings of that phone. If it still does not connect, read [docs/PENDANT_HARDWARE.md](docs/PENDANT_HARDWARE.md) together. Do not go on to the reset.

### The iPhone app: what the person must do first

The agent cannot do these steps. The iPhone needs iOS 26 or later.

1. **Apple Account.** Add it in Xcode > Settings > Accounts. The account decides how long the app works:
   - With a free account, the app stops after 7 days. Then you must build and install it again with the Mac.
   - With the paid Apple Developer Program, it works for up to one year.
2. **Cable and trust.** Connect the iPhone to the Mac with a cable. Unlock it, tap **Trust** and type its passcode.
3. **Developer Mode.** Turn it on in Settings > Privacy & Security > Developer Mode. The iPhone restarts. If the switch is missing, open Xcode with the iPhone connected and look again.
4. **Register the iPhone.** The build script does not do this. If this iPhone never ran an app from your Xcode, do this one time:
   - In Xcode, make a new empty iOS app outside this repository. Choose your team, and run the app on the iPhone.
   - This gives you a certificate and registers the iPhone with your team. Delete the empty app only after Pendant works.
5. **Tailscale.** Install [Tailscale](https://tailscale.com) on the Mac and on the iPhone. Sign in to the same network on both, and keep it connected.

### The iPhone app: steps for the agent

Run the commands in the folder of this repository. Do not export `PENDANT_IOS`: the script sets it.

1. **Build libopus for iOS, one time.** The script downloads the source and checks its hash.

   ```sh
   ./scripts/build-opus-ios.sh
   ```

2. **Find the team ID.** It has 10 capital letters and digits, and stands after `OU`. It is not the code in the name of the certificate. The second command shows one certificate only. If the first one lists more, ask the person which team to use.

   ```sh
   security find-identity -v -p codesigning
   security find-certificate -c "Apple Development" -p | openssl x509 -noout -subject
   ```

3. **Build and sign the app.** Replace `<TEAM_ID>` and `<BUNDLE_ID>`. The bundle ID is the name of the app for Apple, for example `com.example.pendant`. Choose one that belongs to the person.

   ```sh
   ./ios/build-app.sh device <TEAM_ID> PENDANT_BUNDLE_ID=<BUNDLE_ID> -allowProvisioningUpdates
   ```

   Always use the same team ID and bundle ID later. With another bundle ID, iOS installs a second, empty app. `-allowProvisioningUpdates` lets Xcode get the signature files from Apple.

4. **Find the iPhone.** Use its name or identifier from this list as `<DEVICE>`.

   ```sh
   xcrun devicectl list devices
   ```

5. **Install the app.** The iPhone must be unlocked. Use the same command for an update: it goes over the installed app, and the recordings stay.

   ```sh
   xcrun devicectl device install app --device <DEVICE> .build/ios/phone/Build/Products/Release-iphoneos/Pendant.app
   ```

6. **Hand over to the person** for the steps below. If iOS does not open the app, they trust the developer in Settings > General > VPN & Device Management.

Two other commands need no team ID. `./ios/build-app.sh check` builds the app without a signature, and you cannot install that build. `./ios/build-app.sh simulator` runs the tests, and needs the iPhone 17 simulator in Xcode.

### Link the iPhone and add the Pendant

The person does this, in this order:

1. On the Mac, open Pendant > **Settings** > **iPhone**. Set **Recordings come from** to **iPhone**.
2. Press **Link an iPhone**. The Mac shows a QR code. If macOS asks about incoming connections, allow them.
3. On the iPhone, open Pendant and tap **Allow** for notifications. Without this, no warning can reach you.
4. Tap **Link with the Mac** and scan the QR code. You can also press **Copy Link Code** on the Mac and paste the code on the iPhone.
5. If the Pendant is paired with the Mac or another phone, forget it there in the Bluetooth settings.
6. Tap **Add Pendant** on the iPhone, and choose the Pendant in the window of iOS. Accept the pairing if iOS asks.
7. Wait for the first copy. Then open the State screen with the button at the top right. **Connection** must say "connected", and **Audio waiting** goes to "none".

The link code contains the key. Anybody on your Tailscale network who has it can read your recordings. If it got out, press **Make a New Key** on the Mac and link again.

Keep the Mac awake and connected to Tailscale. Do not swipe the iPhone app away in the app switcher: iOS then stops its work in the background.

> [!WARNING]
> **Do not delete the iPhone app while it holds audio that is not on the Mac.** Deleting the app deletes that audio. First look at the State screen: **Audio waiting** must say "none". An app that stopped after 7 days still holds its recordings. Install it again over the old one, with the same team ID and bundle ID.

At the end, the agent tells the person what it installed, how long the signature works, and what is left to do.

## Features

- 📡 **Pendant sync**: pairing, battery and download over Bluetooth. The app syncs by itself while the pendant is connected, and shows its state in the menu bar. Every raw page is hash-verified and kept before anything is parsed, and the pendant is never told to delete a page until it is stored. Freeing pendant storage is opt-in.
- 📱 **iPhone link**: an iPhone can collect the recordings and send them to the Mac over Tailscale. The Mac stores each page, transcribes it, and gives the iPhone the library and the audio.
- ✏️ **Drafts on the iPhone** (opt-in): Apple's speech engine makes a quick text on the iPhone while you wait for the Mac. It has the mark DRAFT, also when you copy or share it, and the text of the Mac replaces it. Hindi and Telugu are in Latin letters.
- 🕶️ **Personal notes with glasses** (first step, iPhone only): the iPhone app records your voice with Bluetooth glasses, such as Ray-Ban Meta, without the camera and without a Meta login. The glasses favor the person who wears them, so other people are faint. Use the Pendant for conversations. Each recording says if speech was heard, and with drafts on, it gets a draft text. You can play, share and delete these recordings on the iPhone. They do not go to the Mac yet. If a recording has no sound, turn the glasses off and on, then record again.
- 🎧 **Mac capture**: system or per-app audio plus an optional microphone. The **Record** page (⌘5) is on by default and can be hidden in Settings.
- 🗣️ **Transcription**: whisper.cpp on your Mac, in any language it detects, also when one recording has several. Growing recordings only transcribe the new audio, and junk like subtitle credits and repeated phrases is filtered out. Optionally use ElevenLabs Scribe instead (off until you add a key and agree to the upload).
- 👥 **Speakers and voice prints**: [FluidAudio](https://github.com/FluidInference/FluidAudio) (CoreML, on your Mac) labels who spoke when. Name speakers on the **Speakers** page (⌘3) or in a recording. Voices you named before get a guessed name. The app uses the guess at once and marks it. Press **Confirm** if it is right. The automatic summary waits until every speaker has a name.
- 🕒 **Time of day and the Day timeline** (⌘2): every line shows the time it was said, and the day is one zoomable lane. Cut it into conversations (split, merge, or let your provider suggest), exactly and undoably. Before a stretch is deleted, the app says how much sound and how many transcript lines go. Notes and tasks stay with what is left. **Recap** sums up the day.
- 📝 **Summaries**: title, decisions, action items (owner and a link to the line), open questions. Tasks you add or edit survive summarizing again, and a right-click adds one to Reminders.
- ✍️ **Write Cleanly and Translate**: Write Cleanly rewrites a transcript as readable text in its own language. **Translate to English** adds an English version. The transcript stays as it is. Small models do both badly, so they can use another provider than the summary (Settings).
- 🗂️ **Library and search**: notes, tags, tabs per recording (Overview, Transcript, Clean text, Notes), hide or delete lines, and diacritic-insensitive full-text search.
- 📤 **Export**: copy any part of a recording, or save it as Markdown or plain text.
- 🔌 **Your choice of model**: see [Summary providers](#summary-providers).
- 🤖 **CLI**: `lesslimitless` searches and edits the library as JSON, and ships with a Claude Code skill.

## Summary providers

Summaries, Write Cleanly and Translate use one of these. Pick it in Settings.

- **Apple Intelligence**: the model built into macOS. On this Mac, nothing to download, small. It is the default when the Mac supports it. Good enough for summaries, but it did Write Cleanly badly in tests.
- **`claude` or `codex` CLI**: uses your subscription and sends the text to Anthropic or OpenAI.
- **OpenAI-compatible endpoint**: text only. For a bigger model on this Mac, install [Ollama](https://ollama.com), run `brew install ollama` and `ollama pull gemma3:4b` (about 3.4 GB), pick this provider and set the model to `gemma3:4b`. Start Ollama with `OLLAMA_CONTEXT_LENGTH=16384` so long parts are not cut off. Thinking is switched off for models on this Mac, so Qwen3.5 works too.

## How it works

```mermaid
flowchart LR
    P[Pendant] -- BLE pages --> V[Raw page vault<br/>ledger + journal + page facts]
    V --> A[Assembler<br/>encounters by 2 min gap]
    A --> E[Streaming exporter<br/>one WAV per encounter, made when needed]
    M[Mac audio + mic] --> L[(Library)]
    E --> L
    L --> W[whisper.cpp<br/>words + timestamps]
    L --> D[FluidAudio<br/>speaker per line]
    W --> T[Transcript]
    D --> T
    T --> S[Summary / Write Cleanly<br/>optional LLM]
    T --> C[CLI + search]
```

The pendant stores about 1.5 s Opus pages in flash. Each page header holds the time the page **starts**, which the app sets on connect. The app saves raw pages first, groups pages into encounters when the gap between them is under two minutes, and writes one WAV per encounter. A clock anchor per page maps an audio offset back to wall-clock time. This gives the time of day on every line and exact cut points.

Only the raw pages are the source of truth. Exports, transcripts and summaries can be rebuilt from them. Pages with an unset or future clock are kept, but they lose their time and the recording shows "times are approximate".

## How the iPhone and the Mac work together

- **The iPhone can collect the recordings** in place of the Mac (see "The iPhone app" below). On the Mac, in **Settings**, set **Recordings come from** to **iPhone**. The Mac then does not use Bluetooth. The Pendant works with one device at a time.
- **The link uses Tailscale.** The Mac listens on its Tailscale address only, on port 8765, and only while an iPhone is linked. Each request needs the key in the link code. **Make a New Key** and **Remove iPhone** stop the old key at once.
- **A page is confirmed only when it is safe.** The Mac writes the page to the disk, reads it back and answers with its SHA-256 hash. A page that the Mac already has gets the same answer and makes no second copy.
- **New pages are imported and transcribed without a click.** The Mac waits until no page came for 15 seconds, so that many uploads give one import.
- **Pages can arrive in the wrong order.** When a page is missing, the import takes only the pages before it. It waits 30 minutes at most. Then it takes all pages.
- **A late page does not leave a second recording.** When the missing pages join two recordings, the second one goes, but only if nobody changed it and the new text is ready. A recording that you changed stays. Changes from the iPhone for a removed recording go to the recording that has its audio now.
- **The Mac checks its own link.** Every 30 seconds it makes sure that its server answers. After two failures, or after sleep, it starts the server again. **Settings** and the log show the reason when the server cannot start.
- **The iPhone gets the library and the audio.** The audio is a small AAC copy in the folder `PhoneAudio` of the library. Voice prints stay on the Mac.
- **You can make changes on the iPhone.** You can change the title, notes, tags, tasks and speaker names, and delete a recording. Each change has effect one time.
- **No text is lost when both devices change the same thing.** Both notes stay, one below the other. The newer title or name shows, and the other one goes into the notes. Two versions of a task both stay. A recording that changed on the Mac is not deleted: the iPhone asks again.
- **A speaker name never goes to another person.** The Mac can transcribe a recording again, and "Speaker 1" can then be another voice. A name that you gave before that goes into the notes.
- **The iPhone shows how far a copy is.** The State screen shows the progress, and if the last copy was complete or stopped early.
- **The length of a recording ends at its last sound.** The Pendant also sends pages without sound. They do not make a recording longer.
- **The command line can start skipped transcriptions.** `lesslimitless transcribe <id>...` puts recordings that the app skips back in its queue.
- **The log of the iPhone** is in `~/Library/Logs/Pendant/iphone.log`.

The Mac must be awake and connected to Tailscale. When it is not, the recordings wait on the iPhone.

## The iPhone app

The folder `ios` has an app for iOS 26. It is for a time when the Pendant is not near the Mac.

- **It collects.** The iPhone reads the Pendant over Bluetooth, also in the background, and stores each page.
- **It sends.** The pages go to the Pendant app on the Mac through Tailscale. A page counts as safe only after the Mac returned its hash. Without the Mac, the pages wait on the iPhone.
- **It shows the library.** You can read, search, play and change the recordings of the Mac. New audio plays before the Mac has it. A change that the Mac cannot make stays visible until you decide.
- **It can send live audio.** Tap **Go live** on the iPhone. The Mac then shows the text while people speak, on its **Live** page. This text is a draft: the usual transcript comes later from the stored audio. Apple's speech recognition on the Mac makes the text. The Live page says which of your languages have no live text. When Apple's shared model for Indian languages is available, it writes them in Latin letters. The Mac downloads a missing model only when you choose it in the language menu. When the Mac itself collects the recordings, use **Go live** on its Live page. The live text stays on the Mac until the usual transcript is ready, or for about 7 days. **Stop** ends only the live audio: the Pendant keeps recording.
- **It warns.** You get a notification when nothing was copied or sent for 24 hours, when the iPhone is almost full, when Bluetooth is off, and before the signature of the app ends (3 days, or 14 days when it is for a year).
- **It can free the space of the Pendant.** This is off at first. See [Erase recordings from the Pendant](#erase-recordings-from-the-pendant).
- **It can keep the progress of an interrupted copy.** This is also off at first, and it needs its own test. See [Keep the progress of a copy](#keep-the-progress-of-a-copy).

The install steps are in [Install with an AI agent](#install-with-an-ai-agent). You can also follow them by hand.

### Erase recordings from the Pendant

The Pendant has room for about 38 hours of audio. The iPhone app can erase old pages from it, to make room. A page is about 1.5 seconds of audio. Nobody can bring an erased page back to the Pendant.

- **It is off by default.** Both switches are on the State screen, in the part **Space**.
- **The test comes first.** Press **Test with 5 pages**. The Pendant then erases its 5 oldest pages, about 8 seconds of audio. The app checks that exactly these pages are gone.
- **The test waits until it is safe.** The iPhone must have read the whole Pendant, and the Mac must have confirmed those pages. The State screen shows why the test waits. After 6 hours the app gives up, and you can press the button again.
- **Then you can turn on "Free the Pendant's space".** The button does not turn it on for you. After a sync, the app erases from the oldest page on. It stops at the first page that the Mac has not confirmed.
- **The newest page always stays.** With one page left, the Pendant can show that it erased exactly what the app asked.
- **The iPhone keeps its own copy.** This version erases no pages from the iPhone.

**If the result is not clear, the erasing stops.** This also happens when the connection ends before the app sees the result. The app then erases nothing more, and the State screen shows the problem.

1. Do not delete the app, and do not reset the Pendant. Collecting goes on.
2. Let the iPhone sync again. If the Pendant then shows the right result, the erasing goes on by itself.
3. If the problem stays, check on the Mac that your recent recordings are complete.
4. Only then press **Test again**. This turns both switches off. If the test goes well, turn on the switch that you want.

> [!CAUTION]
> **"Also when the Mac cannot be reached" can erase pages that only the iPhone has.** It is for a long trip, and it is off by default. It works when the Mac did not answer for 24 hours and the Pendant holds more than 6 hours of audio. If you then lose the iPhone or delete the app, those recordings are lost.

The Mac app has its own switch, for when the Mac collects: **Free pendant storage after syncing**. It is also off by default, and it has no 5-page test. It also stops after an unclear result. The Mac app has no button to test again.

### Keep the progress of a copy

The Pendant always sends its oldest audio first. If the connection ends, the next copy begins again from the oldest page on the Pendant. The iPhone app can erase confirmed pages during a copy, so the next copy begins later.

- **It is off until a test goes well.** First do the 5-page test above. Then press **Test during a copy** in the part **Space**.
- **The test erases the 5 oldest pages.** The Mac must have them. The Pendant must hold 30 minutes of audio or more.
- **The test reads the whole Pendant again.** Keep the Pendant near the iPhone and the app open. The app checks that exactly these pages are gone and that the next pages arrive in order.
- **After a good test, it works together with "Free the Pendant's space".** The app looks every 15 seconds for pages that the Mac has confirmed. It erases them when there are 20 or more.
- **The same safety rules apply.** After an unclear result, the erasing stops.

The Mac app does not erase pages during a copy.

### What was not tested

- **Live audio with a real Pendant.** It was tested only with made-up pages and synthetic voices, and in separate parts: the whole way from an iPhone to the installed Mac app did not run yet. The delay from speech to text is not known.
- **Long recordings with glasses.** One pair of Ray-Ban Meta (Gen 1) worked for less than a minute, also with the iPhone locked. Before a restart of the glasses, the recordings were silent.
- **Erasing pages during a copy on a real Pendant.** Only automated tests with a simulated Pendant were done.
- **Collecting for a long time with the iPhone locked.** iOS decides when an app may work in the background. Open the app now and then, and look at **Last copy**.
- **Uploads on mobile data for a long time.** Look at **Audio waiting** on the State screen.
- **The install steps on a new Mac with a new Apple Account.** This includes the empty app that registers the iPhone.

The 5-page test and the erasing of confirmed pages worked on one real Pendant. Other Pendants and firmware versions were not tested.

## Privacy and safety

- No Limitless API, account, telemetry, analytics or remote logging.
- One destructive pendant command is used: freeing pages already stored locally, and only if you turn on "free pendant storage after a sync". The app first writes the pages to the disk, reads each file again and checks its hash. It frees from the oldest page up to the first page that fails. The iPhone app can also do this during a copy, after its own test. A page that the pendant itself could not read stays on the pendant, and so does every later page. Reset, Wi-Fi, backend and key commands are not exposed.
- The iPhone link sends recordings and transcripts only between your Mac and your iPhone, through Tailscale. Nothing listens until you link an iPhone.
- By default, transcription and speaker detection run on the Mac. Speaker models download once from Hugging Face on first use. No audio or text is sent.
- If you turn on **Online** transcription, the audio of recordings you transcribe (and, after a sync, new recordings) is uploaded to `api.elevenlabs.io`. The sidebar then says "Audio sent to api.elevenlabs.io". Switch back to **On this Mac** at any time.
- Apple Intelligence and local models (Ollama over loopback) keep the transcript text on your Mac. With the `claude` or `codex` CLI or a remote endpoint, summaries (when automatic summaries are on, as they are by default) and, after asking, Write Cleanly and Translate send transcript text to that provider. The sidebar says where. Remote endpoints need HTTPS. Redirects and Limitless hosts are blocked.
- Voice prints are numbers made from a voice, kept in your library on this Mac. They are used only to guess names for speakers you named before. Deleting a recording removes its prints.
- Provider credentials live only in the macOS Keychain.

## Requirements

- macOS 26+
- Xcode 26.4+ (Swift 5.9+ tools, macOS 26 SDK)
- [libopus](https://opus-codec.org/), pkg-config and CMake. The build script compiles whisper.cpp from source (a pinned release, with Core ML so the encoder can run on the Neural Engine) the first time, which takes a few minutes, and reuses it after that:

  ```sh
  brew install opus pkg-config cmake
  ```

The portable core (everything except `LessLimitlessApp`) also builds and tests on Linux:

```sh
sudo dnf install swift-lang opus-devel   # Debian/Ubuntu: libopus-dev + a Swift toolchain
```

## Build

Get the source first. To use the app, build the tag of the latest release ([docs/RELEASING.md](docs/RELEASING.md)). To work on the code, use the branch `pendant`. `main` is the original app, without changes.

```sh
git clone --branch pendant https://github.com/surekap/pendant.git
cd pendant
```

Run these commands in the folder of this repository:

```sh
swift package resolve
swift test
./scripts/build-macos.sh --debug
open dist/Pendant.app
```

Only one copy of the app can use a library folder at a time. Quit the installed app before you open the copy in `dist`.

The install step is in [CLAUDE.md](CLAUDE.md), with the signing certificate and the project layout.

## First run

1. Open the app and grant Bluetooth access.
2. Press **Sync** next to the pendant. Pages are stored and grouped into recordings.
3. Open **Day** (⌘2) or the Library. Cut the day into conversations, and hide or delete lines you do not want.
4. Transcription starts by itself once a model is downloaded. Speakers and times are added.
5. Name the speakers on the **Speakers** page (⌘3) or in the Transcript tab. Voices you named before get a guessed name, which the app uses at once. Press **Confirm** if it is right. The automatic summary waits until every speaker has a name, and you can also press **Summarize** yourself. Turn **Wait until speakers have names** off in Settings to summarize at once. **Write Cleanly** and **Translate** are on request.
6. In **Settings**, choose a summary provider (and another one for Write Cleanly and Translate if you like), turn automatic summaries on or off, show or hide the Record page, and choose whether to free pendant storage after a sync.

## Sync history

When the pendant has streamed its entire backlog to this Mac during the current connection, Sync can skip the download. The app checks the pendant’s reported first and last page and page count, then reads and hashes each local file again. If the reported range includes one extra page at the end, the app can free the verified pages first and download what remains. The last page stays on the pendant until a later sync. A gap, reconnect, missing file or ambiguous status triggers a normal download. The same optional cleanup setting applies either way.

After a sync, the Pendant page shows only what went wrong. Transfer speed, local storage delay and repeated page indices are in the sync reports. A repeated index can contain different data. Only a matching page identity and hash count as a duplicate. With cleanup enabled, the app checks how many pages the pendant reports in use after the write. This is a net change because recording can continue during cleanup.

The last 100 sync reports are stored locally in `~/Library/Application Support/Pendant/RawPageVault/sync-history.json`. They include page ranges, ten-second transfer windows and cleanup results, without audio or transcript text.

## Updates

The app does not update itself. To update, check https://github.com/surekap/pendant/releases/latest, check out the new tag, then build and install again (see [Build](#build)). Releases follow [docs/RELEASING.md](docs/RELEASING.md).

## Use the library from an LLM

### Connect ChatGPT desktop or Codex

This Mac build includes a signed, read-only MCP helper. In **Settings → AI assistants (MCP)**, optionally limit sharing to a project tag, then turn on **Allow read-only transcript access**. Use **Copy ChatGPT & Codex command** and run the command once in Terminal with the Codex CLI installed. Refresh the connection or start a new session. For other local clients, choose **Copy MCP config**.

The assistant can search titles and visible transcript lines across weeks, then retrieve timestamps, language and speaker details. It can compare them with project files it has separate permission to read. MCP excludes audio, hidden lines, private notes and summaries. Access is off by default and you can revoke it at any time. Your AI provider may receive retrieved text.

Other apps on the same Mac can also read the library through a local gateway, when you allow each of them in **Settings → Connected Apps**. See [the Mac gateway](docs/GATEWAY.md). A recording that you mark **Private**, on the Mac or on the iPhone, never goes to an assistant, another app or an export.

See the [setup and fictional demo](tools/chinwaggle-mcp/README.md) and [product design, Plaud comparison and MCP contract](DESIGN.md). The public v0.3.0 release predates this feature.

### Command-line tools

The app bundle includes `lesslimitless`. Link it into your path:

```sh
ln -s "/Applications/Pendant.app/Contents/MacOS/lesslimitless" ~/.local/bin/lesslimitless
```

Let Claude Code use it:

```sh
ln -s "$PWD/skills/lesslimitless" ~/.claude/skills/lesslimitless
```

Commands: `search`, `list`, `show`, `transcript`, `tasks`, `day`, `edit`, `task`, `export`, `export-done`. JSON output includes `time`, `decisions`, `openQuestions` and `speakerNames`. `--library DIR` uses another library folder. Run `lesslimitless help` for details. The app and the CLI can run together; the app refreshes when the CLI changes something.

## Pendant hardware

Light colors, reset and pairing: [docs/PENDANT_HARDWARE.md](docs/PENDANT_HARDWARE.md).

## Limitations

- Mac capture mixes microphone and system audio without echo cancellation; use headphones to avoid doubled speech.
- Raw Opus without packet boundaries is deliberately not decoded. Guessing can corrupt audio.
- Very quiet background music can still produce junk lines. Hide or delete them.
- Merging across recordings from the Day view is not built yet.
- Apple Intelligence is a small model: its summaries are rougher than Claude's, and Write Cleanly (and so probably Translate) does not work well with it.
- Voice prints are a guess. The app uses a guessed name at once, also in summaries and in the export, and marks it. A guess teaches nothing until you confirm it. Voice prints need a speaker named once first.

## Contributing

Keep features local-first and non-destructive. Do not add Limitless endpoint calls. Add tests for protocol, storage or processing changes and run `swift test`. Notes for developers are in [CLAUDE.md](CLAUDE.md).

## License

[MIT](LICENSE), copyright Erik Lindberg, the author of the original Less Limitless app. Bundled libraries (libopus, whisper.cpp, FluidAudio) keep their own licenses. The pendant protocol notes in [docs/PRODUCT_SPEC.md](docs/PRODUCT_SPEC.md) say where they came from; review them before commercial use.
