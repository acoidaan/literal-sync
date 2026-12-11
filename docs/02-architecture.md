# Phase 2: Architecture design

Reference: KOReader `v2026.07.1` · Literal API validated on 2026-12-10 (see `01-research.md` §6).

## 0. Decisions confirmed by the user (2026-12-10)

- ISBN match: confirmed with one tap the first time, then remembered.
- Same text highlighted twice in a book: published once.
- *Sync all books*: KOReader history only.

## 1. Decision

A standalone `literal.koplugin`. It modifies no KOReader files, does not touch SimpleUI and does not depend on `exporter.koplugin`. It reads annotations from the same source as the exporter (the sidecar `DocSettings`).

## 2. File layout

```
literal.koplugin/
├── _meta.lua            name, description
├── main.lua             WidgetContainer: menu, Dispatcher actions, orchestration,
│                        automatic sync on Wi-Fi
└── literal/
    ├── api.lua          GraphQL client (injectable transport → mocks)
    ├── auth.lua         sign-in/sign-out, token, session state
    ├── jwt.lua          reads the token's expiry (no signature check)
    ├── transport.lua    HTTPS through KOReader's luasocket/ssl
    ├── annotations.lua  reads highlights (current + legacy format), fingerprints
    ├── text.lua         Unicode-safe normalisation and comparison keys
    ├── books.lua        book ↔ Literal edition resolution
    ├── ledger.lua       local sync state (LuaSettings)
    ├── sync.lua         sync engine (no UI, testable)
    ├── background.lua   coroutine runner with non-blocking waits
    └── ui.lua           dialogs: edition picker, lists, messages
```

(This was the planned layout in phase 2; it is updated to the final code.)

Rule: `api`, `annotations`, `text`, `books`, `ledger`, `sync` and `background` receive their dependencies as parameters (transport, store, clock). This lets them be tested with plain LuaJIT + busted outside the Kindle. Only `main.lua` and `ui.lua` touch KOReader widgets.

## 3. Local storage

Everything lives in `DataStorage:getSettingsDir()` (`/mnt/us/koreader/settings/`). None of it is written to the book sidecars.

| File | Contents |
|---|---|
| `literal_sync_auth.lua` | `token`, `handle`, `expires_at`. **Never the password.** |
| `literal_sync.lua` | preferences: `export_notes` (off), the reading options of 1.1 (see docs/04-reading-sync.md §8), `last_sync={time, counters, automatic}` |
| `literal_sync_ledger.lua` | `books` (links), `highlights` (sync state), `reading` (progress and status, since 1.1) and `schema` |
| `literal_sync_ledger.v1.bak.lua` | copy of the 1.0 ledger, written once by the 1.1 migration |

```lua
books = {
  ["<partial_md5_checksum>"] = {
    literal_id = "cldajryig10724500hha1gb1qsg6",
    title = "Diario para estoicos", isbn13 = "9788429195828",
    source = "isbn" | "search", linked_at = 1765361830,
  },
}
highlights = {
  ["<fingerprint>"] = {
    book = "<partial_md5_checksum>",
    state = "synced" | "in_flight" | "failed",
    moment_id = "cmxheknb416385905vs9eeg1j7ny",  -- once synced
    adopted = true,          -- it already existed on Literal, it was not uploaded
    attempts = 0, last_error = nil, updated = 1765361830,
  },
}
```

- The book key is KOReader's `partial_md5_checksum`, the same one it uses for its own sidecar. It survives renaming or moving the file.
- **"Pending" is not stored.** It is derived as local highlights whose fingerprint is not `synced`. There is no second list that can drift out of step with reality.
- Every state transition calls `flush()` → a KOReader restart loses no more than the in-progress request.
- **Token security, honestly:** `/mnt/us` is FAT32, so there are no file permissions. Anyone with USB access to the Kindle can read the token. Obfuscating it would not be real security, so I don't. Mitigations: the token is never logged, log-out deletes the file, and it expires after 6 months.

## 4. Highlight identity and deduplication

**Local fingerprint** = `md5(datetime ‖ pos0 ‖ pos1)`. KOReader declares `datetime` "not changeable" and the positions locate the text. Editing the highlight's text or note does not change its identity. For PDFs, `pos0`/`pos1` are tables and are serialised as `page:x:y`.

**Comparison key** (`Text.comparable`, used only for comparisons, never to modify what is sent): trim, collapse whitespace and line breaks, remove soft hyphens, and **strip punctuation and quote marks at the ends** (« » “ ” ‘ ’ … , . ; : ? !). Real case found on 2026-12-10: the local selection ended in `»,` and the copy on Literal in `»`; without this rule it would have been published twice.

Four layers against duplicates:

1. **Ledger:** a `synced` fingerprint is never uploaded again.
2. **Literal as the source of truth:** before uploading anything for a book, the plugin runs one `momentsByHandleAndBookId` call. Local highlights whose normalised text already exists remotely are marked `synced` with `adopted=true` and the remote `id`. This covers highlights uploaded before the plugin was installed, including the test one from today.
3. **Within the book:** two local highlights with the same normalised text are published once.
4. **Interrupted connection:** before `createMoment` → `in_flight` + `flush`. If the response doesn't arrive (timeout, Wi-Fi cut, restart), the highlight **stays `in_flight` and `createMoment` is not retried during that run**. On the next sync, step 2 resolves it: if Literal received it, it is adopted; if not, it goes back to pending. There is no idempotency key, so this is the only safe strategy.

## 5. Edition resolution

Order for each book:

1. **Saved link** (`books[md5]`).
2. **ISBN** from `doc_props.identifiers`: recognises `isbn:…`, `urn:isbn:…` and bare 10/13-digit numbers. Validates the check digit and converts ISBN-10 to ISBN-13. One exact result → **one confirmation tap the first time** (title, publisher, year), then saved.
3. **`searchBookV2("title author")`**: the 20 noisy results are ranked by title and author match. The user is shown the top 8, plus *Search again* (editable text) and *Skip*. **There is never an automatic link from a text search.**
4. *Skip* → the book stays unlinked; its highlights are kept as pending.

Under **Sync all books**, no dialogs are opened book by book. Unlinked books are counted as "needs linking" and resolved in *Linked books*.

## 6. Synchronisation

```
Sync this book / Sync all books
  └─ auth valid? (JWT exp local) ──no──> log-in dialog
  └─ NetworkMgr:runWhenOnline(function()       -- respects the Wi-Fi settings
       Trapper:wrap(function()                  -- progress + cancel
         for each book:
           resolve edition (§5)
           read highlights (§7) → candidates = not synced
           if candidates: list remote moments once, adopt (§4.2)
           for each candidate: in_flight → createMoment → synced | failed
             (pace: 1 request/s; Trapper:info allows cancelling between highlights)
       end)
     end)
```

Error handling:

| Case | Action |
|---|---|
| `errors: "Unauthenticated user"` | stop everything, nothing marked failed (the in-progress highlight goes back to its previous state), session marked as rejected |
| Network timeout/failure in a **read** | up to 2 retries (2 s, 4 s), then **stop the whole sync** (with no network, the following books would only spend battery on timeouts) |
| Network failure or answer with no `id` in `createMoment` | stays `in_flight` (§4.4) and the sync stops |
| HTTP 429 | stop; the in-progress highlight goes back to its previous state |
| HTTP 5xx in `createMoment` | ambiguous: `in_flight` and stop |
| Any other GraphQL error in `createMoment` | `failed`, `attempts+1`, `last_error`; retried on the next sync, at most 5 |
| Unexpected response (non-JSON, missing fields) | treated as a network failure (ambiguous) |

Final result, with real counters:

```
Synchronization complete
Uploaded: 8
Already synchronized: 12
Pending: 0
Failed: 0
```

`Pending` includes `in_flight` highlights and those from unlinked books. The plugin does not turn Wi-Fi off itself; it leaves that to KOReader's settings. There are no timers or background tasks.

## 7. Highlight reading

- Current book: `self.ui.annotation.annotations` (in-memory state, includes unsaved changes).
- Other books: `DocSettings:open(file):readSetting("annotations")`. If it is missing, falls back to the legacy `highlight`+`bookmarks` format, with the same conversion as the upstream exporter.
- Book source for *Sync all*: KOReader history (`readhistory`), like the exporter.
- Included: items with `drawer` (highlights) and non-empty `text`. Excluded: page bookmarks and image highlights (PDF without text).
- `note` is only sent if *Export personal notes* is on (off by default). The original annotations are never written to.
- The page goes in `where = "p. <pageref or pageno>"`.

## 8. Menu (Tools tab, first item of page 1)

```
Literal Sync
├── Sync this book                  (reader only)
├── Sync all books
├── Link this book / This book: …   (reader only)
├── Pending highlights              list by book, with counts
├── Linked books                    list; tap: details · hold: unlink
├── Last sync: 10 Dec, 11:17 · …    (information; "(auto)" if automatic)
├── Settings
│   ├── Account                     status · Sign in (again) · Sign out
│   ├── Export personal notes       ☐ (off)
│   └── Sync when Wi-Fi connects    ☐ (off)
└── About                           version, visibility notice, help
```

Changes from your proposal: *Connection settings* is removed (KOReader already manages Wi-Fi, and duplicating it would add confusion). *Help* is folded into *About* to keep the menu short. Both actions are also registered in `Dispatcher`, so a gesture or the Quick menu can call them.

**Position.** KOReader orders menus with `ui/elements/reader_menu_order` and `ui/elements/filemanager_menu_order`, loaded once through `require`. Unknown plugin items are appended to the end of *Tools*, which put Literal Sync on page 2. At load time the plugin inserts `literal_sync` at the head of the cached `tools` list, the same in-memory technique KOReader's own `ui/plugin/insert_menu.lua` uses. No file is modified; if the user has a custom `settings/reader_menu_order.lua` with its own `tools` list, that one wins and the item falls back to the end of *Tools*.

## 8b. Sync when Wi-Fi connects (1.0.0)

- KOReader broadcasts `NetworkConnected` every time Wi-Fi connects; the plugin listens with `onNetworkConnected` (as `kosync` and `autosuspend` do). It never turns Wi-Fi on, and it starts no timers of its own while Wi-Fi is off.
- Off by default (*Settings → Sync when Wi-Fi connects*).
- 5 s after the event (repeated events collapse into one timer), it checks: setting on, session usable, `NetworkMgr:isConnected()`, no sync running, at least 15 min since the previous automatic sync, and at least one pending highlight in a **linked** book. Otherwise it does nothing and makes no request.
- Unlinked books are skipped silently: linking needs the user's confirmation, so it is never automatic.
- The sync runs in a coroutine (`literal/background.lua`). Pacing pauses and read retries become `UIManager:scheduleIn` timers, so KOReader stays usable between requests. Each request is still a blocking socket call (≤ 10 s block / 30 s total timeout).
- It uses the same engine and ledger as the manual sync, so all deduplication guarantees hold. A process-wide flag (`sync_running`) prevents a manual and an automatic sync from running at the same time; the plugin's reader and file-browser instances share one ledger in memory.
- At the end: a short `Notification` only if something was uploaded or the session was rejected. No dialogs.
- Leaving the reader cancels a timer that has not fired yet (`onCloseWidget`). A sync that has already started finishes on its own.

## 9. Known limitations

- Pace: 1 request per second. A first sync with many highlights takes a while (≈ 1 min per 60 highlights); it can be cancelled and resumed without losing anything.

- The original highlight date is lost (Literal sets `createdAt` itself).
- Editing a highlight or its note after syncing does not update Literal (there is no known `updateMoment`).
- Turning on *Export personal notes* after syncing does not add notes to highlights that are already synced.
- All highlights are public on Literal.
- The token can be read via USB (FAT32).
- *Sync all* only covers books in KOReader's history.
- Highlights from unlinked books stay pending until you link them.
- The automatic sync only sees highlights already saved in the sidecar, plus the open book's.
- During an automatic sync, each individual request can still freeze the screen for up to its timeout on a very bad connection.
