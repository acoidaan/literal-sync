#!/bin/sh
# Tests literal-sync-kindle.sh under busybox ash, on a fake /mnt/us.
# Needs: busybox, luajit, and the release files built by make_kindle_bundle.sh.
#
#   sh tools/kindle/test_installer.sh dist/literal.koplugin-X.Y.Z.tar.gz
set -u

here=$(cd "$(dirname "$0")" && pwd)
pkg=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
sums="$(dirname "$pkg")/SHA256SUMS"
script="$here/literal-sync-kindle.sh"
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
pass=0
fail=0

ok() { pass=$((pass + 1)); echo "ok   $*"; }
ko() { fail=$((fail + 1)); echo "FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else ko "$1"; fi; }

KO="$root/us/koreader"
export KOREADER_DIR="$KO" LITERAL_WORK="$root/us/install" LITERAL_BACKUPS="$root/us/backups"
lsk() { busybox ash "$script" "$@"; }

mkdir -p "$KO/plugins/literal.koplugin" "$KO/settings" "$LITERAL_WORK"
cp "$(command -v luajit)" "$KO/luajit"
printf 'local VERSION = "1.0.0"\nreturn {}\n' >"$KO/plugins/literal.koplugin/main.lua"
printf 'return {}\n' >"$KO/plugins/literal.koplugin/_meta.lua"
echo 'return {token="t"}' >"$KO/settings/literal_sync_auth.lua"
echo 'return {links={}}' >"$KO/settings/literal_sync_ledger.lua"
echo 'return {}' >"$KO/settings/settings.reader.lua"
snapshot=$(cat "$KO"/settings/*.lua | md5sum)
version() { sed -n 's/^local VERSION = "\([^"]*\)".*/\1/p' "$KO/plugins/literal.koplugin/main.lua"; }

cd "$LITERAL_WORK" || exit 1
cp "$pkg" "$sums" .
base=$(basename "$pkg")
new=$(gzip -dc "$pkg" | tar -xOf - literal.koplugin/main.lua | sed -n 's/^local VERSION = "\([^"]*\)".*/\1/p')

lsk install "$base" >log 2>&1
check "install .tar.gz" '[ "$(version)" = "$new" ]'
check "data files untouched" '[ "$(cat "$KO"/settings/*.lua | md5sum)" = "$snapshot" ]'
check "no staging dirs left in plugins/" '[ "$(ls -A "$KO/plugins")" = "literal.koplugin" ]'
first=$(ls "$LITERAL_BACKUPS" | sort | head -n 1)
check "backup holds the old plugin" 'grep -q 1.0.0 "$LITERAL_BACKUPS/$first/INFO"'
check "backup holds the data files" '[ -f "$LITERAL_BACKUPS/$first/settings/literal_sync_auth.lua" ]'

lsk restore "$first" >log 2>&1
check "restore puts the old plugin back" '[ "$(version)" = "1.0.0" ]'

# base64 package decoded by KOReader's luajit (no base64/openssl/sha256sum).
nob64="$root/nob64.sh"
sed 's/^has() {/has() {\n    case "$1" in base64|openssl|sha256sum) return 1;; esac/' "$script" >"$nob64"
base64 "$pkg" >"$base.b64"
busybox ash "$nob64" install "$base.b64" >log 2>&1
check "install .b64 with the luajit decoder" '[ "$(version)" = "$new" ]'

head -n 200 "$base.b64" >cut.tar.gz.b64
lsk install cut.tar.gz.b64 >log 2>&1
check "truncated paste is refused" '[ $? -ne 0 ] || grep -q "damaged or incomplete" log'
check "...and the plugin is unchanged" '[ "$(version)" = "$new" ]'

cp "$base" good.bak
printf 'Z' | dd of="$base" bs=1 seek=2000 conv=notrunc 2>/dev/null
lsk install "$base" >log 2>&1
check "SHA-256 mismatch is refused" 'grep -q "SHA-256 mismatch" log'
mv good.bak "$base"

mkdir bad && (cd bad && gzip -dc "$pkg" | tar -xf - && echo 'local x = = 1' >>literal.koplugin/main.lua && tar -czf ../bad.tar.gz literal.koplugin)
lsk install bad.tar.gz >log 2>&1
check "Lua syntax error is refused" 'grep -q "syntax error" log'
check "...and the plugin is unchanged" '[ "$(version)" = "$new" ]'

echo 'return {changed=true}' >"$KO/settings/literal_sync_ledger.lua"
lsk restore "$first" >log 2>&1
check "restore without --data keeps data" 'grep -q changed "$KO/settings/literal_sync_ledger.lua"'
lsk restore "$first" --data >log 2>&1
check "restore --data brings data back" 'grep -q links "$KO/settings/literal_sync_ledger.lua"'
check "restores are themselves backed up" '[ "$(ls "$LITERAL_BACKUPS" | grep -c before-restore)" -ge 2 ]'

rm -rf "$KO/plugins/literal.koplugin"
lsk install "$base" >log 2>&1
check "fresh install (no previous plugin)" '[ "$(version)" = "$new" ]'
lsk restore >log 2>&1
check "restoring that backup removes the plugin" '[ ! -d "$KO/plugins/literal.koplugin" ]'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
