# Pendant for macOS — Product & Architecture Specification

Pendant is a private fork of Less Limitless by Erik Lindberg. This document comes from the original project. The statements about names, folders, releases and features are corrected for the fork. The product plan (sections 3 to 17) is the plan of the original project, and the fork does not promise all of it.

**Status:** In use as a private app. Filters and onboarding are not built
**Target:** macOS 26+  
**Principle:** The app never calls Limitless APIs or web endpoints. Pendant access is direct over Bluetooth Low Energy.

## 1. Product vision

A private, local-first Mac app that turns a Limitless Pendant and Mac meeting audio into a searchable personal memory library. It directly syncs recordings from the pendant, captures selected Mac app/system audio and microphone input, transcribes audio on-device, and optionally sends user-selected text to a user-configured LLM.

The app must remain useful with no account, no subscription, and no network connection.

## 2. Product principles

1. **Local by default:** Audio, transcripts, search indexes, and metadata stay on the Mac.
2. **No Limitless endpoints:** No Limitless authentication, ingestion, lifelog, or other HTTP APIs.
3. **Safe sync:** Never delete or acknowledge pendant data until a durable, validated local copy exists.
4. **Transparent processing:** Every record shows its source, transcription model, processing state, and whether data left the Mac.
5. **Portable data:** Users can export audio, Markdown, JSON, and SRT/VTT without proprietary lock-in.
6. **Progressive capability:** BLE sync and playback work without transcription; transcription works without an LLM.
7. **Explicit consent:** Recording controls and indicators must make capture obvious. The app should remind users to follow local consent laws.

## Current implementation checkpoint (2026-12-20)

### Implemented

- **Pendant:** bounded BLE protobuf framing, fragment reassembly, raw page vault, hash verification, durable page ledger, session assembly, libopus decode, WAV export. Synced pendant recordings register in the library automatically, and a growing encounter updates in place. Encounters match by any page.
- **Pendant UX:** automatic sync while the pendant is connected, one Sync button, live sync progress, the pendant's own storage and listening state, collapsible help, and a setting for how much silence starts a new recording.
- **Pendant erase:** optional "free pendant storage after a sync" setting, using a stored-page ACK tracker. This replaces the earlier "never erase automatically" rule. Deleting a pendant recording is permanent, and the deletion registry names each deleted page, so a page that the pendant sends again does not come back.
- **Mac capture:** ScreenCaptureKit app/system audio, optional AVAudioEngine microphone, segmented CAF, M4A finalization with microphone and system audio mixed, playback. The Record page is shown by default and can be hidden in Settings.
- **Transcription:** whisper.cpp runner with timeout/cancellation. Models download on demand with checksums (no bundled model; `large-v3-turbo` replaced `medium`). Hallucination loops are collapsed, and optional VAD is available but unbundled. Apple Speech was tried and reverted. Pendant syncs transcribe and summarize automatically.
- **Summaries:** OpenAI-compatible HTTP provider, plus Claude and Codex CLI backends. The sidebar privacy label follows the provider. Action items are extracted into a Tasks tab (open/completed, edit, delete, clear completed, link to recording).
- **Library:** JSON store, notes, tags, token search, sort, hide-empty-transcripts, multi-select.
- **Conversations:** a day of pendant audio can be cut into separate conversations after the fact. Right-click a transcript line (or ⌘K at the playhead) to start a new conversation there; merge neighbours again; or ask the summary provider to propose cuts ("Find Conversations…"). Cuts are stored against the pendant's own pages (`conversation-boundaries.json`) and applied whenever pages are assembled, so later syncs keep them, and the transcript is divided rather than redone. Pendant recordings only, and only while their pages are still in the vault.
- **Vault hardening:** one shared `PendantPageLedger` per folder, with an append-only journal plus snapshot, `flush()` before the pendant frees pages, and recovery of orphaned raw pages. A bad page costs only itself; a lost page splits the audio there; a recording is never replaced by a shorter export (`lostPages` guard in `syncPendant`). `PendantPageIndex` caches per-page facts (hash, size, mtime, timestamp, sample counts, flags) so sync, cut and merge read only pages they have not seen. Ordering is a total order. A page stamped more than 5 min after it was received loses its time, and the recording is marked "times approximate".
- **Streaming exporter:** one WAV per encounter, decoded per burst with a fresh decoder, written as a stream (bounded memory), reusing byte ranges from sibling exports. The WAV is made when a recording's audio is first needed, not at sync, and old ones are pruned from a 200 MB cache; the raw page vault stays the source.
- **Time of day:** `ClockAnchor` maps audio offset to wall-clock time per page. Transcript lines, the summary and clean text show 24-hour times.
- **Day timeline:** one zoomable lane from the first to the last recording of the day (⌘2), with range cutting.
- **Incremental transcription:** a growing recording transcribes only the new audio (`transcribedThrough`, whisper `-ot`). Hallucination filters drop stock credits, repeated phrases, wrong-script gibberish and long unvoiced runs.
- **Online transcription (opt-in):** Settings > Transcription > Online uses ElevenLabs Scribe (`scribe_v3`, the default; Scribe v3 makes about 27% fewer word errors than v2 by ElevenLabs' own figures, word timestamps, `diarize=true`). Off until a key is saved in the Keychain and the user ticks the agreement to upload audio to `api.elevenlabs.io`; the sidebar privacy label says so while it is on. Incremental runs upload only the new tail. The same hallucination filters apply; provider speaker labels are used when returned, else local FluidAudio. HTTPS only, no redirects, never a Limitless host (`EndpointPolicy`).
- **Speakers:** FluidAudio diarization (speaker detection only; whisper writes the words). Speakers are renamed from a card at the top of the recording; names feed summaries and the CLI. Voice prints guess the names of people who were named before.
- **Transcript editing:** hide or truly delete lines; Select mode (click, shift-click, right-click menu); single-click opens a recording; recording page has tabs (Transcript, Summary, Clean text, Notes).
- **Day recap and Ask:** a recap of one day from its summaries; Ask lists matching moments on-device, and only writes an answer with cited sources when turned on in Settings. Retrieval is word matching, not semantic.
- **Summaries v2 and Write Cleanly:** decisions, action items with owner and due date, open questions; long input summarized in parts and merged. Write Cleanly produces an editable readable text in the recording's language, sent to the provider only after confirmation.
- **LLM access:** a bundled `lesslimitless` CLI (search, list, show, transcript, tasks, day, edit, task, export, export-done) with an agent skill in `skills/lesslimitless`. The library store takes a file lock and re-reads before each write, so the CLI and the app can run together.
- **Menu bar:** the app keeps running without a window. The menu shows the pendant state and the last sync, and has Sync now, Open library and Start at login.
- **Export:** copy or save a recording as Markdown or plain text. `lesslimitless export` writes settled pendant text as JSON.
- **Build:** there are no releases and no updater. `scripts/build-macos.sh` builds, signs and installs the app on this Mac (see `CLAUDE.md`). The minimum OS is **macOS 26** (spec originally said 14).

### Not implemented

- First-run flow.
- Export as SRT, VTT or audio.
- Library filters by date, source, transcription state, tag, or people. Only sort and hide-empty exist.
- SQLite/FTS5. Persistence is still atomic JSON.
- Persistent job queue, long-audio chunking with overlap.
- App Sandbox entitlements, privacy report, external-processing audit history.
- Retention policies, updater, accessibility pass.

### Still requires validation

- Hardware: BLE pairing and transfer, TCC permissions, long recordings, device changes.
- The hardware compatibility matrix.

## 3. MVP scope

### 3.1 Pendant

- Discover, pair, remember, connect, and auto-reconnect to one pendant.
- Display connection state, battery, firmware, recording state, and storage usage.
- Synchronize stored pendant recordings over BLE.
- Decode pendant Opus audio locally and save a standard playable file.
- Persist a transactional sync ledger so interrupted transfers resume safely.
- Group nearby recording sessions into encounters.
- Free pendant storage only after a verified local copy exists, through an opt-in setting. Never erase all storage unconditionally.

### 3.2 Mac meeting capture

- Capture audio from a selected app using ScreenCaptureKit.
- Optionally capture and mix a selected microphone using AVAudioEngine.
- Show live level meters and an unambiguous recording indicator.
- Save audio continuously in crash-tolerant segments and finalize to a standard format.
- Support pause, resume, stop, and recovery of an interrupted recording.
- Record source metadata such as selected app, start/end time, and devices.

### 3.3 Local transcription

- Transcribe locally using a replaceable engine adapter, initially whisper.cpp.
- Offer model download/selection with size, speed, language, and disk-use details.
- Queue jobs and expose progress, cancellation, retry, and error states.
- Store timestamped transcript segments and detected language.
- Do not require an LLM for titles, playback, editing, or search.

### 3.4 Optional LLM processing

- Optional providers:
  - Local OpenAI-compatible endpoint, such as Ollama or LM Studio.
  - User-configured HTTPS OpenAI-compatible endpoint.
- Never configure or call a Limitless endpoint.
- Send transcript text only after an explicit per-provider disclosure and opt-in.
- Generate a title, summary, topics, decisions, and action items.
- Store provider/model/prompt version provenance on every generated artifact.
- Keep provider credentials in macOS Keychain.

### 3.5 Library and search

- Timeline/library combining pendant encounters and Mac recordings.
- Full-text search across transcript, title, notes, people, and generated content.
- Detail view with waveform/scrubber, transcript-following playback, editable title and notes.
- Filters for date, source, transcription state, tags, and people.
- Export original/normalized audio, Markdown, JSON, SRT, and VTT.
- Delete with clear scope: database record, generated artifacts, and audio files.

## 4. Explicit non-goals for MVP

- Limitless account sign-in or any Limitless API integration.
- iPhone/iPad clients or cross-device synchronization.
- Multiple simultaneous pendants.
- Speaker recognition/voiceprints.
- Semantic/vector search.
- Calendar, Slack, Linear, or task-manager integrations.
- Automatic recording based on calendar events.
- Live captions.
- Remote start/stop recording on the pendant; firmware support is unreliable.
- Decrypting historical recordings encrypted to Limitless's server key.

## 5. Recommended user experience

### 5.1 App structure

Use a normal SwiftUI app with an optional menu-bar companion.

- **Library:** timeline, search, filters, processing states.
- **Record:** app/system source, microphone, gain meters, timer, start/stop.
- **Pendant:** device card, battery/storage, sync progress, safe cleanup.
- **Tasks:** action items extracted by an optional LLM.
- **Settings:** storage, transcription model, LLM providers, privacy, exports.

The menu-bar item should show recording/connection state and provide fast record, stop, sync, and open-library actions.

### 5.2 First-run flow

1. Explain local-first behavior and the no-Limitless-endpoint guarantee.
2. Let the user choose either **Connect Pendant**, **Set up Mac capture**, or **Continue without setup**.
3. Request Bluetooth only when pendant setup starts.
4. Request Screen Recording and Microphone only when capture setup starts.
5. Offer a local transcription model download; permit skipping it.
6. Keep LLM setup optional and separate.

## 6. Technical architecture

### 6.1 Technology choices

- Swift 5.9+ and SwiftUI on macOS 26+.
- AppKit only for menu-bar/window integration where SwiftUI is insufficient.
- CoreBluetooth for pendant communication.
- ScreenCaptureKit for per-app/system audio.
- AVAudioEngine/Core Audio for microphone input and conversion.
- AVFoundation for local audio files.
- libopus for pendant frame decoding.
- Atomic JSON library and page ledgers today; migrate to SQLite/FTS5 when multi-process scale and richer query requirements justify it.
- whisper.cpp behind a local transcription protocol.
- Security/Keychain for provider credentials.
- Unified Logging with private/redacted fields.

The app is a Swift package without an Xcode project. `scripts/build-macos.sh` makes and signs the app bundle.

### 6.2 Module boundaries

```text
LessLimitlessApp
├── AppShell             SwiftUI navigation, commands, menu bar
├── Domain               Recording, Transcript, Encounter, Job models
├── PendantKit
│   ├── BLETransport     CoreBluetooth state machine
│   ├── PendantWire      protobuf/framing and command correlation
│   ├── PendantSync      durable page ledger and safe ACK policy
│   └── OpusDecode       raw pendant Opus → PCM
├── CaptureKit
│   ├── SystemCapture    ScreenCaptureKit
│   ├── Microphone       AVAudioEngine
│   └── AudioPipeline    resample, mix, meter, segmented writer
├── TranscriptionKit     engine protocol + whisper.cpp adapter
├── IntelligenceKit      optional local/remote LLM adapters
├── Persistence          Atomic JSON ledgers, file store, planned SQLite/FTS migration
├── Playback             AVFoundation playback and transcript sync
├── Export               audio/Markdown/JSON/SRT/VTT
└── Security             Keychain, endpoint policy, privacy ledger
```

Dependencies point inward: UI depends on application services and domain protocols; device, model, storage, and provider implementations remain replaceable.

### 6.3 Core service protocols

```swift
protocol PendantTransport {
    var events: AsyncStream<PendantEvent> { get }
    func scan() async throws -> [PendantCandidate]
    func connect(to id: UUID) async throws
    func disconnect() async
    func send(_ command: PendantCommand) async throws -> PendantResponse?
}

protocol RecordingSyncService {
    func inspectDevice() async throws -> PendantSnapshot
    func sync() -> AsyncThrowingStream<SyncProgress, Error>
    func verifyLocalCopy(recordingID: RecordingID) async throws -> VerificationResult
    func eraseVerifiedPages() async throws
}

protocol AudioCaptureService {
    func availableSources() async throws -> [CaptureSource]
    func start(configuration: CaptureConfiguration) async throws -> RecordingID
    func pause() async throws
    func resume() async throws
    func stop() async throws -> RecordingID
}

protocol TranscriptionEngine {
    var capabilities: TranscriptionCapabilities { get }
    func transcribe(_ request: TranscriptionRequest) -> AsyncThrowingStream<TranscriptionProgress, Error>
}

protocol IntelligenceProvider {
    var locality: ProcessingLocality { get }
    func generateArtifacts(for transcript: Transcript, options: GenerationOptions) async throws -> GeneratedArtifacts
}
```

## 7. Pendant protocol implementation

The protocol was reverse-engineered from the Android app and is not an official stable API. Isolate it behind tests and version-tolerant parsers.

### 7.1 BLE services

- Audio service: `632DE001-604C-446B-A80F-7963E950F3FB`
- Control characteristic: `632DE002-604C-446B-A80F-7963E950F3FB`
- Data notification characteristic: `632DE003-604C-446B-A80F-7963E950F3FB`
- Standard battery service/level: `180F` / `2A19`

Discover by service and name, but connect only to a user-selected, remembered `CBPeripheral.identifier`. Do not rely on a MAC address, which CoreBluetooth does not expose.

### 7.2 Pairing and connection

- Initialize `CBCentralManager` only after the user opts into pendant support.
- Retain the selected peripheral identifier and use state restoration/retrieval for reconnects.
- Subscribe to data notifications before issuing commands.
- Trigger macOS bonding by writing the encrypted TimeSync/control characteristic.
- Do not invent an application authentication handshake without captured evidence.
- Respect CoreBluetooth's `maximumWriteValueLength` and backpressure callbacks.

### 7.3 Message framing

Messages are protobuf payloads wrapped by an envelope containing message index, fragment sequence, fragment count, and payload bytes.

The implementation must:

- Generate or rigorously test protobuf codecs.
- Increment outbound message IDs safely.
- Fragment outbound messages based on actual maximum write size.
- Reassemble inbound fragments by message ID and sequence.
- Reject impossible fragment counts and oversized payloads.
- Detect duplicates, expire incomplete messages, and cap memory usage.
- Correlate request IDs with responses and enforce command timeouts.
- Preserve unknown protobuf fields for forward compatibility where feasible.

### 7.4 Sync flow

1. Connect and subscribe.
2. Read device identity, battery, storage, and recording status.
3. Send current time and confirm response.
4. Request batch flash-page download.
5. For each page:
   - Validate envelope and protobuf structure.
   - Record device ID, session, run, sequence, page index, timestamps, flags, and error state.
   - Persist raw page bytes atomically.
   - Mark the page `received`, never `acknowledged` yet.
6. Determine completion by a conservative idle timeout plus storage/status reconciliation. The reference CLI's fixed 120-second wait is not sufficient.
7. Assemble sessions using firmware start/stop flags with timestamp-gap fallback.
8. Decode Opus to PCM and write crash-safe audio segments.
9. Finalize audio and calculate SHA-256 hashes for raw pages and output audio.
10. Commit recording metadata, page mappings, and verification state in one database transaction.
11. Only then make pages eligible for acknowledgement/deletion.
12. Keep an audit trail of every acknowledgement and cleanup action.

The pendant's delete command means "everything up to and including this page index". After a sync, the app may send it only when the opt-in "free pendant storage after a sync" setting is on. It sends it only up to the last page of an unbroken, ascending run of durably stored pages (`StoredPageAckTracker`). A failed or out-of-order page stops or cancels the ACK. The app also checks the pages by index (`PageCoverage`). It never frees a page that did not arrive, or any page after it. If the Pendant does not say which pages it holds, the app frees nothing. With the setting off, pages stay on the device. Never infer destructive semantics from any other undocumented message.

### 7.5 Audio details

- Common codec: raw Opus, 16 kHz, mono.
- Frames lack an Ogg container and may lack explicit length prefixes.
- Chunks may carry audio plus status fields; `Chunk` is not a `oneof`.
- Respect `did_start_recording` and `did_stop_recording` flags.
- Preserve original page data so decoding can be improved later.
- Existing encrypted recordings using Limitless's public key cannot be recovered locally.
- User-owned key injection is experimental and should be a post-MVP, advanced feature after cryptographic behavior is verified.

## 8. Mac audio capture design

### 8.1 Sources

- Use `SCShareableContent` to list applications and displays.
- Prefer per-application capture for clear consent and lower noise.
- Exclude this app's own process/audio.
- Capture microphone separately through AVAudioEngine.
- Resample both paths into a common 16-kHz mono float/PCM format for transcription.

### 8.2 Reliability

- Keep capture callbacks free of database, network, and heavy model work.
- Feed bounded actor-owned buffers; expose overruns as visible errors rather than silently dropping audio.
- Write short recoverable segments, then finalize/merge when recording stops.
- Save recording state and segment manifests frequently enough to recover after a crash.
- Handle source termination, device changes, sleep/wake, permission revocation, and disk-full conditions.

## 9. Persistence model

Use atomic JSON ledgers under `~/Library/Application Support/Pendant/` for the current implementation, with media under stable relative paths. Store provider secrets only in Keychain. SQLite/FTS5 remains the planned migration for multi-process scale and advanced queries.

### 9.1 Main entities

- `device`: stable CoreBluetooth ID, serial, firmware, last seen.
- `recording`: ID, source, start/end, status, audio paths, hashes, device ID.
- `audio_segment`: recording ID, order, path, duration, hash, finalized state.
- `pendant_page`: device/session/run/page/sequence identity, raw path/hash, receive/verify/ACK states.
- `transcript`: recording ID, engine/model/language, version, status.
- `transcript_segment`: transcript ID, start/end, text, optional speaker.
- `encounter`: grouped recording IDs and date range.
- `note` and `tag`.
- `generated_artifact`: type, provider, model, prompt version, content, locality.
- `action_item`: text, owner, due date, completion state, source artifact.
- `job`: kind, input, state, progress, attempts, error, timestamps.
- `privacy_event`: provider disclosure/consent and external processing audit.

Use uniqueness constraints for pendant page identity and content hashes to make sync idempotent.

### 9.2 File protection

- Rely on FileVault as the baseline and clearly state this in settings.
- Use atomic writes and restrictive file permissions.
- Offer an optional encrypted-library mode after MVP; do not market plaintext local storage as encrypted.
- Ensure deletion removes every referenced original, derived, cache, and export file.

## 10. Processing pipeline

```text
Pendant BLE pages ─→ raw page vault ─→ Opus decode ─┐
                                                    ├→ normalized audio
Mac app + mic ─→ resample/mix ─→ segmented writer ─┘
                  ↓
             local ASR job
                  ↓
       transcript segments + FTS
                  ↓ optional, explicit
       local or configured LLM
                  ↓
 summary / decisions / tasks / topics
```

Every stage is resumable and represented by a durable job. A failed later stage never invalidates safely stored audio.

## 11. Local transcription

Initial engine: whisper.cpp wrapped through a narrow C/Swift bridge.

Requirements:

- Model manager verifies downloaded model checksums.
- User chooses model and can delete models independently of recordings.
- Chunk long audio with overlap and reconcile timestamps.
- Use Voice Activity Detection to skip silence where reliable.
- Preserve engine/model/version and options for reproducibility.
- Support English first while retaining language fields and an upgrade path.
- Run at a utility/background priority and pause under thermal pressure if appropriate.

Speaker diarization is done by FluidAudio on the Mac (labels "Speaker 1", "Speaker 2", renameable by hand) and is best effort: when it fails, the transcript is kept without speakers. Voice profiles that recognise the same person across recordings are still out of scope.

## 12. Optional LLM policy

- Local OpenAI-compatible endpoints may use HTTP only for loopback hosts.
- Non-loopback providers must use HTTPS.
- Validate URL scheme/host; do not force-unwrap URLs.
- Store bearer tokens in Keychain.
- Show exactly what content will be sent and whether audio is ever included. MVP sends text only.
- Summaries run automatically after transcription when a provider is set up; a setting turns this off. Other generation actions are explicit.
- Redact transcript content and tokens from logs.
- Block known Limitless domains and do not ship a Limitless provider adapter.

## 13. Security and privacy requirements

- App Sandbox enabled unless a documented capability makes it impossible.
- Hardened runtime and library validation enabled for release builds.
- Sign every build that is installed. The fork is not distributed, so it is not notarized.
- Bluetooth, microphone, and screen-capture purpose strings must be specific.
- No analytics, telemetry, crash upload, or remote logging by default.
- No plaintext provider keys.
- No full BLE payloads, transcript text, or audio bytes in production logs.
- Remember and allowlist the user-selected peripheral identifier.
- Treat all BLE/protobuf lengths as hostile input.
- Maintain a visible external-processing history.
- Provide a privacy report listing on-disk locations and configured endpoints.

## 14. Testing strategy

### 14.1 Protocol tests

- Golden protobuf command/response fixtures from known captures.
- Fragmentation/reassembly: one/many fragments, out of order, duplicates, missing fragments, invalid counts, oversized payloads, and index wrap.
- Unknown fields and firmware variants.
- Transfer gaps, duplicate pages, page errors, disconnect/resume, and idempotency.
- Ensure no ACK/delete is emitted before transactional verification.
- Fuzz wire and flash-page parsers.

### 14.2 Audio tests

- Golden Opus fixtures covering observed codec modes and frame durations.
- PCM duration, sample rate, channel count, and deterministic hash checks.
- Mixed source gain/clipping and buffer-overrun tests.
- Crash recovery and disk-full simulations.

### 14.3 App tests

- SQLite migration and FTS tests.
- Job restart/retry tests.
- Mock CoreBluetooth transport state-machine tests.
- Provider URL policy and Keychain tests.
- UI tests for permission denial, offline use, destructive cleanup, and exports.
- Manual hardware matrix across supported macOS versions and known pendant firmware.

## 15. Delivery phases

**Current focus (2026-12-20):** phases 0 to 4 are built. The fork adds reliable automatic sync, the menu bar and the export for another program on the same Mac.

### Phase 0 — Protocol fixture harness — **implemented; hardware validation pending**

- Wire framing, bounded decoding, fixture tests, raw-page persistence, and safe command subset are implemented.
- Remaining: capture sanitized hardware traces and confirm pairing/download/reconnect against owned pendant firmware.

### Phase 1 — Safe pendant library — **implemented; device-data validation pending**

- Durable page ledger, hash verification, session assembly, packet-stream archive, Opus/WAV export, and Library UI/detail workflows are implemented.
- Pendant exports now register in the library automatically, with opt-in post-sync storage freeing.
- Remaining: verify on actual device data.

### Phase 2 — Mac capture — **implemented; validation pending**

- Screen/system/app capture, optional microphone track, segmented CAF recovery, M4A finalization, library registration, and playback controls are implemented.
- Record tab is optional (Settings). Remaining: real permission, device-change, long-recording, and audio-quality validation.

### Phase 3 — Local transcription and search — **implemented; job queue, chunking and filters pending**

- Local whisper.cpp-compatible runner, timeout/cancellation, timestamp parsing, durable transcript storage, detail action, and local token search are implemented.
- Model download on demand and automatic pendant transcription are done. Remaining: persistent job queue, long-audio chunking, and macOS runtime tests.

### Phase 4 — Optional intelligence — **implemented; provenance and audit UI pending**

- Explicit OpenAI-compatible text provider, endpoint policy, redirect blocking, Keychain key storage, Settings UI, and persisted summary artifacts are implemented.
- Claude/Codex CLI backends, action-item schema and Tasks UI are done. Remaining: live provider validation, provenance display, and consent/audit report.

### Phase 5 — Release hardening — **not needed for a private fork**

- The build script can sign, notarize and make a DMG. There is a CI definition for tests and no release definition.
- Not done: notarization, macOS hardware matrix, accessibility pass, sandbox and privacy report.

## 16. MVP acceptance criteria

1. Network inspection confirms the app works offline and never contacts a Limitless domain.
2. A selected pendant pairs through macOS and reconnects by remembered identifier.
3. Interrupted sync resumes without duplicate records or premature deletion.
4. A downloaded recording is playable and its local copy is hash-verified.
5. Mac app audio and optional microphone can be captured with visible status and no silent buffer drops.
6. Both pendant and Mac recordings can be transcribed locally.
7. Search finds transcript body text, titles, notes, tags, and generated content.
8. The app remains fully useful when no LLM provider is configured.
9. Remote text processing is explicit, HTTPS-only except loopback, and credentials are in Keychain.
10. Deleting a recording removes all associated local files and index entries.
11. Production logs contain no transcript, audio payload, BLE payload, or credentials.
12. Export produces usable audio, Markdown/JSON, and SRT/VTT files.

## 17. Feature roadmap

### High-value next features

- Calendar-aware meeting naming without auto-recording by default.
- Live captions in a compact always-on-top window.
- Obsidian/Markdown folder export with stable links.
- Local semantic search and “ask my history” with citations to transcript timestamps.
- Better encounter grouping using time, device state, and topic continuity.
- User-defined local automations, such as tagging meetings by source app.
- Multi-language transcription and translation.
- Speaker labeling and opt-in local voice profiles.
- Retention policies by source/tag and automatic verified pendant cleanup.
- Encrypted backup/export archive.

### Useful small features

- Global hotkey for Mac recording.
- “Copy last five minutes” transcript action.
- Bookmarks during recording or pendant playback.
- Silence trimming and playback speed controls.
- Status notifications for low pendant battery, full storage, sync completion, and failed jobs.
- Duplicate detection for imported audio.
- Health view for model disk usage, media storage, and pending sync pages.

## 18. Source learnings and provenance

This architecture is informed by:

- `sdelcore/pendant-cli` at commit `1c7165976d1113707f5b73550510ee5ddfd6a89b`, especially its reverse-engineered GATT UUIDs, protobuf schema, flash-page layout, and raw Opus findings. Its code is described as personal/research use only, so protocol knowledge should be independently validated and its code should not be copied into a commercial product without legal review.
- `ArgentAIOS/xoome` at commit `5017df78d905efa769cc8b694f4a93a4d52cccae`, an MIT native Swift example demonstrating CoreBluetooth, ScreenCaptureKit, AVAudioEngine, and libopus integration. Its prototype patterns are useful, but its plaintext secrets, non-durable sync ledger, heuristic parser, and early destructive ACK behavior must not be inherited.
- BasedHardware/Omi protocol lineage referenced by XooMe. Verify upstream licenses and provenance before reusing code or generated definitions.

Reverse-engineered protocol compatibility and product distribution should receive legal review. The product must not imply affiliation with or endorsement by Limitless.

## 19. Open decisions before implementation

The name (Pendant) and the bundle identifier (`capital.sureka.pendant`) are decided. The fork is installed on one Mac and is not released.

- Minimum hardware/firmware versions available for testing.
- Whether app audio capture means selected-app only or also whole-system mode in MVP.
- Default whisper.cpp model and distribution/download approach.
- Audio archival format: original/raw + M4A, or original/raw + FLAC.
- Whether remote LLM support ships in MVP or immediately after the offline core.
