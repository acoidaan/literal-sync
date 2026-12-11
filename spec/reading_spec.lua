-- Unit tests of literal/reading (SIMULATED: pure logic, no KOReader).
local Reading = require("literal/reading")

local INFO = { file = "/b.epub", title = "Libro" }
local ALL_ON = { progress_sync = true, status_sync = true, mark_reading = true,
                 mark_finished = true, never_decrease = true }

local function clock(t) return function() return t end end

-- Pages 1..100 → fraction page/100.
local function turn(tracker, from, to)
    for page = from, to do
        tracker:onPage(page, page / 100)
    end
end

describe("literal.reading tracker", function()
    it("follows sequential reading and keeps the maximum", function()
        local record = Reading.newRecord(INFO, 0.10, 0)
        local t = Reading.Tracker.new(record, 10, clock(5))
        turn(t, 11, 65)
        assert.near(0.65, record.max, 1e-9)
        -- Back to a highlight at 20 %: the maximum stays.
        t:onPage(20, 0.20)
        turn(t, 21, 30)
        assert.near(0.65, record.max, 1e-9)
    end)

    it("ignores jumps (links, table of contents, footnotes)", function()
        local record = Reading.newRecord(INFO, 0.30, 0)
        local t = Reading.Tracker.new(record, 30, clock(1))
        assert.is_false(t:onPage(95, 0.95)) -- footnote at the end
        assert.is_false(t:onPage(31, 0.31)) -- back to the text
        assert.near(0.30, record.max, 1e-9)
        -- One page read at the end is not enough either...
        t:onPage(95, 0.95)
        assert.is_false(t:onPage(96, 0.96))
        -- ...but reading on from there is.
        assert.is_true(t:onPage(97, 0.97))
        assert.near(0.97, record.max, 1e-9)
    end)

    it("needs two forward turns after opening before moving", function()
        local record = Reading.newRecord(INFO, 0.10, 0)
        local t = Reading.Tracker.new(record, 10, clock(1))
        assert.is_false(t:onPage(11, 0.11))
        assert.is_true(t:onPage(12, 0.12))
    end)

    it("clamps odd values and ignores missing pages", function()
        local record = Reading.newRecord(INFO, 0 / 0, 0)
        assert.equal(0, record.max)
        local t = Reading.Tracker.new(record, nil, clock(1))
        assert.is_false(t:onPage(nil, 0.5))
        assert.equal(1, Reading.clamp(7))
    end)
end)

describe("literal.reading state", function()
    it("does not count a book as started just because it was opened",
       function()
        local record = Reading.newRecord(INFO, 0.005, 0)
        Reading.refresh(record, "reading", 10) -- KOReader sets this on open
        assert.is_nil(record.started_at)
        assert.is_false(Reading.isStarted(record))
        record.max = 0.02
        Reading.refresh(record, "reading", 20)
        assert.equal(20, record.started_at)
    end)

    it("finishes from KOReader's status or from the last page", function()
        local a = Reading.newRecord(INFO, 0.80, 0)
        Reading.refresh(a, "complete", 50)
        assert.is_true(a.finished)
        assert.equal(50, a.finished_at)
        assert.equal("status", a.finished_by)

        local b = Reading.newRecord(INFO, 0.98, 0)
        local t = Reading.Tracker.new(b, 98, clock(60))
        t:onPage(99, 0.99)
        t:onPage(100, 1)
        assert.is_true(b.finished)
        assert.equal("end", b.finished_by)
    end)

    it("undoes a local finish marked by mistake, but only locally", function()
        local record = Reading.newRecord(INFO, 0.40, 0)
        Reading.refresh(record, "complete", 1)
        Reading.refresh(record, "reading", 2)
        assert.is_nil(record.finished)
    end)

    it("resets for a re-read and ignores the old 'complete'", function()
        local record = Reading.newRecord(INFO, 1, 0)
        Reading.refresh(record, "complete", 1)
        record.sent = { fraction = 1, status = Reading.STATUS_FINISHED }
        Reading.reset(record, 0.02, "complete", 100)
        assert.is_true(record.reset_pending)
        assert.is_true(record.reread)
        assert.is_nil(record.finished)
        Reading.refresh(record, "complete", 101)
        assert.is_nil(record.finished) -- still the old mark
        Reading.refresh(record, "reading", 102)
        Reading.refresh(record, "complete", 103)
        assert.is_true(record.finished) -- finished again
    end)
end)

describe("literal.reading needsSync", function()
    local function synced(max, fraction, status)
        local record = Reading.newRecord(INFO, max, 0)
        record.active = true
        Reading.refresh(record, nil, 0)
        record.sent = { fraction = fraction, status = status }
        return record
    end

    it("only for books opened since 1.1", function()
        local record = Reading.newRecord(INFO, 0.5, 0)
        assert.is_false(Reading.needsSync(record, ALL_ON))
        record.active = true
        assert.is_true(Reading.needsSync(record, ALL_ON))
    end)

    it("ignores changes under one percentage point", function()
        assert.is_false(Reading.needsSync(
            synced(0.505, 0.50, Reading.STATUS_READING), ALL_ON))
        assert.is_true(Reading.needsSync(
            synced(0.52, 0.50, Reading.STATUS_READING), ALL_ON))
    end)

    it("never asks to lower progress unless allowed", function()
        local record = synced(0.30, 0.65, Reading.STATUS_READING)
        assert.is_false(Reading.needsSync(record, ALL_ON))
        local opts = {}
        for k, v in pairs(ALL_ON) do opts[k] = v end
        opts.never_decrease = false
        assert.is_true(Reading.needsSync(record, opts))
    end)

    it("respects the options", function()
        local record = synced(0.6, nil, nil)
        assert.is_false(Reading.needsSync(record, {}))
        assert.is_true(Reading.needsSync(record, { progress_sync = true }))
        assert.is_true(Reading.needsSync(record,
            { status_sync = true, mark_reading = true }))
    end)

    it("gives up on repeated failures until the values change", function()
        local record = synced(0.6, nil, nil)
        record.failures = Reading.MAX_ATTEMPTS
        record.failed_signature = Reading.signature(record, ALL_ON)
        assert.is_false(Reading.needsSync(record, ALL_ON))
        record.max = 0.7
        assert.is_true(Reading.needsSync(record, ALL_ON))
    end)
end)

describe("literal.reading plan", function()
    local function record(max, extra)
        local r = Reading.newRecord(INFO, max, 0)
        r.active = true
        Reading.refresh(r, nil, 0)
        for k, v in pairs(extra or {}) do r[k] = v end
        return r
    end

    local PAGE_RECORD = { id = "rp1", progress = 381, capacity = 416,
                          unit = "Page" }

    it("uses the scale Literal already has (pages of that edition)",
       function()
        local plan = Reading.plan(record(0.95), { opts = ALL_ON,
            remote = PAGE_RECORD, status = Reading.STATUS_READING })
        assert.same({ unit = "Page", capacity = 416, progress = 395,
                      progress_id = "rp1" }, plan.progress)
        assert.is_nil(plan.status_before)
    end)

    it("prefers percentages when Literal has no record", function()
        local plan = Reading.plan(record(0.65), { opts = ALL_ON,
            percent_unit = "Percent", page_count = 300 })
        assert.same({ unit = "Percent", capacity = 100, progress = 65 },
                    plan.progress)
        assert.equal(Reading.STATUS_READING, plan.status_before)
    end)

    it("falls back to the edition's page count, never screen pages",
       function()
        local plan = Reading.plan(record(0.5), { opts = ALL_ON,
            page_count = 416 })
        assert.same({ unit = "Page", capacity = 416, progress = 208 },
                    plan.progress)
        local none = Reading.plan(record(0.5), { opts = ALL_ON })
        assert.is_nil(none.progress)
        assert.equal("no_scale", none.reason)
    end)

    it("keeps Literal's value when it is ahead", function()
        local plan = Reading.plan(record(0.5), { opts = ALL_ON,
            remote = PAGE_RECORD, status = Reading.STATUS_READING })
        assert.is_nil(plan.progress)
        assert.equal("remote_ahead", plan.reason)
        assert.near(381 / 416, plan.observed.fraction, 1e-9)
    end)

    it("sends nothing when Literal already has the value", function()
        local plan = Reading.plan(record(381 / 416), { opts = ALL_ON,
            remote = PAGE_RECORD, status = Reading.STATUS_READING })
        assert.is_nil(plan.progress)
        assert.is_nil(plan.status_before)
        assert.is_nil(plan.status_after)
    end)

    it("never claims the last page of an unfinished book", function()
        local plan = Reading.plan(record(0.999), { opts = ALL_ON,
            percent_unit = "Percent", status = Reading.STATUS_READING })
        assert.equal(99, plan.progress.progress)
    end)

    it("finishes: full progress, then Finished", function()
        local r = record(0.97)
        Reading.refresh(r, "complete", 1)
        local plan = Reading.plan(r, { opts = ALL_ON, remote = PAGE_RECORD,
            status = Reading.STATUS_READING })
        assert.equal(416, plan.progress.progress)
        assert.equal(Reading.STATUS_FINISHED, plan.status_after)
    end)

    it("leaves books finished or dropped on Literal alone", function()
        for __, status in ipairs({ Reading.STATUS_FINISHED,
                                   Reading.STATUS_DROPPED }) do
            local plan = Reading.plan(record(0.4), { opts = ALL_ON,
                percent_unit = "Percent", status = status })
            assert.is_nil(plan.progress)
            assert.is_nil(plan.status_before)
            assert.is_nil(plan.status_after)
        end
    end)

    it("moves a re-read back to Reading and allows a lower value",
       function()
        local r = record(1)
        Reading.refresh(r, "complete", 1)
        r.sent = { fraction = 1, status = Reading.STATUS_FINISHED }
        Reading.reset(r, 0.05, "complete", 2)
        local plan = Reading.plan(r, { opts = ALL_ON, remote = PAGE_RECORD,
            status = Reading.STATUS_FINISHED })
        assert.equal(Reading.STATUS_READING, plan.status_before)
        assert.equal(21, plan.progress.progress)
    end)

    it("marks as Reading only from no status or Want to read", function()
        for status, expected in pairs({
                [Reading.STATUS_NONE] = Reading.STATUS_READING,
                [Reading.STATUS_WANTS] = Reading.STATUS_READING,
                [Reading.STATUS_READING] = false }) do
            local plan = Reading.plan(record(0.3), { opts = ALL_ON,
                percent_unit = "Percent", status = status })
            assert.equal(expected or nil, plan.status_before)
        end
    end)

    it("respects mark_reading and mark_finished being off", function()
        local opts = { progress_sync = true, status_sync = true }
        local r = record(0.3)
        Reading.refresh(r, "complete", 1)
        local plan = Reading.plan(r, { opts = opts, percent_unit = "Percent" })
        assert.is_nil(plan.status_before)
        assert.is_nil(plan.status_after)
        assert.equal(100, plan.progress.progress)
    end)
end)
