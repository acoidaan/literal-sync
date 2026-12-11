#!/usr/bin/env python3
"""Validates Literal's reading-progress operations for literal.koplugin 1.1.

Run it on your own computer, from the tools folder, next to
literal_api_check.py. Credentials are typed locally and never written.

What it checks:
    1. login (same as literal_api_check.py).
    2. readingProgresses(bookIds, active) answers at the plugin's endpoint,
       with and without the `active` filter.
    3. Which page-count field a book has (for books with no progress yet).
    4. Which units ReadingProgressUnit offers (if introspection is open).
    5. updateReadingProgress, writing back the SAME page you already have,
       so nothing visible changes (asks before writing).
    6. Reads the progress again to see whether the record was updated in
       place or a new one was created.

The report contains no e-mail, password, token, handle or profile id.

Usage:
    python literal_progress_check.py
"""

import argparse
import sys

import literal_api_check as base

_DEFAULT_BOOK_ID = "cldajryig10724500hha1gb1qsg6"  # Diario para estoicos
_DEFAULT_ISBN = "9788429195828"

_PROGRESS_FIELDS = "id bookId progress capacity unit completed createdAt"

_PROGRESSES = """
query readingProgresses($bookIds: [String!]!, $active: Boolean) {
  readingProgresses(bookIds: $bookIds, active: $active) { %s }
}""" % _PROGRESS_FIELDS

_UPDATE_PROGRESS = """
mutation updateReadingProgress($bookId: String!, $unit: ReadingProgressUnit!,
    $capacity: Int, $progress: Int!, $readingProgressId: String) {
  updateReadingProgress(bookId: $bookId, unit: $unit, capacity: $capacity,
      progress: $progress, readingProgressId: $readingProgressId) { %s }
}""" % _PROGRESS_FIELDS

_BOOK_PAGES = """
query GetBookByIsbn($isbn13: String!) {
  book(where: { isbn13: $isbn13 }) { id %s }
}"""

_PAGE_FIELD_CANDIDATES = ("pageCount", "pages", "numberOfPages")

_UNITS = """
query { __type(name: "ReadingProgressUnit") { enumValues { name } } }"""


def describe_progress(item):
    """One line per progress record; the record id is only shown as present."""
    return ("progress=%s capacity=%s unit=%s completed=%s createdAt=%s "
            "id=%s" % (item.get("progress"), item.get("capacity"),
                       item.get("unit"), item.get("completed"),
                       item.get("createdAt"),
                       "present" if item.get("id") else "missing"))


def read_progresses(client, book_id, active):
    variables = {"bookIds": [book_id]}
    if active is not None:
        variables["active"] = active
    result = client.request(_PROGRESSES, variables)
    items = (result.data or {}).get("readingProgresses") if result.ok else None
    return result, items


def check_progresses(client, report, book_id):
    details, current = [], None
    status = "PASS"
    for active in (True, None, False):
        result, items = read_progresses(client, book_id, active)
        label = "active=%s" % ("omitted" if active is None else active)
        if items is None:
            status = "FAIL" if active is True else status
            details.append("%s: %s" % (label, result.describe()))
            continue
        details.append("%s: %d record(s)" % (label, len(items)))
        details.extend("    " + describe_progress(i) for i in items)
        if active is True and items:
            current = items[0]
    report.check(2, "readingProgresses", status, details)
    return current


def check_page_field(client, report, isbn):
    details, found = [], None
    for field in _PAGE_FIELD_CANDIDATES:
        result = client.request(_BOOK_PAGES % field, {"isbn13": isbn})
        if result.ok:
            book = result.data.get("book") or {}
            details.append("%s: works, value=%s" % (field, book.get(field)))
            found = found or field
        else:
            details.append("%s: %s" % (field, result.describe()))
    report.check(3, "book page count field", "PASS" if found else "INFO",
                 details)


def check_units(client, report):
    result = client.request(_UNITS)
    values = None
    if result.ok:
        enum = (result.data or {}).get("__type") or {}
        values = [v.get("name") for v in enum.get("enumValues") or []]
    if values:
        report.check(4, "ReadingProgressUnit values", "PASS",
                     ["values: %s" % ", ".join(values)])
    else:
        report.check(4, "ReadingProgressUnit values", "INFO",
                     ["introspection not available: %s" % result.describe()])


def check_update(client, report, book_id, current):
    if not current:
        report.check(5, "updateReadingProgress", "SKIP",
                     ["the book has no active progress on Literal; set a "
                      "page on the website first and run again"])
        return None
    print("\nWrite test: sends the SAME progress you already have "
          "(%s of %s, %s). Nothing visible should change."
          % (current.get("progress"), current.get("capacity"),
             current.get("unit")))
    if base.ask("Type 'update' to continue, anything else to skip") != "update":
        report.check(5, "updateReadingProgress", "SKIP", ["skipped by user"])
        return None
    result = client.request(_UPDATE_PROGRESS, {
        "bookId": book_id,
        "unit": current.get("unit"),
        "capacity": current.get("capacity"),
        "progress": current.get("progress"),
        "readingProgressId": current.get("id"),
    })
    updated = (result.data or {}).get("updateReadingProgress") \
        if result.ok else None
    if not isinstance(updated, dict):
        report.check(5, "updateReadingProgress", "FAIL", [result.describe()])
        return None
    report.check(5, "updateReadingProgress", "PASS", [
        describe_progress(updated),
        "same record id: %s" % (updated.get("id") == current.get("id"))])
    return updated


def check_after(client, report, book_id, before):
    result, items = read_progresses(client, book_id, True)
    if items is None:
        report.check(6, "progress after update", "FAIL", [result.describe()])
        return
    same = [i for i in items if i.get("id") == before.get("id")]
    report.check(6, "progress after update", "PASS" if same else "INFO", [
        "%d active record(s)" % len(items),
        "original record still active: %s" % bool(same),
    ] + ["    " + describe_progress(i) for i in items])


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--endpoint", default=base._DEFAULT_ENDPOINT)
    parser.add_argument("--report", default="literal-progress-report.txt")
    args = parser.parse_args(argv)

    print("literal-sync progress check -> %s" % args.endpoint)
    print("Your e-mail, password and token are never written to disk.\n")
    client = base.LiteralClient(args.endpoint)
    report = base.Report()

    if base.check_login(client, report):
        book_id = base.ask("Literal book id", _DEFAULT_BOOK_ID)
        isbn = base.ask("ISBN-13 of that book", _DEFAULT_ISBN)
        current = check_progresses(client, report, book_id)
        check_page_field(client, report, isbn)
        check_units(client, report)
        updated = check_update(client, report, book_id, current)
        if updated:
            check_after(client, report, book_id, current)
    client.token = None

    with open(args.report, "w", encoding="utf-8", newline="\n") as f:
        f.write(report.render())
    print("\nReport written to %s (contains no credentials)." % args.report)
    return 0


if __name__ == "__main__":
    sys.exit(main())
