# Literal Sync for KOReader

A KOReader plugin that sends your highlights, reading progress and reading
status to your [Literal](https://literal.club) account, directly from the
e-reader.
No computer, no intermediate server, no other service.

Built and tested on a Kindle Paperwhite (12th gen) with KOReader v2026.07.1.
It only uses KOReader's own libraries, so it should work on other devices,
but that has not been tested.

## Features

- Sign in with your Literal account. Only the session token is stored, never
  your password.
- **Highlights**: never published twice, even if the connection drops in the
  middle of an upload.
- **Reading progress**: the furthest point you have read, as a percentage
  (or in pages of the linked Literal edition when Literal already tracks the
  book in pages). Going back to a highlight or an earlier chapter never
  lowers it.
- **Reading status**: *Reading* once you have read 1 % of a book (books that
  are only in your library are never touched), *Finished* when you finish it.
- **Automatic**: on book close, every 15 minutes while reading when already
  online, and as soon as a connection is available. No request is made when
  nothing changed.
- Finds the right edition: saved link → ISBN → title and author → you choose,
  only when several editions match.
- Optional: send your personal notes too.
- Gesture actions, so you can sync with one tap.

## Privacy: read this first

- **Highlights on Literal are public** on your profile.
- Personal notes are sent only if you turn on *Export personal notes*
  (off by default). They are public too.
- Deleting a highlight in KOReader **never** deletes it from Literal.
- The plugin only talks to `literal.club`. It sends no statistics.
- Reading progress and status are visible on your Literal profile like any
  progress you set on the website.
- The session token is stored in `koreader/settings/literal_sync_auth.lua`.
  The Kindle's storage has no file permissions, so anyone with USB access can
  read it. *Sign out* deletes it, and it expires after 6 months.

## Installation

1. Download `literal.koplugin-1.1.1.zip` and unzip it.
2. Connect the Kindle by USB and copy the `literal.koplugin` folder to
   `koreader/plugins/` (on a Kindle: `/mnt/us/koreader/plugins/literal.koplugin`).
3. Eject and restart KOReader.

Nothing in KOReader is modified.

### Updating from an earlier version

Replace the `literal.koplugin` folder with the new one and restart KOReader.
Your session, linked books, sync records and settings are kept: they live in
`koreader/settings/`, not in the plugin folder. On the first start the
plugin adds the new data it needs, after copying the old file to
`koreader/settings/literal_sync_ledger.v1.bak.lua`.

### Without a computer (SSH from a phone)

On a jailbroken Kindle with KOReader's SSH server, the plugin can be installed
or updated from the terminal, with a backup first and a one-command restore:

```sh
cd /mnt/us/literal-sync-install
sh literal-sync-kindle.sh install literal.koplugin-1.1.1.tar.gz
sh literal-sync-kindle.sh restore
```

The release has the files for this: the `.tar.gz` package, the installer,
`SHA256SUMS` and a text block to paste when the Kindle cannot download them.
See [docs/05-kindle-ssh-install.md](docs/05-kindle-ssh-install.md).

## First use

1. Open a book → *Tools* (wrench icon) → **Literal Sync** (first item) →
   *Settings* → *Account* → *Sign in*. Type your e-mail and password on the
   device's keyboard.
2. *Sync this book*. The first time, it looks up the book on Literal:
   - An exact ISBN match is linked directly.
   - Otherwise it searches by title and author. If exactly one edition
     matches, it is linked; if several do, you choose.
3. Done. From then on, highlights, progress and status sync by themselves;
   the next syncs only send what changed.

**Tip: give the book an ISBN.** Matching by ISBN is the most reliable. In
Calibre: *Edit metadata* → *Ids* → `isbn:978…` (ISBN-13 preferred), then save
the EPUB with the metadata embedded and copy it over the old file with the
same name (keep the `.sdr` folder; that is where your highlights live).

## Quick access

- Literal Sync is the first item of the *Tools* tab.
- Faster: *Settings → Taps and gestures → Gesture manager*, pick a gesture
  and assign **Literal Sync: sync this book** (or *sync now*). The same
  actions can go into a *Quick menu*.

## Reading progress and status

Everything is on by default (*Literal Sync → Settings*), except *Enable
Wi-Fi automatically*:

| Setting | What it does |
|---|---|
| Automatic progress sync | Sends how far you have read |
| Sync reading status | Keeps Reading / Finished in step |
| Mark started books as reading | From 1 % read |
| Mark finished books automatically | Marked as finished in KOReader, or last page reached |
| Never decrease progress | Literal keeps your furthest point |
| Sync on book close | When you close the book or go back to Home |
| Sync when connection is available | When Wi-Fi connects; also every 15 min while reading if already online |
| Enable Wi-Fi automatically | Off. On book close only, and only if there is something to send. Follows KOReader's own Wi-Fi settings (ask / turn on, and turn off afterwards) |

In the menu:

- **Sync now**: everything pending, for every book, with a report.
- **Reading progress: 65 %**: tap for start / finish dates and the value on
  Literal.
- **Reset reading progress**: for a re-read. Tracking starts again from where
  you are, Literal is set to that value even if lower, and a finished book
  goes back to *Reading*.

How the percentage reaches Literal: if Literal already tracks the book in
pages of its edition (for example 381 of 416), the plugin converts your
percentage to that edition's pages (92 % → page 383). Screen pages in
KOReader, which depend on font size and margins, are never sent.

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

- **Dates on Literal are the dates of the sync**, not of the highlight or of
  the moment you started or finished a book. Literal's API sets them itself;
  no known operation lets a client write them. KOReader keeps the real dates
  locally (see *Reading progress*).
- Reading progress and status operations were taken from Literal's own web
  app and from two open-source clients. Literal's API is not officially
  documented and may change.
- Whether Literal accepts a percentage unit is discovered at run time. If it
  does not, pages of the linked edition are used; if Literal has no page
  count for that edition and no progress record, only the status is sent.
- Books finished or dropped on Literal are not changed automatically (use
  *Reset reading progress* to re-read).
- The first position of a book opened for the first time with this version
  is KOReader's last saved position.
- Editing a highlight or its note after syncing does not update Literal.
- Turning on notes later does not add them to highlights already synced.
- 1 request per second: about 1 minute per 60 highlights on a first sync.
- *Sync now* covers books in KOReader's history.
- Tested together with `2-track-reading-location.lua` only by design (the
  plugin listens to events and replaces nothing), not on the device yet.

## How it works

- [docs/01-research.md](docs/01-research.md): Literal's API and KOReader internals.
- [docs/02-architecture.md](docs/02-architecture.md): design, local storage,
  deduplication, error handling, background sync.
- [docs/03-testing.md](docs/03-testing.md): what is tested, how, and where.
- [docs/04-reading-sync.md](docs/04-reading-sync.md): reading progress and
  status: operations, rules, triggers, storage.
- [docs/05-kindle-ssh-install.md](docs/05-kindle-ssh-install.md): installing,
  updating and restoring over SSH, without a computer.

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
