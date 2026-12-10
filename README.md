# Literal Sync for KOReader

A KOReader plugin that sends your highlights to your
[Literal](https://literal.club) account, directly from the e-reader.
No computer, no intermediate server, no other service.

Built and tested on a Kindle Paperwhite (12th gen) with KOReader v2026.07.1.
It only uses KOReader's own libraries, so it should work on other devices,
but that has not been tested.

## Features

- Sign in with your Literal account. Only the session token is stored, never
  your password.
- **Sync this book** / **Sync all books** (books in KOReader's history).
- Finds the right edition: saved link → ISBN (asks once) → search → you choose.
  Ambiguous matches are never linked automatically.
- **Never publishes the same highlight twice**, even if the connection drops
  in the middle of an upload.
- Optional: **sync when Wi-Fi connects**, in the background.
- Optional: send your personal notes too.
- Lists of pending highlights and linked books.
- Gesture actions, so you can sync with one tap.

## Privacy: read this first

- **Highlights on Literal are public** on your profile.
- Personal notes are sent only if you turn on *Export personal notes*
  (off by default). They are public too.
- Deleting a highlight in KOReader **never** deletes it from Literal.
- The plugin only talks to `literal.club`. It sends no statistics.
- The session token is stored in `koreader/settings/literal_sync_auth.lua`.
  The Kindle's storage has no file permissions, so anyone with USB access can
  read it. *Sign out* deletes it, and it expires after 6 months.

## Installation

1. Download `literal.koplugin-1.0.0.zip` and unzip it.
2. Connect the Kindle by USB and copy the `literal.koplugin` folder to
   `koreader/plugins/` (on a Kindle: `/mnt/us/koreader/plugins/literal.koplugin`).
3. Eject and restart KOReader.

Nothing in KOReader is modified.

## First use

1. Open a book → *Tools* (wrench icon) → **Literal Sync** (first item) →
   *Settings* → *Account* → *Sign in*. Type your e-mail and password on the
   device's keyboard.
2. *Sync this book*. The first time, it looks up the book on Literal:
   - If the book has an ISBN, it asks you to confirm the edition once.
   - Otherwise it searches by title and author and you choose.
3. Done. The next syncs only send new highlights.

**Tip: give the book an ISBN.** Matching by ISBN is the most reliable. In
Calibre: *Edit metadata* → *Ids* → `isbn:978…` (ISBN-13 preferred), then save
the EPUB with the metadata embedded and copy it over the old file with the
same name (keep the `.sdr` folder; that is where your highlights live).

## Quick access

- Literal Sync is the first item of the *Tools* tab.
- Faster: *Settings → Taps and gestures → Gesture manager*, pick a gesture
  and assign **Literal Sync: sync this book** (or *sync all books*). The same
  actions can go into a *Quick menu*.

## Sync when Wi-Fi connects

*Literal Sync → Settings → Sync when Wi-Fi connects* (off by default).

When on, every time you turn Wi-Fi on, new highlights of **linked** books are
uploaded in the background a few seconds later, and a short notification
tells you how many. It never turns Wi-Fi on by itself, never shows dialogs,
runs at most once every 15 minutes, and does nothing (not even a request) if
there is nothing new. Books that are not linked yet wait until you link them.

## Uninstall

1. Optional: *Settings → Account → Sign out*.
2. Delete `koreader/plugins/literal.koplugin`.
3. Optional, to remove all local data: delete
   `koreader/settings/literal_sync.lua`,
   `koreader/settings/literal_sync_auth.lua` and
   `koreader/settings/literal_sync_ledger.lua`.

Your book files and highlights are never touched. Highlights already on
Literal stay there.

## Known limitations

- **Literal shows the date of the upload, not the date of the highlight.**
  Its API sets the date itself. The page is kept (`p. 377`), and KOReader
  keeps the original date locally.
- Editing a highlight or note after syncing does not update Literal.
- Turning on notes later does not add them to highlights already synced.
- 1 request per second: about 1 minute per 60 highlights on a first sync.
  It can be cancelled and resumed without losing or duplicating anything.
- *Sync all books* only covers books in KOReader's history.
- Literal's API is not officially documented. It was validated by hand on
  2026-12-10 and may change.

## How it works

- [docs/01-research.md](docs/01-research.md): Literal's API and KOReader internals.
- [docs/02-architecture.md](docs/02-architecture.md): design, local storage,
  deduplication, error handling, background sync.
- [docs/03-testing.md](docs/03-testing.md): what is tested, how, and where.

## Development

```
literal.koplugin/   the plugin (copy this folder to the device)
spec/               busted tests with simulated KOReader and Literal
tools/              lint script and a PC script to validate the API
docs/               research, architecture, testing
```

```bash
busted && tools/lint.sh
```

## License

[AGPL-3.0](LICENSE), the same license as KOReader.
Copyright © 2026 literal.koplugin contributors.

Not affiliated with Literal or KOReader.
