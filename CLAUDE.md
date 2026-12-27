# Pendant

This is a fork of the Less Limitless app (see `LICENSE` for the original author). It is called Pendant, has bundle identifier `capital.sureka.pendant`, and keeps its library in `~/Library/Application Support/Pendant`, separate from the original app. `AppIdentity` (in `Sources/Domain`) holds these names; use it, never a hardcoded folder. The Swift targets and executables keep their old names (`LessLimitlessApp`, `lesslimitless`).

A local-first macOS 26 app for the Limitless Pendant: SwiftUI, SwiftPM (only the iPhone app in `ios` has an Xcode project), libopus, whisper.cpp, FluidAudio. There is no in-app updater. Keep features local-first and non-destructive, never call Limitless endpoints, and add tests for protocol, storage or processing changes.

Licensing: read `docs/LICENSING.md` before you add a dependency, a binary, a model, or copied code, or start a device adapter from another project's work. Never bundle a closed binary. Use the clean-room process there for sources under GPL, AGPL or other incompatible licenses.

## Keep the list of changes current

`README.md` starts with **What is different from Less Limitless**. Update it in the same commit as each change that a user can notice: a new feature, a fix, a removal or a different default. Write what the user gets, not how the code works. Change or delete a line that is no longer true. If `main` takes a newer version of the original app, change the version number in that section and delete each line that the original app now also has.

## Layout

- `Sources/Domain`: recording, transcript, library, `ClockAnchor`, day timeline and voice print models (pure, tested).
- `Sources/PendantKit`: BLE protocol, page vault (`PendantPageLedger`, `PendantPageIndex`), session assembler, Opus decode, streaming WAV exporter, whisper process engine, transcript cleaner and translator, summarizer, provider clients.
- `Sources/LessLimitlessApp`: SwiftUI shell, Library, Day timeline, Speakers page, Mac capture, speaker diarization, the Apple Intelligence provider. The only target that links FluidAudio and FoundationModels, so the rest builds on Linux. It has no tests.
- `Sources/LessLimitlessCLI`: the `lesslimitless` tool. `skills/lesslimitless`: its Claude Code skill.
- `scripts/build-macos.sh`: bundle, sign, notarize, DMG. `docs/`: product spec, hardware notes, README screenshots.
- `Tests/DomainTests`, `Tests/PendantKitTests`.
- `ios`: the iPhone app and its tests (Xcode project). `ios/build-app.sh simulator` builds and tests it, `device <team ID>` signs it, `check` builds the Release app without a signature. It is installed over the older test app (`tools/phone-test`), so the names in `Uploader.identifier`, `Collector` and `Takeover` must not change. `Freeing+Client.swift` is the only place that lets the client free pages.

## Build, test, run

```sh
swift test                         # what CI runs
./scripts/build-macos.sh --debug   # dist/Pendant.app; needs brew install opus pkg-config cmake
```

- The process is named `LessLimitlessApp`, not "Pendant". Quit it with `pkill -x LessLimitlessApp` before relaunching. Otherwise `open` just focuses the old copy and you test stale code.
- `LESSLIMITLESS_LIBRARY=/some/dir` runs the app on another library folder (the CLI has `--library DIR`). Use it for demos and screenshots. A `HOME` override does not work, and the app would read the real library.
- `PendantKit` also builds for iOS: run `scripts/build-ios.sh` after you add a file to `Sources/PendantKit` or change one there (run `scripts/build-opus-ios.sh` one time first), and never export `PENDANT_IOS` in a shell.
- The README screenshots show a made-up library (Swedish and English meetings). Do not use real recordings. `screencapture` from an agent terminal is blocked by macOS Screen Recording permission, so capture by hand.

## Installing

There is no release process. Sign with the Apple Development certificate, so that macOS keeps the Bluetooth permission and the Keychain access from one build to the next. Without `SIGN_IDENTITY` the script makes an ad-hoc signature, and macOS then treats each build as a new app.

```sh
SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')" ./scripts/build-macos.sh --install
```

The command builds `dist/Pendant.app` and copies it to `/Applications/Pendant.app` after the signature check. It stops with an error if `LessLimitlessApp` is running. Never push without asking the user first.

## Things that are not obvious

- **Summary providers** implement `SummaryBackend`. `MeetingSummarizer` cuts input by `maximumInputCharacters` and merges parts in groups that fit. Apple Intelligence (4K to 8K tokens, read at runtime) uses guided generation for summaries (`completeSummary`), because freehand JSON from the small model was often broken. Unreadable summary JSON from any provider throws and is never saved.
- Codex runs without `--output-schema`: its strict mode cannot take one schema for the summary, clean text and translation replies.
- Local endpoints get `reasoning_effort: none` (a thinking model otherwise takes minutes), a 10 minute timeout, and a retry without JSON mode on 400, 404, 422 and 501.
- Small models rewrite badly, so Write Cleanly and Translate have their own provider setting (`rewriteProviderKind`).
- Names for speakers come only from the user and from voice prints (a guess marked in `guessedSpeakerLabels`, never used to train). Summaries do not suggest names. The automatic summary waits until every speaker has a name.
- The FluidAudio diarizer runs on every transcription, also with online transcription, to make the voice prints. Prints map to labels by time overlap (`labels(for:)`).
- Action items have no due dates.
- **whisper.cpp is built from source** by `scripts/build-macos.sh` (tag in `WHISPER_TAG`, cached in `.build/`), with Core ML and `WHISPER_COREML_ALLOW_FALLBACK`. Homebrew's build has no Core ML. When `ggml-<model>-encoder.mlmodelc` sits next to the model the encoder runs on the Neural Engine (about twice as fast); without it the GPU is used. Without the fallback flag whisper-cli refuses to start when the folder is missing. The encoder is opt-in (the Speed Up button in Settings), never downloaded automatically; the default is the GPU (Metal). macOS compiles the encoder the first time it is used (about 25 s, cached per macOS build), so `AppSettingsController.warmUpEncoderIfNeeded` does that in the background.
- **whisper-cli runs with default context (no `-mc 0`).** Measured against ElevenLabs transcripts it is more accurate on most recordings, 25-45% slower, and brings back repeat loops, which `collapsingHallucinatedRepeats` removes. `-nth`, `-nf`, `-lpt`, `-et` and `--prompt` made no gain or made it worse (a prompt is ignored with `-mc 0`); `-sns` and short contexts (`-mc 64/112/128`) were worse. A custom vocabulary would go through `--prompt` with `--carry-initial-prompt`.
- **One recording can have several languages.** whisper uses one language for a whole file, and drops or misspells the rest. With Auto-detect, `transcribeByLanguage` cuts the audio at every pause (`SpeechPieces`), asks `-dl` for the language of every piece, writes an unsure piece (p < 0.9) in the language heard and, when that scores below 0.95, in the user's other languages (`LanguagePlan`), and joins neighbours with one language into runs. Do not join sentences before the check, also not unsure ones heard in the same language: whisper then picks one language, at times with p > 0.9, and leaves the other sentence out. A score counts the speech that has no text. The user's languages are the saved list, or else the languages of the Mac. They are empty ("Not chosen") when the Mac has a language that Settings does not offer: then nothing is compared and whisper's own answer is used. One language gives one run over the whole file with the same arguments as a fixed language. Pieces without speech have no say: whisper invents text for noise in every language, with probabilities up to 0.98. `--vad` crashes here; do not use it. Give one process at most 200 files: `Process` ends the app above 4096 arguments. Sound of a run that was cut off (`pendant-pieces-<pid>-…`) is removed at the next launch.
- Every line has its own `language`; `recording.language` is the one with the most speech. Use `recording.languages` for prompts and the UI, and `setTranscript` to replace a transcript, which keeps both right.
- **All pages have one fixed Pendant ID** (`pendant-id.json` in the library folder, `PendantIDStore`), because the Bluetooth ID differs per device and can change after a new pairing. Use `PendantPageIngestor.pendantID(connected:)` for pages and live checks, and the Bluetooth ID only to connect. The file is `{"version":1,"pendantID":"<ID>"}`; when a library has pages of several IDs the app does not guess and nothing syncs until a person writes it (the IDs are the folder names in `RawPageVault/raw-pages`). The app supports one Pendant; a second one would get the same ID.
- **Two different pages with one name** are both kept: the second goes to `RawPageVault/conflicting-pages`, with a line in `conflicting-pages.log` there. While a `.raw` file is in that folder, or the folder cannot be read, no sync frees anything on the Pendant, also after a restart. A person releases this by moving the files to `RawPageVault/released-pages` (`PendantClient.releaseConflictingPages()` does the same). Keep the files there: without them, the next full read of the Pendant makes the clash again.
- **Freeing erases the original audio, and the command is "every page up to and including this index".** `BeforeFreeing.decide` is the only place that allows it. From the oldest page on, each page must be of this read, stored, have a file with the right hash after the flush, and pass the app's gate `mayFree` (name and hash); the first page that fails ends the range. Just before the command, the Pendant must confirm that it still holds the same page numbers. A page that the Pendant could not read also ends the range, unless an earlier read stored it. The newest page always stays. `FreeingRun` writes `RawPageVault/freeing-stopped.json` before it sends the command, and removes it only when the Pendant shows that exactly the asked pages are gone. While the file is there, nothing is freed. A later status can still confirm an unknown result; a wrong one ends only with a `testFreeing(through:mayFree:)` that goes as asked.
- **A checkpoint frees confirmed pages while the read goes on**, so an interrupted copy keeps its progress. The Pendant always sends from its oldest page on, and it cannot start in the middle.
  - `CheckpointPlan` says when one is due: after 15 seconds, with 20 or more pages. `ReadLoop` waits for the end of the read and runs `CheckpointRun` meanwhile, one at a time. `BeforeFreeing` and `FreeingRun` decide as always.
  - **Never replace `PendantRead` or its tracker during a read.** Pages arrive while the command runs, and a new tracker forgets an encrypted page. After an exact result, call `drop(through:)`. After every other result, that read has no more checkpoints.
  - `PendantRead` starts again one time, when the oldest page arrives for the first time: pages of an old read can come before it. After that, a page out of order ends all freeing in this read.
  - A connection can end directly after a command. The next read with checkpoints first asks the Pendant for the result (`FreeingRun.settle`).
  - `ConnectionRead` holds the peripheral and the read together: a new connection ends all freeing of a read that still runs. `ReadRequest` says what a sync may free. Keep these decisions out of `PendantClient`, which has no tests.
  - A read that freed pages and misses others is not complete (`SyncOutcome.completedRead`), so the iPhone reads again at once. When a page is really lost, the next read frees nothing, and the reads end.
  - Checkpoints are only in the iPhone app, and off until its "Test during a copy" went well (`testFreeingDuringRead`, saved as `Phone.checkpointTestPassed`). A wrong result turns them off again, also when a later read is the first to see it (`onWrongFreeing`). The Mac app does not use them.
  - A read ends by time only after 15 minutes, and only when no missing page arrived for 5 minutes (`PendantSyncGate`).
- **Live audio is a copy for display.** It never confirms a page, and it never permits freeing.
  - The way: `PendantClient.onStoredPage` (after the page is stored) → `PendantStreamSource` → `LiveSender` (iPhone, `ios/App/Live.swift`) → `POST /v1/live` → `LiveHub` → `LiveScribe` with a `LiveTranscriber`. An older Mac answers 404. The contract stays version 1.
  - Live text is only in `Live/<session>.json` in the library folder. Never put it in `library.json` or in an export.
  - The Speech framework is only in `AppleLiveTranscriber` (Mac) and `AppleQuickEngine` (iPhone drafts). Apple's `mul-IN` model writes English and Indian languages mixed, always in Latin letters.
  - Give Apple's engine the sound without a hole and without `bufferStartTime`: after a jump of the clock it lost words. `LiveTimeMap` gives the times back. Do not call `finalize(through:)` in a session: it loses words.
  - Ask `installedLocales` if a model is there. `AssetInventory.status` said "supported" for a model that works.
  - A debug build has the bundle ID of the installed app, and so its settings. To run one next to it, change the bundle ID, and give it a test library and another port. It still writes to the same `~/Library/Logs/Pendant/iphone.log`.
- **The glasses are a normal Bluetooth headset** (iPhone only, step 1 of the design). `GlassesMicrophone` (the only file with `AVAudioEngine`) → `MicrophoneRecorder` (states and pauses, tested with a false microphone) → `SoundPartWriter` → `SoundPartStore`. `Glasses` shows it and asks the person.
  - Only sound of the chosen headset is saved. `SoundGate` holds each buffer until the next one also came from the headset, because iOS changes to the iPhone's own microphone without a stop.
  - While the glasses are away, the engine runs with any input and its sound is thrown away. This keeps the app alive in the background. Do not "clean this up".
  - iOS refuses starts in the background: leave a running engine alone, and note that a recording with `mixWithOthers` is usually refused there (`cannotStartRecording`), so `begin` tries again without it. Never release an engine in its own configuration message, and give `installTap` no format.
  - "Recording" means that sound of the headset arrives, not only that the route names it.
  - A part has 5 seconds and its own hash, in `glasses` in `Storage.notes`. It is the only copy: no cleaning may touch it. A recording without an end part gets one at the next start of the app.
  - Nothing may play or change the `AVAudioSession` category during a recording (`Player.block`).
  - `ClipTexts` checks each recording (`SoundCheck`: levels, and speech from Apple's sound classifier, because noise is loud too) and makes its draft with the engine of the other drafts (`TurnEngine`: one at a time). It only reads the parts. Its files are in `glasses-texts` and can be made again.
  - The right route and buffers do not prove that the microphone works: the first real clip had only zeros and clicks. So the log measures the same sound with `SoundMeter` at three places: `microphone: input` (before `TapConverter`), `microphone: recorded` (after the gate) and `glasses: checked` (after the decoder). Clicks do not count as sound. `SoundPathTests` sends speech through the whole way.
  - "Test: record as in a phone call" (State screen, off) is only for the search for that cause.
  - Never put these texts into `QuickTextMaker.texts`: it gives a draft to a Pendant recording by the clock, and both can have the same time.
  - The simulator has no headset: start the app there with `-madeUpGlasses list|choices|recording|silent|paused` to see the screens, and add `-madeUpScreen clip` for the page of one recording.
- **Draft texts are only on the iPhone** (`ios/App/Quick….swift`). `QuickTextMaker` makes them with Apple's engine from the stored pages, one at a time and only on the screen. The Mac's text replaces them.
  - They never go to the Mac, into `PhoneLink` or into the log. All text that goes out goes through `QuickShare`, which adds the DRAFT mark. Draft lines have no text selection for that reason.
  - `QuickText` is a draft text. `LibraryStore.Draft` is something else: notes that are being typed.
  - The clock links a draft line to a recording (`QuickRules`), because the Mac can cut or join in another way.
  - Nothing is downloaded before a tap of the person.
- A damaged page file is repaired when the Pendant sends the whole page again. Damaged bytes that are not the beginning of the page are kept in `RawPageVault/damaged-pages`.
- **The iPhone link.** `PhoneLinkServer` (plain sockets in `PhoneSocket.swift`, one request per connection) → `PhoneLinkRouter` (the wire contract, tested without a network) → `PhoneLinkHandlers`, which `PhoneLinkController` in the app fills. The messages (`Sources/Domain/PhoneLink.swift`) and `PageBundle` are also compiled into the iPhone app: change them only together with it.
  - `PhonePageStore` gives a page its hash only after `flush()` (F_FULLFSYNC) and after it read the file back. The iPhone lets the Pendant delete confirmed pages, so never confirm earlier.
  - The server listens on the Tailscale address only (a `utun` interface, 100.64.0.0/10), accepts only Tailscale peers, and looks for the address every 30 seconds.
  - **Do not use Network.framework for the server.** On macOS 27 its listener says "ready" on the Tailscale address, but connections fail. Loopback does not show this: keep `testOnTheRealTailscaleAddress`.
  - At each look the server sends a request to itself (`x-self-check`, no contact from the iPhone). Two failures in a row, or a wake from sleep, give a new listener.
  - `LatePages` holds pages after a missing page index for 30 minutes at most, only while the iPhone collects. `importedPages` contains only pages that the import looked at.
  - `LateLeftovers` removes a row that an import made too early, only if nobody changed it and the recording that took its pages is `.ready`: until then its text is nowhere else. When you add an edit on the Mac that does not show in `LibraryRecording.isAsImported`, call `noteOtherMacEdit` before it.
  - An error is 503 and never an empty library. `PhoneSnapshot` makes the ETag from the bytes of `library.json`.
  - Changes from the iPhone go through `PhoneChangeLog` (each change ID one time, `phone-changes.json`) and `PhoneMerge` (the rules for two versions). Doing a change again must do no harm. When a person edits a title or a speaker name on the Mac, call `noteMacEdits`.
  - `LibraryRecording.speakersChangedAt` is the time when the labels got another meaning. `setTranscript` sets it. Set it yourself when you change labels without `setTranscript`. `PhoneChange.seenUpdatedAt` older than this, or missing: the name goes into the notes.
  - The iPhone shows the message of an answer only with `merged`, `needsDecision` and `failed`, not with `applied`.
  - `phone-imported-pages.json` holds the highest imported page index per session and run. It only grows, and contains deleted pages.
  - Settings, also before the first start: `defaults write capital.sureka.pendant Pendant.collector iPhone` (or `mac`) and `Pendant.phoneLinkPort -int 8765`. The key is `phone-link.key` in the library folder (64 small hexadecimal digits, mode 0600). With a key, the server starts at launch. Never print the key or put it in git.
  - When the iPhone collects, nothing may start Bluetooth on the Mac. Check `phone.collector` before you call `PendantClient`.
- **The gateway for other apps** (`docs/GATEWAY.md`, off by default, `127.0.0.1:8766`). `GatewayController` in the app → `PhoneLinkServer.gateway` (the same server as the iPhone link, with another router) → `GatewayRouter` (the HTTP contract) → `GatewayService` (`look()` compares the library with the rows of `GatewayLedger`).
  - It never uses `phone-link.key`. Each client has its own token in `gateway-clients.json`, saved only as a hash.
  - An unreadable library is 503 and changes no row. Otherwise clients delete their copies.
  - Contract v2 (`GatewayItem`) only grows. A field that breaks a client needs `/v3`.
- **"Private" is a tag** (`PrivateMark`), so that older apps keep it. Everything that goes out leaves out private recordings: the gateway, the MCP, `export` v1 and the reading commands of the CLI (`--include-private` shows them).
  - Show `visibleTags`, never `tags`. Save the field for tags with `setTags`, the switch with `setPrivate`, and a merge with `joinedTags`.
  - When you write code that makes a recording from the audio of another one, or moves audio, the mark must go with it: use `PrivateImport`, or `create(_:privateWith:)` and `update(id:privateWith:)`.
- **Pendant audio is a cache.** `RawPageVault` (Opus pages) is the source; `PendantAudio/<id>.wav.export` is decoded from it. Sync (`describeForLibrary`) decodes nothing. `LibraryController.mediaURL(for:)` rebuilds a missing WAV (`exportEncounter`), and `prunePendantAudio` keeps the folder under 200 MB, deleting only audio the vault can rebuild. Never read a WAV path without going through `mediaURL`.

## Releases and names

- The product is **Chinwaggle** (https://chinwaggle.com). The bundle ID, `Pendant.app`, the process name and the library folder stay as they are; the README's names table lists them.
- Follow `docs/RELEASING.md` for every release: only tagged GitHub Releases from the branch `pendant`, one version for both apps, a DMG only when it is Developer ID-signed and notarized.
- The website's source is `website/`. Deploy it from there, only after the owner says yes.
