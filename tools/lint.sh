#!/bin/sh
# Static checks for literal.koplugin. Run from the repository root.
set -u
status=0

luacheck --no-color literal.koplugin spec || status=1

# In files that use gettext, `_` must never be rebound (it would crash the
# UI on the Kindle). luacheck ignores `_`, so check it here.
for f in $(grep -l 'require("gettext")' literal.koplugin/*.lua literal.koplugin/literal/*.lua); do
    if grep -nE '(for|local)[[:space:]]+_[[:space:]]*[,=]|function[[:space:]]*[[:alnum:]_.:]*\([[:space:]]*_[[:space:]]*[,)]' "$f" \
        | grep -v 'local _ = require("gettext")'; then
        echo "error: $f rebinds '_' (gettext). Use '__' instead." >&2
        status=1
    fi
done

for f in literal.koplugin/*.lua literal.koplugin/literal/*.lua; do
    luajit -bl "$f" > /dev/null || status=1
done

[ "$status" -eq 0 ] && echo "lint: OK"
exit "$status"
