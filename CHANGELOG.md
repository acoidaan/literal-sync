# Changelog

All notable changes. Versions follow [Semantic Versioning](https://semver.org/).

## [1.0.0] - 2026-12-10

### Added
- **Sync when Wi-Fi connects** (Settings, off by default): uploads new
  highlights of linked books in the background each time Wi-Fi connects.
  Never turns Wi-Fi on, never shows dialogs, at most once every 15 minutes,
  short notification only when something was uploaded or the session needs
  attention.
- Literal Sync is now the first item of the *Tools* tab (page 1), in the
  reader and the file browser, without modifying KOReader files.
- "(auto)" marker on *Last sync* for automatic runs.
- README, license, testing and storage documentation.

### Changed
- One shared ledger and session for the reader and file browser, and one
  sync at a time ("A sync is already running").
- An unexpected error during a manual sync is reported instead of
  interrupting KOReader.

## [0.3.0] - 2026-12-10

### Added
- *Sync this book* and *Sync all books* (KOReader history), with progress and
  tap-to-cancel.
- Deduplication: local fingerprints, adoption of moments already on Literal,
  `in_flight` state for uploads whose result is unknown, limited retries.
- *Export personal notes* (off by default, with a public-visibility warning).
- Gesture actions: "Literal Sync: sync this book" and "sync all books".

## [0.2.0] - 2026-12-10

### Added
- Book linking: saved link → ISBN (one confirmation) → search → manual choice.
- *Pending highlights* and *Linked books* lists; unlink with hold.

## [0.1.0] - 2026-12-10

### Added
- Sign in with Literal's own login; only the session token is stored.
- Account status with expiry, sign out, sign in again.
