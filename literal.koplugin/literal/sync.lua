--[[--
Synchronisation engine. No UI: everything is injected, so it can be tested.

Guarantees (docs/02-architecture.md, sections 4 and 6):
- A highlight is marked `synced` only after Literal returns the moment id.
- Before uploading anything for a book, Literal's moments for that book are
  read once; local highlights already there are adopted, not re-uploaded.
- A `createMoment` without a valid answer is never retried in the same run:
  the highlight stays `in_flight` and is reconciled against Literal next time.
- The ledger is flushed after every state change.
- Local annotations are only read, never written.

@module literal.sync
]]

local Annotations = require("literal/annotations")
local Api = require("literal/api")
local Ledger = require("literal/ledger")
local Text = require("literal/text")

local Sync = {
    MAX_ATTEMPTS = 5,              -- failed uploads retried on later syncs
    READ_RETRY_DELAYS = { 2, 4 },  -- seconds, for read requests only

    STOP_AUTH = "auth",
    STOP_CONNECTION = "connection",
    STOP_RATE_LIMIT = "rate_limit",
    STOP_CANCELLED = "cancelled",
}

--[[--
@tparam table o
  - api, ledger
  - handle: Literal handle of the signed-in user
  - export_notes: bool (default false)
  - now: function → epoch seconds
  - sleep: function(seconds)
  - progress: function(text) → false to cancel (optional)
]]
function Sync:new(o)
    o = o or {}
    assert(o.api and o.ledger and o.handle, "api, ledger and handle are mandatory")
    setmetatable(o, self)
    self.__index = self
    o.now = o.now or os.time
    o.sleep = o.sleep or function() end
    o.progress = o.progress or function() return true end
    return o
end

local function stopFor(err)
    if err.kind == Api.ERR_AUTH then
        return Sync.STOP_AUTH
    elseif err.kind == Api.ERR_RATE_LIMIT then
        return Sync.STOP_RATE_LIMIT
    end
    return Sync.STOP_CONNECTION
end

local function pageWhere(item)
    if item.page == nil then
        return nil
    end
    return "p. " .. tostring(item.page)
end

-- Reads Literal's moments for a book, retrying network-type failures.
function Sync:_readRemote(book_id)
    local attempt = 0
    while true do
        local moments, err = self.api:momentsForBook(book_id, self.handle)
        if moments then
            return moments
        end
        attempt = attempt + 1
        local delay = Sync.READ_RETRY_DELAYS[attempt]
        if not Api.isAmbiguous(err) or not delay then
            return nil, err
        end
        self.sleep(delay)
    end
end

function Sync:_record(fingerprint, fields)
    local record = self.ledger:getHighlight(fingerprint) or {}
    for k, v in pairs(fields) do
        record[k] = v
    end
    record.updated = self.now()
    self.ledger:setHighlight(fingerprint, record)
    self.ledger:flush()
end

function Sync:_markSynced(item, book_key, moment_id, adopted)
    self:_record(item.fingerprint, {
        book = book_key,
        state = Ledger.SYNCED,
        moment_id = moment_id,
        adopted = adopted or nil,
        last_error = false,
    })
end

-- Candidates still worth trying: not synced, not exhausted.
function Sync:_candidates(unique)
    local list = {}
    for __, item in ipairs(unique) do
        local record = self.ledger:getHighlight(item.fingerprint)
        local exhausted = record and record.state == Ledger.FAILED
            and (record.attempts or 0) >= Sync.MAX_ATTEMPTS
        if not self.ledger:isSynced(item.fingerprint) and not exhausted then
            table.insert(list, item)
        end
    end
    return list
end

-- Duplicates inside a book follow the state of the kept highlight.
function Sync:_settleDuplicates(duplicates, book_key)
    for fingerprint, kept in pairs(duplicates) do
        local kept_record = self.ledger:getHighlight(kept.fingerprint)
        if kept_record and kept_record.state == Ledger.SYNCED
                and not self.ledger:isSynced(fingerprint) then
            self:_record(fingerprint, {
                book = book_key,
                state = Ledger.SYNCED,
                moment_id = kept_record.moment_id,
                adopted = true,
                duplicate_of = kept.fingerprint,
            })
        end
    end
end

--[[--
Synchronises one linked book.

@treturn string|nil stop reason (Sync.STOP_*), nil to continue
@treturn table|nil api error behind the stop
]]
function Sync:syncBook(book, uploaded)
    local key = book.info.key
    local unique, duplicates = Annotations.uniqueByQuote(book.items)
    local candidates = self:_candidates(unique)
    if #candidates == 0 then
        self:_settleDuplicates(duplicates, key)
        return nil
    end

    if self.progress(book.info.title) == false then
        return Sync.STOP_CANCELLED
    end
    local moments, err = self:_readRemote(book.link.literal_id)
    if not moments then
        if err.kind == Api.ERR_GRAPHQL or err.kind == Api.ERR_HTTP then
            -- Literal refused to list this book's moments: its highlights
            -- stay pending, the other books go on.
            return nil, err
        end
        return stopFor(err), err
    end
    local last_err
    local remote = {}
    for __, moment in ipairs(moments) do
        if type(moment.quote) == "string" and moment.id then
            remote[Text.comparable(moment.quote)] = remote[Text.comparable(moment.quote)]
                or moment.id
        end
    end

    local to_upload = {}
    for __, item in ipairs(candidates) do
        local moment_id = remote[Text.comparable(item.quote)]
        if moment_id then
            -- Already on Literal: uploaded before the plugin, by an earlier
            -- interrupted request (in_flight), or by hand.
            self:_markSynced(item, key, moment_id, true)
        else
            table.insert(to_upload, item)
        end
    end

    for i, item in ipairs(to_upload) do
        if self.progress(book.info.title, i, #to_upload) == false then
            self:_settleDuplicates(duplicates, key)
            return Sync.STOP_CANCELLED
        end
        local previous = self.ledger:getHighlight(item.fingerprint)
        local attempts = (previous and previous.attempts or 0) + 1
        self:_record(item.fingerprint, {
            book = key,
            state = Ledger.IN_FLIGHT,
            attempts = attempts,
        })

        local moment, create_err = self.api:createMoment{
            book_id = book.link.literal_id,
            quote = item.quote,
            note = self.export_notes and item.note or nil,
            where = pageWhere(item),
        }
        if moment then
            self:_markSynced(item, key, moment.id, false)
            uploaded[item.fingerprint] = true
        elseif Api.isAmbiguous(create_err) then
            -- Literal may have stored it: leave in_flight, verify next time.
            self:_settleDuplicates(duplicates, key)
            return Sync.STOP_CONNECTION, create_err
        elseif create_err.kind == Api.ERR_AUTH
                or create_err.kind == Api.ERR_RATE_LIMIT then
            -- Definitely not stored: restore the previous state.
            self.ledger:setHighlight(item.fingerprint, previous)
            self.ledger:flush()
            self:_settleDuplicates(duplicates, key)
            return stopFor(create_err), create_err
        else
            self:_record(item.fingerprint, {
                state = Ledger.FAILED,
                last_error = Api.describe(create_err),
            })
            last_err = create_err
        end
    end
    self:_settleDuplicates(duplicates, key)
    return nil, last_err
end

--[[--
Synchronises a list of books and returns real counters.

@tparam table books `{ { info, items, link = link|nil } }`
@treturn table report `{ uploaded, already, pending, failed, not_linked,
                         stopped = Sync.STOP_*|nil, error = api error|nil }`
]]
function Sync:run(books)
    local uploaded = {}
    local report = { uploaded = 0, already = 0, pending = 0, failed = 0,
                     not_linked = 0 }
    for __, book in ipairs(books) do
        if not report.stopped and book.link and #book.items > 0 then
            local stop, err = self:syncBook(book, uploaded)
            if stop then
                report.stopped, report.error = stop, err
            elseif err then
                report.error = err  -- a book failed; the others went on
            end
        end
    end

    -- Counters from the final ledger state: always consistent.
    for __, book in ipairs(books) do
        local unique = Annotations.uniqueByQuote(book.items)
        local pending_here = 0
        for __, item in ipairs(unique) do
            local record = self.ledger:getHighlight(item.fingerprint)
            local state = record and record.state
            if state == Ledger.SYNCED then
                if uploaded[item.fingerprint] then
                    report.uploaded = report.uploaded + 1
                else
                    report.already = report.already + 1
                end
            elseif state == Ledger.FAILED then
                report.failed = report.failed + 1
            else
                pending_here = pending_here + 1
            end
        end
        report.pending = report.pending + pending_here
        if not book.link and pending_here > 0 then
            report.not_linked = report.not_linked + 1
        end
    end
    return report
end

return Sync
