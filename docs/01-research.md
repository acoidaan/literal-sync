# Phase 1: Technical research and feasibility

Date: 2026-12-10. Status: complete, pending validation against the live API.

## 1. Sources consulted

| Source | Status | What it contributed |
|---|---|---|
| `literal.club/developers` | **HTTP 403** to automated clients | none |
| `pages.literal.club/api/` (official docs) | **HTTP 522** (server down at the time of consultation) | none; retry later |
| Direct probing of the GraphQL endpoint (introspection) | Disabled on Literal (HTTP 400, checked 2026-12-11); fields were checked instead by sending each query without a session (see 04-reading-sync.md) | none |
| `eddsteel/literal-quotes` (Kotlin, uploads quotes) | read | `login`, `book(where:{isbn13})`, `createMoment`, `momentsByHandleAndBookId` |
| `raycast/extensions` › `extensions/literal` (TS, Raycast store) | read | `login` with `profile { handle }`, `Authorization: Bearer` header |
| `Rabrg/personal-website` `app/lib/literal.tsx` | read | full `createMoment` signature and the `Moment` type |
| `mattstein/literal-export`, `benbacardi/literal-export` | read | confirm `login`, `myBooks`, `myReadingStates` |
| `akamgm/bookie` `src/backend/functions.ts` | read | `searchBookV2(query: String!)` for text search |
| `koreader/koreader` master (`9daeac5`, 2026-12-09) | read | plugins, Provider, NetworkMgr, annotations |
| User's `exporter.koplugin` (uploaded) | read | an older version than master |
| User's `metadata.epub.lua` (uploaded) | read | actual sidecar format |

**Important:** everything about the Literal API comes from independent clients, not from the official documentation. Each operation is backed by at least one working client, and the core operations by three or more. It still has to be validated against the real API before the plugin is called stable (see §6).

## 2. Literal API (as used by working clients)

- Endpoint: `POST https://literal.club/graphql/` with JSON `{query, variables}`.
- Errors: HTTP 200 with an `errors: [{message}]` array (GraphQL convention); the clients check `errors` as well as the HTTP code.

### Authentication

```graphql
mutation login($email: String!, $password: String!) {
  login(email: $email, password: $password) {
    token
    email
    profile { id handle name }
  }
}
```

- Header on later requests: `Authorization: Bearer <token>`.
- There is no refresh token or OAuth flow in any known client. The token's lifetime is **undocumented** (in practice it is long-lived; all the clients store it indefinitely).
- Consequence: the password is used once, in memory, for `login`, and **is never stored**. Only the token and the `handle` are persisted.

### Book lookup

```graphql
query GetBookByIsbn($isbn13: String!) {
  book(where: { isbn13: $isbn13 }) {
    id slug title subtitle isbn10 isbn13 publisher publishedDate pageCount language
    authors { id name }
  }
}

query SearchBooks($query: String!) {
  searchBookV2(query: $query) {
    id title subtitle isbn10 isbn13 publisher publishedDate authors { name }
  }
}
```

- Each `Book` in Literal carries its own ISBN, so **each edition is a separate `Book` with its own `id`**. There is no "work" concept visible in the API. Searching by title therefore returns several editions → manual selection is required whenever there is ambiguity.
- `searchBookV2` has only one source in open code (Bookie). Its argument name has to be validated.

### Highlights ("moments")

```graphql
mutation createMoment($note: String, $quote: String, $spoiler: Boolean,
                      $bookId: String!, $where: String) {
  createMoment(note: $note, quote: $quote, spoiler: $spoiler,
               bookId: $bookId, where: $where) {
    id quote note where spoiler bookId createdAt
  }
}

query momentsByHandleAndBookId($bookId: String!, $handle: String) {
  momentsByHandleAndBookId(bookId: $bookId, handle: $handle) {
    id quote note where spoiler createdAt
  }
}
```

API-derived limitations:

| Requirement | Possible? | Detail |
|---|---|---|
| Unicode text, line breaks | Yes | JSON/UTF-8; it is sent as a GraphQL variable, never interpolated |
| Page | Partial | `where: String` free text, e.g. `"p. 377"` |
| Original highlight date | **No** | `createMoment` takes no date; `createdAt` = upload time |
| Personal note | Yes | `note` (off by default for privacy) |
| Idempotency key | **No** | there is no client-side `externalId`; dedup is done by us |
| Delete/edit | Not explored | not needed: the plugin never deletes |
| Visibility | **Unconfirmed** | moments appear on the public profile (`momentsByHandleAndBookId` works by handle). I don't know of a per-moment private flag. |
| Rate limits | Undocumented | we'll use conservative pacing (1 request/s, backoff on 429/5xx) |

## 3. KOReader

### Annotations (current sidecar, `annotations` key)

Your `metadata.epub.lua` confirms the model:

```lua
["annotations"] = { [1] = {
    chapter = "...", color = "gray", drawer = "lighten",
    datetime = "2026-12-10 10:59:09",   -- creation, "not changeable" (readerannotation.lua:67)
    pos0 = "/body/DocFragment[3]/body/p[682]/text()[2].159",
    pos1 = "/body/DocFragment[3]/body/p[682]/text()[2].246",
    pageno = 377, text = "«Si todos tus instintos...»,",
    -- note = "..." if there is one; datetime_updated if edited
}}
```

- **There is no stable ID.** The fingerprint will be `sha1(datetime | pos0 | pos1)`. These are immutable fields; `text` and `note` can change. The normalized text goes into the content comparison against Literal, not into the identity.
- Older books (before 2024) use `highlight` + `bookmarks`; the upstream exporter already converts them (`clip.lua: parseHighlight`). We will cover both formats.
- `doc_props.identifiers` in your book: only `uuid:` and `calibre:`, **no ISBN**. KOReader extracts no ISBNs anywhere in `frontend/`. Lookup by ISBN only works if Calibre wrote `isbn:` to the OPF (it can be added in Calibre before copying the book).

### Network and HTTP

- `NetworkMgr:runWhenOnline(cb)` turns Wi-Fi on following the user's settings and runs `cb`; `NetworkMgr:isOnline()`. Wi-Fi is only switched on in response to an explicit action.
- HTTP: `socket.http` + `ltn12` (KOReader's luasocket supports HTTPS via `ssl.https`), `socketutil:set_timeout()`, JSON via `rapidjson`. **No external dependencies.**
- No background processes: everything is synchronous and triggered by the user.

### Exporter and the `Provider` mechanism

- `frontend/provider.lua` lets an external plugin register a target with `Provider:register("exporter", name, impl)`. Your exporter version already reads it (`genExportersTable`).
- **Contract limitations:** `target:export(booknotes) -> bool` returns a single success flag. There is no room for the per-book selection dialog, the real counters (uploaded / already synced / pending / failed), a pending queue, or linked books. Also, the `clippings` the exporter builds drop `pos0/pos1/datetime` raw (it only passes `time`, `page`, `pn_xp`), which weakens the fingerprint.
- Your exporter **does not match master** (`settings_key`, `getEnabledTargetCount`, `v.plugin = self`...). The Provider contract between versions is a moving dependency.

### Existing integrations

No KOReader ↔ Literal plugin was found on GitHub. The closest projects go the other way (Literal → Readwise) or are desktop scripts.

## 4. Feasibility

**Feasible.** Every required function has an operation in the API, with two documented losses: the original date and certainty about visibility. Deduplication and the handling of an interrupted connection are solved locally (see the architecture phase).

## 5. Architecture decision (proposed)

**Standalone `literal.koplugin`**, with no modifications to `exporter.koplugin`. Reasons:

1. The exporter's `export() -> bool` contract can't express what is required: interactive selection, real counters, queues, retries.
2. The exporter's parser discards the raw fields the fingerprint needs.
3. Depending on the internal API of a plugin that has already changed between your version and master makes maintenance more fragile.
4. Installing/uninstalling = copying/deleting a folder. It touches neither SimpleUI nor your patches.

Reading annotations will be done straight from `DocSettings` (the same source the exporter uses), so pre-installation highlights are included.

*Optional, post-MVP:* a thin adapter that registers itself as a `Provider` so that "Export highlights" also lists Literal, delegating to the plugin's engine.

## 6. Validation against the real API (2026-12-10, user's PC, `tools/literal_api_check.py`)

| # | Check | Result |
|---|---|---|
| 1 | `login` | PASS. JWT, 248 characters, **valid for 6 months** (`exp` = `iat` + 182 days) |
| 2 | `book(where:{isbn13})` | PASS. `9788429195828` → Diario para estoicos, Reverté Management 2020, `id=cldajryig10724500hha1gb1qsg6` |
| 3 | `searchBookV2(query:)` | PASS. Argument `query` confirmed. **20 noisy results**: the right one first, the rest unrelated or with `isbn13=None` |
| 4 | `createMoment` | PASS. Unicode («», á, í) preserved byte for byte; `where` preserved; `createdAt` = upload time |
| 5 | `momentsByHandleAndBookId` | PASS. Fields: `bookId, createdAt, id, note, quote, spoiler, where` |
| 6 | Visibility | Moments are **public**: readable with no token. The user accepts this |
| 7 | Invalid token | **HTTP 200** + `errors: "Unauthenticated user"`, `data` null. The HTTP code is not enough to detect it |

Consequences for the design:
- The token's expiry is known locally from the JWT → notice before it expires, no API calls.
- An authentication error is detected by the GraphQL message, not by HTTP 401.
- Text search is too noisy to choose automatically: always manual selection.
- Pre-existing test highlight on Literal: `id=cmxheknb416385905vs9eeg1j7ny` (book above, p. 377). It will be used to check that the plugin recognises it as already synced.
- KOReader reference: tag `v2026.07.1`; the user's `exporter.koplugin` is identical to that tag.
