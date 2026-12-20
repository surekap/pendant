<div align="center">

# 🎙️ Pendant

**A private, local-first Mac app for the Limitless Pendant. No account, no cloud.**

![Xcode](https://img.shields.io/badge/Xcode-26.4%2B-orange)
![Platform](https://img.shields.io/badge/platform-macOS%2026%2B-blue)
![Transcription](https://img.shields.io/badge/transcription-whisper.cpp-green)
![Status](https://img.shields.io/badge/status-active%20development-yellow)

</div>

Pendant is a fork of [Less Limitless](https://github.com/Shadester/lesslimitless) by Erik Lindberg. It has its own name, bundle identifier and library folder, so it can be installed next to the original app.

## What is different from Less Limitless

This list compares Pendant with Less Limitless 0.2.6, the version it was forked from. See also [every change in the code](https://github.com/surekap/pendant/compare/main...pendant).

**New**

- **Automatic sync.** The app reconnects to your pendant when it is in range and syncs in the background, also with the window closed.
- **Menu bar status.** The icon shows if the pendant is connected, syncing, out of range or has a problem. The app can start at login, and it can alert you when syncing has stopped.
- **"This is me".** Mark your own voice once. The app then knows which lines are yours, also after you change the name.
- **More careful voice guesses.** The export marks a name that the app only guessed. If two known voices are too much alike, the app leaves the name empty.
- **Several languages in one recording.** Each part is transcribed in the language spoken there, all on your Mac. The app starts with the languages set on your Mac. If you speak others too, tick them in Settings, or unclear speech can be written in the wrong language. Short Tamil and Telugu sentences can still get the wrong language, and transcribing takes longer than with one language.
- **Transcript export for other programs.** `lesslimitless export` gives finished pendant transcripts as JSON.

**Safer with your recordings**

- The pendant is told to free storage only up to the pages that are checked and fully written to the Mac's disk. Encrypted or missing pages stop it. The setting is off at first, and the app asks before it turns on.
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

**Setting it up with an AI agent?** Go to [Install with an AI agent](#install-with-an-ai-agent).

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

## Install with an AI agent

Give your agent (Claude Code, Codex or another one that can run commands on your Mac) the address of this repository and say: *"Install this app for me. Follow 'Install with an AI agent' in the README."*

| App | State |
|---|---|
| Mac app | Ready. The agent builds and installs it with the steps below. |
| iPhone app | **Not available yet.** It is being developed, and there is nothing here to install on an iPhone. |

### Steps for the agent

**Rules.** Ask the person before you install software, quit a running app or change a pairing. Never reset the pendant: a reset erases every recording on it. Never turn on **Free pendant storage after syncing**. Do not delete or move `~/Library/Application Support/Pendant`, which holds the recordings. If a step fails, show the error and stop. Do not work around it.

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

3. **Get the source.** Use the branch `pendant`. The branch `main` is the original app. If the folder is already there, run `git pull --ff-only` in it instead.

   ```sh
   git clone --branch pendant https://github.com/surekap/pendant.git
   cd pendant
   ```

4. **Check if the app is running.** The process is named `LessLimitlessApp`. If this prints a number, ask the person to quit Pendant. If it prints nothing, go on (the exit code is then 1, which is not an error).

   ```sh
   pgrep -x LessLimitlessApp
   ```

5. **Build and install.** The first build also compiles whisper.cpp and takes several minutes. The app goes to `/Applications/Pendant.app`.

   ```sh
   SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')" ./scripts/build-macos.sh --install
   ```

   Without an Apple Development certificate, the app gets a local signature. It works, but macOS can ask for the permissions again after each update. A free Apple Account is enough for a certificate: the person adds it in Xcode > Settings > Accounts.

6. **Check and open it.**

   ```sh
   codesign --verify --deep --strict /Applications/Pendant.app && open /Applications/Pendant.app
   ```

7. **Hand over to the person.** These steps need them:
   - Allow Bluetooth when macOS asks.
   - Connect the pendant on the Pendant page. A pendant keeps only one pairing. If it was used with a phone, first turn off Bluetooth for the Limitless app and forget the pendant in the phone's Bluetooth settings. If it still does not connect, read [docs/PENDANT_HARDWARE.md](docs/PENDANT_HARDWARE.md) together. Do not go on to the reset.
   - Download a transcription model, and choose **Languages you speak** in Settings.

Tell the person at the end what you installed, which signature it has, and what is left for them to do.

## Features

- 📡 **Pendant sync**: pairing, battery and download over Bluetooth. The app syncs by itself while the pendant is connected, and shows its state in the menu bar. Every raw page is hash-verified and kept before anything is parsed, and the pendant is never told to delete a page until it is stored. Freeing pendant storage is opt-in.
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

## Privacy and safety

- No Limitless API, account, telemetry, analytics or remote logging.
- One destructive pendant command is used: freeing pages already stored locally, and only if you turn on "free pendant storage after a sync". Reset, Wi-Fi, backend and key commands are not exposed.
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

Get the source first. `pendant` is the branch of this app. `main` is the original app, without changes.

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

The app does not update itself. To update, get the new source, then build and install again (see [Build](#build)).

## Use the library from an LLM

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
