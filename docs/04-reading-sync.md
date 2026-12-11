# Reading progress and status (1.1.0)

## 1. Literal operations used (nothing guessed)

| Operation | Source |
|---|---|
| `readingProgresses(bookIds: [String!]!, active: Boolean)` | Captured from literal.club's web app (request and response) on 2026-12-10 |
| `updateReadingProgress(bookId, unit: ReadingProgressUnit!, capacity, progress, readingProgressId)` | Same capture. Unit seen: `Page` |
| `myReadingStates { id status bookId }` | raycast/extensions (Literal extension) and Rabrg/personal-website |
| `updateReadingState(bookId, readingStatus: ReadingStatus!)` | Same two clients. Values: `WANTS_TO_READ`, `IS_READING`, `FINISHED`, `DROPPED`, `NONE` |
| `Book.pageCount` | Same two clients; queried separately so a failure never affects linking |
| `ReadingProgressUnit` value `Percent` | Checked on 2026-12-11 against Literal's own validation: `Percent` and `Page` pass; other spellings are rejected with "Did you mean the enum value Percent?". Introspection is disabled (HTTP 400), so it is not used |

Every query and mutation above was also sent without a session on
2026-12-11: all pass Literal's validation and stop at "Unauthenticated
user", so every field and argument used exists.

Literal's official documentation was not reachable (literal.club/developers
answers 403, pages.literal.club/api 522), so these sources are the evidence.

**Not available:** no known operation writes start or finish dates
(`getReadDates` exists, read-only). See limitations.

## 2. Progress model

- KOReader side, always a **fraction of the book** (0–1), computed like
  KOReader's own footer (`page / pages`, per flow when the book has hidden
  flows). Screen pages, fonts and margins never reach Literal.
- **Furthest point read** (`max`), not the current position. It only moves
  forward on *reading moves*: forward page turns of at most 5 screen pages,
  at least two in a row. Jumps (links, table of contents, footnotes, going
  back to a highlight) never move it.
- On the first open of a book, `max` starts from KOReader's saved position.
- Started: `max ≥ 1 %`. KOReader marks *every opened book* as "reading", so
  its status is not used for this. Finished: KOReader status "complete"
  (End of book dialog, book list, or auto-mark), or the last page reached by
  reading.

### Conversion to Literal's scale

1. Literal already has an active progress record → its own unit and
   capacity (for example `Page`, 416 for the Reverté 2020 edition).
   381/416 on Literal and 92 % in KOReader give page 383.
2. No record → `Percent` (capacity 100). Should Literal ever reject it,
   the rejection is a validation error, applied to nothing; it is
   remembered and pages are used from then on.
3. Otherwise → `Page` with the linked edition's `pageCount`.
4. None → progress is not sent for that book (status still is) and the
   report says so.

An unfinished book never rounds up to the last page.

## 3. Status rules

| Literal now | Local | Sent |
|---|---|---|
| none / `NONE` / `WANTS_TO_READ` | started | `IS_READING` |
| `IS_READING` | finished | progress = capacity, then `FINISHED` |
| `FINISHED` | anything | nothing (unless a reset: back to `IS_READING`) |
| `DROPPED` | anything | nothing (unless a reset) |

Literal is never moved back from Finished automatically.

## 4. When it syncs

| Trigger | Scope | Turns Wi-Fi on? |
|---|---|---|
| Book closed / back to Home (`CloseDocument`) | that book | only with *Enable Wi-Fi automatically*, through KOReader's `beforeWifiAction` (KOReader's prompt / turn-on setting) and `afterWifiAction` (its turn-off setting) |
| Every 15 min while reading | the open book | never; only when already connected |
| `NetworkConnected` (5 s later, flaps ≤ 60 s ignored) | all books | never |
| Sync now / Sync this book | all / that book | yes, as any KOReader network action |
| Reset reading progress | that book | never |

Page turns only update memory. The record is written on KOReader's own save
points (`SaveSettings`, which KOReader fires periodically and on close),
on `Suspend` and on close. No timer wakes the device: the 15-minute check is
a UI timer that does not run while the Kindle sleeps.

Before any request, the plugin decides locally whether something changed
(≥ 1 percentage point, a status change, a reset). If nothing did, no request
is made and Wi-Fi is not touched.

## 5. Requests per run

| Situation | Requests |
|---|---|
| Nothing changed | 0 |
| One book moved forward | 3 (progress read, states read, progress write) |
| Same, finished | 4 (+ Finished) |
| n changed books | 2 reads per 25 books + 1–3 writes per book |

Writes are absolute values. If the answer is lost, the next run sends the
same value again: no duplicates are possible, unlike highlights.

## 6. Errors

| Error | Effect |
|---|---|
| No connection / timeout | Run stops, everything stays pending, sent next time |
| Session rejected | Run stops, account shows "Session rejected", short notification, nothing marked as sent |
| 429 | Run stops |
| 5xx on the requests made once per run (all progress records, all shelf states) | Run stops |
| Any other answer about one book: GraphQL error (HTTP 200 or 400), other HTTP status, unexpected body, 5xx on that book's update, failed lookup while linking | Only that book fails (the others go on) and is retried; after 3 failures with the same values, it waits until the values change. A failed lookup while linking is retried the next day |
| `readingProgresses` fails with "Cannot read properties of null (reading 'profile')" | Literal's answer when a book has no progress record yet (seen 2026-12-11; a book with a record is answered normally). Each book of the batch is then asked alone; the same answer for one book means "no record", and its first progress is sent in percent |
| GraphQL error on the requests made once per run | Every book of the run fails (nothing is sent without knowing Literal's state, so nothing can be lowered by mistake); retried as above |
| Unit `Percent` rejected | Remembered; pages of the edition are used instead. Any other refusal of the first percent progress tries pages once, without remembering |

Every error is shown in the report as *Details: operation · kind · HTTP
status: message*, kept for the *Last sync* item and the book's *Reading
progress*, and written to KOReader's log (`literal: request failed: …`;
never passwords, tokens or request bodies).

## 7. Linking

Order: saved link → ISBN (exact match, linked without asking) → title +
author (linked without asking only if exactly one result has the same title
and a shared author surname) → manual choice.

In the background no dialog is ever shown: an ambiguous book is flagged and,
the next time it is opened with a connection, the edition list is shown
**once**. *Link this book* is always available. Unattended retries of an
ambiguous book: at most once a day.

## 8. Storage (ledger schema 2)

```lua
reading = {
  ["<partial_md5_checksum>"] = {
    file = "/mnt/us/Books/…epub", title = "…", active = true,
    max = 0.65, max_at = 1765380000,
    started_at = 1765300000, finished = nil, finished_at = nil,
    sent = { fraction = 0.65, status = "IS_READING", remote_status = "IS_READING", at = … },
    reset_pending = nil, reread = nil, needs_choice = nil,
  },
}
schema = 2
```

Settings (`literal_sync.lua`): `progress_sync`, `status_sync`,
`mark_reading`, `mark_finished`, `never_decrease`, `sync_on_close`,
`sync_when_online` (absent = on), `auto_wifi` (absent = off),
`percent_unit`, `last_online_sync`.

Migration from 1.0.0: `schema` and `reading` are added, nothing is changed
or removed; the old ledger is first copied to
`literal_sync_ledger.v1.bak.lua`. `auto_sync_on_wifi` becomes
`sync_when_online` with the same value.

## 9. Compatibility

- No KOReader file is modified and no KOReader function is replaced: the
  plugin only listens to events (`ReaderReady`, `PageUpdate`, `PosUpdate`,
  `SaveSettings`, `Suspend`, `CloseDocument`, `NetworkConnected`), the same
  ones KOReader's statistics plugin uses. User patches such as
  `2-track-reading-location.lua` and SimpleUI are not touched. The patch's
  source was not available, so it was not tested together with the plugin.
- KOReader's sidecar files are only read, never written.
