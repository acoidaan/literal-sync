--[[--
Reads highlights from KOReader annotations without modifying them.

Input is either the live `ui.annotation.annotations` list of the open book or
a sidecar (`DocSettings`) of another book. Output items:

    {
        fingerprint = "…",   -- stable identity (see `fingerprint`)
        quote = "…",         -- highlighted text, trimmed, otherwise untouched
        note = "…" | nil,    -- personal note, trimmed
        page = 377 | "xii" | nil,
        datetime = "2026-12-10 10:59:09",
        chapter = "…" | nil,
    }

@module literal.annotations
]]

local Text = require("literal/text")

local Annotations = {}

local function serializePosition(pos)
    if type(pos) == "table" then
        -- PDF: { page = n, x = n, y = n, … }
        return string.format("%s:%s:%s", tostring(pos.page),
                             tostring(pos.x), tostring(pos.y))
    end
    return tostring(pos)
end

--[[--
Stable identity of a highlight: creation time + start + end position.
KOReader never changes `datetime` (readerannotation.lua), and editing the
text or note does not change the identity.

@tparam table item raw annotation
@tparam function hash e.g. `require("ffi/sha2").md5`
]]
function Annotations.fingerprint(item, hash)
    local key
    if item.datetime then
        key = table.concat({
            item.datetime,
            serializePosition(item.pos0),
            serializePosition(item.pos1),
        }, "|")
    else
        -- Very old highlights without a timestamp: fall back to content.
        key = "text|" .. Text.normalize(item.text) .. "|"
            .. serializePosition(item.pos0)
    end
    return hash(key)
end

--- True for text highlights (not page bookmarks, not image highlights).
function Annotations.isTextHighlight(item)
    return type(item) == "table" and item.drawer ~= nil
        and Text.nonEmpty(item.text) ~= nil
end

--- Converts raw annotations into highlight items, keeping their order.
-- @tparam table annotations raw list
-- @tparam function hash
function Annotations.extract(annotations, hash)
    local items = {}
    for _, item in ipairs(annotations or {}) do
        if Annotations.isTextHighlight(item) then
            table.insert(items, {
                fingerprint = Annotations.fingerprint(item, hash),
                quote = Text.trim(item.text),
                note = Text.nonEmpty(item.note),
                page = item.pageref or item.pageno,
                datetime = item.datetime,
                chapter = item.chapter,
            })
        end
    end
    return items
end

--[[--
Converts the legacy sidecar format (`highlight` + `bookmarks`, KOReader before
2024) into the annotation shape. Notes are not recovered from this format.
]]
function Annotations.fromLegacy(highlights)
    local list = {}
    local pages = {}
    for page in pairs(highlights or {}) do
        table.insert(pages, page)
    end
    table.sort(pages, function(a, b)
        return (tonumber(a) or 0) < (tonumber(b) or 0)
    end)
    for _, page in ipairs(pages) do
        for _, hl in ipairs(highlights[page]) do
            table.insert(list, {
                datetime = hl.datetime,
                text = hl.text,
                pos0 = hl.pos0,
                pos1 = hl.pos1,
                drawer = hl.drawer,
                chapter = hl.chapter,
                pageno = tonumber(page),
            })
        end
    end
    return list
end

--- Raw annotations stored in a sidecar (current or legacy format).
-- @tparam table doc_settings object with `readSetting`
function Annotations.fromSidecar(doc_settings)
    local annotations = doc_settings:readSetting("annotations")
    if annotations then
        return annotations
    end
    return Annotations.fromLegacy(doc_settings:readSetting("highlight"))
end

--[[--
Removes repeated quotes inside one book (same `Text.comparable` key), keeping the
first. Returns the unique items and a map `duplicate_fingerprint → kept_item`.
]]
function Annotations.uniqueByQuote(items)
    local unique, duplicates, seen = {}, {}, {}
    for _, item in ipairs(items) do
        local key = Text.comparable(item.quote)
        if seen[key] then
            duplicates[item.fingerprint] = seen[key]
        else
            seen[key] = item
            table.insert(unique, item)
        end
    end
    return unique, duplicates
end

--[[--
Book description from a sidecar: identity key, title, authors, identifiers.

@tparam table doc_settings
@tparam string file path of the book
]]
function Annotations.bookInfo(doc_settings, file)
    local props = doc_settings:readSetting("doc_props") or {}
    local stem = (file or ""):match("([^/]+)$") or ""
    stem = stem:gsub("%.[^.]+$", "")
    local stem_title, stem_author = stem:match("^(.-)%s+%-%s+(.+)$")

    local authors = {}
    if type(props.authors) == "string" then
        for name in props.authors:gmatch("[^\n]+") do
            local trimmed = Text.nonEmpty(name)
            if trimmed then
                table.insert(authors, trimmed)
            end
        end
    end
    if #authors == 0 and stem_author then
        authors = { stem_author }
    end

    local md5 = doc_settings:readSetting("partial_md5_checksum")
    return {
        key = md5 or ("file:" .. tostring(file)),
        file = file,
        title = Text.nonEmpty(props.title) or stem_title or stem,
        authors = authors,
        identifiers = props.identifiers,
    }
end

return Annotations
