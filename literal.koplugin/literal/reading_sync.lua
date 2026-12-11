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

-- Network, server, auth and rate-limit errors stop the run; the values stay
-- pending and are sent next time. Other GraphQL errors only affect a book.
local function stops(err)
    return err.kind ~= Api.ERR_GRAPHQL
end

--- Percent unit: remembered value, else introspection, else a first try.
-- @treturn string|nil unit, bool tentative
function ReadingSync:_percentUnit()
    local known = self.units.get()
    if known == false then
        return nil, false
    end
    if known then
        return known, false
    end
    local values, err = self.api:progressUnits()
    if err and stops(err) then
        return nil, false, err
    end
    if values then
        for __, value in ipairs(values) do
            if value:lower():find("^percent") then
                self.units.set(value)
                return value, false
            end
        end
        self.units.set(false)
        return nil, false
    end
    -- Introspection closed: try the natural name once; a rejection is a
    -- validation error, applied to nothing, and is remembered.
    return "Percent", true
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
    record.last_error = err.message
end

--[[--
Executes one plan. Order: Reading → progress → Finished, so a finished book
ends up Finished with a full bar.
@treturn table|nil error that stops the whole run
]]
function ReadingSync:_apply(entry, plan, report)
    local book_id = entry.link.literal_id
    if plan.status_before then
        local ok, err = self.api:updateReadingState(book_id, plan.status_before)
        if not ok then return err end
        report.status_updated = report.status_updated + 1
    end
    if plan.progress then
        local p = plan.progress
        local ok, err = self.api:updateReadingProgress{
            book_id = book_id, unit = p.unit, capacity = p.capacity,
            progress = p.progress, progress_id = p.progress_id,
        }
        if not ok then return err end
        report.progress_updated = report.progress_updated + 1
    end
    if plan.status_after then
        local ok, err = self.api:updateReadingState(book_id, plan.status_after)
        if not ok then return err end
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

    local err = self:_apply(entry, plan, report)
    if err and tentative and Api.isUnitError(err) then
        -- No percentage unit on Literal: remember it and use pages.
        self.units.set(false)
        ctx.percent_unit = nil
        local pages, page_err = self:_pageCount(entry.link)
        if page_err then return page_err end
        ctx.page_count = pages
        plan = Reading.plan(record, ctx)
        -- Status changes before the failed progress already applied: skip
        -- re-sending them (absolute values, but no need for the request).
        plan.status_before = nil
        err = self:_apply(entry, plan, report)
    elseif not err and tentative and plan.progress then
        self.units.set(ctx.percent_unit)
    end

    if err then
        if stops(err) then
            return err
        end
        self:_fail(entry, err)
        report.failed = report.failed + 1
        self.ledger:flush()
        return nil
    end
    if plan.reason == "no_scale" then
        report.no_scale = report.no_scale + 1
    end
    self:_remember(entry, plan, wanted_fraction, wanted_status)
    self.ledger:flush()
    return nil
end

--[[--
@tparam table entries `{ { key, record, link } }`; entries without link
  are ignored (they are linked by the caller first).
@treturn table report `{ progress_updated, status_updated, finished,
  failed, no_scale, considered, stopped, error }`
]]
function ReadingSync:run(entries)
    local report = { progress_updated = 0, status_updated = 0, finished = {},
                     failed = 0, no_scale = 0, considered = 0 }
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

    local remote = {}
    for first = 1, #todo, ReadingSync.BATCH do
        local ids = {}
        for i = first, math.min(first + ReadingSync.BATCH - 1, #todo) do
            table.insert(ids, todo[i].link.literal_id)
        end
        local list, err = self.api:readingProgresses(ids, true)
        if not list then
            return stop(err)
        end
        for __, item in ipairs(list) do
            if type(item) == "table" and item.bookId
                    and not item.completed then
                remote[item.bookId] = remote[item.bookId] or item
            end
        end
    end

    local states = {}
    if self.opts.status_sync then
        local map, err = self.api:readingStates()
        if not map then
            return stop(err)
        end
        states = map
    end

    for __, entry in ipairs(todo) do
        if self.progress(entry.record.title) == false then
            report.stopped = Sync.STOP_CANCELLED
            return report
        end
        local book_id = entry.link.literal_id
        local err = self:_syncOne(entry, {
            opts = self.opts,
            remote = remote[book_id],
            status = states[book_id],
        }, report)
        if err then
            self.ledger:flush()
            return stop(err)
        end
    end
    return report
end

return ReadingSync
