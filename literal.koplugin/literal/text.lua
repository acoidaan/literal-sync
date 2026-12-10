--[[--
Text helpers. Pure Lua, UTF-8 aware where it matters.

- `normalize` is used ONLY to compare highlights (deduplication); the text
  sent to Literal is never modified by it.
- `fold`/`tokens` are used to rank search results.

@module literal.text
]]

local Text = {}

function Text.trim(s)
    if type(s) ~= "string" then
        return nil
    end
    return (s:match("^%s*(.-)%s*$"))
end

--- Trimmed string, or nil when empty or not a string.
function Text.nonEmpty(s)
    local t = Text.trim(s)
    if t == nil or t == "" then
        return nil
    end
    return t
end

--- Canonical form of a quote for equality checks.
function Text.normalize(s)
    if type(s) ~= "string" then
        return ""
    end
    s = s:gsub("\194\173", "")                -- soft hyphen
    s = s:gsub("\194\160", " ")               -- no-break space
    s = s:gsub("\226\128[\168\169]", " ")     -- line/paragraph separator
    s = s:gsub("%s+", " ")
    return Text.trim(s)
end

-- Quote marks and ellipsis that often surround or end a selection.
local EDGE_MARKS = {
    "\194\171", "\194\187",                 -- « »
    "\226\128\156", "\226\128\157",         -- “ ”
    "\226\128\152", "\226\128\153",         -- ‘ ’
    "\226\128\158", "\226\128\166",         -- „ …
    "\226\128\185", "\226\128\186",         -- ‹ ›
}

--[[--
Key used to decide whether two highlights are the same quote: normalized,
then without punctuation or quote marks at either end. A selection often
picks up a trailing comma or misses a closing quote; that must not create a
duplicate on Literal. Inner text is never touched.
]]
function Text.comparable(s)
    s = Text.normalize(s)
    local changed = true
    while changed and s ~= "" do
        changed = false
        local stripped = s:gsub("^[%p%s]+", ""):gsub("[%p%s]+$", "")
        if stripped ~= s then
            s, changed = stripped, true
        end
        for _, mark in ipairs(EDGE_MARKS) do
            if s:sub(1, #mark) == mark then
                s, changed = s:sub(#mark + 1), true
            end
            if #s >= #mark and s:sub(-#mark) == mark then
                s, changed = s:sub(1, -#mark - 1), true
            end
        end
    end
    return s
end

-- UTF-8 Latin letters with diacritics → ASCII, for search ranking only.
local FOLD = {
    ["á"] = "a", ["à"] = "a", ["ä"] = "a", ["â"] = "a", ["ã"] = "a", ["å"] = "a",
    ["Á"] = "a", ["À"] = "a", ["Ä"] = "a", ["Â"] = "a", ["Ã"] = "a", ["Å"] = "a",
    ["é"] = "e", ["è"] = "e", ["ë"] = "e", ["ê"] = "e",
    ["É"] = "e", ["È"] = "e", ["Ë"] = "e", ["Ê"] = "e",
    ["í"] = "i", ["ì"] = "i", ["ï"] = "i", ["î"] = "i",
    ["Í"] = "i", ["Ì"] = "i", ["Ï"] = "i", ["Î"] = "i",
    ["ó"] = "o", ["ò"] = "o", ["ö"] = "o", ["ô"] = "o", ["õ"] = "o", ["ø"] = "o",
    ["Ó"] = "o", ["Ò"] = "o", ["Ö"] = "o", ["Ô"] = "o", ["Õ"] = "o", ["Ø"] = "o",
    ["ú"] = "u", ["ù"] = "u", ["ü"] = "u", ["û"] = "u",
    ["Ú"] = "u", ["Ù"] = "u", ["Ü"] = "u", ["Û"] = "u",
    ["ñ"] = "n", ["Ñ"] = "n", ["ç"] = "c", ["Ç"] = "c",
}

--- Lowercase ASCII-ish form: accents removed, punctuation → spaces.
function Text.fold(s)
    if type(s) ~= "string" then
        return ""
    end
    s = s:gsub("[\195][\128-\191]", function(ch) return FOLD[ch] or " " end)
    s = s:lower():gsub("[^%w]+", " ")
    return Text.trim(s)
end

-- Words too common to help matching titles.
local STOP_WORDS = {
    ["a"] = true, ["an"] = true, ["the"] = true, ["of"] = true, ["and"] = true,
    ["el"] = true, ["la"] = true, ["los"] = true, ["las"] = true,
    ["un"] = true, ["una"] = true, ["de"] = true, ["del"] = true,
    ["y"] = true, ["en"] = true, ["para"] = true,
}

--- Set of meaningful words: `{ word = true }` and its size.
function Text.tokens(s)
    local set, n = {}, 0
    for word in Text.fold(s):gmatch("%S+") do
        if not STOP_WORDS[word] and not set[word] then
            set[word] = true
            n = n + 1
        end
    end
    return set, n
end

return Text
