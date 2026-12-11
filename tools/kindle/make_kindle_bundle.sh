#!/bin/sh
# Builds the Kindle install files from the plugin ZIP (run on a computer).
#
#   sh tools/kindle/make_kindle_bundle.sh dist/literal.koplugin-X.Y.Z.zip
#
# Writes into the ZIP's folder:
#   literal.koplugin-X.Y.Z.tar.gz        same files as the ZIP, for busybox tar
#   literal-sync-kindle.sh               installer / restore tool
#   SHA256SUMS                           checksums of the three files
#   literal-sync-X.Y.Z-kindle-paste.txt  one block to paste into an SSH shell:
#                                        writes the installer, the checksums
#                                        and the package (as base64) on the
#                                        Kindle, without a network download.
set -eu

zip="$1"
here=$(cd "$(dirname "$0")" && pwd)
out=$(cd "$(dirname "$zip")" && pwd)
base=$(basename "$zip" .zip)
version=${base#literal.koplugin-}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

unzip -q "$zip" -d "$tmp/x"
find "$tmp/x" -type d -exec chmod 755 {} +
find "$tmp/x" -type f -exec chmod 644 {} +
(cd "$tmp/x" && find literal.koplugin -print | LC_ALL=C sort >"$tmp/list")
tar -C "$tmp/x" --owner=0 --group=0 --numeric-owner --mtime='2026-01-01 00:00:00' \
    --no-recursion -T "$tmp/list" -cf "$tmp/pkg.tar"
gzip -9 -n -c "$tmp/pkg.tar" >"$out/$base.tar.gz"

cp "$here/literal-sync-kindle.sh" "$out/literal-sync-kindle.sh"
(cd "$out" && sha256sum "$base.tar.gz" "$base.zip" literal-sync-kindle.sh >SHA256SUMS)

paste="$out/literal-sync-$version-kindle-paste.txt"
# Not run by the interactive shell: on the Kindle, sed reads it from the
# terminal into paste.sh (stopping at LSK_END), and sh runs that file.
{
    echo "# Literal Sync $version: Kindle files. Paste all of it, down to LSK_END."
    echo "set -e"
    echo "mkdir -p /mnt/us/literal-sync-install"
    echo "cd /mnt/us/literal-sync-install"
    echo "rm -f $base.tar.gz $base.tar.gz.b64"
    echo "cat > literal-sync-kindle.sh <<'LSK_SCRIPT_EOF'"
    cat "$here/literal-sync-kindle.sh"
    echo "LSK_SCRIPT_EOF"
    echo "cat > SHA256SUMS <<'LSK_SUMS_EOF'"
    cat "$out/SHA256SUMS"
    echo "LSK_SUMS_EOF"
    echo "cat > $base.tar.gz.b64 <<'LSK_B64_EOF'"
    base64 -w 76 "$out/$base.tar.gz"
    echo "LSK_B64_EOF"
    echo "if command -v sha256sum >/dev/null 2>&1 || busybox sha256sum </dev/null >/dev/null 2>&1; then"
    echo "  s=\$(sha256sum literal-sync-kindle.sh 2>/dev/null || busybox sha256sum literal-sync-kindle.sh)"
    echo "  grep -q \"^\${s%% *}  literal-sync-kindle.sh\$\" SHA256SUMS || { echo 'ERROR: the installer arrived damaged: paste again.'; exit 1; }"
    echo "fi"
    echo "echo 'OK: files written to /mnt/us/literal-sync-install'"
    echo "LSK_END"
} >"$paste"

if grep -q "$(printf '\t')" "$paste"; then
    echo "error: the paste file contains tabs (they would trigger shell completion)" >&2
    exit 1
fi
ls -l "$out/$base.tar.gz" "$out/literal-sync-kindle.sh" "$out/SHA256SUMS" "$paste"
