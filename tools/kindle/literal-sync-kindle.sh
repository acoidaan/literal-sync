#!/bin/sh
# Literal Sync for KOReader: installer, updater and restore tool for Kindle.
#
# Runs in the Kindle's own shell (busybox ash) over SSH. Everything it
# writes lives under /mnt/us: the root file system is never touched.
#
#   sh literal-sync-kindle.sh check
#   sh literal-sync-kindle.sh fetch URL [URL...]
#   sh literal-sync-kindle.sh install PACKAGE
#   sh literal-sync-kindle.sh backups
#   sh literal-sync-kindle.sh restore [BACKUP] [--data]
#   sh literal-sync-kindle.sh log [LINES]
#
# PACKAGE is literal.koplugin-X.Y.Z.tar.gz, .zip, or either of them encoded
# as .b64 text. If a SHA256SUMS file sits next to it, it is checked.
#
# The plugin's data in koreader/settings (session, linked books, sync
# records, options) is only read, to back it up. install never writes it;
# restore writes it back only when asked with --data.

KO="${KOREADER_DIR:-/mnt/us/koreader}"
WORK="${LITERAL_WORK:-/mnt/us/literal-sync-install}"
BACKUPS="${LITERAL_BACKUPS:-/mnt/us/literal-sync-backups}"
NAME="literal.koplugin"
DEST="$KO/plugins/$NAME"
# Staging names inside plugins/ must not end in .koplugin, or KOReader
# would load them as plugins.
NEW="$KO/plugins/.literal-sync-new"
OLD="$KO/plugins/.literal-sync-old"

say() { echo "$*"; }
warn() { echo "WARNING: $*" >&2; }
die() { echo "ERROR: $*" >&2; exit 1; }

# A tool is usable if it is on PATH or is a busybox applet.
has() {
    command -v "$1" >/dev/null 2>&1 && return 0
    command -v busybox >/dev/null 2>&1 || return 1
    busybox --list 2>/dev/null | grep -qx "$1"
}

run() {
    tool="$1"
    shift
    if command -v "$tool" >/dev/null 2>&1; then
        "$tool" "$@"
    else
        busybox "$tool" "$@"
    fi
}

need() {
    for tool in "$@"; do
        has "$tool" || die "'$tool' is not available on this device."
    done
}

version_of() {
    if [ -f "$1/main.lua" ]; then
        v=$(sed -n 's/^local VERSION = "\([^"]*\)".*/\1/p' "$1/main.lua" | head -n 1)
        [ -n "$v" ] && { echo "$v"; return; }
        echo "unknown"
    else
        echo "none"
    fi
}

luajit_ok() {
    [ -x "$KO/luajit" ] && "$KO/luajit" -e "os.exit(0)" >/dev/null 2>&1
}

sha256_of() {
    if has sha256sum; then
        run sha256sum "$1" | sed 's/ .*//'
    elif has openssl; then
        openssl dgst -sha256 "$1" | sed 's/.*= *//'
    fi
}

# Checks FILE against a SHA256SUMS file in the same folder, if there is one.
verify_sum() {
    file="$1"
    sums="$(dirname "$file")/SHA256SUMS"
    base=$(basename "$file")
    [ -f "$sums" ] || return 0
    expected=$(sed -n "s/^\([0-9a-f]\{64\}\)  *\*\{0,1\}$base\$/\1/p" "$sums" | head -n 1)
    [ -n "$expected" ] || return 0
    actual=$(sha256_of "$file")
    if [ -z "$actual" ]; then
        warn "no SHA-256 tool; the archive's own integrity check is used instead."
        return 0
    fi
    [ "$actual" = "$expected" ] || die "$base is damaged or incomplete (SHA-256 mismatch). Copy or download it again."
    say "SHA-256 OK: $base"
}

# Decodes base64 text IN into OUT, with whatever this device has.
decode_b64() {
    in="$1"
    out="$2"
    rm -f "$out"
    if has base64 && run base64 -d "$in" >"$out" 2>/dev/null && [ -s "$out" ]; then
        return 0
    fi
    if has openssl && openssl base64 -d -in "$in" -out "$out" 2>/dev/null && [ -s "$out" ]; then
        return 0
    fi
    if luajit_ok; then
        lua="$WORK/.b64decode.lua"
        cat >"$lua" <<'LUA_EOF'
local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local map = {}
for i = 1, 64 do map[chars:byte(i)] = i - 1 end
local src = assert(io.open(arg[1], "rb")):read("*a")
local out, acc, bits = {}, 0, 0
for i = 1, #src do
    local v = map[src:byte(i)]
    if v then
        acc = acc * 64 + v
        bits = bits + 6
        if bits >= 8 then
            bits = bits - 8
            local b = math.floor(acc / 2 ^ bits)
            out[#out + 1] = string.char(b)
            acc = acc - b * 2 ^ bits
        end
    end
end
local f = assert(io.open(arg[2], "wb"))
f:write(table.concat(out))
f:close()
LUA_EOF
        "$KO/luajit" "$lua" "$in" "$out" && [ -s "$out" ] && { rm -f "$lua"; return 0; }
        rm -f "$lua"
    fi
    die "could not decode $in (no base64, openssl or KOReader luajit)."
}

# Unpacks PACKAGE into DIR, which must end up holding literal.koplugin/.
unpack() {
    pkg="$1"
    dir="$2"
    rm -rf "$dir"
    mkdir -p "$dir" || die "cannot create $dir"
    case "$pkg" in
        *.b64)
            decoded="$WORK/$(basename "$pkg" .b64)"
            say "Decoding $(basename "$pkg")..."
            decode_b64 "$pkg" "$decoded"
            verify_sum "$decoded"
            unpack "$decoded" "$dir"
            return
            ;;
        *.tar.gz|*.tgz)
            need gzip tar
            run gzip -t "$pkg" 2>/dev/null || die "$(basename "$pkg") is damaged or incomplete. Copy or download it again."
            run gzip -dc "$pkg" | (cd "$dir" && run tar -xf -) || die "could not unpack $(basename "$pkg")"
            ;;
        *.zip)
            if has unzip; then
                run unzip -q -o "$pkg" -d "$dir" || die "could not unpack $(basename "$pkg")"
            else
                die "'unzip' is not available here: use the .tar.gz package instead."
            fi
            ;;
        *)
            die "unknown package type: $pkg (expected .tar.gz, .zip or .b64)"
            ;;
    esac
    [ -f "$dir/$NAME/main.lua" ] && [ -f "$dir/$NAME/_meta.lua" ] \
        || die "$(basename "$pkg") does not contain $NAME/main.lua and _meta.lua"
}

# Compiles every Lua file with KOReader's own LuaJIT (nothing is run).
lua_check() {
    if ! luajit_ok; then
        say "Syntax check skipped (KOReader luajit not usable from the shell)."
        return 0
    fi
    list="$WORK/.lua-files"
    find "$1" -type f -name '*.lua' >"$list"
    count=0
    while read -r f; do
        "$KO/luajit" -e "assert(loadfile([[$f]]))" || die "syntax error in $f"
        count=$((count + 1))
    done <"$list"
    rm -f "$list"
    say "Syntax check OK: $count Lua files."
}

# True when every file under A exists in B with the same bytes, and B has no
# extra files.
same_tree() {
    a="$1"
    b="$2"
    la="$WORK/.tree-a"
    lb="$WORK/.tree-b"
    (cd "$a" && find . -type f | sort) >"$la" || return 1
    (cd "$b" && find . -type f | sort) >"$lb" || return 1
    if ! run cmp -s "$la" "$lb"; then
        rm -f "$la" "$lb"
        return 1
    fi
    while read -r f; do
        run cmp -s "$a/$f" "$b/$f" || { rm -f "$la" "$lb"; return 1; }
    done <"$la"
    rm -f "$la" "$lb"
    return 0
}

copy_tree() {
    rm -rf "$2"
    cp -r "$1" "$2" || return 1
    same_tree "$1" "$2"
}

# Puts a copy of the plugin and of its data files in a new backup folder,
# and prints the folder's path.
make_backup() {
    label="$1"
    stamp=$(date +%Y%m%d-%H%M%S)
    bk="$BACKUPS/$stamp$label"
    n=1
    while [ -e "$bk" ]; do
        bk="$BACKUPS/$stamp$label-$n"
        n=$((n + 1))
    done
    mkdir -p "$bk/settings" || die "cannot create $bk"
    if [ -d "$DEST" ]; then
        copy_tree "$DEST" "$bk/$NAME" || die "backup of the plugin failed; nothing was changed."
    else
        : >"$bk/NO_PLUGIN"
    fi
    for f in "$KO"/settings/literal_sync*.lua; do
        [ -f "$f" ] || continue
        cp "$f" "$bk/settings/" && run cmp -s "$f" "$bk/settings/$(basename "$f")" \
            || die "backup of $(basename "$f") failed; nothing was changed."
    done
    {
        echo "date=$(date '+%Y-%m-%d %H:%M:%S')"
        echo "plugin_version=$(version_of "$DEST")"
        echo "reason=${label#-}"
    } >"$bk/INFO"
    echo "$bk"
}

# Replaces the installed plugin with the tree at SRC. If any step fails, the
# previous plugin is put back.
swap_in() {
    src="$1"
    rm -rf "$NEW" "$OLD"
    copy_tree "$src" "$NEW" || { rm -rf "$NEW"; die "copy to plugins/ failed; the installed plugin was not changed."; }
    if [ -d "$DEST" ]; then
        mv "$DEST" "$OLD" || { rm -rf "$NEW"; die "could not move the old plugin aside; it was not changed."; }
    fi
    if ! mv "$NEW" "$DEST"; then
        [ -d "$OLD" ] && mv "$OLD" "$DEST"
        rm -rf "$NEW"
        die "could not put the new plugin in place; the old one was restored."
    fi
    if ! same_tree "$src" "$DEST"; then
        rm -rf "$DEST"
        [ -d "$OLD" ] && mv "$OLD" "$DEST"
        die "the installed copy does not match the package; the old plugin was restored."
    fi
    rm -rf "$OLD"
}

# Copies the plugin's data files to DIR, to prove later they were not changed.
snapshot_settings() {
    rm -rf "$1"
    mkdir -p "$1"
    for f in "$KO"/settings/literal_sync*.lua; do
        [ -f "$f" ] && cp "$f" "$1/"
    done
}

same_settings() {
    for f in "$1"/*.lua; do
        [ -f "$f" ] || continue
        run cmp -s "$f" "$KO/settings/$(basename "$f")" || return 1
    done
    return 0
}

require_koreader() {
    [ -d "$KO/plugins" ] || die "$KO/plugins not found. Set KOREADER_DIR if KOReader is elsewhere."
    [ -d "$KO/settings" ] || mkdir -p "$KO/settings"
    mkdir -p "$WORK" "$BACKUPS" || die "cannot write to /mnt/us"
}

cmd_check() {
    say "Literal Sync: device check"
    say "KOReader folder: $KO"
    [ -d "$KO/plugins" ] && say "  plugins/  OK" || say "  plugins/  MISSING"
    [ -d "$KO/settings" ] && say "  settings/ OK" || say "  settings/ MISSING"
    say "Installed plugin: $(version_of "$DEST")"
    for f in "$KO"/settings/literal_sync*.lua; do
        [ -f "$f" ] && say "  data file: $(basename "$f")"
    done
    say "Tools:"
    for tool in sh cp mv rm mkdir find sort cmp sed grep date gzip tar unzip base64 sha256sum openssl curl wget; do
        if has "$tool"; then
            say "  OK  $tool"
        else
            say "  --  $tool"
        fi
    done
    if luajit_ok; then
        say "  OK  KOReader luajit"
    else
        say "  --  KOReader luajit"
    fi
    say "Needed: cp mv rm mkdir find sort cmp sed date, plus gzip+tar (or unzip for .zip)."
    say "To download from the Kindle: curl or wget. To paste a package: base64, openssl or luajit."
    say "Free space on /mnt/us:"
    df -h /mnt/us 2>/dev/null | tail -n 1
}

cmd_fetch() {
    [ $# -ge 1 ] || die "usage: fetch URL [URL...]"
    mkdir -p "$WORK" || die "cannot create $WORK"
    for url in "$@"; do
        out="$WORK/$(basename "$url")"
        say "Downloading $(basename "$url")..."
        rm -f "$out.part"
        if has curl; then
            curl -fL --retry 2 --connect-timeout 20 -o "$out.part" "$url" || { rm -f "$out.part"; die "download failed: $url"; }
        elif has wget; then
            run wget -q -O "$out.part" "$url" || { rm -f "$out.part"; die "download failed: $url"; }
        else
            die "neither curl nor wget is available."
        fi
        [ -s "$out.part" ] || { rm -f "$out.part"; die "empty download: $url"; }
        mv "$out.part" "$out"
        say "Saved: $out"
    done
}

cmd_install() {
    [ $# -eq 1 ] || die "usage: install PACKAGE"
    pkg="$1"
    [ -f "$pkg" ] || die "file not found: $pkg"
    case "$pkg" in /*) ;; *) pkg="$(pwd)/$pkg" ;; esac
    need cp mv rm mkdir find sort cmp sed date
    require_koreader

    case "$pkg" in *.b64) ;; *) verify_sum "$pkg" ;; esac
    stage="$WORK/stage"
    unpack "$pkg" "$stage"
    new_version=$(version_of "$stage/$NAME")
    old_version=$(version_of "$DEST")
    lua_check "$stage/$NAME"

    snapshot_settings "$WORK/.settings-before"
    bk=$(make_backup "") || exit 1
    say "Backup: $bk"

    swap_in "$stage/$NAME"
    same_settings "$WORK/.settings-before" || warn "the plugin's data files changed during the install (KOReader was probably saving). Nothing was overwritten by this script."
    rm -rf "$stage" "$WORK/.settings-before"

    say ""
    say "Installed $NAME $new_version (was: $old_version)."
    say "Your session, linked books, sync records and options were not touched."
    say "Now restart KOReader: top menu > Exit > Restart KOReader."
    say "If anything goes wrong: sh $0 restore"
}

latest_backup() {
    ls -1 "$BACKUPS" 2>/dev/null | grep -v -- '-before-restore' | sort | tail -n 1
}

cmd_backups() {
    [ -d "$BACKUPS" ] || { say "No backups yet."; return 0; }
    for d in $(ls -1 "$BACKUPS" | sort); do
        info="$BACKUPS/$d/INFO"
        v=$(sed -n 's/^plugin_version=//p' "$info" 2>/dev/null)
        files=$(ls -1 "$BACKUPS/$d/settings" 2>/dev/null | wc -l)
        say "$d  plugin=$v  data_files=$files"
    done
}

cmd_restore() {
    name=""
    data=0
    for a in "$@"; do
        case "$a" in
            --data) data=1 ;;
            *) name="$a" ;;
        esac
    done
    need cp mv rm mkdir find sort cmp sed date
    require_koreader
    [ -n "$name" ] || name=$(latest_backup)
    [ -n "$name" ] || die "no backups in $BACKUPS"
    bk="$BACKUPS/$(basename "$name")"
    [ -d "$bk" ] || die "backup not found: $bk"
    say "Restoring from $bk"

    safety=$(make_backup "-before-restore") || exit 1
    say "Current state saved first in: $safety"

    if [ -d "$bk/$NAME" ]; then
        swap_in "$bk/$NAME"
        say "Plugin restored: $(version_of "$DEST")"
    elif [ -f "$bk/NO_PLUGIN" ]; then
        rm -rf "$DEST"
        say "That backup had no plugin installed: the plugin was removed (a copy is in $safety)."
    fi

    if [ "$data" -eq 1 ]; then
        say "Restoring data: keep KOReader in the library (no book open) until you restart it."
        for f in "$bk"/settings/literal_sync*.lua; do
            [ -f "$f" ] || continue
            cp "$f" "$KO/settings/" || die "could not restore $(basename "$f")"
            say "Data restored: $(basename "$f")"
        done
    else
        say "Data files were left as they are (add --data to restore them too)."
    fi
    say "Now restart KOReader: top menu > Exit > Restart KOReader."
}

# The plugin's lines from KOReader's log: what Literal answered when a sync
# failed (operation, error kind, HTTP status, message). The plugin never
# logs passwords, tokens or request bodies.
cmd_log() {
    lines="${1:-40}"
    log="$KO/crash.log"
    [ -f "$log" ] || die "$log not found (KOReader writes it while running)."
    say "Installed plugin: $(version_of "$DEST")"
    say "Last $lines Literal Sync lines of $log:"
    grep -a 'literal' "$log" | tail -n "$lines"
}

case "$1" in
    check) cmd_check ;;
    log) shift; cmd_log "$@" ;;
    fetch) shift; cmd_fetch "$@" ;;
    install) shift; cmd_install "$@" ;;
    backups) cmd_backups ;;
    restore) shift; cmd_restore "$@" ;;
    *)
        say "usage: sh $0 check | fetch URL... | install PACKAGE | backups | restore [BACKUP] [--data] | log [LINES]"
        exit 2
        ;;
esac
