"""Tests for receiver.py and compare.py.

They run only on 127.0.0.1 with port 0 and in temporary folders. They use no real recording,
name, address or key. Run: python3 -m unittest tools/phone-test/test_receiver.py
"""
import hashlib
import http.client
import io
import json
import os
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import compare  # noqa: E402
import receiver  # noqa: E402

COMPARE = os.path.join(HERE, "compare.py")
REPO = os.path.realpath(os.path.join(HERE, "..", ".."))
PENDANT_ID = "test-pendant-id"
MB = 1024 * 1024


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def tree(folder):
    """Every path below folder, except the key file."""
    found = []
    for root, dirs, files in os.walk(folder):
        for name in dirs + files:
            full = os.path.join(root, name)
            rel = os.path.relpath(full, folder)
            if rel != receiver.KEY_FILE_NAME:
                found.append(rel)
    return sorted(found)


class ReceiverCase(unittest.TestCase):
    timeout = 5

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="receiver-test-")
        self.addCleanup(self._cleanup)
        self.folder = os.path.join(self.tmp, "received")
        self.start()

    def _cleanup(self):
        import shutil
        shutil.rmtree(self.tmp, ignore_errors=True)

    def start(self):
        self.server = receiver.make_server("127.0.0.1", 0, self.folder, PENDANT_ID, timeout=self.timeout)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.stop)
        with open(os.path.join(self.folder, receiver.KEY_FILE_NAME)) as f:
            self.key = f.read().strip()

    def stop(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(5)

    def request(self, method, path, body=None, headers=None, key="default"):
        h = dict(headers or {})
        if key == "default":
            key = self.key
        if key is not None:
            h["Authorization"] = "Bearer " + key
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        try:
            conn.request(method, path, body=body, headers=h)
            r = conn.getresponse()
            return r.status, r.read()
        finally:
            conn.close()

    def put(self, name, data, digest="auto", **kw):
        headers = {}
        if digest == "auto":
            digest = sha(data)
        if digest is not None:
            headers["X-SHA256"] = digest
        return self.request("PUT", "/pages/" + name, body=data, headers=headers, **kw)

    def raw(self, payload: bytes, read=True):
        """Send raw bytes; return the answer bytes (b'' if the server closes)."""
        s = socket.create_connection(("127.0.0.1", self.port), timeout=10)
        try:
            s.sendall(payload)
            if not read:
                return b""
            chunks = []
            while True:
                try:
                    c = s.recv(65536)
                except socket.timeout:
                    break
                if not c:
                    break
                chunks.append(c)
            return b"".join(chunks)
        finally:
            s.close()

    def raw_put(self, path: str, extra_headers: str, body: bytes = b"", auth=True):
        head = f"PUT {path} HTTP/1.1\r\nHost: x\r\n"
        if auth:
            head += f"Authorization: Bearer {self.key}\r\n"
        head += f"X-SHA256: {sha(body)}\r\n" + extra_headers + "\r\n"
        return self.raw(head.encode("utf-8") + body)

    @staticmethod
    def status_of(answer: bytes):
        return int(answer.split(b" ", 2)[1]) if answer.startswith(b"HTTP/") else None

    def stored(self):
        return tree(self.folder)


class StartRules(unittest.TestCase):
    def test_address_rules(self):
        for ok in ["100.64.0.0", "100.64.0.1", "100.100.100.100", "100.127.255.255", "127.0.0.1"]:
            receiver.check_address(ok)
        for bad in ["100.63.255.255", "100.128.0.0", "192.168.1.5", "10.0.0.1", "0.0.0.0", "::1",
                    "127.0.0.2", "localhost", "", "100.64.0", "100.64.0.1/10", "fd7a:115c:a1e0::1"]:
            with self.assertRaises(ValueError, msg=bad):
                receiver.check_address(bad)

    def test_folder_inside_library_is_refused(self):
        lib = os.path.join(os.path.expanduser("~"), "Library")
        for sub in ["Caches/receiver-test-never-created", "", "Application Support/receiver-test-never-created"]:
            with self.assertRaises(ValueError, msg=sub):
                receiver.check_folder(os.path.join(lib, sub))

    def test_folder_that_leads_into_library_is_refused(self):
        lib = os.path.join(os.path.expanduser("~"), "Library")
        with tempfile.TemporaryDirectory() as tmp:
            link = os.path.join(tmp, "link")
            os.symlink(os.path.join(lib, "Caches"), link)
            with self.assertRaises(ValueError):
                receiver.check_folder(os.path.join(link, "receiver-test-never-created"))
            with self.assertRaises(ValueError):
                receiver.check_folder(link)
        relative = os.path.relpath(os.path.join(lib, "Caches", "receiver-test-never-created"))
        with self.assertRaises(ValueError):
            receiver.check_folder(relative)
        dotted = os.path.join(os.path.expanduser("~"), "Documents", "..", "Library", "Caches", "receiver-test-never-created")
        with self.assertRaises(ValueError):
            receiver.check_folder(dotted)

    def test_folder_inside_repository_is_refused(self):
        for sub in ["", "tools/phone-test/received-never-created", "x"]:
            with self.assertRaises(ValueError, msg=sub):
                receiver.check_folder(os.path.join(REPO, sub))

    def test_pendant_id_rules(self):
        receiver.check_pendant_id("abc-DEF_1.2")
        for bad in ["", ".", "..", "a/b", "a b", "a\n", "é"]:
            with self.assertRaises(ValueError, msg=repr(bad)):
                receiver.check_pendant_id(bad)

    def test_make_server_refuses_bad_input_and_creates_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(ValueError):
                receiver.make_server("192.168.1.5", 0, os.path.join(tmp, "f"), PENDANT_ID)
            self.assertEqual(os.listdir(tmp), [])


class KeyFile(ReceiverCase):
    def test_key_is_32_random_bytes_mode_600(self):
        self.assertRegex(self.key, r"\A[0-9a-f]{64}\Z")
        path = os.path.join(self.folder, receiver.KEY_FILE_NAME)
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)

    def test_key_is_kept_at_second_start(self):
        old = self.key
        self.stop()
        self.addCleanup(lambda: None)
        server = receiver.make_server("127.0.0.1", 0, self.folder, PENDANT_ID)
        try:
            with open(os.path.join(self.folder, receiver.KEY_FILE_NAME)) as f:
                self.assertEqual(f.read().strip(), old)
        finally:
            server.server_close()
        # setUp's cleanup calls stop() again: make it harmless
        self.server = receiver.make_server("127.0.0.1", 0, self.folder, PENDANT_ID)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def test_two_folders_get_two_keys(self):
        with tempfile.TemporaryDirectory() as tmp:
            s = receiver.make_server("127.0.0.1", 0, os.path.join(tmp, "other"), PENDANT_ID)
            try:
                with open(os.path.join(tmp, "other", receiver.KEY_FILE_NAME)) as f:
                    self.assertNotEqual(f.read().strip(), self.key)
            finally:
                s.server_close()

    def test_start_prints_key_file_path_not_key(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = io.StringIO()
            with mock.patch.object(sys, "stdout", out), mock.patch.object(sys, "stderr", out):
                s = receiver.make_server("127.0.0.1", 0, os.path.join(tmp, "f"), PENDANT_ID, announce=True)
                with open(os.path.join(tmp, "f", receiver.KEY_FILE_NAME)) as f:
                    key = f.read().strip()
                s.server_close()
            self.assertIn(os.path.join(os.path.realpath(tmp), "f", receiver.KEY_FILE_NAME), out.getvalue())
            self.assertNotIn(key, out.getvalue())


class Auth(ReceiverCase):
    def test_hello(self):
        status, body = self.request("GET", "/hello")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"pendantID": PENDANT_ID})

    def test_missing_or_wrong_key_gives_401(self):
        wrong = "0" * 64
        for key in [None, wrong, "", self.key[:-1], self.key + "0"]:
            status, _ = self.request("GET", "/hello", key=key)
            self.assertEqual(status, 401, msg=repr(key))
        status, _ = self.request("GET", "/hello", headers={"Authorization": "Basic " + self.key}, key=None)
        self.assertEqual(status, 401)
        status, _ = self.request("GET", "/hello", headers={"Authorization": self.key}, key=None)
        self.assertEqual(status, 401)
        status, _ = self.request("GET", "/hello", headers={"Authorization": "Bearer \u00e9"}, key=None)
        self.assertEqual(status, 401)

    def test_wrong_key_stores_nothing_for_put_and_log(self):
        self.assertEqual(self.put("1/2/3-4.raw", b"abc", key="0" * 64)[0], 401)
        self.assertEqual(self.request("POST", "/log", body=b"x\n", key="0" * 64)[0], 401)
        self.assertEqual(self.stored(), [])

    def test_key_is_checked_before_the_body_is_read(self):
        # The client promises 1 MB and sends nothing. A wrong key must get 401 at once.
        answer = self.raw(
            b"PUT /pages/1/2/3-4.raw HTTP/1.1\r\nHost: x\r\nContent-Length: 1048576\r\n"
            b"Authorization: Bearer wrong\r\nX-SHA256: " + b"0" * 64 + b"\r\n\r\n")
        self.assertEqual(self.status_of(answer), 401)

    def test_unknown_path_and_method(self):
        self.assertEqual(self.request("GET", "/nothing")[0], 404)
        self.assertIn(self.request("DELETE", "/pages/1/2/3-4.raw")[0], (404, 405, 501))
        self.assertEqual(self.request("GET", "/nothing", key=None)[0], 401)


class PutPages(ReceiverCase):
    def page_path(self, s="1", r="2", seq="3", pg="4"):
        return os.path.join(self.folder, "pages", s, r, f"{seq}-{pg}.raw")

    def test_store_page(self):
        data = os.urandom(5000)
        status, body = self.put("1/2/3-4.raw", data)
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"sha256": sha(data)})
        with open(self.page_path(), "rb") as f:
            self.assertEqual(f.read(), data)
        self.assertEqual(stat.S_IMODE(os.stat(self.page_path()).st_mode), 0o600)
        self.assertEqual(self.stored(), ["pages", "pages/1", "pages/1/2", "pages/1/2/3-4.raw"])

    def test_zero_names_and_large_numbers(self):
        self.assertEqual(self.put("0/0/0-0.raw", b"a")[0], 200)
        self.assertEqual(self.put("1700000000/12/987654/321.raw".replace("987654/321", "987654-321"), b"a")[0], 200)

    def test_empty_page(self):
        self.assertEqual(self.put("1/2/3-4.raw", b"")[0], 200)
        self.assertEqual(os.path.getsize(self.page_path()), 0)

    def test_same_page_again_gives_200(self):
        data = b"same page"
        self.assertEqual(self.put("1/2/3-4.raw", data)[0], 200)
        status, body = self.put("1/2/3-4.raw", data)
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"sha256": sha(data)})

    def test_other_content_same_name_gives_409_and_first_stays(self):
        self.assertEqual(self.put("1/2/3-4.raw", b"first")[0], 200)
        self.assertEqual(self.put("1/2/3-4.raw", b"second")[0], 409)
        with open(self.page_path(), "rb") as f:
            self.assertEqual(f.read(), b"first")
        self.assertEqual(self.stored(), ["pages", "pages/1", "pages/1/2", "pages/1/2/3-4.raw"])

    def test_wrong_hash_gives_422_and_stores_nothing(self):
        status, _ = self.put("1/2/3-4.raw", b"abc", digest=sha(b"other"))
        self.assertEqual(status, 422)
        self.assertEqual(self.stored(), [])

    def test_missing_or_malformed_hash_gives_400(self):
        for d in [None, "", "abc", "g" * 64, sha(b"abc") + "0", sha(b"abc")[:-1]]:
            status, _ = self.put("1/2/3-4.raw", b"abc", digest=d)
            self.assertEqual(status, 400, msg=repr(d))
        self.assertEqual(self.stored(), [])

    def test_upper_case_hash_is_accepted(self):
        self.assertEqual(self.put("1/2/3-4.raw", b"abc", digest=sha(b"abc").upper())[0], 200)

    def test_bad_names_give_400_and_write_nothing(self):
        bad = [
            "../2/3-4.raw", "1/../3-4.raw", "1/2/../3-4.raw", "../../../x-1.raw",
            "%2e%2e/2/3-4.raw", "1/%2e%2e/3-4.raw", "1%2f2/3-4.raw", "1/2%2f3-4.raw", "1/2/3-4%2eraw",
            "%2E%2E%2F2/3-4.raw", "1//2/3-4.raw", "1/2//3-4.raw", "/1/2/3-4.raw",
            "1\\2/3-4.raw", "1/2\\3-4.raw", "1/2/3-4.raw%00", "1/2/3%00-4.raw", "1%00/2/3-4.raw",
            "1/2/3-4.raw%0a", "1/2/3-4.raw%0d%0a", "1/2/3-4.raw/", "1/2/3-4.raw/x", "1/2/3-4.raw?x=1",
            "1/2/3-4.raw#a", "1/2/3-4.RAW", "1/2/3-4.rawx", "1/2/3-4", "1/2/3_4.raw", "1/2/34.raw",
            "a/2/3-4.raw", "1/b/3-4.raw", "1/2/c-4.raw", "1/2/3-d.raw", "-1/2/3-4.raw", "1/2/-3-4.raw",
            "+1/2/3-4.raw", "1/2/3-+4.raw", "1.0/2/3-4.raw", "1 /2/3-4.raw", "1%20/2/3-4.raw",
            "01/2/3-4.raw", "1/02/3-4.raw", "1/2/03-4.raw", "1/2/3-04.raw", "00/2/3-4.raw",
            "\u0661/2/3-4.raw", "%D9%A1/2/3-4.raw", "1/2/3-4.raw/../../x", "1/2", "1", "", "1/2/3/4-5.raw",
            "1/2/" + "9" * 40 + "-4.raw", "1/2/3-" + "9" * 40 + ".raw", "*/2/3-4.raw", "~/2/3-4.raw",
            "./2/3-4.raw", "1/./3-4.raw", "1/2/.-4.raw", "1/2/3-4.raw%2f..",
        ]
        for name in bad:
            answer = self.raw_put("/pages/" + name, "Content-Length: 3\r\n", b"abc")
            self.assertEqual(self.status_of(answer), 400, msg=name)
        self.assertEqual(self.stored(), [])

    def test_bad_name_is_refused_even_with_good_hash_and_before_body(self):
        answer = self.raw(
            b"PUT /pages/../2/3-4.raw HTTP/1.1\r\nHost: x\r\nContent-Length: 1048576\r\nAuthorization: Bearer "
            + self.key.encode() + b"\r\nX-SHA256: " + b"0" * 64 + b"\r\n\r\n")
        self.assertEqual(self.status_of(answer), 400)

    def test_pages_without_the_prefix_and_other_roots_are_404_or_400(self):
        for path in ["/page/1/2/3-4.raw", "/pages", "/pages/", "/other/1/2/3-4.raw", "//pages/1/2/3-4.raw"]:
            answer = self.raw_put(path, "Content-Length: 3\r\n", b"abc")
            self.assertIn(self.status_of(answer), (400, 404), msg=path)
        self.assertEqual(self.stored(), [])

    def test_body_of_exactly_1mb_is_ok_and_larger_gives_413(self):
        data = b"\x01" * MB
        self.assertEqual(self.put("1/2/3-4.raw", data)[0], 200)
        big = b"\x02" * (MB + 1)
        self.assertEqual(self.put("1/2/3-5.raw", big)[0], 413)
        self.assertNotIn("pages/1/2/3-5.raw", self.stored())

    def test_413_is_given_without_reading_the_body(self):
        answer = self.raw_put("/pages/1/2/3-4.raw", "Content-Length: 99999999999\r\n")
        self.assertEqual(self.status_of(answer), 413)
        self.assertEqual(self.stored(), [])

    def test_missing_content_length_stores_nothing(self):
        answer = self.raw_put("/pages/1/2/3-4.raw", "", b"abc")
        self.assertIn(self.status_of(answer), (400, 411))
        self.assertEqual(self.stored(), [])

    def test_bad_content_length_stores_nothing(self):
        for value in ["-1", "+3", "3.0", "abc", "", " ", "0x3", "3, 3", "٣"]:
            answer = self.raw_put("/pages/1/2/3-4.raw", f"Content-Length: {value}\r\n", b"abc")
            self.assertIn(self.status_of(answer), (400, 411, None), msg=value)
        self.assertEqual(self.stored(), [])

    def test_two_content_length_headers_store_nothing(self):
        answer = self.raw_put("/pages/1/2/3-4.raw", "Content-Length: 3\r\nContent-Length: 3\r\n", b"abc")
        self.assertEqual(self.status_of(answer), 400)
        self.assertEqual(self.stored(), [])

    def test_chunked_body_stores_nothing(self):
        body = b"3\r\nabc\r\n0\r\n\r\n"
        answer = self.raw_put("/pages/1/2/3-4.raw", "Transfer-Encoding: chunked\r\n", body)
        self.assertIn(self.status_of(answer), (400, 411, 501))
        answer = self.raw_put("/pages/1/2/3-4.raw", "Transfer-Encoding: chunked\r\nContent-Length: 3\r\n", b"abc")
        self.assertIn(self.status_of(answer), (400, 411, 501))
        self.assertEqual(self.stored(), [])

    def test_body_that_ends_early_stores_nothing(self):
        head = (b"PUT /pages/1/2/3-4.raw HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\nAuthorization: Bearer "
                + self.key.encode() + b"\r\nX-SHA256: " + sha(b"x" * 100).encode() + b"\r\n\r\n")
        s = socket.create_connection(("127.0.0.1", self.port), timeout=10)
        s.sendall(head + b"x" * 10)
        s.shutdown(socket.SHUT_WR)
        answer = s.recv(65536)
        s.close()
        self.assertNotEqual(self.status_of(answer), 200)
        # The server must be well afterwards, and nothing is stored.
        self.assertEqual(self.request("GET", "/hello")[0], 200)
        self.assertEqual(self.stored(), [])

    def test_extra_bytes_after_the_body_are_not_stored(self):
        answer = self.raw_put("/pages/1/2/3-4.raw", "Content-Length: 3\r\n", b"abcEXTRA")
        # The hash in raw_put is for the whole body, so it does not match the 3 bytes: 422.
        self.assertEqual(self.status_of(answer), 422)
        self.assertEqual(self.stored(), [])

    def test_fsync_of_file_and_folder_before_the_answer(self):
        calls = []
        real = os.fsync

        def spy(fd):
            calls.append(stat.S_ISDIR(os.fstat(fd).st_mode))
            return real(fd)

        with mock.patch.object(receiver.os, "fsync", spy):
            self.assertEqual(self.put("1/2/3-4.raw", b"abc")[0], 200)
        self.assertIn(False, calls, "the file must be fsynced")
        self.assertIn(True, calls, "the folder must be fsynced")
        self.assertLess(calls.index(False), len(calls) - 1 - calls[::-1].index(True) + 1)

    def test_failure_to_write_gives_500_and_no_confirmation(self):
        with mock.patch.object(receiver.os, "fsync", side_effect=OSError("disk")):
            status, _ = self.put("1/2/3-4.raw", b"abc")
        self.assertEqual(status, 500)
        self.assertEqual([n for n in self.stored() if n.endswith(".raw")], [])
        self.assertEqual([n for n in self.stored() if ".tmp" in n], [])

    def test_no_temporary_files_stay(self):
        self.put("1/2/3-4.raw", b"abc")
        self.put("1/2/3-4.raw", b"abc")
        self.put("1/2/3-4.raw", b"other")
        self.assertEqual([n for n in self.stored() if "tmp" in n], [])

    def test_symlink_in_pages_is_not_followed(self):
        outside = os.path.join(self.tmp, "outside")
        os.makedirs(outside)
        os.makedirs(os.path.join(self.folder, "pages"))
        os.symlink(outside, os.path.join(self.folder, "pages", "1"))
        status, _ = self.put("1/2/3-4.raw", b"abc")
        self.assertNotEqual(status, 200)
        self.assertEqual(os.listdir(outside), [])

    def test_same_page_at_the_same_time_same_content(self):
        data = os.urandom(200000)
        results = []

        def go():
            results.append(self.put("5/6/7-8.raw", data))

        threads = [threading.Thread(target=go) for _ in range(12)]
        [t.start() for t in threads]
        [t.join() for t in threads]
        self.assertEqual([r[0] for r in results], [200] * 12)
        with open(self.page_path("5", "6", "7", "8"), "rb") as f:
            self.assertEqual(f.read(), data)
        self.assertEqual([n for n in self.stored() if "tmp" in n], [])

    def test_same_page_at_the_same_time_other_content(self):
        blobs = [os.urandom(100000) for _ in range(10)]
        results = {}

        def go(i):
            results[i] = self.put("5/6/7-8.raw", blobs[i])[0]

        threads = [threading.Thread(target=go, args=(i,)) for i in range(10)]
        [t.start() for t in threads]
        [t.join() for t in threads]
        winners = [i for i, s in results.items() if s == 200]
        self.assertEqual(len(winners), 1)
        self.assertEqual(sorted(s for s in results.values() if s != 200), [409] * 9)
        with open(self.page_path("5", "6", "7", "8"), "rb") as f:
            self.assertEqual(f.read(), blobs[winners[0]])
        self.assertEqual([n for n in self.stored() if "tmp" in n], [])

    def test_the_server_output_has_no_page_names_headers_or_key(self):
        err = io.StringIO()
        out = io.StringIO()
        with mock.patch.object(sys, "stderr", err), mock.patch.object(sys, "stdout", out):
            self.put("111/222/333-444.raw", b"abc")
            self.put("111/222/333-445.raw", b"abc", key="0" * 64)
            self.raw(b"GARBAGE\r\n\r\n")
            self.request("GET", "/hello")
        text = err.getvalue() + out.getvalue()
        for secret in ["111", "222", "333", "444", "445", self.key, "Bearer", "Authorization", sha(b"abc"), "pages"]:
            self.assertNotIn(secret, text)
        self.assertRegex(text, r"PUT 200")
        self.assertRegex(text, r"PUT 401")


class ShortTimeout(ReceiverCase):
    timeout = 0.7

    def test_a_silent_phone_does_not_hold_the_thread(self):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=10)
        s.sendall(b"PUT /pages/1/2/3-4.raw HTTP/1.1\r\nHost: x\r\nContent-Len")
        started = time.time()
        data = s.recv(100)  # b"" when the server closes, or an error answer
        self.assertLess(time.time() - started, 5)
        self.assertNotEqual(self.status_of(data), 200)
        s.close()

    def test_a_body_that_stops_does_not_hold_the_thread_and_stores_nothing(self):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=10)
        s.sendall(b"PUT /pages/1/2/3-4.raw HTTP/1.1\r\nHost: x\r\nContent-Length: 50\r\nAuthorization: Bearer "
                  + self.key.encode() + b"\r\nX-SHA256: " + sha(b"x" * 50).encode() + b"\r\n\r\n" + b"x" * 10)
        started = time.time()
        data = s.recv(100)
        self.assertLess(time.time() - started, 5)
        self.assertNotEqual(self.status_of(data), 200)
        s.close()
        self.assertEqual(self.stored(), [])


class LogEndpoint(ReceiverCase):
    def log_text(self):
        with open(os.path.join(self.folder, "phone.log"), "rb") as f:
            return f.read()

    def test_lines_are_appended(self):
        self.assertEqual(self.request("POST", "/log", body=b"first line\nsecond line\n")[0], 200)
        self.assertEqual(self.request("POST", "/log", body=b"third line")[0], 200)
        self.assertEqual(self.log_text(), b"first line\nsecond line\nthird line\n")

    def test_control_characters_are_removed(self):
        body = b"a\x1b[31mred\x1b[0m\x00b\rc\x07d\x7fe\ttab\nnext\x0b\x0cend\xc2\x85x\n"
        self.assertEqual(self.request("POST", "/log", body=body)[0], 200)
        text = self.log_text().decode("utf-8")
        for ch in text:
            self.assertTrue(ch in "\n\t" or ord(ch) >= 0x20 and not (0x7f <= ord(ch) <= 0x9f), repr(ch))
        self.assertIn("\ttab\nnext", text)

    def test_invalid_utf8_is_written_safely(self):
        self.assertEqual(self.request("POST", "/log", body=b"ok \xff\xfe bad\n")[0], 200)
        self.log_text().decode("utf-8")

    def test_log_over_1mb_gives_413(self):
        self.assertEqual(self.request("POST", "/log", body=b"x" * (MB + 1))[0], 413)
        self.assertFalse(os.path.exists(os.path.join(self.folder, "phone.log")))

    def test_log_needs_content_length(self):
        head = f"POST /log HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {self.key}\r\n\r\nline\n".encode()
        self.assertIn(self.status_of(self.raw(head)), (400, 411))
        head = (f"POST /log HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {self.key}\r\n"
                "Transfer-Encoding: chunked\r\n\r\n5\r\nline\n\r\n0\r\n\r\n").encode()
        self.assertIn(self.status_of(self.raw(head)), (400, 411, 501))
        self.assertFalse(os.path.exists(os.path.join(self.folder, "phone.log")))

    def test_log_get_is_not_allowed(self):
        self.assertIn(self.request("GET", "/log")[0], (404, 405))

    def test_concurrent_logs_do_not_mix_lines(self):
        def go(i):
            self.request("POST", "/log", body=(f"line-{i}-" + "z" * 5000 + "\n").encode())

        threads = [threading.Thread(target=go, args=(i,)) for i in range(10)]
        [t.start() for t in threads]
        [t.join() for t in threads]
        lines = self.log_text().decode().splitlines()
        self.assertEqual(len(lines), 10)
        for line in lines:
            self.assertRegex(line, r"\Aline-\d-z{5000}\Z")


class CompareCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="compare-test-")
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, ignore_errors=True))
        self.vault = os.path.join(self.tmp, "vault")
        self.received = os.path.join(self.tmp, "received")
        os.makedirs(os.path.join(self.vault, "raw-pages", "some-id"))
        os.makedirs(os.path.join(self.received, "pages"))

    def vault_page(self, rel, data, pid="some-id"):
        p = os.path.join(self.vault, "raw-pages", pid, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as f:
            f.write(data)

    def phone_page(self, rel, data):
        p = os.path.join(self.received, "pages", rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as f:
            f.write(data)

    def run_compare(self, *extra, received=None, vault=None):
        return subprocess.run(
            [sys.executable, COMPARE, "--received", received or self.received, "--vault", vault or self.vault, *extra],
            capture_output=True, text=True, timeout=60)

    def snapshot(self):
        snap = []
        for base in (self.vault, self.received):
            for root, dirs, files in os.walk(base):
                for n in dirs + files:
                    p = os.path.join(root, n)
                    st = os.lstat(p)
                    snap.append((p, st.st_mtime_ns, st.st_size))
        return sorted(snap)


class Compare(CompareCase):
    def test_counts(self):
        self.vault_page("1/2/3-0.raw", b"same")
        self.vault_page("1/2/3-1.raw", b"vault version")
        self.vault_page("1/2/3-2.raw", b"only mac")
        self.vault_page("9/9/9-9.raw", b"only mac too")
        self.phone_page("1/2/3-0.raw", b"same")
        self.phone_page("1/2/3-1.raw", b"phone version")
        self.phone_page("4/4/4-4.raw", b"only phone")
        r = self.run_compare()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.splitlines(), ["same: 1", "different: 1", "only on phone: 1", "only on Mac: 2"])

    def test_prints_only_counts(self):
        self.vault_page("1234/5678/91011-1213.raw", b"a")
        self.phone_page("1234/5678/91011-1213.raw", b"a")
        r = self.run_compare()
        for text in ("1234", "5678", "91011", "1213", "some-id", self.tmp):
            self.assertNotIn(text, r.stdout + r.stderr)

    def test_list_option_does_not_exist(self):
        r = self.run_compare("--list")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")

    def test_all_empty_gives_counts_but_a_warning_and_non_zero_code(self):
        r = self.run_compare()
        self.assertEqual(r.stdout.splitlines(), ["same: 0", "different: 0", "only on phone: 0", "only on Mac: 0"])
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("same", r.stderr)

    def test_it_writes_nothing(self):
        self.vault_page("1/2/3-0.raw", b"a")
        self.phone_page("1/2/3-0.raw", b"a")
        before = self.snapshot()
        self.run_compare()
        self.assertEqual(self.snapshot(), before)

    def test_it_does_not_follow_symbolic_links(self):
        outside = os.path.join(self.tmp, "outside")
        os.makedirs(os.path.join(outside, "2"))
        with open(os.path.join(outside, "2", "3-0.raw"), "wb") as f:
            f.write(b"secret")
        os.makedirs(os.path.join(self.received, "pages"), exist_ok=True)
        os.symlink(outside, os.path.join(self.received, "pages", "1"))
        # A symbolic link for a file, and for a folder in the vault:
        self.vault_page("5/6/7-0.raw", b"real")
        os.symlink(os.path.join(outside, "2", "3-0.raw"), os.path.join(self.vault, "raw-pages", "some-id", "5", "6", "7-1.raw"))
        os.symlink(outside, os.path.join(self.vault, "raw-pages", "some-id", "8"))
        r = self.run_compare()
        # A link is an entry of an unexpected type: an error, and it is not followed.
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")
        self.assertNotIn("secret", r.stdout + r.stderr)

    def test_a_symlinked_id_folder_is_not_an_id_folder(self):
        outside = os.path.join(self.tmp, "outside-id")
        os.makedirs(outside)
        os.symlink(outside, os.path.join(self.vault, "raw-pages", "linked-id"))
        r = self.run_compare()  # an entry of an unexpected type: error, never followed
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")

    def test_missing_folders_give_error(self):
        for kw in [{"received": os.path.join(self.tmp, "nope")}, {"vault": os.path.join(self.tmp, "nope")}]:
            r = self.run_compare(**kw)
            self.assertNotEqual(r.returncode, 0)
            self.assertEqual(r.stdout, "")
            self.assertTrue(r.stderr.strip())
        os.rmdir(os.path.join(self.vault, "raw-pages", "some-id"))
        os.rmdir(os.path.join(self.vault, "raw-pages"))
        r = self.run_compare()
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")

    def test_received_without_pages_folder_gives_error(self):
        os.rmdir(os.path.join(self.received, "pages"))
        r = self.run_compare()
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")

    def test_no_id_folder_or_several_id_folders_give_error(self):
        os.rmdir(os.path.join(self.vault, "raw-pages", "some-id"))
        r = self.run_compare()
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")
        os.makedirs(os.path.join(self.vault, "raw-pages", "id-one"))
        os.makedirs(os.path.join(self.vault, "raw-pages", "id-two"))
        r = self.run_compare()
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")
        self.assertNotIn("id-one", r.stderr)

    def test_unexpected_entries_are_an_error_but_ds_store_and_tmp_are_not(self):
        self.vault_page("1/2/3-0.raw", b"a")
        self.vault_page("1/2/.DS_Store", b"x")
        self.vault_page("1/2/.tmp-abc", b"x")
        self.phone_page("1/2/3-0.raw", b"a")
        self.phone_page("1/2/.tmp-abc", b"partial")
        r = self.run_compare()
        self.assertEqual(r.stdout.splitlines(), ["same: 1", "different: 0", "only on phone: 0", "only on Mac: 0"])
        for bad in ["1/2/notes.txt", "1/x/3-0.raw", "1/2/3-0.raw.bak", "1/2/03.raw"]:
            self.vault_page(bad, b"x")
            r = self.run_compare()
            self.assertNotEqual(r.returncode, 0, msg=bad)
            self.assertEqual(r.stdout, "", msg=bad)
            self.assertNotIn("notes", r.stderr)
            os.remove(os.path.join(self.vault, "raw-pages", "some-id", bad))
            if bad.startswith("1/x"):
                os.rmdir(os.path.join(self.vault, "raw-pages", "some-id", "1", "x"))
        os.makedirs(os.path.join(self.received, "pages", "7", "8", "9"))  # a folder where a page should be
        self.assertNotEqual(self.run_compare().returncode, 0)
        os.rmdir(os.path.join(self.received, "pages", "7", "8", "9"))
        os.symlink(os.path.join(self.tmp, "nowhere"), os.path.join(self.received, "pages", "7", "8", "9-9.raw"))
        self.assertNotEqual(self.run_compare().returncode, 0)

    def test_temporary_files_of_the_mac_app_are_ignored(self):
        self.vault_page("1/2/3-0.raw", b"a")
        self.phone_page("1/2/3-0.raw", b"a")
        self.vault_page("1/2/3-1.raw.sb-f6cdd8dc-iGaU8t", b"half")
        r = self.run_compare()
        self.assertEqual(r.stdout.splitlines(), ["same: 1", "different: 0", "only on phone: 0", "only on Mac: 0"], r.stderr)

    def test_other_names_like_a_temporary_file_are_still_an_error(self):
        self.vault_page("1/2/3-0.raw", b"a")
        self.phone_page("1/2/3-0.raw", b"a")
        base = os.path.join(self.vault, "raw-pages", "some-id")
        for bad in ["1/2/x-0.raw.sb-abc", "1/2/3-1.raw.sb-", "1/2/3-1.raw.bak"]:
            self.vault_page(bad, b"x")
            self.assertEqual(self.run_compare().returncode, 1, msg=bad)
            os.remove(os.path.join(base, bad))
        link = os.path.join(base, "1", "2", "3-1.raw.sb-abc")
        os.symlink("nowhere", link)
        self.assertEqual(self.run_compare().returncode, 1)
        os.remove(link)
        os.mkdir(os.path.join(base, "3-1.raw.sb-abc"))  # not in a page folder
        self.assertEqual(self.run_compare().returncode, 1)

    def test_a_temporary_file_may_vanish_while_the_folder_is_read(self):
        class Entry:
            def __init__(self, name):
                self.name = name

            def stat(self, follow_symlinks=True):
                raise FileNotFoundError(self.name)

        def listing(*names):
            found = mock.MagicMock()
            found.__enter__.return_value = [Entry(n) for n in names]
            return mock.patch.object(compare.os, "scandir", return_value=found)

        with listing("3-1.raw.sb-f6cdd8dc-iGaU8t"):
            self.assertEqual(compare.entries("x"), [])
        with listing("3-1.raw"), self.assertRaises(FileNotFoundError):
            compare.entries("x")

    def test_same_size_other_content_is_different(self):
        self.vault_page("1/2/3-0.raw", b"aaaa")
        self.phone_page("1/2/3-0.raw", b"aaab")
        r = self.run_compare()
        self.assertEqual(r.stdout.splitlines()[:2], ["same: 0", "different: 1"])

    def test_unreadable_file_names_the_side_but_not_the_file(self):
        self.vault_page("1/2/3-0.raw", b"a")
        self.phone_page("1/2/3-0.raw", b"a")
        for side, base in (("vault", os.path.join(self.vault, "raw-pages", "some-id")), ("received", os.path.join(self.received, "pages"))):
            path = os.path.join(base, "1", "2", "3-0.raw")
            os.chmod(path, 0)
            try:
                r = self.run_compare()
            finally:
                os.chmod(path, 0o600)
            self.assertNotEqual(r.returncode, 0)
            self.assertEqual(r.stdout, "")
            self.assertIn(side, r.stderr)
            self.assertNotIn("3-0", r.stderr)
            self.assertNotIn(self.tmp, r.stderr)

    def test_receiver_output_is_what_compare_reads(self):
        """End to end: pages stored by the receiver have the layout that compare expects."""
        folder = os.path.join(self.tmp, "live")
        server = receiver.make_server("127.0.0.1", 0, folder, PENDANT_ID)
        t = threading.Thread(target=server.serve_forever, daemon=True)
        t.start()
        try:
            with open(os.path.join(folder, receiver.KEY_FILE_NAME)) as f:
                key = f.read().strip()
            c = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=10)
            c.request("PUT", "/pages/1/2/3-0.raw", body=b"page", headers={"Authorization": "Bearer " + key, "X-SHA256": sha(b"page")})
            self.assertEqual(c.getresponse().status, 200)
            c.close()
        finally:
            server.shutdown()
            server.server_close()
            t.join(5)
        self.vault_page("1/2/3-0.raw", b"page")
        r = self.run_compare(received=folder)
        self.assertEqual(r.stdout.splitlines(), ["same: 1", "different: 0", "only on phone: 0", "only on Mac: 0"])


class FolderRefusalSpellings(unittest.TestCase):
    """The checks call the function only. Nothing is created in the real ~/Library or the repository."""

    HOME = os.path.expanduser("~")

    def refuse(self, path):
        with self.assertRaises(ValueError, msg=path):
            receiver.check_folder(path)

    def test_other_case_of_library(self):
        lower = os.path.join(self.HOME, "library", "Caches", "receiver-test-never-created")
        if not os.path.isdir(os.path.join(self.HOME, "library")):
            self.skipTest("this volume is case sensitive")
        self.refuse(lower)
        self.refuse(os.path.join(self.HOME, "LIBRARY"))

    def test_data_volume_spelling_of_library(self):
        path = "/System/Volumes/Data" + os.path.join(self.HOME, "Library", "Caches", "receiver-test-never-created")
        if not os.path.isdir(os.path.dirname(os.path.dirname(path))):
            self.skipTest("no data volume path here")
        self.refuse(path)

    def test_other_spellings_of_the_repository(self):
        repo = receiver.REPO_ROOT
        data = "/System/Volumes/Data" + repo
        if os.path.isdir(data):
            self.refuse(os.path.join(data, "never-created"))
        swapped = repo.lower()
        if swapped != repo and os.path.isdir(swapped):
            self.refuse(os.path.join(swapped, "never-created"))
            self.refuse(swapped)

    def test_walk_up_uses_samefile_for_ancestors_that_exist(self):
        with tempfile.TemporaryDirectory() as tmp:
            real = os.path.realpath(tmp)
            seen = []
            real_same = os.path.samefile

            def spy(a, b):
                seen.append((a, b))
                return real_same(a, b)

            with mock.patch.object(receiver.os.path, "samefile", spy):
                receiver.check_folder(os.path.join(tmp, "new", "deeper"))
            self.assertTrue(seen)
            self.assertIn(real, [a for a, _ in seen])

    def test_a_good_folder_is_still_accepted(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(receiver.check_folder(os.path.join(tmp, "a", "b")), os.path.join(os.path.realpath(tmp), "a", "b"))


class Durability(ReceiverCase):
    def spies(self):
        calls = []
        real_dir = receiver.fsync_dir
        real_file = os.fsync

        def dir_spy(path):
            calls.append(("dir", os.path.realpath(path)))
            return real_dir(path)

        def full_spy(fd):
            calls.append(("full", None))

        def fsync_spy(fd):
            if not stat.S_ISDIR(os.fstat(fd).st_mode):
                calls.append(("file", None))
            return real_file(fd)

        return calls, dir_spy, full_spy, fsync_spy

    def run_put(self, name, data):
        calls, d, f, s = self.spies()
        with mock.patch.object(receiver, "fsync_dir", d), mock.patch.object(receiver, "full_fsync", f), \
                mock.patch.object(receiver.os, "fsync", s):
            result = self.put(name, data)
        return result, calls

    def test_full_fsync_after_file_and_folder_syncs_before_200(self):
        (status, _), calls = self.run_put("1/2/3-4.raw", b"abc")
        self.assertEqual(status, 200)
        kinds = [c[0] for c in calls]
        self.assertIn("file", kinds)
        self.assertEqual(kinds[-1], "full")
        self.assertLess(max(i for i, k in enumerate(kinds) if k == "dir"), len(kinds) - 1)
        self.assertLess(kinds.index("file"), kinds.index("full"))

    def test_same_page_again_syncs_file_folders_and_full_before_200(self):
        self.assertEqual(self.put("1/2/3-4.raw", b"abc")[0], 200)
        (status, _), calls = self.run_put("1/2/3-4.raw", b"abc")
        self.assertEqual(status, 200)
        kinds = [c[0] for c in calls]
        self.assertIn("file", kinds)
        self.assertEqual(kinds[-1], "full")
        root = os.path.realpath(self.folder)
        synced = {p for k, p in calls if k == "dir"}
        for level in [os.path.join(root, "pages", "1", "2"), os.path.join(root, "pages", "1"),
                      os.path.join(root, "pages"), root]:
            self.assertIn(level, synced)

    def test_the_log_is_synced_like_a_page_before_200(self):
        calls, d, f, s = self.spies()
        with mock.patch.object(receiver, "fsync_dir", d), mock.patch.object(receiver, "full_fsync", f), \
                mock.patch.object(receiver.os, "fsync", s):
            self.assertEqual(self.request("POST", "/log", body=b"a line")[0], 200)
        self.assertEqual(calls, [("file", None), ("dir", os.path.realpath(self.folder)), ("full", None)])
        with mock.patch.object(receiver, "full_fsync", side_effect=OSError("disk")):
            self.assertEqual(self.request("POST", "/log", body=b"a line")[0], 500)

    def test_retry_after_failed_folder_sync_syncs_before_200(self):
        final = os.path.join(self.folder, "pages", "1", "2", "3-4.raw")
        real_dir = receiver.fsync_dir

        def failing(path):
            if os.path.exists(final):
                raise OSError("disk")  # the page is visible, the folder is not synced
            return real_dir(path)

        with mock.patch.object(receiver, "fsync_dir", failing):
            self.assertEqual(self.put("1/2/3-4.raw", b"abc")[0], 500)
        self.assertTrue(os.path.exists(final))
        (status, body), calls = self.run_put("1/2/3-4.raw", b"abc")
        self.assertEqual(status, 200)
        kinds = [c[0] for c in calls]
        self.assertIn("dir", kinds)
        self.assertEqual(kinds[-1], "full")

    def test_existing_folder_parent_is_synced_too(self):
        self.put("1/2/3-4.raw", b"abc")
        (status, _), calls = self.run_put("1/2/3-5.raw", b"abc")
        root = os.path.realpath(self.folder)
        self.assertEqual(status, 200)
        self.assertIn(("dir", os.path.join(root, "pages", "1")), calls)
        self.assertIn(("dir", os.path.join(root, "pages")), calls)

    def test_full_fsync_failure_gives_500_and_no_confirmation(self):
        with mock.patch.object(receiver, "full_fsync", side_effect=OSError("not supported")):
            self.assertEqual(self.put("1/2/3-4.raw", b"abc")[0], 500)
            self.put("1/2/3-4.raw", b"abc")
            self.assertEqual(self.put("1/2/3-4.raw", b"abc")[0], 500)  # also for the same page

    def test_full_fsync_that_is_not_supported_stops_the_start(self):
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(receiver, "full_fsync", side_effect=OSError("not supported")):
                with self.assertRaises((ValueError, OSError)):
                    receiver.make_server("127.0.0.1", 0, os.path.join(tmp, "f"), PENDANT_ID)

    def test_full_fsync_uses_f_fullfsync_where_it_exists(self):
        if not hasattr(receiver.fcntl, "F_FULLFSYNC"):
            self.skipTest("not macOS")
        with mock.patch.object(receiver.fcntl, "fcntl") as m:
            receiver.full_fsync(5)
        m.assert_called_once_with(5, receiver.fcntl.F_FULLFSYNC)
        with mock.patch.object(receiver.fcntl, "fcntl", side_effect=OSError("no")), \
                mock.patch.object(receiver.os, "fsync") as plain:
            with self.assertRaises(OSError):
                receiver.full_fsync(5)
            plain.assert_not_called()  # no silent fall back

    def test_link_that_finds_the_name_taken_compares_again(self):
        final = os.path.join(self.folder, "pages", "1", "2", "3-4.raw")

        def taken_with(content):
            def fake(src, dst, **kw):
                with open(dst, "wb") as f:
                    f.write(content)
                raise FileExistsError()
            return fake

        with mock.patch.object(receiver.os, "link", taken_with(b"abc")):
            self.assertEqual(self.put("1/2/3-4.raw", b"abc")[0], 200)
        os.remove(final)
        with mock.patch.object(receiver.os, "link", taken_with(b"zzz")):
            self.assertEqual(self.put("1/2/3-4.raw", b"abc")[0], 409)
        with open(final, "rb") as f:
            self.assertEqual(f.read(), b"zzz")
        self.assertEqual([n for n in self.stored() if "tmp" in n], [])


class ConnectionsAndAnswers(ReceiverCase):
    def capture(self, work):
        err = io.StringIO()
        with mock.patch.object(sys, "stderr", err):
            work()
            time.sleep(0.3)
        return err.getvalue()

    def test_a_reset_connection_prints_one_fixed_line_without_traceback_or_address(self):
        def work():
            s = socket.create_connection(("127.0.0.1", self.port), timeout=10)
            s.sendall(b"PUT /pages/1/2/3-4.raw HTTP/1.1\r\nHost: x\r\nContent-Le")
            s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, b"\x01\x00\x00\x00\x00\x00\x00\x00")
            s.close()  # sends RST

        text = self.capture(work)
        self.assertNotIn("Traceback", text)
        self.assertNotIn("127.0.0.1", text)
        self.assertNotIn("Error", text)
        self.assertLessEqual(len(text.strip().splitlines()), 1)
        self.assertEqual(self.request("GET", "/hello")[0], 200)

    def test_handle_error_is_one_fixed_line(self):
        err = io.StringIO()
        with mock.patch.object(sys, "stderr", err):
            try:
                raise ConnectionResetError("secret 127.0.0.1")
            except ConnectionResetError:
                self.server.handle_error(None, ("127.0.0.1", 5))
        self.assertEqual(len(err.getvalue().strip().splitlines()), 1)
        self.assertNotIn("secret", err.getvalue())
        self.assertNotIn("127.0.0.1", err.getvalue())

    def test_a_fault_of_the_server_is_not_called_a_connection_error(self):
        for error, line in [(ConnectionResetError("secret"), "connection error"), (TimeoutError("secret"), "connection error"),
                            (OSError("secret"), "server error"), (ValueError("secret"), "server error")]:
            err = io.StringIO()
            with mock.patch.object(sys, "stderr", err):
                try:
                    raise error
                except Exception:
                    self.server.handle_error(None, ("127.0.0.1", 5))
            self.assertRegex(err.getvalue(), rf"\A[0-9:]{{8}} {line}\n\Z")

    def test_a_page_or_log_that_cannot_be_written_prints_server_error(self):
        for patched, path, send in [("put_page", "page", lambda: self.put("1/2/3-4.raw", b"abc")),
                                    ("append_log", "log", lambda: self.request("POST", "/log", body=b"x"))]:
            with mock.patch.object(self.server.store, patched, side_effect=OSError(28, "secret", "/secret/path")):
                text = self.capture(lambda: self.assertEqual(send()[0], 500, msg=path))
            self.assertIn(" server error\n", text)
            for word in ("secret", "Traceback", "127.0.0.1"):
                self.assertNotIn(word, text)

    def test_small_body_with_wrong_key_is_drained_so_the_answer_arrives(self):
        for _ in range(5):
            body = b"x" * 40000
            head = (f"PUT /pages/1/2/3-4.raw HTTP/1.1\r\nHost: x\r\nContent-Length: {len(body)}\r\n"
                    f"Authorization: Bearer wrong\r\nX-SHA256: {sha(body)}\r\n\r\n").encode()
            self.assertEqual(self.status_of(self.raw(head + body)), 401)
        self.assertEqual(self.stored(), [])

    def test_small_body_with_bad_name_and_unknown_path_is_drained(self):
        body = b"y" * 40000
        for path, status in (("/pages/../x", 400), ("/nothing", 404)):
            head = (f"PUT {path} HTTP/1.1\r\nHost: x\r\nContent-Length: {len(body)}\r\nAuthorization: Bearer "
                    f"{self.key}\r\nX-SHA256: {sha(body)}\r\n\r\n").encode()
            self.assertEqual(self.status_of(self.raw(head + body)), status)
        self.assertEqual(self.stored(), [])

    def test_draining_never_keeps_the_whole_body(self):
        # The drain reads in small pieces: the biggest read is far below the limit.
        sizes = []
        real = receiver.Handler._drain

        def spy(self_, length):
            sizes.append(length)
            return real(self_, length)

        with mock.patch.object(receiver.Handler, "_drain", spy):
            body = b"z" * 30000
            head = (f"PUT /pages/1/2/3-4.raw HTTP/1.1\r\nHost: x\r\nContent-Length: {len(body)}\r\n"
                    f"Authorization: Bearer wrong\r\n\r\n").encode()
            self.raw(head + body)
        self.assertEqual(sizes, [30000])
        self.assertLessEqual(receiver.DRAIN_CHUNK, 65536)

    def test_a_body_that_ends_early_gives_408_in_the_output(self):
        head = (b"PUT /pages/1/2/3-4.raw HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\nAuthorization: Bearer "
                + self.key.encode() + b"\r\nX-SHA256: " + sha(b"x" * 100).encode() + b"\r\n\r\n")

        def work():
            s = socket.create_connection(("127.0.0.1", self.port), timeout=10)
            s.sendall(head + b"x" * 10)
            s.shutdown(socket.SHUT_WR)
            self.assertEqual(self.status_of(s.recv(4096)), 408)
            s.close()

        text = self.capture(work)
        self.assertEqual(sum("PUT 408" in line for line in text.splitlines()), 1)
        self.assertEqual(sum("PUT" in line for line in text.splitlines()), 1)
        self.assertEqual(self.stored(), [])


class ConnectionsTimeout(ReceiverCase):
    timeout = 0.7

    def test_a_stopped_body_gives_408_once_in_the_output(self):
        err = io.StringIO()
        with mock.patch.object(sys, "stderr", err):
            s = socket.create_connection(("127.0.0.1", self.port), timeout=10)
            s.sendall(b"PUT /pages/1/2/3-4.raw HTTP/1.1\r\nHost: x\r\nContent-Length: 50\r\nAuthorization: Bearer "
                      + self.key.encode() + b"\r\nX-SHA256: " + sha(b"x" * 50).encode() + b"\r\n\r\n" + b"x" * 10)
            answer = s.recv(4096)
            s.close()
            time.sleep(0.2)
        self.assertEqual(self.status_of(answer), 408)
        self.assertEqual(sum("PUT 408" in line for line in err.getvalue().splitlines()), 1)


class KeyFileChecks(unittest.TestCase):
    def test_key_file_with_other_mode_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = os.path.join(tmp, "f")
            receiver.make_server("127.0.0.1", 0, folder, PENDANT_ID).server_close()
            key = os.path.join(folder, receiver.KEY_FILE_NAME)
            for mode in (0o644, 0o640, 0o400, 0o700):
                os.chmod(key, mode)
                with self.assertRaises((ValueError, OSError), msg=oct(mode)):
                    receiver.make_server("127.0.0.1", 0, folder, PENDANT_ID)
            os.chmod(key, 0o600)
            receiver.make_server("127.0.0.1", 0, folder, PENDANT_ID).server_close()

    def test_key_file_that_is_a_symbolic_link_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = os.path.join(tmp, "f")
            os.makedirs(folder)
            target = os.path.join(tmp, "elsewhere")
            with open(target, "w") as f:
                f.write("0" * 64 + "\n")
            os.chmod(target, 0o600)
            os.symlink(target, os.path.join(folder, receiver.KEY_FILE_NAME))
            with self.assertRaises((ValueError, OSError)):
                receiver.make_server("127.0.0.1", 0, folder, PENDANT_ID)


if __name__ == "__main__":
    unittest.main()
