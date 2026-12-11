--[[--
Sends reading progress and status to Literal. No UI: testable with mocks.

Requests per run, at most:
  0                         when no linked book changed (decided locally)
  1 per 25 books            readingProgresses (current values on Literal)
  1                         myReadingStates (only with status sync on)
  1                         unit discovery, once per installation
  1 per book that changed   updateReadingProgress
  ≤ 2 per book              updateReadingState (Reading before, Finished after)

All writes are absolute values, so repeating one after a lost answer is
harmless: there is no "in flight" ambiguity like with highlights.

@module literal.reading_sync
]]

local Api = require("literal/api")
local Reading = require("literal/reading")
local Sync = require("literal/sync")

local ReadingSync = {
    BATCH = 25,
}

--[[--
@tparam table o
  - api, ledger
  - opts: { progress_sync, status_sync, mark_reading, mark_finished,
            never_decrease }
  - units: { get = function() → value|false|nil, set = function(value|false) }
    remembers the ReadingProgressUnit for percentages (false = none)
  - now: function → epoch seconds
  - progress: function(title) → false to cancel (optional)
]]
function ReadingSync:new(o)
    o = o or {}
    assert(o.api and o.ledger and o.opts, "api, ledger and opts are mandatory")
    setmetatable(o, self)
    self.__index = self
    o.now = o.now or os.time
    o.progress = o.progress or function() return true end
    o.units = o.units or { get = function() return nil end,
                           set = function() end }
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

-- Only errors that would hit every book stop the run: no connection, the
-- session, the rate limit. Anything else Literal answers about one book
-- (GraphQL errors, other HTTP statuses, an unexpected body, a server error
-- on that book) is a failure of that book: recorded with its message,
-- retried later, and the other books go on.
local function stops(err)
    return err.kind == Api.ERR_NETWORK or err.kind == Api.ERR_AUTH
        or err.kind == Api.ERR_RATE_LIMIT
end

-- Errors of the requests made once per run (all progress records, all
-- shelf states): a server error there is not about one book, so it stops.
local function stopsRun(err)
    return stops(err) or err.kind == Api.ERR_SERVER
end

--- Percent unit: the remembered value, else "Percent" (accepted by the
-- server's validation). Until a progress has been sent with it, a rejection
-- falls back to pages and is remembered.
-- @treturn string|nil unit, bool tentative
function ReadingSync:_percentUnit()
    local known = self.units.get()
    if known == false then
        return nil, false
    end
    if type(known) == "string" then
        return known, false
    end
    return Api.UNIT_PERCENT, true
end

function ReadingSync:_pageCount(link)
    if tonumber(link.page_count) then
        return link.page_count
    end
    if not link.isbn13 or link.page_count_checked then
        return nil
    end
    local pages, err = self.api:bookPageCount(link.isbn13)
    if err and stops(err) then
        return nil, err
    end
    link.page_count_checked = true
    link.page_count = pages
    return pages
end

function ReadingSync:_remember(entry, plan, wanted_fraction, wanted_status)
    local record = entry.record
    record.sent = {
        fraction = plan.observed.fraction or wanted_fraction,
        status = wanted_status,
        remote_status = plan.observed.status,
        -- Literal was further than this device and was left as it is.
        ahead = plan.reason == "remote_ahead" or nil,
        at = self.now(),
    }
    record.reset_pending = nil
    if wanted_status == Reading.STATUS_FINISHED then
        record.reread = nil
    end
    record.failures = nil
    record.failed_signature = nil
    record.last_error = nil
end

function ReadingSync:_fail(entry, err)
    local record = entry.record
    record.failures = (record.failures or 0) + 1
    record.failed_signature = Reading.signature(record, self.opts)
    record.last_error = Api.describe(err)
end

local function addProgresses(remote, list)
    for __, item in ipairs(list) do
        if type(item) == "table" and item.bookId and not item.completed then
            remote[item.bookId] = remote[item.bookId] or item
        end
    end
end

--[[--
Literal's active progress records for the books of the run, in batches.

Literal's server fails the whole request when one of the books has no
progress record yet (Api.isNoProgressError). Then each book of that batch
is asked alone: the same failure for a single book means it has no record.
@treturn table remote bookId → record
@treturn table unknown bookId → error, for books Literal could not answer
@treturn table|nil error of the whole request
]]
function ReadingSync:_readProgresses(todo)
    local remote, unknown = {}, {}
    for first = 1, #todo, ReadingSync.BATCH do
        local ids = {}
        for i = first, math.min(first + ReadingSync.BATCH - 1, #todo) do
            table.insert(ids, todo[i].link.literal_id)
        end
        local list, err = self.api:readingProgresses(ids, true)
        if list then
            addProgresses(remote, list)
        elseif Api.isNoProgressError(err) then
            for __, id in ipairs(ids) do
                local one, one_err = self.api:readingProgresses({ id }, true)
                if one then
                    addProgresses(remote, one)
                elseif Api.isNoProgressError(one_err) then
                    remote[id] = nil -- no progress on Literal yet
                elseif stopsRun(one_err) then
                    return nil, nil, one_err
                else
                    unknown[id] = one_err
                end
            end
        else
            return nil, nil, err
        end
    end
    return remote, unknown
end

-- Literal refused a request every book needs (without the remote state,
-- nothing is sent: a value on Literal could be lowered by mistake).
function ReadingSync:_failAll(todo, err, report)
    for __, entry in ipairs(todo) do
        self:_fail(entry, err)
    end
    report.failed = report.failed + #todo
    report.error = err
    self.ledger:flush()
    return report
end

--[[--
Executes one plan. Order: Reading → progress → Finished, so a finished book
ends up Finished with a full bar.
@treturn table|nil error
@treturn string|nil the step that failed: "status" or "progress"
]]
function ReadingSync:_apply(entry, plan, report)
    local book_id = entry.link.literal_id
    if plan.status_before then
        local ok, err = self.api:updateReadingState(book_id, plan.status_before)
        if not ok then return err, "status" end
        report.status_updated = report.status_updated + 1
    end
    if plan.progress then
        local p = plan.progress
        local ok, err = self.api:updateReadingProgress{
            book_id = book_id, unit = p.unit, capacity = p.capacity,
            progress = p.progress, progress_id = p.progress_id,
        }
        if not ok then return err, "progress" end
        report.progress_updated = report.progress_updated + 1
    end
    if plan.status_after then
        local ok, err = self.api:updateReadingState(book_id, plan.status_after)
        if not ok then return err, "status" end
        report.status_updated = report.status_updated + 1
        if plan.status_after == Reading.STATUS_FINISHED then
            table.insert(report.finished, entry.record.title or "?")
        end
    end
    return nil
end

function ReadingSync:_syncOne(entry, ctx, report)
    local record = entry.record
    local wanted_fraction = Reading.wantedFraction(record, self.opts)
    local wanted_status = Reading.wantedStatus(record, self.opts)
    ctx.page_count = nil
    ctx.percent_unit = nil
    local plan = Reading.plan(record, ctx)
    local tentative = false
    if plan.reason == "no_scale" then
        local unit, maybe, err = self:_percentUnit()
        if err then return err end
        if unit then
            ctx.percent_unit, tentative = unit, maybe
        else
            local pages, page_err = self:_pageCount(entry.link)
            if page_err then return page_err end
            ctx.page_count = pages
        end
        plan = Reading.plan(record, ctx)
    end

    local err, step = self:_apply(entry, plan, report)
    if err and tentative and step == "progress" and not stops(err) then
        -- The first progress in percent was refused. A refused unit is
        -- remembered; any other refusal only uses pages this time.
        if Api.isUnitError(err) then
            self.units.set(false)
        end
        local pages, page_err = self:_pageCount(entry.link)
        if page_err then return page_err end
        if pages or Api.isUnitError(err) then
            ctx.percent_unit = nil
            ctx.page_count = pages
            plan = Reading.plan(record, ctx)
            -- Status changes before the failed progress already applied:
            -- skip re-sending them.
            plan.status_before = nil
            err = self:_apply(entry, plan, report)
        end
        -- Otherwise there is nothing else to try: the error is kept.
    elseif not err and tentative and plan.progress then
        self.units.set(ctx.percent_unit)
    end

    if err then
        if stops(err) then
            return err
        end
        self:_fail(entry, err)
        report.failed = report.failed + 1
        report.error = err
        self.ledger:flush()
        return nil
    end
    if plan.reason == "no_scale" then
        report.no_scale = report.no_scale + 1
    elseif plan.reason == "remote_ahead" then
        report.kept_ahead = report.kept_ahead + 1
    end
    self:_remember(entry, plan, wanted_fraction, wanted_status)
    self.ledger:flush()
    return nil
end

--[[--
@tparam table entries `{ { key, record, link } }`; entries without link
  are ignored (they are linked by the caller first).
@treturn table report `{ progress_updated, status_updated, finished,
  failed, no_scale, kept_ahead, considered, stopped, error }`; `error` is
  the error that stopped the run, or the last one that failed a book
]]
function ReadingSync:run(entries)
    local report = { progress_updated = 0, status_updated = 0, finished = {},
                     failed = 0, no_scale = 0, kept_ahead = 0,
                     considered = 0 }
    local todo = {}
    for __, entry in ipairs(entries) do
        if entry.link and Reading.needsSync(entry.record, self.opts) then
            table.insert(todo, entry)
        end
    end
    report.considered = #todo
    if #todo == 0 then
        return report
    end

    local function stop(err)
        report.stopped = stopFor(err)
        report.error = err
        return report
    end

    if self.progress(todo[1].record.title) == false then
        report.stopped = Sync.STOP_CANCELLED
        return report
    end

    local remote, unknown, read_err = self:_readProgresses(todo)
    if read_err then
        if stopsRun(read_err) then
            return stop(read_err)
        end
        return self:_failAll(todo, read_err, report)
    end

    local states = {}
    if self.opts.status_sync then
        local map, err = self.api:readingStates()
        if not map then
            if stopsRun(err) then
                return stop(err)
            end
            return self:_failAll(todo, err, report)
        end
        states = map
    end

    for __, entry in ipairs(todo) do
        if self.progress(entry.record.title) == false then
            report.stopped = Sync.STOP_CANCELLED
            return report
        end
        local book_id = entry.link.literal_id
        if unknown[book_id] then
            -- Literal could not say what it has for this book: nothing is
            -- sent (a value on Literal could be lowered by mistake).
            self:_fail(entry, unknown[book_id])
            report.failed = report.failed + 1
            report.error = unknown[book_id]
            self.ledger:flush()
            goto continue
        end
        local err = self:_syncOne(entry, {
            opts = self.opts,
            remote = remote[book_id],
            status = states[book_id],
        }, report)
        if err then
            self.ledger:flush()
            return stop(err)
        end
        ::continue::
    end
    return report
end

return ReadingSync
