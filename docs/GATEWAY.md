# The Mac gateway

The gateway lets other apps on the same Mac read the Chinwaggle library. It is a small server inside the Mac app. It listens only on `127.0.0.1`. It is off until the owner turns it on in **Settings > Connected Apps**.

This document is for a person who writes an app that reads from the gateway. The reasons for the design are in [the design document](superpowers/specs/2026-12-27-mac-gateway-design.md).

## Rules for each client

- The owner allows each app. An allowed app can read all recordings, except those that are marked Private.
- Chinwaggle does not control what an app does with the data. The consent sheet tells this to the owner.
- When the gateway sends `item.removed`, delete your copy. Also delete what you made from it, for example search data.
- Ignore fields, types and device kinds that you do not know. New ones can come at any time. A change that breaks a client gets a new path, `/v3`.

## Address

`http://127.0.0.1:8766`

To use another port, set it and start the app again:

```sh
defaults write capital.sureka.pendant Pendant.gatewayPort -int 8770
```

- Send `Host: 127.0.0.1:8766` or `Host: localhost:8766`. Normal HTTP libraries do this.
- Do not send an `Origin` header. The gateway refuses it, so a web page cannot use the gateway.
- Each connection has one request. At most 8 requests can run at the same time.
- The gateway works only while the Mac app runs. When it does not answer, try again later. Nothing is lost.
- While the Mac app is closed, another program on the Mac can use the port. Before you send the token, you cannot see who answers. The token gives access only to this gateway.

## Connect

1. Ask for access:

   ```sh
   curl -s http://127.0.0.1:8766/v2/connect \
     -d '{"name": "Secondbrain", "scopes": ["items.read", "transcripts.read", "summaries.read"]}'
   ```

   The answer has the status 202:

   ```json
   {"status": "waiting", "id": "…", "code": "482913", "expiresAt": "…", "scopes": ["items.read", "transcripts.read", "summaries.read"]}
   ```

2. Show the code. The Mac shows the same code to the owner. Keep `id` secret, because it gives the token.
3. Ask for the decision with `GET /v2/connect/<id>`, for example each 2 seconds.

   | Answer | Meaning |
   |---|---|
   | 202, `"status": "waiting"` | The owner did not decide yet. |
   | 200, `"status": "allowed"` | The answer has `token`, `client` and `scopes`. It comes one time. Save the token. |
   | 200, `"status": "denied"` | The owner said no. |
   | 404 | The request is not known, or its 10 minutes are over. |

4. Send the token with each other request: `Authorization: Bearer <token>`.

- Look at `scopes` in the answer. The owner can allow less than you asked for.
- One request can wait at a time. When another app waits, the answer is 503.
- To get more scopes, send the present token with `POST /v2/connect`. The client and the token stay the same, so the answer has no `token`. Then read from the start (step 5 below), to get the new parts of old items.
- For an app that cannot ask, the owner can make a token in Settings with **Add an App by Hand**.

## Scopes

| Scope | Gives |
|---|---|
| `items.read` | Title, times, state, tags, languages and device kind. Each client has it. |
| `transcripts.read` | Visible lines, speakers and times |
| `summaries.read` | Summary, decisions, open questions and tasks |
| `notes.read` | The owner's notes |
| `media.read` | A small audio copy (AAC). It also has the sound of hidden lines. |
| `devices.read` | The devices and their events |

No scope gives voice prints, the text of hidden lines, or draft text.

## Requests

| Request | Scope | Answer |
|---|---|---|
| `GET /v2/hello` | none | `contract`, `libraryId`, `client`, `scopes` |
| `GET /v2/changes?since=<cursor>&limit=<n>&wait=<seconds>` | `items.read` | The changes after the cursor |
| `GET /v2/items/<id>` | `items.read` | One item, with the parts that the scopes allow |
| `GET /v2/items/<id>/audio` | `media.read` | The audio. The Mac can need some minutes to make it. |
| `GET /v2/devices` | `devices.read` | The devices |
| `POST /mcp` | `items.read` and `transcripts.read` | MCP, see below |

An error has this form: `{"error": {"code": "not_found", "message": "…"}}`

| Status | Code | What to do |
|---|---|---|
| 400 | `bad_request` | Correct the request. |
| 401 | `unauthorized` | The token is wrong or removed. Ask for access again. |
| 403 | `forbidden` | The scope is missing, or the headers are not allowed. |
| 404 | `not_found` | There is no such item for this client. Remove your copy. A private item gives the same answer. |
| 405 | `wrong_method` | Use the method in the `Allow` header. |
| 410 | `unknown_cursor` | Start again without a cursor. |
| 413 | `too_large` | Send less. |
| 503 | `unavailable` | Try again later. An unreadable library gives this answer, and never an empty list. |

## Changes

```json
{
  "changes": [
    {"type": "item.transcribed", "id": "…", "revision": 1798348200000, "changedAt": "2026-12-27T05:10:00Z"},
    {"type": "item.merged", "id": "…", "into": "…", "revision": 1798348260000, "changedAt": "…"},
    {"type": "item.removed", "id": "…", "revision": 1798348320000, "changedAt": "…"},
    {"type": "device.connected", "id": "pendant-3f2a…", "changedAt": "…"}
  ],
  "cursor": "k7Qx.4182",
  "more": false
}
```

| Type | What to do |
|---|---|
| `item.stored`, `item.transcribed`, `item.updated` | Get the item. |
| `item.merged` | Remove your copy, and get the item `into`. |
| `item.removed` | Remove your copy. |
| `device.connected`, `device.disconnected`, `device.updated` | Get the devices. |

- Each item is in the list one time, with its last change. A client can be offline for a year and still get everything.
- `limit` is 100 when you do not give it, and at most 500. When `more` is true, ask again with the new cursor.
- With `wait`, the answer comes when something changes, or after that number of seconds. The maximum is 60. A newer request of the same client with `wait` ends the older one.
- `changedAt` is the time when the gateway saw the change. It is not always the time when the change was made.

### The steps of a client

1. Ask for the changes with your saved cursor.
2. For the first three types, get the item. If its `revision` is not lower than yours, save the parts that are there. The same revision can have more parts after you got more scopes. If the answer is 404, remove your copy.
3. For `item.merged` and `item.removed`, remove your copy.
4. Save the new cursor together with these changes. The next request with this cursor tells the Mac that you got the changes. The owner can then see that your app got a request to remove a copy.
5. After a 410, or when you read from the start for another reason, read without a cursor until `more` is false. Then always remove each copy that was not in the list. This list does not show old removals.

You can do each step again without harm.

## An item

The design document shows a [full example](superpowers/specs/2026-12-27-mac-gateway-design.md#7-an-item-in-contract-v2). These points are easy to miss:

- A part that is **not there** says nothing: keep what you have. The text changes now, or the scopes do not allow the part. A part that is **null** is empty now.
- `transcript` is there only with the state `ready`. The text goes out when the audio did not change for 30 minutes.
- A recording that Chinwaggle does not transcribe stays in the state `processing`.
- `transcript.hash` changes only when the text, the times or the speakers change. Use it to skip expensive work.
- `speaker.attribution` is `confirmed`, `guessed` or `none`. Do not show a guess as a fact.
- `summary.text` can be null when there are only tasks, decisions or questions.
- `personId`, `producer` and `clockUncertaintySeconds` are null now. Their places are kept.

## Devices

- `connected` is null when the Mac cannot know it. This is so for the iPhone, and for the Pendant while the iPhone collects.
- `lastContact` of the Mac is null, because the Mac is the device that answers.

## MCP

`POST /mcp` has the same two tools as the [MCP helper](../tools/chinwaggle-mcp/README.md): `search_recordings` and `get_transcript`. Use it for an AI app that can send a token to a local address. The switch and the tag of the helper do not count here.

A client that uses only the MCP never asks for changes. So it cannot get a request to remove a copy. The owner sees this on the page of the recording.

## Files in the library folder

| File | Content |
|---|---|
| `gateway-clients.json` | Names, scopes, and the SHA-256 hash of each token. Only the owner's account can read it. |
| `gateway-ledger.json` | One row for each item: ID, revision, state. No text. |
| `gateway-reads.json` | Which client read which item, and when. No text. |

- When `gateway-clients.json` is damaged, no app has access. Settings says so, and the owner decides to start again.
- When `gateway-ledger.json` is lost or damaged, a new one starts. Old cursors then give 410.

## The limit of this protection

The gateway gives order and an overview. It is not a wall inside the Mac. A program that runs under the owner's macOS account can also open the library folder directly.
