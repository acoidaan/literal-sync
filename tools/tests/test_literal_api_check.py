"""Simulated tests for literal_api_check.py against a local mock GraphQL server.

These are MOCK tests: they validate the script's logic, not Literal's API.
"""

import http.server
import json
import os
import sys
import tempfile
import threading
import unittest
from unittest import mock

# The local mock server must never be reached through an HTTP proxy.
for _var in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY"):
    os.environ.pop(_var, None)
os.environ["NO_PROXY"] = os.environ["no_proxy"] = "127.0.0.1,localhost"

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import literal_api_check as check  # pylint: disable=wrong-import-position

_TOKEN = "aaa.eyJpYXQiOjE3NjUzNjAwMDAsImV4cCI6MTc5NjkwMDAwMH0.sig"
_BOOK = {"id": "book-1", "slug": "diario", "title": "Diario para estoicos",
         "isbn13": "9788408000000", "authors": [{"name": "Ryan Holiday"}]}


class MockLiteral:
    """In-memory imitation of the Literal operations the script uses."""

    def __init__(self):
        self.moments = []
        self.created = 0
        self.reject_invalid_with_http = False
        self.search_arg_name = "query"

    def handle(self, body, auth):
        query = body["query"]
        variables = body.get("variables") or {}
        authed = auth == "Bearer " + _TOKEN
        if "login(" in query:
            if variables.get("password") != "secret":
                return 200, {"data": None,
                             "errors": [{"message": "Invalid credentials"}]}
            return 200, {"data": {"login": {
                "token": _TOKEN, "profile": {"id": "p1", "handle": "me"}}}}
        if "myReadingStates" in query:
            if not authed:
                if self.reject_invalid_with_http:
                    return 401, {"errors": [{"message": "Unauthorized"}]}
                return 200, {"data": {"myReadingStates": None},
                             "errors": [{"message": "Not authenticated"}]}
            return 200, {"data": {"myReadingStates": []}}
        if "book(where" in query:
            found = _BOOK if variables.get("isbn13") == _BOOK["isbn13"] \
                else None
            return 200, {"data": {"book": found}}
        if "searchBookV2" in query:
            if self.search_arg_name not in query:
                return 400, {"errors": [{"message": "Unknown argument"}]}
            return 200, {"data": {"searchBookV2": [_BOOK]}}
        if "momentsByHandleAndBookId" in query:
            return 200, {"data": {"momentsByHandleAndBookId": [
                m for m in self.moments
                if m["bookId"] == variables["bookId"]]}}
        if "createMoment" in query:
            if not authed:
                return 200, {"data": None,
                             "errors": [{"message": "Not authenticated"}]}
            self.created += 1
            moment = {"id": "m%d" % self.created,
                      "quote": variables["quote"], "note": variables["note"],
                      "where": variables["where"], "spoiler": False,
                      "bookId": variables["bookId"],
                      "createdAt": "2026-12-10T12:00:00Z"}
            self.moments.append(moment)
            return 200, {"data": {"createMoment": moment}}
        return 400, {"errors": [{"message": "unknown operation"}]}


def _make_handler(api):
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):  # pylint: disable=invalid-name
            length = int(self.headers["Content-Length"])
            body = json.loads(self.rfile.read(length).decode("utf-8"))
            status, payload = api.handle(body, self.headers.get("Authorization"))
            raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def log_message(self, *args):
            pass
    return Handler


class ApiCheckTest(unittest.TestCase):

    def setUp(self):
        self.api = MockLiteral()
        self.server = http.server.HTTPServer(("127.0.0.1", 0),
                                             _make_handler(self.api))
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.endpoint = "http://127.0.0.1:%d/graphql/" % self.server.server_port
        self.tmp = tempfile.TemporaryDirectory()
        self.report_path = os.path.join(self.tmp.name, "report.txt")
        self.pacing = mock.patch.object(check, "_PACING_SECONDS", 0)
        self.pacing.start()

    def tearDown(self):
        self.pacing.stop()
        if self.server is not None:
            self.server.shutdown()
            self.server.server_close()
        self.tmp.cleanup()

    def run_script(self, answers, password="secret"):
        with mock.patch("builtins.input", side_effect=answers), \
             mock.patch("getpass.getpass", return_value=password), \
             mock.patch("sys.stdout"):
            check.main(["--endpoint", self.endpoint,
                        "--report", self.report_path])
        with open(self.report_path, encoding="utf-8") as f:
            return f.read()

    def test_happy_path_publishes_once_and_keeps_unicode(self):
        report = self.run_script(["me@example.com", _BOOK["isbn13"], "",
                                  "y", "publish"])
        self.assertEqual(self.api.created, 1)
        self.assertEqual(self.api.moments[0]["quote"], check._DEFAULT_QUOTE)
        for line in ("PASS  1. login", "PASS  2. book by ISBN",
                     "PASS  3. searchBookV2", "PASS  4. createMoment",
                     "PASS  5. momentsByHandleAndBookId",
                     "PASS  7. invalid token"):
            self.assertIn(line, report)
        self.assertIn("quote round-trip identical: True", report)
        self.assertIn("expires at: 2026-12-10 10:53 UTC", report)

    def test_rerun_does_not_create_duplicate(self):
        self.run_script(["me@example.com", _BOOK["isbn13"], "", "y",
                         "publish"])
        report = self.run_script(["me@example.com", _BOOK["isbn13"], "",
                                  "y"])
        self.assertEqual(self.api.created, 1)
        self.assertIn("identical quote already on Literal", report)

    def test_report_contains_no_secrets(self):
        report = self.run_script(["me@example.com", _BOOK["isbn13"], "",
                                  "y", "publish"])
        for secret in (_TOKEN, "secret", "me@example.com", "p1"):
            self.assertNotIn(secret, report)
        self.assertNotIn("handle=me", report)

    def test_invalid_password_stops_before_writing(self):
        report = self.run_script(["me@example.com"], password="wrong")
        self.assertIn("FAIL  1. login", report)
        self.assertIn("Invalid credentials", report)
        self.assertEqual(self.api.created, 0)

    def test_declining_publish_writes_nothing(self):
        report = self.run_script(["me@example.com", "", "", "0", "no"])
        self.assertIn("SKIP  2. book by ISBN", report)
        self.assertIn("SKIP  4. createMoment", report)
        self.assertEqual(self.api.created, 0)

    def test_invalid_token_rejected_by_http_status(self):
        self.api.reject_invalid_with_http = True
        report = self.run_script(["me@example.com", "", "", ""])
        self.assertIn("PASS  7. invalid token", report)
        self.assertIn("HTTP 401", report)

    def test_wrong_search_argument_reported_as_failure(self):
        self.api.search_arg_name = "searchTerm"
        report = self.run_script(["me@example.com", "", ""])
        self.assertIn("FAIL  3. searchBookV2", report)
        self.assertIn("Unknown argument", report)

    def test_network_down_is_reported_not_raised(self):
        self.server.shutdown()
        self.server.server_close()
        report = self.run_script(["me@example.com"])
        self.assertIn("FAIL  1. login", report)
        self.assertIn("network error", report)
        self.server = None


class JwtTest(unittest.TestCase):

    def test_decode_times(self):
        self.assertEqual(check.decode_jwt_times(_TOKEN),
                         (1765360000, 1796900000))

    def test_opaque_token(self):
        self.assertEqual(check.decode_jwt_times("opaque"), (None, None))


if __name__ == "__main__":
    unittest.main()
