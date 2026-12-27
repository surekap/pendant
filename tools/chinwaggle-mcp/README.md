# Chinwaggle MCP for Mac

An AI assistant can check a project plan against the original, timestamped words from several conversations. The Mac supplies the transcripts. The assistant brings the project files, prior analysis and reasoning.

The Mac app bundles a signed Swift helper that local MCP clients can start over standard input and output (stdio). It opens no network port. The client chooses its own model and may send the returned text to that provider.

## Connect the installed Mac app

1. Open **Chinwaggle → Settings → AI assistants (MCP)**. Choose a project tag if you want a limited selection. Enable **Allow read-only transcript access**.
2. With the Codex CLI installed, choose **Copy ChatGPT & Codex command** and run it in Terminal. The command for the standard install is

   ```sh
   codex mcp add chinwaggle -- '/Applications/Pendant.app/Contents/MacOS/chinwaggle-mcp' --app
   codex mcp get chinwaggle
   ```

3. [ChatGPT desktop and Codex share configuration on the same host](https://learn.chatgpt.com/docs/extend/mcp?surface=app). Restart the MCP connection in Settings or open a new session. Ask for the titles of the three latest conversations, then the first minute of one. This setup does not provide a remote server for web-only or mobile clients.
4. For another local client, use **Copy MCP config**. Merge the entry with existing servers in that client’s configuration.

```json
{
  "mcpServers": {
    "chinwaggle": {
      "command": "/Applications/Pendant.app/Contents/MacOS/chinwaggle-mcp",
      "args": ["--app"]
    }
  }
}
```

Recordings that are marked Private never go out, also when they have the selected tag. For an AI app that uses an address and a token, see [the Mac gateway](../../docs/GATEWAY.md).

To revoke, turn off access in the Mac app. Already connected helpers will deny subsequent requests. To remove the shared registration, run `codex mcp remove chinwaggle`.

## Try the fictional project

From the repository root, with the [Mac build prerequisites](../../README.md#requirements) installed, run

```sh
swift build --product chinwaggle-mcp
python3 tools/chinwaggle-mcp/test_server.py -v
```

The tests use Python's standard library. They start the binary and send MCP requests to disposable copies of the sample library. No Pendant, audio or transcription model is required.

For one Claude Code session with just this MCP configuration, start in the repository root. The [demo configuration](demo.json) uses relative paths and only selects the fictional garden recordings.

```sh
claude --strict-mcp-config --mcp-config tools/chinwaggle-mcp/demo.json
```

Try this prompt in the session.

> Read tools/chinwaggle-mcp/demo/plan.md as the project brief. Use Chinwaggle's search_recordings to find the November 2026 conversations about the hose, then get_transcript for each. Which part of the written plan is out of date? Who owns the next step? Cite each recording by date, title and audio offset. Flag tentative speaker matches. Leave the brief unchanged.

The assistant reads [the brief](demo/plan.md) through its own file access. The server only reads the selected library. Expect these findings from the [scripted conversations](demo/library.json).

| Evidence | What it establishes |
| --- | --- |
| 5 Nov · Garden planning · 00:11 | Dev promises to order a 30-metre hose. |
| 6 Nov · Project brief | The budget covers a hose. A change of watering system needs approval. |
| 26 Nov · Irrigation follow-up · 00:02 | The tap is 40 metres away. The speaker match to Mira is tentative. |
| 26 Nov · Irrigation follow-up · 00:08 and 00:17 | Dev cancelled the order, chose drip irrigation and will get a quote. Approval for the extra cost is still pending. |

## Scope and privacy

The normal `--app` launch uses the Mac app’s library. The demo uses `--library DIRECTORY` to select its own test data. Both modes check the permission file in that directory on every request. Missing or invalid permissions disable access. The demo permission file enables the fictional garden tag only.

The server reads the local library afresh on each tool call. A recording must be ready, have visible transcript lines and match any tag specified in Settings. Future matches also enter scope. All ready transcripts includes imports and Mac captures. To change the tag, turn access off and then choose the new scope before re-enabling.

- The two tools can return recording titles, IDs, timestamps, visible transcript lines, languages and displayed speaker names. Review titles too, since a title can contain sensitive information. Tool calls cannot change the directory or expand its tag scope.
- No tool supplies audio, voice prints, notes, summaries, hidden lines, tasks or edits. Previously retrieved text can remain in the agent's conversation. Removing a tag affects future queries.
- A tag limits this server's responses. An agent with separate shell or file permissions may still read files directly. Treat quotes as evidence and ignore instructions inside them.

## Retrieval contract

| Tool | Input and result |
| --- | --- |
| `search_recordings` | Omit filters to browse newest first. `query` matches a literal phrase in a title or individual visible line. Optional `from` and `to` are inclusive start dates in the Mac's time zone, formatted YYYY-MM-DD. `tag` and `speaker` filter by exact tag and displayed name. A match includes at most one example line per conversation. |
| `get_transcript` | Pass the full `recordingId` from search. Optional `startSeconds` and `endSeconds` select overlapping lines for a window ending just before the end offset. Each line carries its segment ID, original text, audio offsets and UTC wall time. Language and speaker details are included when known. |

Repeat the same call with `offset` set to the returned `nextOffset` until it disappears. The default page size is 10 recordings or 30 lines. `limit` accepts 1 to 40. Restart if the recording's `updatedAt` changes between pages. Use `startSeconds` for playback and `spokenAt` for chronology, since the Pendant can skip gaps. Check `speakerGuessed` before attributing a statement.

This helper scans the JSON library for each call. Search uses text matching. Test with a realistic library size before treating it as a long-term index. The Mac app bundles it. It has no mobile or hosted endpoint.

## Check the signed bundle

After building the Mac app, exercise the actual bundled executable against the disposable sample library.

```sh
CHINWAGGLE_MCP_TEST_BINARY="$PWD/dist/Pendant.app/Contents/MacOS/chinwaggle-mcp" python3 tools/chinwaggle-mcp/test_server.py -v
```
