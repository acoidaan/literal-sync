--[[--
Local sync state, stored in a LuaSettings file (literal_sync_ledger.lua).

    books      = { [book_key] = link }
    highlights = { [fingerprint] = { book, state, moment_id, adopted,
                                     attempts, last_error, updated } }
    reading    = { [book_key] = record }      (since schema 2, see literal.reading)
    schema     = 2

"Pending" is never stored: it is derived from the local highlights whose
fingerprint is not `synced`. See docs/02-architecture.md, section 3.

@module literal.ledger
]]

local Ledger = {
    SCHEMA = 2,
    SYNCED = "synced",
    IN_FLIGHT = "in_flight",
    FAILED = "failed",
}

function Ledger:new(o)
    o = o or {}
    assert(o.store, "store is mandatory")
    setmetatable(o, self)
    self.__index = self
    o.books = o.store:readSetting("books") or {}
    o.highlights = o.store:readSetting("highlights") or {}
    o.reading = o.store:readSetting("reading") or {}
    o.schema = o.store:readSetting("schema") or 1
    return o
end

--[[--
Upgrades the stored structure. Schema 1 (0.1.0–1.0.0) had `books` and
`highlights`; schema 2 adds `reading`. Nothing existing is changed or
removed. `backup()` is called once before the first write, so the previous
file can be restored by hand.
@treturn bool true when a migration ran
]]
function Ledger:migrate(backup)
    if self.schema >= Ledger.SCHEMA then
        return false
    end
    if backup then
        backup()
    end
    self.schema = Ledger.SCHEMA
    self:flush()
    return true
end

function Ledger:flush()
    self.store:saveSetting("books", self.books)
    self.store:saveSetting("highlights", self.highlights)
    self.store:saveSetting("reading", self.reading)
    self.store:saveSetting("schema", self.schema)
    self.store:flush()
end

function Ledger:getReading(book_key)
    return self.reading[book_key]
end

function Ledger:setReading(book_key, record)
    self.reading[book_key] = record
end

--- Reading records as a list `{ key, record }`.
function Ledger:readingRecords()
    local list = {}
    for key, record in pairs(self.reading) do
        table.insert(list, { key = key, record = record })
    end
    table.sort(list, function(a, b) return a.key < b.key end)
    return list
end

function Ledger:getLink(book_key)
    return self.books[book_key]
end

function Ledger:setLink(book_key, link)
    self.books[book_key] = link
end

function Ledger:removeLink(book_key)
    self.books[book_key] = nil
end

--- Links sorted by local title.
function Ledger:links()
    local list = {}
    for key, link in pairs(self.books) do
        table.insert(list, { key = key, link = link })
    end
    table.sort(list, function(a, b)
        return (a.link.local_title or a.link.title or "")
            < (b.link.local_title or b.link.title or "")
    end)
    return list
end

function Ledger:getHighlight(fingerprint)
    return self.highlights[fingerprint]
end

function Ledger:setHighlight(fingerprint, record)
    self.highlights[fingerprint] = record
end

function Ledger:isSynced(fingerprint)
    local record = self.highlights[fingerprint]
    return record ~= nil and record.state == Ledger.SYNCED
end

--- Items (from Annotations.extract) that are not synced yet.
function Ledger:pendingOf(items)
    local pending = {}
    for _, item in ipairs(items) do
        if not self:isSynced(item.fingerprint) then
            table.insert(pending, item)
        end
    end
    return pending
end

return Ledger
