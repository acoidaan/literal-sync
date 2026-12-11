# Changelog

All notable changes. Versions follow [Semantic Versioning](https://semver.org/).

## [1.1.5] - 2026-12-11

### Fixed
- Republished 1.1.4's fixes: the files attached to the v1.1.4 release were
  an earlier build that still showed only the best 8 editions, so
  editions without an ISBN (such as some of *1984*'s) could not be chosen.
  No code changes since 1.1.4.

## [1.1.4] - 2026-12-11

### Fixed
- After changing a book's edition (*This book: … → choose another*), its
  progress and status are sent to the new edition at the next sync. They
  were only sent once the progress grew again.
- The edition list shows every search result (up to 20, in pages) instead
  of the best 8: editions without an ISBN were ranked last and could not
  be chosen.

## [1.1.3] - 2026-12-11

### Fixed
- Books with no reading progress on Literal yet never got one: Literal's
  server fails the progress query for such a book ("Cannot read
  properties of null (reading 'profile')", seen on the device thanks to
  1.1.2's details) instead of returning an empty list, and the whole
  batch failed with it. Now, when that happens, each book is asked alone:
  the same answer for a single book means it has no progress yet, and its
  first progress is sent in percent. Books that have a record keep their
  own scale; a book Literal cannot answer for gets nothing sent.

## [1.1.2] - 2026-12-11

### Fixed
- One book could stop the whole sync with "The connection was
  interrupted" whatever Literal had answered. Now only a real connection
  problem, a rejected session or the rate limit stops a sync; any other
  answer about one book (an error, an unexpected response, a server
  error on that book, a failed lookup) fails only that book, which is
  retried later, and the other books go on. This applies to linking,
  highlights, reading progress and reading status.
- A first progress in percent that Literal refuses for another reason
  than the unit is tried once in the edition's pages.

### Added
- The report shows what Literal answered (*Details:* operation, error,
  HTTP status, message). *Last sync* can be tapped to see it again, and
  *Reading progress* shows the last error of the book.
- Every error Literal returns is written to KOReader's log with the
  operation's name (never passwords, tokens or request bodies).
  `sh literal-sync-kindle.sh log` shows those lines over SSH.

## [1.1.1] - 2026-12-11

### Fixed
- A started book with no progress on Literal yet stopped the whole sync
  with "The connection was interrupted", and was not marked as *Reading*.
  The plugin asked Literal's schema for the percentage unit, which Literal
  refuses (introspection disabled, HTTP 400), and took the refusal for a
  network error. It now sends `Percent` directly (checked against
  Literal's own validation), and a GraphQL error with HTTP 400 is no
  longer treated as a connection problem.

### Changed
- When Literal is further than the device (for example a page set on the
  website), the report, *Sync now*, *Sync this book* and *Reading progress*
  say that it was kept and that *Reset reading progress* lowers it, instead
  of only "up to date".

## [1.1.0] - 2026-12-10

### Added
- **Install over SSH without a computer** (`tools/kindle/`): an installer
  for the Kindle's shell. It backs up the plugin and its data files before
  installing, checks the package (SHA-256, gzip, Lua syntax with KOReader's
  LuaJIT), rolls back on failure, and restores any backup with one command.
  The release adds a `.tar.gz` package and a text block to paste when the
  Kindle cannot download files.
- **Reading progress on Literal**: the furthest point you have read, as a
  percentage, or in pages of the linked edition when Literal already tracks
  the book in pages. Going back to an earlier chapter or highlight never
  lowers it; jumps (links, table of contents, footnotes) are ignored.
- **Reading status**: books become *Reading* once 1 % is read (opening a
  book is not enough) and *Finished* when marked as finished in KOReader or
  read to the last page. Start and finish dates are recorded locally.
- **Automatic sync**: on book close / back to Home, every 15 minutes while
  reading (only when already connected) and when a connection becomes
  available. Nothing is requested when nothing changed.
- **Reset reading progress** (for re-reads) and **Sync now** actions.
- Settings: Automatic progress sync, Sync reading status, Mark started books
  as reading, Mark finished books automatically, Never decrease progress,
  Sync on book close, Sync when connection is available (all on), Enable
  Wi-Fi automatically (off; uses KOReader's own Wi-Fi settings).
- *Reading progress* item with started / finished dates and the value on
  Literal.
- Started books that are not linked are linked in the background when the
  match is unambiguous; otherwise the edition list is shown once, the next
  time the book is opened.

### Changed
- Linking no longer asks for confirmation of an exact ISBN match, nor of a
  title + author search with a single matching edition. It asks only when
  several editions match.
- *Sync all books* is now *Sync now* (highlights, progress and status). The
  gesture action keeps its id, so assigned gestures keep working.
- *Sync when Wi-Fi connects* is now *Sync when connection is available*
  (your previous choice is kept) and also sends progress and status.

### Migration
- Automatic and additive: credentials, links, highlight states and settings
  are kept. The previous ledger is copied to
  `literal_sync_ledger.v1.bak.lua` first.

## [1.0.0] - 2026-12-10

### Added
- **Sync when Wi-Fi connects** (Settings, off by default): uploads new
  highlights of linked books in the background each time Wi-Fi connects.
- Literal Sync is the first item of the *Tools* tab (page 1), in the reader
  and the file browser, without modifying KOReader files.
- README, license, testing and storage documentation.

### Changed
- One shared ledger and session for the reader and file browser, and one
  sync at a time.

## [0.3.0] - 2026-12-10

### Added
- *Sync this book* and *Sync all books* (KOReader history), with progress and
  tap-to-cancel.
- Deduplication: local fingerprints, adoption of moments already on Literal,
  `in_flight` state for uploads whose result is unknown, limited retries.
- *Export personal notes* (off by default, with a public-visibility warning).
- Gesture actions.

## [0.2.0] - 2026-12-10

### Added
- Book linking: saved link → ISBN → search → manual choice.
- *Pending highlights* and *Linked books* lists; unlink with hold.

## [0.1.0] - 2026-12-10

### Added
- Sign in with Literal's own login; only the session token is stored.
- Account status with expiry, sign out, sign in again.
