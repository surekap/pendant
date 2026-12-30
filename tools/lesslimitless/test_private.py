"""Private recordings and the command-line tool, with a made-up library. Run after `swift build --product lesslimitless`."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
TOOL = Path(os.environ.get("LESSLIMITLESS_TEST_BINARY", HERE.parents[1] / ".build/debug/lesslimitless"))
FIXTURE = json.loads((HERE.parent / "chinwaggle-mcp/demo/library.json").read_bytes())
TASK = "D1000001-2F40-4146-B419-FE7184A425AB"


class PrivateRecordings(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.file = self.root / "library.json"
        library = json.loads(json.dumps(FIXTURE))
        self.open, self.secret = library["recordings"]
        self.secret["tags"] = ["garden", "PRIVATE"]
        self.secret["actionItems"] = [{"id": TASK, "text": "Get a quote", "state": "open"}]
        self.file.write_text(json.dumps(library))

    def run_tool(self, *args):
        return subprocess.run([str(TOOL), "--library", str(self.root), *args], capture_output=True, text=True, timeout=20)

    def output(self, *args):
        done = self.run_tool(*args)
        self.assertEqual(done.returncode, 0, done.stderr)
        return json.loads(done.stdout)

    def stored(self):
        return next(r for r in json.loads(self.file.read_text())["recordings"] if r["id"] == self.secret["id"])

    def test_lists_leave_it_out(self):
        for args in (["search", "hose"], ["list"], ["list", "--tag", "private"], ["tasks", "--state", "all"], ["day", "2026-11-26"], ["export"]):
            text = json.dumps(self.output(*args))
            for secret in (self.secret["id"], self.secret["title"], "quote"):
                self.assertNotIn(secret, text, args)
        self.assertEqual([r["id"] for r in self.output("list")], [self.open["id"]])

    def test_a_row_that_was_merged_into_it_stays_out_too(self):
        merges = self.root / "merged-recordings.json"
        merges.write_text(json.dumps({"entries": [{"id": self.open["id"], "into": self.secret["id"], "at": 1900000000}]}))
        self.assertEqual(self.output("list"), [])
        self.assertEqual(self.run_tool("show", self.open["id"]).returncode, 1)
        self.assertEqual(len(self.output("--include-private", "list")), 2)
        merges.write_text("{")
        self.assertEqual(self.run_tool("list").returncode, 1)

    def test_no_command_shows_or_changes_it(self):
        before = self.file.read_bytes()
        unknown = self.run_tool("show", "ABCDEF12").stderr.replace("ABCDEF12", "X")
        for args in (["show"], ["transcript"], ["transcribe"], ["edit", "--remove-tag", "Private"], ["edit", "--title", "x"]):
            done = self.run_tool(args[0], self.secret["id"], *args[1:])
            self.assertEqual(done.returncode, 1, args)
            self.assertEqual(done.stderr.replace(self.secret["id"], "X"), unknown, args)
        for args in (["task", "add", self.secret["id"], "x"], ["task", "done", TASK], ["task", "delete", TASK], ["task", "edit", TASK, "x"]):
            self.assertEqual(self.run_tool(*args).returncode, 1, args)
        self.assertEqual(self.file.read_bytes(), before)

    def test_the_option_shows_and_changes_it(self):
        option = "--include-private"
        self.assertEqual(len(self.output(option, "list")), 2)
        self.assertEqual(self.output("show", self.secret["id"], option)["summary"]["title"], self.secret["title"])
        self.assertEqual(len(self.output("search", option, "quote")), 1)
        self.output("task", "done", TASK, option)
        self.output("edit", self.secret["id"], "--remove-tag", "private", option)
        self.assertEqual(self.stored()["tags"], ["garden"])
        self.assertEqual(self.output("show", self.secret["id"])["tasks"][0]["state"], "completed")

    def test_export_has_no_option(self):
        done = self.run_tool("export", "--include-private")
        self.assertEqual(done.returncode, 1)
        self.assertNotIn(self.secret["title"], done.stdout)

    def test_the_mark_can_be_set(self):
        reply = self.output("edit", self.open["id"], "--add-tag", "Private")
        self.assertEqual(reply, {"id": self.open["id"].upper(), "status": "private"})
        self.assertEqual(self.output("list"), [])


if __name__ == "__main__":
    unittest.main()
