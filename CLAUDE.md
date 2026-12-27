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
- **Pendant audio is a cache.** `RawPageVault` (Opus pages) is the source; `PendantAudio/<id>.wav.export` is decoded from it. Sync (`describeForLibrary`) decodes nothing. `LibraryController.mediaURL(for:)` rebuilds a missing WAV (`exportEncounter`), and `prunePendantAudio` keeps the folder under 200 MB, deleting only audio the vault can rebuild. Never read a WAV path without going through `mediaURL`.

## Releases and names

- The product is **Chinwaggle** (https://chinwaggle.com). The bundle ID, `Pendant.app`, the process name and the library folder stay as they are; the README's names table lists them.
- Follow `docs/RELEASING.md` for every release: only tagged GitHub Releases from the branch `pendant`, one version for both apps, a DMG only when it is Developer ID-signed and notarized.
- The website's source is `website/`. Deploy it from there, only after the owner says yes.
