"""Simulated tests for literal_progress_check.py (local mock GraphQL server).

These are MOCK tests: they validate the script's logic, not Literal's API.
"""

import http.server
import os
import sys
import tempfile
import threading
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
# pylint: disable=wrong-import-position
import literal_api_check as base
import literal_progress_check as check
import test_literal_api_check as support

_BOOK_ID = "book-1"


class MockProgress(support.MockLiteral):
    """Adds the reading-progress operations to the mock."""

    def __init__(self, records=None, page_field="pageCount",
                 introspection=True):
        super().__init__()
        self.records = records if records is not None else [
            {"id": "rp1", "bookId": _BOOK_ID, "progress": 381,
             "capacity": 416, "unit": "Page", "completed": False,
             "createdAt": "2026-12-10T13:35:42Z"}]
        self.page_field = page_field
        self.introspection = introspection
        self.updates = []

    def handle(self, body, auth):
        query = body["query"]
        variables = body.get("variables") or {}
        if "__type" in query:
            if not self.introspection:
                return 200, {"data": None, "errors": [
                    {"message": "introspection is disabled"}]}
            return 200, {"data": {"__type": {"enumValues": [
                {"name": "Page"}, {"name": "Percent"}]}}}
        if "readingProgresses" in query:
            return 200, {"data": {"readingProgresses": [
                r for r in self.records
                if r["bookId"] in variables["bookIds"]]}}
        if "updateReadingProgress" in query:
            self.updates.append(variables)
            for r in self.records:
                if r["id"] == variables.get("readingProgressId"):
                    r["progress"] = variables["progress"]
                    return 200, {"data": {"updateReadingProgress": r}}
            return 200, {"data": None, "errors": [{"message": "not found"}]}
        if "book(where" in query and "authors" not in query:
            for field in check._PAGE_FIELD_CANDIDATES:
                if " %s " % field in query and field != self.page_field:
                    return 400, {"errors": [{"message":
                        'Cannot query field "%s" on type "Book".' % field}]}
            return 200, {"data": {"book": {"id": _BOOK_ID,
                                           self.page_field: 416}}}
        return super().handle(body, auth)


class ProgressCheckTest(unittest.TestCase):

    def start(self, api):
        self.api = api
        self.server = http.server.HTTPServer(("127.0.0.1", 0),
                                             support._make_handler(api))
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.endpoint = "http://127.0.0.1:%d/graphql/" % self.server.server_port

    def setUp(self):
        self.server = None
        self.tmp = tempfile.TemporaryDirectory()
        self.report_path = os.path.join(self.tmp.name, "report.txt")
        self.pacing = mock.patch.object(base, "_PACING_SECONDS", 0)
        self.pacing.start()

    def tearDown(self):
        self.pacing.stop()
        if self.server is not None:
            self.server.shutdown()
            self.server.server_close()
        self.tmp.cleanup()

    def run_script(self, answers):
        with mock.patch("builtins.input", side_effect=answers), \
             mock.patch("getpass.getpass", return_value="secret"), \
             mock.patch("sys.stdout"):
            check.main(["--endpoint", self.endpoint,
                        "--report", self.report_path])
        with open(self.report_path, encoding="utf-8") as f:
            return f.read()

    def test_happy_path_rewrites_the_same_page(self):
        self.start(MockProgress())
        report = self.run_script(["me@example.com", _BOOK_ID, "", "update"])
        for line in ("PASS  1. login", "PASS  2. readingProgresses",
                     "PASS  3. book page count field",
                     "PASS  4. ReadingProgressUnit values",
                     "PASS  5. updateReadingProgress",
                     "PASS  6. progress after update"):
            self.assertIn(line, report)
        self.assertEqual(1, len(self.api.updates))
        sent = self.api.updates[0]
        self.assertEqual((381, 416, "Page", "rp1"),
                         (sent["progress"], sent["capacity"], sent["unit"],
                          sent["readingProgressId"]))
        self.assertIn("same record id: True", report)
        self.assertIn("values: Page, Percent", report)
        self.assertIn("pageCount: works, value=416", report)

    def test_declining_writes_nothing(self):
        self.start(MockProgress())
        report = self.run_script(["me@example.com", _BOOK_ID, "", "no"])
        self.assertIn("SKIP  5. updateReadingProgress", report)
        self.assertEqual([], self.api.updates)

    def test_no_progress_skips_the_write(self):
        self.start(MockProgress(records=[]))
        report = self.run_script(["me@example.com", _BOOK_ID, ""])
        self.assertIn("SKIP  5. updateReadingProgress", report)
        self.assertEqual([], self.api.updates)

    def test_reports_other_page_field_and_closed_introspection(self):
        self.start(MockProgress(page_field="pages", introspection=False))
        report = self.run_script(["me@example.com", _BOOK_ID, "", "no"])
        self.assertIn('pageCount: HTTP 400, errors: Cannot query field', report)
        self.assertIn("pages: works, value=416", report)
        self.assertIn("INFO  4. ReadingProgressUnit values", report)

    def test_report_contains_no_secrets_or_record_ids(self):
        self.start(MockProgress())
        report = self.run_script(["me@example.com", _BOOK_ID, "", "update"])
        for secret in (support._TOKEN, "secret", "me@example.com", "rp1"):
            self.assertNotIn(secret, report)


if __name__ == "__main__":
    unittest.main()
