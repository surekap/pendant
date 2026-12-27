"""Exercise the built Swift server over stdio with disposable, fictional recordings."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
SERVER = Path(os.environ.get("CHINWAGGLE_MCP_TEST_BINARY", HERE.parents[1] / ".build/debug/chinwaggle-mcp"))
FIXTURE = (HERE / "demo/library.json").read_bytes()


def request(method, params=None, request_id=1):
    return {"jsonrpc": "2.0", "id": request_id, "method": method, "params": params or {}}


def call(name, **arguments):
    return request("tools/call", {"name": name, "arguments": arguments})


class TranscriptServer(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.file = self.root / "library.json"
        self.file.write_bytes(FIXTURE)
        self.library = json.loads(FIXTURE)
        self.first, self.last = self.library["recordings"]
        self.grant = self.root / "mcp-access.json"
        self.grant.write_bytes((HERE / "demo/mcp-access.json").read_bytes())
        self.args = [str(SERVER), "--library", str(self.root)]

    def send(self, *messages, legacy=True):
        if legacy:
            messages = (request("initialize", {"protocolVersion": "2025-11-25"}, 0),
                        {"jsonrpc": "2.0", "method": "notifications/initialized"}, *messages)
        lines = [json.dumps(m) if isinstance(m, dict) else m for m in messages]
        proc = subprocess.run(self.args, input="\n".join(lines) + "\n", text=True,
                              capture_output=True, check=True, timeout=10)
        self.assertEqual(proc.stderr, "")
        replies = [json.loads(line) for line in proc.stdout.splitlines()]
        if legacy:
            self.assertEqual(replies.pop(0)["result"]["protocolVersion"], "2025-11-25")
        return replies

    def run_tool(self, name, **arguments):
        reply, = self.send(call(name, **arguments))
        result = reply["result"]
        self.assertFalse(result["isError"])
        self.assertEqual(json.loads(result["content"][0]["text"]), result["structuredContent"])
        return result["structuredContent"]

    def test_discovery_and_read_only_surface(self):
        meta = {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientInfo": {"name": "test", "version": "1"},
                "io.modelcontextprotocol/clientCapabilities": {}}
        discovery, listing, search = self.send(
            request("server/discover", {"_meta": meta}),
            request("tools/list", {"_meta": meta}, "list"),
            request("tools/call", {"_meta": meta, "name": "search_recordings"}, 3), legacy=False)
        self.assertIn("2026-07-28", discovery["result"]["supportedVersions"])
        for reply in (discovery, listing, search):
            self.assertEqual(reply["result"]["resultType"], "complete")
        for reply in (discovery, listing):
            self.assertEqual(reply["result"]["cacheScope"], "private")
            self.assertEqual(reply["result"]["ttlMs"], 0)
        self.assertEqual(listing["id"], "list")
        tools = listing["result"]["tools"]
        self.assertEqual([t["name"] for t in tools], ["search_recordings", "get_transcript"])
        self.assertTrue(all(t["annotations"]["readOnlyHint"] for t in tools))
        self.assertEqual(len(search["result"]["structuredContent"]["recordings"]), 2)
        for name in ("edit", "task", "export", "delete", "get_audio"):
            self.assertEqual(self.send(call(name))[0]["error"]["code"], -32602)

    def test_earlier_commitment_and_later_revision(self):
        latest = self.run_tool("search_recordings", query="HOSE", limit=1)
        earlier = self.run_tool("search_recordings", query="hose", offset=latest["nextOffset"])
        self.assertTrue(latest["recordings"][0]["match"]["speakerGuessed"])
        self.assertEqual(earlier["recordings"][0]["match"]["speaker"], "Dev")
        self.assertNotIn("nextOffset", earlier)
        lines = self.run_tool("get_transcript", recordingId=self.last["id"],
                              startSeconds=8, endSeconds=17)["lines"]
        self.assertEqual(len(lines), 1)
        self.assertIn("cancelled", lines[0]["text"])
        self.assertEqual(lines[0]["segmentId"], self.last["transcriptSegments"][1]["id"])
        self.assertEqual(lines[0]["spokenAt"], "2026-11-26T05:30:08Z")
        self.assertEqual(self.file.read_bytes(), FIXTURE)
        self.assertEqual(set(self.root.iterdir()), {self.file, self.grant})

    def test_hindi_dates_speakers_and_paging(self):
        results = self.run_tool("search_recordings", query="पानी", speaker="Mira", tag="GARDEN",
                                **{"from": "2026-11-03", "to": "2026-11-08"})["recordings"]
        self.assertEqual([r["recordingId"] for r in results], [self.first["id"]])
        self.assertEqual(results[0]["match"]["language"], "hi")
        page = self.run_tool("get_transcript", recordingId=self.first["id"], limit=1)
        tail = self.run_tool("get_transcript", recordingId=self.first["id"], offset=page["nextOffset"])
        self.assertEqual([line["language"] for line in tail["lines"]], ["hi", "en"])
        self.assertNotIn("nextOffset", tail)
        self.assertEqual(self.run_tool("search_recordings", query="पानी", speaker="Dev")["recordings"], [])
        self.assertEqual(self.run_tool("search_recordings", to="2026-10-01")["recordings"], [])

    def test_tag_scope_hidden_lines_and_private_fields(self):
        self.last["tags"] = ["elsewhere"]
        self.first["hiddenSegmentIDs"] = [self.first["transcriptSegments"][2]["id"]]
        self.first["speakerPrints"] = {"Speaker 1": [123.45]}
        self.first["generatedArtifacts"] = [{"kind": "summary", "text": "Private summary",
                                              "createdAt": 1793854910, "id": self.last["id"]}]
        self.file.write_text(json.dumps(self.library))
        self.assertEqual(self.run_tool("search_recordings", query="hose")["recordings"], [])
        self.assertEqual(self.run_tool("search_recordings", tag="elsewhere")["recordings"], [])
        denied, = self.send(call("get_transcript", recordingId=self.last["id"]))
        self.assertTrue(denied["result"]["isError"])
        visible = self.run_tool("get_transcript", recordingId=self.first["id"])
        self.assertEqual(len(visible["lines"]), 2)
        output = json.dumps([visible, self.run_tool("search_recordings"), denied])
        for secret in ("hose", "private note", "123.45", "Private summary", self.last["id"], "Fictional Pendant"):
            self.assertNotIn(secret, output)

    def test_private_recordings_do_not_exist_here(self):
        unknown, = self.send(call("get_transcript", recordingId="00000000-0000-0000-0000-000000000009"))
        for tag in ("Private", "PRIVATE"):
            self.last["tags"] = ["garden", tag]
            self.file.write_text(json.dumps(self.library))
            for arguments in ({}, {"query": "hose"}, {"tag": "private"}, {"tag": "garden"}):
                found = self.run_tool("search_recordings", **arguments)["recordings"]
                self.assertNotIn(self.last["id"], [r["recordingId"] for r in found])
            self.assertEqual(self.send(call("get_transcript", recordingId=self.last["id"]))[0], unknown)
        self.grant.write_text('{"enabled": true, "tag": "Private"}')
        self.assertEqual(self.run_tool("search_recordings")["recordings"], [])

    def test_rejects_invalid_parameters_and_recovers(self):
        for arguments in ({"limit": True}, {"limit": 41}, {"offset": -1}, {"offset": 0.5},
                          {"from": "2026-02-29"}, {"from": "2026-01-01", "to": "2025-01-01"},
                          {"library": ".."}, {"query": ["hose"]}, {"query": "   "}):
            self.assertTrue(self.send(call("search_recordings", **arguments))[0]["result"]["isError"])
        malformed, unknown, ping = self.send("{", request("edit"), request("ping"))
        self.assertEqual(malformed["error"]["code"], -32700)
        self.assertEqual(unknown["error"]["code"], -32601)
        self.assertEqual(ping["result"], {})

    def test_live_revocation_and_scope_changes(self):
        with subprocess.Popen(self.args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as proc:
            def exchange(message):
                print(json.dumps(message), file=proc.stdin, flush=True)
                return json.loads(proc.stdout.readline())["result"]
            try:
                exchange(request("initialize", {"protocolVersion": "2025-11-25"}))
                query = call("get_transcript", recordingId=self.last["id"])
                self.assertFalse(exchange(query)["isError"])
                for rule in ({"enabled": False, "tag": ""}, {"enabled": True, "tag": "other"},
                             {"enabled": True}, {}):
                    self.grant.write_text(json.dumps(rule))
                    self.assertTrue(exchange(query)["isError"])
                self.grant.unlink()
                self.assertTrue(exchange(call("search_recordings"))["isError"])
                self.grant.write_text('{"enabled": true, "tag": ""}')
                self.assertFalse(exchange(query)["isError"])
            finally:
                proc.stdin.close()
                proc.wait(timeout=5)

    def test_no_default_library_and_no_linked_library(self):
        self.assertNotEqual(subprocess.run([str(SERVER)], capture_output=True, timeout=5).returncode, 0)
        original = self.root / "other.json"
        self.file.rename(original)
        self.assertTrue(self.send(call("search_recordings"))[0]["result"]["isError"])
        self.assertFalse(self.file.exists())
        self.file.symlink_to(original)
        self.assertTrue(self.send(call("search_recordings"))[0]["result"]["isError"])


if __name__ == "__main__":
    unittest.main()
