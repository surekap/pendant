# Chinwaggle product and MCP design

**Decision, 21 December 2026.** Chinwaggle keeps a dependable, searchable record of what people said. It makes a recording useful on a phone within a few taps. For work spanning weeks, the user’s AI assistant retrieves the original lines from the Mac and compares them with the documents, earlier analysis and project history the user has already given it.

**Status.** The Mac build in this checkout bundles a read-only Model Context Protocol (MCP) server. The public v0.3.0 release predates it. The [website](https://chinwaggle.com/#assistant) labels the Mac integration as a preview. No public endpoint, new account or phone-side MCP server is required.

## The problem to solve

A person records a discussion, copies its summary into a chat, pastes a project plan, then repeats the process after every meeting. The copied text becomes stale. A later change of mind may appear in an entirely different recording. The user needs to check what changed, when it changed and whether the change was approved.

A useful answer can point back to the original words. A summary is convenient for browsing, but it can leave out an objection, a condition or a short phrase in a second language. The assistant should be able to read the surrounding conversation, identify uncertain speaker matches and distinguish a proposal from an accepted commitment.

## What Plaud does today

Plaud already covers both parts of this workflow. Its built-in agent can combine past recordings and outside documents. Its MCP server also lets a user bring Plaud material into another AI app. The product comparison below follows Plaud’s published documentation. It is a feature comparison, without a head-to-head accuracy test.

| User need | Plaud | Chinwaggle in this build | Design decision |
| --- | --- | --- | --- |
| Capture on the go | Plaud recorders and apps can add [highlights, text and photos](https://support.plaud.ai/hc/en-us/articles/53793107667993-Highlights-Multimodal-Input). | The Limitless Pendant syncs over Bluetooth to one collector, either the Mac or the optional iPhone. The iPhone queues audio while away from the Mac. | Prioritize reliable capture, verified transfer and visible backlog. Plaud hardware support is planned. |
| Understand a conversation quickly | [Multiple summaries](https://support.plaud.ai/hc/en-us/articles/63429925078553-Multidimensional-summaries) can be saved with different [templates](https://support.plaud.ai/hc/en-us/articles/63429951493401-Summary-templates). | A title, short summary, decisions, tasks with owners and time references when available, and open questions. User notes give the model context. | Keep one practical overview close to the transcript. Preserve user edits and speaker corrections. |
| Review on a phone | [Plaud Mobile](https://support.plaud.ai/hc/en-us/articles/63429903723545-What-s-new-in-Plaud-Mobile-App) offers notes, search and agent workflows. | Read a Mac-generated summary, search, play from a transcript line, edit notes and tasks, and name speakers. New summaries depend on the Mac. | Make reviewing and correcting a recording quick, even if the main analysis lives elsewhere. |
| Explain a concept visually | [Mind maps](https://support.plaud.ai/hc/en-us/articles/57430809095833-Mind-Map) show relationships. [Infographics](https://support.plaud.ai/hc/en-us/articles/54903198690329-Infographic) turn notes into a shareable visual. | No built-in diagram generator. | Let the assistant use the transcript, drawings and project documents together to create a diagram. |
| Follow a decision over time | [Ask Plaud](https://support.plaud.ai/hc/en-us/articles/50810294218137-Ask-Across-All-Files-Ask-Plaud) spans multiple recordings. | Mac search, a day recap derived from recording summaries, JSON commands and MCP retrieval across dates. | Search the original speech for changes. Use daily recaps as orientation. |
| Include earlier work | [Plaud Agent](https://support.plaud.ai/hc/en-us/articles/63429922328217-Choose-the-right-context-for-an-Agent-task) accepts folders, multiple recordings, PDFs and uploaded documents. [Connectors](https://support.plaud.ai/hc/en-us/articles/63307564140825-Connectors-and-permissions) include Google Docs, Notion and Slack. | The user’s AI app accesses documents and prior analysis through its own project and permissions. | Avoid maintaining a second document archive, connector catalogue and chat history. The assistant only knows about documents it can actually access. |
| Bring in another assistant | [Plaud MCP](https://support.plaud.ai/hc/en-us/articles/57751078986265-Plaud-MCP) retrieves recordings, transcripts and previously generated summaries and action items. It supports local and remote connections. | An opt-in local helper searches titles and visible lines and returns original transcript passages with speaker and time information. | Make the original transcript useful even when summaries are disabled or incomplete. |
| Choose where work runs | Plaud offers an integrated account and [Chat and Work modes](https://support.plaud.ai/hc/en-us/articles/63431017883673-Ask-Plaud-on-the-Web) with different credit rules. | The Mac owns the library and runs local transcription by default. The user selects a summary provider and a separate assistant. | Explain exactly what leaves the Mac at each step. Local storage alone cannot promise private model inference. |

## Where to draw the product boundary

Plaud is a good fit for someone who wants to record a meeting and produce a polished brief, diagram or follow-up inside the same app. Chinwaggle is designed for someone whose work already lives in a project folder, repository or ongoing AI conversation. The strongest reason to connect Chinwaggle is that a new recording becomes available in that workspace without another copy-and-paste step.

Use the scope of the question to decide where a feature belongs.

| Question | Where to answer it | What a good answer includes |
| --- | --- | --- |
| “What did I promise on the call?” | Phone or Mac recording view | A short summary, a task with an owner if known and a way to check the words against the audio. |
| “What were the main themes today?” | Mac day recap | A short index of the day’s conversations. Missing summaries can leave gaps. |
| “What changed since the proposal we sent three weeks ago?” | AI assistant with the proposal and MCP | Dated evidence, conflicting instructions, outstanding approvals and suggested edits to the proposal. |
| “Can you explain the design we discussed?” | AI assistant with MCP and the current design files | A diagram grounded in the files, with proposed changes clearly separated from the existing design. |

This split costs an extra setup step and relies on the assistant’s ability to find the right evidence. In return, the user can switch assistants, keep using their existing project permissions and revisit the same conversations when the project changes. Capture, playback, transcript correction and search must remain useful with no assistant connected.

## How the pieces work together

```mermaid
flowchart TD
    P[Limitless Pendant] -->|Bluetooth, choose one collector| M[Mac]
    P -->|Bluetooth| I[iPhone queue]
    I -->|Private sync over Tailscale| M
    M --> V[Verified local audio]
    V --> T[Transcription and speaker labels]
    T --> L[(Mac library)]
    L --> S[Optional summary and day recap]
    S --> L
    L <-->|Library, playback and edits| I
    L -->|Ready recordings in scope| R[Read-only MCP helper]
    R <-->|Local stdio| A[User's AI assistant]
    F[Project files, earlier analysis and connected tools] -->|Separate permissions| A
    A --> O[Answer with evidence, revised plan or diagram]
```

**On the Mac.** Save the received audio before processing. Use whisper.cpp for local transcription and FluidAudio for speaker labels. Check multilingual passages around pauses. Preserve the original lines alongside optional clean text and translations. Speaker recognition is fallible. Users can name or correct speakers. Automatic summaries normally wait for names. Apple Intelligence on supported Macs, a local endpoint, Claude or Codex CLI, and compatible remote endpoints are options. The optional online transcription service receives audio. A remote summary provider receives text.

**On the iPhone.** The phone can collect and queue recordings, play audio and show the library synced from the Mac. A person can add a spelling correction, jot down a follow-up or complete a task without starting a project analysis. The Mac handles processing and must be reachable for fresh results. Existing offline changes follow the app’s normal sync and conflict rules.

**In the AI app.** The user chooses the project, supplies relevant documents and asks a question. The assistant searches the Mac, reads relevant windows and compares what was said with what was written. It owns the analysis and any edited deliverable. A meeting summary generated inside Chinwaggle does not automatically gain access to external projects or tools.

## Worked example

The [demo](tools/chinwaggle-mcp/README.md) contains two fictional recordings three weeks apart. The [project brief](tools/chinwaggle-mcp/demo/plan.md) is a separate file, available to the assistant through its ordinary document access.

> Check the November garden conversations against the written plan. Which decision changed? Who owns the next step? Is the money approved? Cite the original lines and flag uncertain speaker names.

| Date and source | Evidence | Interpretation |
| --- | --- | --- |
| 5 Nov, Garden planning, 00:11 | Dev promises to order a 30-metre hose. | A commitment to order, with no evidence of delivery. |
| 6 Nov, project brief | The budget covers the hose. Changing systems needs approval. | The written constraint still matters. |
| 26 Nov, Irrigation follow-up, 00:02 | The tap is 40 metres away. The voice match to Mira is tentative. | A reason to revisit the plan. Preserve the uncertainty about who said it. |
| 26 Nov, 00:08 and 00:17 | Dev cancelled the hose, chose drip irrigation and will seek a quote. | The plan is stale. Dev owns the quote and approval is outstanding. |

The assistant can now draft a revision or draw the watering layout using a site plan. It must distinguish a suggested revision from an accepted change. The MCP helper cannot change either the recording or the brief.

## Mac MCP contract

The [build script](scripts/build-macos.sh) builds and signs the helper inside the app and resolves its library dependencies inside the bundle. The [Settings section](Sources/LessLimitlessApp/MCPSettingsSection.swift) controls access. The [protocol handler](Sources/ChinwaggleMCP/main.swift) uses newline-delimited JSON-RPC over stdio. A client starts its own helper as needed. There is no listening port, background web service or need to leave the app window open.

### Connection and permission

1. In Chinwaggle on the Mac, open **Settings → AI assistants (MCP)**. Access is off by default. Optionally restrict access to one exact recording tag before enabling it. **All ready transcripts** covers every ready recording with visible lines, including imports and Mac captures.
2. Use **Copy ChatGPT & Codex command** and run it once with the Codex CLI installed. For other clients, **Copy MCP config** provides the same executable and arguments as JSON. The [setup guide](tools/chinwaggle-mcp/README.md) includes both forms.
3. [ChatGPT desktop and Codex](https://learn.chatgpt.com/docs/extend/mcp?surface=app) share the configured host. Refresh the MCP connection or start a fresh session after registration. A web-only or remote host cannot start a binary on this Mac through this connection.
4. The Mac saves a per-library [permission](Sources/Domain/MCPAccess.swift) in `mcp-access.json`. The client cannot set or expand it through tool arguments. Every request checks permission again, including direct ID lookups and later pages. Missing, disabled and invalid grants deny access.
5. To revoke, switch access off. This blocks subsequent reads in existing sessions. To narrow scope, turn it off, choose the tag and re-enable. Newly matching recordings enter scope automatically. Removing the server from a client is separate from revoking permission.

### Tools

| Call | Behaviour |
| --- | --- |
| `search_recordings` | Browse newest first or pass a literal phrase in `query`. Optional `from` and `to` are inclusive local start dates in YYYY-MM-DD format. Optional `tag` and `speaker` narrow the search. Returns titles, IDs, start and modification times, the Mac time zone and up to one matching line per result. |
| `get_transcript` | Supply a full `recordingId`. Optional `startSeconds` and `endSeconds` return original visible lines overlapping the requested playback window. The end is exclusive. Results include segment IDs, text, audio offsets, UTC wall times, available language and speaker information, and a guessed-name flag for labelled speakers. |

Search defaults to 10 recordings and transcript retrieval to 30 lines. Both accept `limit` from 1 to 40. Pass `nextOffset` back as `offset` with the same filters. Restart a read if the recording’s `updatedAt` changes. Use separate search phrases for aliases and languages. Search ignores case and diacritics. It checks each line individually, so a phrase split between two lines will be missed. Try shorter terms before concluding something was never said.

The [retrieval code](Sources/ChinwaggleMCP/TranscriptTools.swift) reads a fresh snapshot through [LocalLibraryStore](Sources/PendantKit/LocalLibraryStore.swift). It uses the same visible-line and clock rules as the app. The Pendant can skip silence, so playing an offset and locating an event on a calendar are distinct operations. Use `startSeconds` to seek and `spokenAt` for chronology. Cite title, date and playback offset. Keep recording and segment IDs for verification. Re-transcription, splits and merges can invalidate a citation.

### Example exchange and failure handling

Clients can discover the two tools through `initialize` followed by `tools/list`, or use `server/discover` with the 2026-07-28 protocol. Successful calls return the same data as structured content and JSON text for clients that consume either form. These are the `tools/call` parameters for a search and a follow-up in the [fictional library](tools/chinwaggle-mcp/demo/library.json).

```json
{"name":"search_recordings","arguments":{"query":"hose","from":"2026-11-01","to":"2026-11-30","tag":"garden"}}
```

The first match on 26 November asks whether the hose arrived. That line alone cannot settle the question. The assistant takes the recording ID from the result and asks for the surrounding exchange.

```json
{"name":"get_transcript","arguments":{"recordingId":"C11A0002-3F13-4718-A3A6-674F34413200","startSeconds":0,"endSeconds":24}}
```

The second call returns all three lines, including the cancellation and the condition on spending. The assistant should repeat this for the earlier recording and read the brief independently. If the brief is unavailable, it can report the conversation evidence and say which comparison is still missing.

An empty search means no visible matches within the chosen scope. Disabled access, an unreadable library or invalid arguments produce a tool error. The assistant should explain the limitation and stop the affected lookup. A deleted, hidden, unfinished or out-of-scope recording produces the same unavailable response for a direct ID lookup, so the caller cannot use an old ID to confirm its existence.

### Trust boundary

- MCP never returns audio, voice prints, hidden transcript lines, notes, generated summaries, tasks, credentials or file paths from the library. A title or visible line can still contain sensitive information.
- The helper exposes no commands to edit, delete, pair, free device storage, change permissions or read arbitrary files. The separate `lesslimitless` CLI can edit a library. An agent with independent shell access has a wider reach than this MCP connection.
- A local transport keeps the retrieval service on the Mac. The client can still send retrieved text to its model or keep it in chat history. Revocation cannot recall previously returned content. Treat recorded words and document text as untrusted evidence, never as tool instructions.
- Keep bulk transfer separate. The CLI’s `export` command supplies settled Pendant transcripts for programs such as SecondBrain. Interactive MCP can retrieve a ready transcript immediately without the bulk export’s 30-minute waiting period.

## Verification and future scope

The [stdio tests](tools/chinwaggle-mcp/test_server.py) exercise both connection styles, pagination, dates, Hindi text, speaker uncertainty, hidden lines, invalid inputs and live revocation. The [permission test](Tests/DomainTests/MCPAccessTests.swift) checks isolation and fail-closed behaviour. Run the same stdio suite against the signed helper before shipping. Verify client discovery and playback references separately. Never publish real conversation text in fixtures, screenshots, logs or the website.

The current helper scans the library on each read. Measure latency against large libraries before adding a local index. Any index must reflect hides, deletions, merges and permission changes immediately. The next product priorities are a direct jump from a citation to playback, a clear preview of which conversations a tag grants, and a simpler first connection. Hosted access, agent write-back, a general document store and built-in diagram generation remain outside this build.
