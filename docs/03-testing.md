# Testing

Three kinds of evidence, kept apart on purpose. Only the last one says anything
about the Kindle.

## 1. Simulated (automated, no network, no device)

`busted` on LuaJIT 2.1 with mocks for KOReader and for Literal. 124 tests.

| Spec | Tests | What it proves |
|---|---|---|
| `api_spec.lua` | 16 | Exact GraphQL documents and variables; error classification (network, HTTP, 429, 5xx, GraphQL, "Unauthenticated user" → auth); pacing; no secrets in errors |
| `auth_spec.lua` | 14 | JWT expiry decoding; sign-in stores token, handle and expiry, never the password; sign-out; expired / expiring / rejected states |
| `annotations_spec.lua` | 18 | Current and legacy annotation formats, PDF positions, stable fingerprints, Unicode normalisation, comparison key (the real `»,` vs `»` case), duplicates by text, book identity |
| `books_spec.lua` | 18 | ISBN-10/13 validation and conversion, ranking of real noisy search results, the full resolution flow (saved link → ISBN + confirmation → search → manual choice → skip) |
| `sync_spec.lua` | 23 | Idempotency, adoption of moments already on Literal, `in_flight` on ambiguous failures, restart persistence, auth / 429 / read retries, `MAX_ATTEMPTS`, multi-book stops, cancel, annotations never modified |
| `background_spec.lua` | 3 | Coroutine runner: waits through timers, reports errors once, never raises |
| `main_spec.lua` | 32 | Wiring with simulated KOReader widgets: menu (and its first position in *Tools*), account, linking, lists, manual sync, notes opt-in, gestures, Wi-Fi sync (off by default, never turns Wi-Fi on, no dialogs, 15-min interval, unlinked books skipped, non-blocking waits, lock against a manual sync, timer cancelled on close) |

Also: `tools/tests/test_literal_api_check.py` (10 tests, local mock server)
for the PC validation script.

Static checks (`tools/lint.sh`): `luacheck` with KOReader-like globals, a rule
that rejects rebinding gettext's `_` (it would crash the menu on the device,
and luacheck does not report it), and a LuaJIT bytecode compile of every file.

Run everything:

```bash
busted
```

```bash
tools/lint.sh
```

```bash
python3 -m unittest discover -s tools/tests
```

Requirements on Debian/Ubuntu: `luajit lua-busted lua-cjson lua-check`.

Against real KOReader source (v2026.07.1, read-only): the menu order tables
were loaded and checked to contain the `tools` list the plugin edits.

## 2. Real API (from the user's PC, 2026-12-10)

`tools/literal_api_check.py` against `https://literal.club/graphql/` with the
user's own account, typed locally. All 7 checks passed: login, token expiry
(6 months), `book(where: {isbn13})`, `searchBookV2`, `createMoment` with
exact Unicode round-trip, `momentsByHandleAndBookId`, invalid-token answer.
The report is redacted (no e-mail, password, token or handle).

## 3. On the device (Kindle Paperwhite 12th gen, FW 5.19.6, KOReader v2026.07.1)

Done by the user:

| Version | Checked |
|---|---|
| 0.1.0 | Sign in, account status, sign out, sign in again |
| 0.2.0 | Link by ISBN (after setting it in Calibre), pending list, linked books |
| 0.3.0 | Sync this book: the existing moment was adopted, not duplicated |

**Not yet checked on the device (1.0.0):** Literal Sync as first item of
*Tools*, *Sync when Wi-Fi connects*, the background notification, a sync with
more than a handful of highlights, and *Sync all books* with several books.
