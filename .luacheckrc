-- Based on KOReader's own .luacheckrc (v2026.07.1).
std = "luajit"
unused_args = false
self = false
max_line_length = false

read_globals = {
    "G_reader_settings",
    "G_defaults",
}

ignore = {
    "211/__*", -- unused local variable
    "213/__",  -- unused loop variable
    "231/__",  -- set but never accessed
    "4.1/__",  -- shadowing an ignored variable
    "423/__",  -- shadowing an ignored loop variable
}

-- luacheck does not report shadowing of `_` (gettext in KOReader code):
-- tools/lint.sh has a dedicated rule for that.

files["spec"] = { std = "+busted" }
