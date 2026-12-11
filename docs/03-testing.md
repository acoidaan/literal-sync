# Testing

Three kinds of evidence, kept apart on purpose. Only the last one says
anything about the Kindle.

## 1. Simulated (automated, no network, no device)

`busted` on LuaJIT 2.1 with simulated KOReader modules and a simulated
Literal. **202 tests, all passing** (1.1.3).

| Spec | Tests | What it proves |
|---|---|---|
| `api_spec.lua` | 19 | Exact GraphQL documents and variables (progress mutation identical to Literal's web app); error classification; pacing; no secrets in errors |
| `auth_spec.lua` | 14 | JWT expiry; only the token is stored, never the password; session states |
| `annotations_spec.lua` | 18 | Annotation formats, fingerprints, Unicode, comparison keys, book identity |
| `books_spec.lua` | 21 | ISBN checks; ranking of real noisy results; ISBN and unambiguous title+author linked without asking; two editions → asks; unattended mode never asks |
| `sync_spec.lua` | 23 | Highlights: idempotency, adoption, `in_flight`, restart, auth / 429 / retries, cancel, annotations untouched |
| `reading_spec.lua` | 24 | Furthest point, going back, jumps and footnotes ignored, started (≥ 1 %, not just opened), finished, re-read reset, ≥ 1-point threshold, never decrease, scale conversion between editions, Literal finished/dropped left alone |
| `reading_sync_spec.lua` | 18 | Request counts (0 when nothing changed, one batched read), Reading → progress → Finished order, remote ahead kept, reset, percent unit discovery and fallback to the edition's pages, missing `pageCount`, auth / network / 429 / 5xx / GraphQL errors, harmless retries, cancel |
| `background_spec.lua` | 3 | Non-blocking waits through UI timers |
| `main_spec.lua` | 45 | KOReader wiring, below |

`main_spec.lua`, automatic sync part (simulated KOReader events):

| Scenario | Result |
|---|---|
| Options and defaults | all on except *Enable Wi-Fi automatically*; *Sync now* and *Reset* are actions |
| Migration from 1.0.0 | links, highlight states, token and settings kept; old Wi-Fi choice kept; second start changes nothing |
| Reading 10 → 65 %, back to a highlight at 20 %, reading on to 30 % | max stays 65 %; no file write and no request per page |
| KOReader restart, book reopened at 30 % | max still 65 % |
| Book closed | 3 requests; closing again without reading: 0 |
| Offline reading, then Wi-Fi in the file browser | nothing while offline, Wi-Fi not turned on; one sync when it connects (flapping ignored) |
| Literal ahead of the device | not lowered |
| Book only opened (0 %) | no request |
| Book started | Reading, then progress |
| Book finished | progress full, Finished, one short notification |
| Re-read after Reset | Reading again, lower value sent |
| Switches off (close / connection) | nothing sent |
| Enable Wi-Fi automatically | used only on close with something to send; KOReader's before/after Wi-Fi actions called |
| 15-minute check | only when connected; 0 requests when nothing changed; timers cancelled on close |
| Unlinked started book | linked in the background when unambiguous; otherwise the list is shown once at the next open, never in the background |
| Highlights in the same run | still uploaded; notification |
| Rejected session | no dialogs, notification, account marked, nothing marked as sent |
| Manual sync during a background one | refused politely, then works |
| Sync now | report with progress, status and finished books |

Also simulated: `tools/tests/` (15 Python tests) for the two PC validation
scripts.

The SSH installer has 17 tests in `tools/kindle/test_installer.sh`, run with
busybox ash on a fake `/mnt/us`. They cover:

- install, backup, restore, and restore with `--data`;
- decoding the package with KOReader's LuaJIT;
- refusing a truncated paste, a checksum mismatch and a Lua syntax error.

The paste method was also tested end to end through a pseudo-terminal. See
`docs/05-kindle-ssh-install.md`. It has not been run on the Kindle.

Static checks (`tools/lint.sh`): luacheck, a rule against rebinding gettext's
`_` (it crashes menus on the device and luacheck does not report it), and a
LuaJIT bytecode compile of every file. 0 warnings, 0 errors.

## 2. Against real KOReader code (v2026.07.1, read-only)

- The menu order tables contain the `tools` list the plugin edits.
- The events used (`ReaderReady`, `PageUpdate`, `PosUpdate`, `SaveSettings`,
  `Suspend`, `CloseDocument`, `NetworkConnected`) are delivered to plugins:
  KOReader's statistics and kosync plugins use them.
- `NetworkMgr:beforeWifiAction` / `afterWifiAction` and
  `ReaderUI:getCurrentPage` exist with the signatures used.
- **Migration with KOReader's real `LuaSettings` and `dump`**: a 1.0.0
  ledger written on disk was upgraded; links, highlight states, token and
  settings kept; the backup is byte-identical to the 1.0 file; a restart
  rewrites nothing.

## 3. Real Literal API

| Date | What | How |
|---|---|---|
| 2026-12-10 | login, book by ISBN, search, createMoment, moments, invalid token | `tools/literal_api_check.py` from the user's PC: 7/7 |
| 2026-12-10 | `updateReadingProgress`, `readingProgresses` | request and response captured by the user in the browser (literal.club web app) |
| — | `myReadingStates`, `updateReadingState`, `pageCount` | **not called by us yet**: taken from two open-source clients |
| — | Percent unit | **unknown**: discovered at run time, falls back to pages |

`tools/literal_progress_check.py` validates the progress operations from a PC
(it writes back the same value you already have).

## 4. On the device (Kindle Paperwhite 12th gen, FW 5.19.6, KOReader v2026.07.1)

| Version | Checked by the user |
|---|---|
| 0.1.0 | Sign in, account status, sign out, sign in again |
| 0.2.0 | Link by ISBN, pending list, linked books |
| 0.3.0 | Sync this book: existing moment adopted, not duplicated |
| 1.0.0 | First item of Tools, Sync when Wi-Fi connects with background notification |
| 1.1.0 | Installed over SSH with `literal-sync-kindle.sh`. Found: a book with no progress on Literal stopped with "The connection was interrupted" (fixed in 1.1.1); Literal ahead of the device was reported as "up to date" (clarified in 1.1.1) |
| 1.1.1 | Installed over SSH. The new book still showed "Synchronization stopped"; the cause was not visible on the device, so 1.1.2 shows and logs Literal's answer |
| 1.1.2 | The report showed the cause: `readingProgresses · graphql · HTTP 200: Cannot read properties of null (reading 'profile')` for *1984*, a book with no progress on Literal (fixed in 1.1.3) |
| 1.1.3 | *1984* got its first progress (4 %) and *Currently reading* on Literal, but on an automatically chosen edition; changing it did not resend the progress (fixed in 1.1.4) |
| 1.1.4 | The release files were an earlier build (8 editions at most); republished as 1.1.5 |
| 1.1.5 | **Not yet tested on the device** |
