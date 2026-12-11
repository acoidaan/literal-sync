--[[--
Reading progress and status: pure logic, no network and no widgets.

Internally progress is always a fraction of the book (0..1), the same measure
KOReader shows as a percentage. It is converted to Literal's scale (percent,
or pages of the linked edition) only when sending, so font size, margins and
screen pages never leak into Literal.

One record per book, stored in the ledger under `reading[book_key]`:

    file, title           last known path and local title
    active                opened in the reader since version 1.1
    max, max_at           furthest position reached by reading (0..1)
    started_at            first time `max` reached STARTED_MIN
    finished, finished_at, finished_by ("status" | "end")
    complete_ignored      KOReader still says "complete" from before a reset
    reset_pending, reset_at, reread
    sent                  { fraction, status, at }: last state Literal confirmed
    failures, failed_signature, last_error

@module literal.reading
]]

local Reading = {
    -- A book counts as started from 1 % read (opening it is not enough).
    STARTED_MIN = 0.01,
    -- Changes smaller than one percentage point are not worth a request.
    MIN_DELTA = 0.01,
    -- Forward moves of at most this many screen pages are "reading".
    STEP_MAX = 5,
    -- Consecutive reading moves needed before a new maximum is accepted, so
    -- that jumps (links, table of contents, footnotes) do not inflate it.
    STREAK_MIN = 2,
    -- After this many failures with the same values, wait for new values.
    MAX_ATTEMPTS = 3,
    STATUS_READING = "IS_READING",
    STATUS_FINISHED = "FINISHED",
    STATUS_DROPPED = "DROPPED",
    STATUS_WANTS = "WANTS_TO_READ",
    STATUS_NONE = "NONE",
}

local EPSILON = 1e-6

function Reading.newRecord(info, fraction, now)
    fraction = Reading.clamp(fraction)
    return {
        file = info.file,
        title = info.title,
        max = fraction,
        max_at = now,
    }
end

function Reading.clamp(fraction)
    fraction = tonumber(fraction) or 0
    if fraction ~= fraction then -- NaN
        return 0
    end
    return math.max(0, math.min(1, fraction))
end

function Reading.isStarted(record)
    return (record.max or 0) >= Reading.STARTED_MIN or record.finished == true
end

-- ── Tracking during a reading session ──────────────────────────────────

local Tracker = {}
Tracker.__index = Tracker
Reading.Tracker = Tracker

--- `page` is the current screen page; `now` returns epoch seconds.
function Tracker.new(record, page, now)
    return setmetatable({ record = record, page = page, streak = 0,
                          now = now }, Tracker)
end

--[[--
Called on every page change. Only memory is touched here (no I/O, no
network): saving and syncing happen later.
@treturn bool true when the maximum progress moved forward
]]
function Tracker:onPage(page, fraction)
    if type(page) ~= "number" then
        return false
    end
    local step = self.page and page - self.page or 0
    if step >= 1 and step <= Reading.STEP_MAX then
        self.streak = self.streak + 1
    else
        self.streak = 0
    end
    self.page = page
    fraction = Reading.clamp(fraction)
    local record = self.record
    if self.streak >= Reading.STREAK_MIN
            and fraction > (record.max or 0) + EPSILON then
        record.max = fraction
        record.max_at = self.now()
        Reading.refresh(record, nil, self.now())
        return true
    end
    return false
end

-- ── Local state ────────────────────────────────────────────────────────

--[[--
Updates started / finished from the record and KOReader's book status
(`summary.status`: "reading", "abandoned", "complete" or nil).
@treturn bool true when something changed
]]
function Reading.refresh(record, koreader_status, now)
    local changed = false
    if koreader_status ~= nil and koreader_status ~= "complete"
            and record.complete_ignored then
        record.complete_ignored = nil
        changed = true
    end
    if not record.started_at and Reading.isStarted(record) then
        record.started_at = now
        changed = true
    end
    local complete = koreader_status == "complete"
        and not record.complete_ignored
    local at_end = (record.max or 0) >= 1 - EPSILON
    if not record.finished and (complete or at_end) then
        record.finished = true
        record.finished_at = now
        record.finished_by = complete and "status" or "end"
        record.started_at = record.started_at or now
        changed = true
    elseif record.finished and record.finished_by == "status"
            and koreader_status ~= nil and koreader_status ~= "complete"
            and not at_end then
        -- Marked as finished by mistake and unmarked in KOReader: local only,
        -- Literal is never moved back from Finished automatically.
        record.finished = nil
        record.finished_at = nil
        record.finished_by = nil
        changed = true
    end
    return changed
end

--[[--
Starts tracking again from `fraction` (re-reading). The next sync sends this
value even if it is lower than Literal's, and a book finished on Literal goes
back to Reading.
]]
function Reading.reset(record, fraction, koreader_status, now)
    local was_finished = record.finished
        or (record.sent and record.sent.status == Reading.STATUS_FINISHED)
    record.max = Reading.clamp(fraction)
    record.max_at = now
    record.started_at = now
    record.finished = nil
    record.finished_at = nil
    record.finished_by = nil
    record.complete_ignored = koreader_status == "complete" or nil
    record.reset_pending = true
    record.reset_at = now
    record.reread = was_finished or nil
    record.failures = nil
    record.failed_signature = nil
end

-- ── What should Literal show ───────────────────────────────────────────

--- @treturn number|nil fraction to send, nil when progress is not synced
function Reading.wantedFraction(record, opts)
    if not opts.progress_sync or not Reading.isStarted(record) then
        return nil
    end
    if record.finished then
        return 1
    end
    return record.max or 0
end

--- @treturn string|nil Literal status this book should have
function Reading.wantedStatus(record, opts)
    if not opts.status_sync then
        return nil
    end
    if record.finished and opts.mark_finished then
        return Reading.STATUS_FINISHED
    end
    if Reading.isStarted(record) and opts.mark_reading then
        return Reading.STATUS_READING
    end
    return nil
end

local function signature(fraction, status)
    return string.format("%.3f|%s", fraction or -1, status or "")
end

--[[--
True when the book has something Literal does not have yet. Cheap: decided
from the local record only, so an unchanged library makes no request.
]]
function Reading.needsSync(record, opts)
    if not record.active then
        return false
    end
    local fraction = Reading.wantedFraction(record, opts)
    local status = Reading.wantedStatus(record, opts)
    if (record.failures or 0) >= Reading.MAX_ATTEMPTS
            and record.failed_signature == signature(fraction, status) then
        return false
    end
    if record.reset_pending then
        return true
    end
    local sent = record.sent or {}
    if status and status ~= sent.status then
        return true
    end
    if fraction then
        if sent.fraction == nil then
            return true
        end
        local delta = fraction - sent.fraction
        if delta >= Reading.MIN_DELTA - EPSILON then
            return true
        end
        if fraction >= 1 and sent.fraction < 1 then
            return true
        end
        if not opts.never_decrease and -delta >= Reading.MIN_DELTA - EPSILON then
            return true
        end
    end
    return false
end

--- Same values as needsSync looks at, to remember repeated failures.
function Reading.signature(record, opts)
    return signature(Reading.wantedFraction(record, opts),
                     Reading.wantedStatus(record, opts))
end

-- ── Planning one book against Literal's current state ──────────────────

--[[--
Converts a fraction to Literal's scale.
@tparam table scale `{ unit, capacity, progress_id? }`
]]
function Reading.toValue(fraction, scale, finished)
    local capacity = scale.capacity
    local value = math.floor(fraction * capacity + 0.5)
    if finished then
        return capacity
    end
    -- Rounding must never claim the last page of an unfinished book.
    if value >= capacity and capacity > 1 then
        value = capacity - 1
    end
    return math.max(0, value)
end

--[[--
Decides what to send for one book.

@tparam table record reading record
@tparam table ctx
  - opts: settings (progress_sync, status_sync, mark_reading, mark_finished,
    never_decrease)
  - remote: active progress record on Literal or nil
  - status: Literal reading status or nil
  - percent_unit: ReadingProgressUnit value for percentages, or nil
  - page_count: pages of the linked edition, or nil
@treturn table `{ status_before, progress, status_after, observed, reason }`
  `progress` is `{ unit, capacity, progress, progress_id }`; `observed` is
  what Literal will show after a successful run (`{ fraction, status }`).
]]
function Reading.plan(record, ctx)
    local opts = ctx.opts
    local plan = { observed = {} }
    local remote_status = ctx.status
    local reset = record.reset_pending
    local fraction = Reading.wantedFraction(record, opts)
    local wanted = Reading.wantedStatus(record, opts)
    plan.observed.status = remote_status

    if remote_status == Reading.STATUS_FINISHED and not record.reread then
        -- Finished on Literal: never touched unless the user resets.
        plan.reason = "finished_on_literal"
        plan.observed.fraction = fraction
        return plan
    end
    if remote_status == Reading.STATUS_DROPPED and not reset then
        plan.reason = "dropped_on_literal"
        plan.observed.fraction = fraction
        return plan
    end

    if wanted == Reading.STATUS_FINISHED then
        if remote_status ~= Reading.STATUS_FINISHED then
            plan.status_after = Reading.STATUS_FINISHED
        end
    elseif wanted == Reading.STATUS_READING then
        if remote_status == nil or remote_status == Reading.STATUS_NONE
                or remote_status == Reading.STATUS_WANTS
                or (remote_status == Reading.STATUS_FINISHED and record.reread)
                or (remote_status == Reading.STATUS_DROPPED and reset) then
            plan.status_before = Reading.STATUS_READING
        end
    end
    plan.observed.status = plan.status_after or plan.status_before
        or remote_status

    if fraction == nil then
        return plan
    end
    local remote = ctx.remote
    local scale
    if remote and tonumber(remote.capacity) and remote.capacity > 0
            and remote.unit then
        scale = { unit = remote.unit, capacity = remote.capacity,
                  progress_id = remote.id }
    elseif ctx.percent_unit then
        scale = { unit = ctx.percent_unit, capacity = 100 }
    elseif tonumber(ctx.page_count) and ctx.page_count > 0 then
        scale = { unit = "Page", capacity = ctx.page_count }
    else
        plan.reason = "no_scale"
        return plan
    end

    local value = Reading.toValue(fraction, scale, record.finished)
    if value < 1 then
        return plan
    end
    local remote_value = remote and tonumber(remote.progress)
    if remote_value and scale.progress_id then
        if remote_value == value then
            plan.observed.fraction = fraction
            return plan
        end
        if remote_value > value and opts.never_decrease and not reset then
            -- Literal is ahead (another device, the website): keep it.
            plan.reason = "remote_ahead"
            plan.observed.fraction = remote_value / scale.capacity
            return plan
        end
    end
    scale.progress = value
    plan.progress = scale
    plan.observed.fraction = fraction
    return plan
end

return Reading
