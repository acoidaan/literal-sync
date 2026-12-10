#!/usr/bin/env python3
"""Validates the Literal GraphQL operations that literal.koplugin will use.

Phase 3 of literal-sync. Run it on your own computer; credentials are typed
locally and never leave this process except in the HTTPS login request.

What it checks (see docs/01-research.md, section 6):
    1. login returns a token and a profile handle.
    2. book(where: {isbn13}) finds a book by ISBN.
    3. searchBookV2(query) finds books by title/author.
    4. createMoment keeps Unicode text and returns an id (asks before writing).
    5. momentsByHandleAndBookId lists the created moment.
    6. Moments are readable without a token (public visibility).
    7. An invalid token is rejected, and how (HTTP code or GraphQL error).

The report written to disk never contains the e-mail, password, token,
handle or profile id, so it can be shared safely.

Usage:
    python literal_api_check.py
    python literal_api_check.py --endpoint http://127.0.0.1:8765/graphql/
"""

import argparse
import base64
import datetime
import getpass
import json
import sys
import time
import urllib.error
import urllib.request

_DEFAULT_ENDPOINT = "https://literal.club/graphql/"
_USER_AGENT = "literal-sync-api-check/0.1"
_TIMEOUT_SECONDS = 30
_PACING_SECONDS = 1.0
_INVALID_TOKEN = "invalid.token.literal-sync-check"

# A real highlight from the user's "Diario para estoicos" sidecar.
_DEFAULT_QUOTE = ("«Si todos tus instintos están equivocados, "
                                    "entonces lo opuesto tendría que estar bien»")
_DEFAULT_WHERE = "p. 377"
_DEFAULT_SEARCH = "Diario para estoicos Holiday"

_BOOK_FIELDS = """
        id slug title subtitle isbn10 isbn13 publisher publishedDate language
        authors { name }
"""

_MOMENT_FIELDS = "id quote note where spoiler bookId createdAt"

_LOGIN = """
mutation login($email: String!, $password: String!) {
    login(email: $email, password: $password) {
        token
        profile { id handle }
    }
}
"""

_BOOK_BY_ISBN = """
query GetBookByIsbn($isbn13: String!) {
    book(where: { isbn13: $isbn13 }) { %s }
}
""" % _BOOK_FIELDS

_SEARCH = """
query SearchBooks($query: String!) {
    searchBookV2(query: $query) { %s }
}
""" % _BOOK_FIELDS

_MOMENTS = """
query momentsByHandleAndBookId($bookId: String!, $handle: String) {
    momentsByHandleAndBookId(bookId: $bookId, handle: $handle) { %s }
}
""" % _MOMENT_FIELDS

_CREATE_MOMENT = """
mutation createMoment($note: String, $quote: String, $spoiler: Boolean,
                                            $bookId: String!, $where: String) {
    createMoment(note: $note, quote: $quote, spoiler: $spoiler,
                              bookId: $bookId, where: $where) { %s }
}
""" % _MOMENT_FIELDS

_MY_READING_STATES = """
query myReadingStates {
    myReadingStates { id }
}
"""


class GqlResult:
    """Outcome of one GraphQL request, network errors included."""

    def __init__(self, http_status=None, data=None, errors=None,
                              network_error=None, raw_excerpt=None):
        self.http_status = http_status
        self.data = data
        self.errors = errors or []
        self.network_error = network_error
        self.raw_excerpt = raw_excerpt

    @property
    def ok(self):
        return (self.network_error is None and self.http_status == 200
                        and not self.errors and self.data is not None)

    def error_messages(self):
        return [str(e.get("message", e)) if isinstance(e, dict) else str(e)
                        for e in self.errors]

    def describe(self):
        """Returns a one-line, secret-free description for the report."""
        if self.network_error:
            return "network error: %s" % self.network_error
        parts = ["HTTP %s" % self.http_status]
        if self.errors:
            parts.append("errors: %s" % "; ".join(self.error_messages()))
        if self.data is None and not self.errors and self.raw_excerpt:
            parts.append("unexpected body: %r" % self.raw_excerpt)
        return ", ".join(parts)


class LiteralClient:
    """Minimal GraphQL client; keeps the token only in memory."""

    def __init__(self, endpoint):
        self._endpoint = endpoint
        self._last_request = 0.0
        self.token = None

    def request(self, query, variables=None, token=None, anonymous=False):
        """Sends one request; never raises for HTTP or network failures."""
        wait = _PACING_SECONDS - (time.monotonic() - self._last_request)
        if wait > 0:
            time.sleep(wait)
        self._last_request = time.monotonic()

        body = json.dumps({"query": query, "variables": variables or {}},
                                            ensure_ascii=False).encode("utf-8")
        headers = {
                "Content-Type": "application/json; charset=utf-8",
                "Accept": "application/json",
                "User-Agent": _USER_AGENT,
        }
        bearer = token if token is not None else self.token
        if bearer and not anonymous:
            headers["Authorization"] = "Bearer " + bearer
        req = urllib.request.Request(self._endpoint, data=body, headers=headers,
                                                                  method="POST")
        try:
            with urllib.request.urlopen(req, timeout=_TIMEOUT_SECONDS) as resp:
                status, raw = resp.status, resp.read()
        except urllib.error.HTTPError as e:
            status, raw = e.code, e.read()
        except (urllib.error.URLError, OSError) as e:
            return GqlResult(network_error=str(getattr(e, "reason", e)))

        text = raw.decode("utf-8", errors="replace")
        try:
            payload = json.loads(text)
        except ValueError:
            return GqlResult(http_status=status, raw_excerpt=text[:200])
        if not isinstance(payload, dict):
            return GqlResult(http_status=status, raw_excerpt=text[:200])
        return GqlResult(http_status=status, data=payload.get("data"),
                                          errors=payload.get("errors"))


def decode_jwt_times(token):
    """Returns (iat, exp) from a JWT payload, or (None, None)."""
    parts = token.split(".")
    if len(parts) != 3:
        return None, None
    segment = parts[1] + "=" * (-len(parts[1]) % 4)
    try:
        claims = json.loads(base64.urlsafe_b64decode(segment))
    except (ValueError, TypeError):
        return None, None
    if not isinstance(claims, dict):
        return None, None
    return claims.get("iat"), claims.get("exp")


def format_epoch(value):
    if not isinstance(value, (int, float)):
        return "not present"
    stamp = datetime.datetime.fromtimestamp(value, tz=datetime.timezone.utc)
    return stamp.strftime("%Y-%m-%d %H:%M UTC")


def describe_book(book):
    authors = ", ".join(a.get("name", "?") for a in book.get("authors") or [])
    return "%s | %s | isbn13=%s | %s %s | id=%s" % (
            book.get("title"), authors or "?", book.get("isbn13"),
            book.get("publisher") or "?", book.get("publishedDate") or "",
            book.get("id"))


class Report:
    """Collects check results; contains no secrets by construction."""

    def __init__(self):
        self.lines = []
        self.summary = []

    def check(self, number, name, status, details=()):
        self.summary.append("%s  %d. %s" % (status.ljust(4), number, name))
        self.lines.append("## %d. %s: %s" % (number, name, status))
        self.lines.extend("- " + d for d in details)
        self.lines.append("")
        print("\n[%s] %d. %s" % (status, number, name))
        for d in details:
            print("    " + d)

    def render(self):
        head = ["# literal-sync API check",
                        "date: %s" % datetime.datetime.now().strftime("%Y-%m-%d %H:%M"),
                        "", "## Summary"] + self.summary + [""]
        return "\n".join(head + self.lines)


def ask(prompt, default=""):
    suffix = " [%s]" % default if default else ""
    answer = input("%s%s: " % (prompt, suffix)).strip()
    return answer or default


def check_login(client, report):
    email = ask("Literal e-mail")
    password = getpass.getpass("Literal password (hidden): ")
    result = client.request(_LOGIN, {"email": email, "password": password},
                                                    anonymous=True)
    del password, email
    login = (result.data or {}).get("login") if result.data else None
    token = login.get("token") if isinstance(login, dict) else None
    profile = login.get("profile") if isinstance(login, dict) else None
    handle = profile.get("handle") if isinstance(profile, dict) else None
    if not result.ok or not token or not handle:
        report.check(1, "login", "FAIL", [result.describe(),
                                                                            "token present: %s" % bool(token),
                                                                            "handle present: %s" % bool(handle)])
        return None
    client.token = token
    iat, exp = decode_jwt_times(token)
    details = ["token received (%d chars, %s)" % (
                                  len(token), "JWT" if iat or exp else "not a JWT / opaque"),
                          "handle received (redacted)",
                          "issued at: %s" % format_epoch(iat),
                          "expires at: %s" % format_epoch(exp)]
    report.check(1, "login", "PASS", details)
    return handle


def check_isbn(client, report):
    isbn = ask("ISBN-13 to look up (empty to skip)").replace("-", "")
    if not isbn:
        report.check(2, "book by ISBN", "SKIP", ["no ISBN given"])
        return None
    result = client.request(_BOOK_BY_ISBN, {"isbn13": isbn})
    book = (result.data or {}).get("book") if result.data else None
    if result.ok and isinstance(book, dict):
        report.check(2, "book by ISBN", "PASS",
                                  ["isbn13=%s" % isbn, describe_book(book)])
        return book
    status = "FAIL" if result.errors or result.network_error else "MISS"
    report.check(2, "book by ISBN", status,
                              ["isbn13=%s" % isbn, result.describe(),
                                "book returned: %s" % (book is not None)])
    return None


def check_search(client, report):
    query = ask("Search text (title author)", _DEFAULT_SEARCH)
    result = client.request(_SEARCH, {"query": query})
    books = (result.data or {}).get("searchBookV2") if result.data else None
    if not result.ok or not isinstance(books, list):
        report.check(3, "searchBookV2", "FAIL",
                                  ["query=%r" % query, result.describe()])
        return []
    details = ["query=%r" % query, "results: %d" % len(books)]
    details += ["[%d] %s" % (i, describe_book(b))
                            for i, b in enumerate(books[:10])]
    report.check(3, "searchBookV2", "PASS" if books else "MISS", details)
    return books[:10]


def choose_book(isbn_book, search_books):
    if isbn_book:
        if ask("Use the ISBN result for the write test? (y/n)", "y") == "y":
            return isbn_book
    if not search_books:
        return None
    for i, b in enumerate(search_books):
        print("  [%d] %s" % (i, describe_book(b)))
    pick = ask("Index of the book for the write test (empty to skip)")
    if pick.isdigit() and int(pick) < len(search_books):
        return search_books[int(pick)]
    return None


def list_moments(client, book_id, handle, anonymous=False):
    result = client.request(_MOMENTS, {"bookId": book_id, "handle": handle},
                                                    anonymous=anonymous)
    moments = (result.data or {}).get("momentsByHandleAndBookId") \
            if result.data else None
    return result, moments if isinstance(moments, list) else None


def check_create_and_list(client, report, book, handle):
    if not book:
        for n, name in ((4, "createMoment"), (5, "momentsByHandleAndBookId"),
                                        (6, "public visibility")):
            report.check(n, name, "SKIP", ["no book selected"])
        return
    book_id = book["id"]
    before_result, before = list_moments(client, book_id, handle)
    if before is None:
        report.check(4, "createMoment", "SKIP",
                                  ["could not list existing moments first; refusing to write "
                                    "blindly", before_result.describe()])
        report.check(5, "momentsByHandleAndBookId", "FAIL",
                                  [before_result.describe()])
        report.check(6, "public visibility", "SKIP", ["listing failed"])
        return

    quote = _DEFAULT_QUOTE
    existing = next((m for m in before if m.get("quote") == quote), None)
    created = None
    if existing:
        report.check(4, "createMoment", "SKIP",
                                  ["identical quote already on Literal (id=%s); not "
                                    "creating a duplicate" % existing.get("id"),
                                    "moments for this book before test: %d" % len(before)])
        target_id = existing.get("id")
    else:
        print("\nWrite test: this will publish ONE public highlight on your "
                    "Literal profile:")
        print("  book : %s" % describe_book(book))
        print("  quote: %s" % quote)
        print("  where: %s" % _DEFAULT_WHERE)
        if ask("Type 'publish' to continue, anything else to skip") != "publish":
            report.check(4, "createMoment", "SKIP", ["declined by user"])
            target_id = None
        else:
            result = client.request(_CREATE_MOMENT, {
                    "note": None, "quote": quote, "spoiler": False,
                    "bookId": book_id, "where": _DEFAULT_WHERE})
            created = (result.data or {}).get("createMoment") \
                    if result.data else None
            if result.ok and isinstance(created, dict) and created.get("id"):
                same = created.get("quote") == quote
                report.check(4, "createMoment", "PASS" if same else "WARN", [
                        "id=%s" % created.get("id"),
                        "quote round-trip identical: %s" % same,
                        "returned where=%r" % created.get("where"),
                        "returned createdAt=%r" % created.get("createdAt")])
                target_id = created.get("id")
            else:
                report.check(4, "createMoment", "FAIL", [
                        result.describe(),
                        "WARNING: check Literal manually before re-running; the "
                        "request may have been applied"])
                target_id = None

    after_result, after = list_moments(client, book_id, handle)
    if after is None:
        report.check(5, "momentsByHandleAndBookId", "FAIL",
                                  [after_result.describe()])
    else:
        found = any(m.get("id") == target_id for m in after) if target_id \
                else None
        details = ["moments listed: %d" % len(after),
                              "test moment found by id: %s" % found]
        if after:
            details.append("fields present: %s" % ", ".join(sorted(after[0])))
        status = "PASS" if found or (found is None and after_result.ok) \
                else "FAIL"
        report.check(5, "momentsByHandleAndBookId", status, details)

    anon_result, anon = list_moments(client, book_id, handle, anonymous=True)
    if anon is None:
        report.check(6, "public visibility", "INFO",
                                  ["moments NOT readable without token",
                                    anon_result.describe()])
    else:
        visible = any(m.get("id") == target_id for m in anon) if target_id \
                else None
        report.check(6, "public visibility", "INFO",
                                  ["moments readable without token: %d" % len(anon),
                                    "test moment publicly visible: %s" % visible])


def check_invalid_token(client, report):
    result = client.request(_MY_READING_STATES, token=_INVALID_TOKEN)
    rejected = not result.ok
    report.check(7, "invalid token", "PASS" if rejected else "FAIL", [
            result.describe(),
            "data returned: %s" % (result.data is not None and
                                                          any(v is not None for v in
                                                                  (result.data or {}).values()))])


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--endpoint", default=_DEFAULT_ENDPOINT)
    parser.add_argument("--report", default="literal-api-report.txt")
    args = parser.parse_args(argv)

    print("literal-sync API check -> %s" % args.endpoint)
    print("Your e-mail, password and token are never written to disk.\n")
    client = LiteralClient(args.endpoint)
    report = Report()

    handle = check_login(client, report)
    if handle:
        isbn_book = check_isbn(client, report)
        search_books = check_search(client, report)
        book = choose_book(isbn_book, search_books)
        check_create_and_list(client, report, book, handle)
    check_invalid_token(client, report)
    client.token = None

    with open(args.report, "w", encoding="utf-8", newline="\n") as f:
        f.write(report.render())
    print("\nReport written to %s (contains no credentials)." % args.report)
    return 0


if __name__ == "__main__":
    sys.exit(main())
