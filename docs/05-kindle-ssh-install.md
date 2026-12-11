# Installing and updating over SSH (no computer)

This is for a jailbroken Kindle running KOReader, reached over SSH from a phone
(for example WebSSH on an iPhone). You don't need a computer, USB or Calibre.
Everything is written under `/mnt/us`, so the read-only root file system is
never touched.

`tools/kindle/literal-sync-kindle.sh` does the work in the Kindle's own shell
(busybox ash):

| Command | What it does |
|---|---|
| `check` | Lists the tools it needs and whether the Kindle has them, plus the installed version, the plugin's data files and free space. |
| `fetch URL...` | Downloads files with `curl`, or with `wget` if there is no curl. |
| `install PACKAGE` | Installs a `.tar.gz`, a `.zip`, or either one as base64 text (`.b64`), with a backup first. |
| `backups` | Lists the backups. |
| `log [LINES]` | Shows the plugin's lines from KOReader's log (`crash.log`): what Literal answered when a sync failed. No passwords, tokens or request bodies are ever logged. |
| `restore [BACKUP] [--data]` | Puts a backup back. With no name it uses the backup from the last install. |

## Release files

`tools/kindle/make_kindle_bundle.sh dist/literal.koplugin-X.Y.Z.zip` builds:

- `literal.koplugin-X.Y.Z.tar.gz`: the same files as the ZIP. `tar` and
  `gzip` are always part of busybox; `unzip` is not always there.
- `literal-sync-kindle.sh`: the installer.
- `SHA256SUMS`: checksums of the package, the ZIP and the installer.
- `literal-sync-X.Y.Z-kindle-paste.txt`: one text block for the paste method
  below. It contains the installer, the checksums and the package as base64.

Attach all of them to the GitHub release.

## Method A: download on the Kindle

Use this method when the files are attached to a GitHub release. Replace
`OWNER/REPO` with your repository.

```sh
mkdir -p /mnt/us/literal-sync-install && cd /mnt/us/literal-sync-install
U=https://github.com/OWNER/REPO/releases/download/v1.1.2
curl -fL -o literal-sync-kindle.sh "$U/literal-sync-kindle.sh" && curl -fL -o SHA256SUMS "$U/SHA256SUMS" && curl -fL -o literal.koplugin-1.1.2.tar.gz "$U/literal.koplugin-1.1.2.tar.gz"
sh literal-sync-kindle.sh install literal.koplugin-1.1.2.tar.gz
```

## Method B: paste, with no download on the Kindle

1. Run `mkdir -p /mnt/us/literal-sync-install && sed -n '/^LSK_END$/q;p' > /mnt/us/literal-sync-install/paste.sh`.
2. Paste the whole content of `literal-sync-X.Y.Z-kindle-paste.txt`. Its last
   line is `LSK_END`. When `sed` reads that line it stops, and the prompt
   comes back.
3. Run `sh /mnt/us/literal-sync-install/paste.sh`. It writes the installer,
   `SHA256SUMS` and the `.b64` package. It refuses an installer that arrived
   damaged.
4. Run `cd /mnt/us/literal-sync-install && sh literal-sync-kindle.sh install literal.koplugin-X.Y.Z.tar.gz.b64`.

The interactive shell never reads the pasted block, because `sed` reads it from the terminal. If busybox's line editor received the block directly, it could mangle a long paste (this was seen in testing).

## What `install` guarantees

1. It unpacks the package in `/mnt/us/literal-sync-install/stage`, never
   straight into `plugins/`.
2. It checks the package against `SHA256SUMS` when the Kindle has
   `sha256sum` or `openssl`. It always runs `gzip -t`, so a truncated paste or
   download is refused.
3. It checks that `literal.koplugin/main.lua` and `_meta.lua` are present.
   Then KOReader's own `luajit` compiles every Lua file, without running any
   of them.
4. It creates a backup in `/mnt/us/literal-sync-backups/<date>/`:
   - a copy of the installed plugin, compared byte by byte;
   - a copy of `koreader/settings/literal_sync*.lua` (session token, linked
     books, sync records, options);
   - an `INFO` file with the date and the old version.
5. It installs the new plugin:
   - copies it to `plugins/.literal-sync-new` (KOReader only loads folders
     ending in `.koplugin`) and checks it;
   - moves the old plugin aside, moves the new one into place, and checks it
     again;
   - if any step fails, puts the old plugin back.
6. It never writes the data files, and it warns if they changed while it was
   running.

Nothing is installed when any check fails. When the Kindle has no `base64`, the `.b64` package is decoded with `openssl` or, failing that, with KOReader's `luajit`.

## Restore

```sh
cd /mnt/us/literal-sync-install
sh literal-sync-kindle.sh restore
```

To pick a backup, list them with `sh literal-sync-kindle.sh backups`, then run
`sh literal-sync-kindle.sh restore 20261211-101500`.

- `--data` also brings back the data files from that backup. Keep KOReader in the library, with no book open, until you restart it. Otherwise an open book can save over them.
- Every restore first saves the current state as `<date>-before-restore`, so a
  restore can itself be undone.
- If that backup was taken before the plugin was installed, the restore
  removes the plugin.

Without the script:

```sh
B=$(ls -1 /mnt/us/literal-sync-backups | grep -v before-restore | sort | tail -n 1); echo "$B"
rm -rf /mnt/us/koreader/plugins/literal.koplugin && cp -r "/mnt/us/literal-sync-backups/$B/literal.koplugin" /mnt/us/koreader/plugins/
```

Restart KOReader after an install or a restore: *Exit → Restart KOReader*.

## Tests

`sh tools/kindle/test_installer.sh dist/literal.koplugin-X.Y.Z.tar.gz` runs the
installer under busybox ash against a fake `/mnt/us` (17 checks). It covers:

- install, backup, data files left unchanged, restore with and without `--data`;
- the `.b64` package decoded by `luajit`;
- refusal of a truncated paste, a checksum mismatch and a Lua syntax error;
- a fresh install with no previous plugin.

The paste method was also run end to end through a pseudo-terminal with
busybox ash.
