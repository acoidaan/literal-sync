-- Tests of literal/reading_sync against a SIMULATED Literal (fake transport).
local Api = require("literal/api")
local Fakes = require("fakes")
local Ledger = require("literal/ledger")
local Reading = require("literal/reading")
local ReadingSync = require("literal/reading_sync")
local Sync = require("literal/sync")

local BOOK = "cldajryig10724500hha1gb1qsg6"
local ALL_ON = { progress_sync = true, status_sync = true, mark_reading = true,
                 mark_finished = true, never_decrease = true }

local function progresses(list)
    return { 200, { data = { readingProgresses = list } } }
end

local function states(map)
    local list = {}
    for book_id, status in pairs(map) do
        table.insert(list, { id = "s-" .. book_id, bookId = book_id,
                             status = status })
    end
    return { 200, { data = { myReadingStates = list } } }
end

local function updated(progress)
    return { 200, { data = { updateReadingProgress = {
        id = "rp1", bookId = BOOK, progress = progress } } } }
end

local function stateSet(status)
    return { 200, { data = { updateReadingState = {
        id = "s1", bookId = BOOK, status = status } } } }
end

local function graphqlError(message)
    return { 200, { data = Fakes.json.null, errors = { { message = message } } } }
end

local function setup(responses, units)
    local transport = Fakes.transport(responses)
    local api = Api:new{ transport = transport.call, json = Fakes.json }
    local store = Fakes.store()
    local ledger = Ledger:new{ store = store }
    local remembered = units
    local engine = ReadingSync:new{
        api = api, ledger = ledger, opts = ALL_ON, now = function() return 500 end,
        units = { get = function() return remembered end,
                  set = function(v) remembered = v end },
    }
    return engine, transport, ledger, function() return remembered end
end

local function entry(max, extra, link)
    local record = Reading.newRecord({ title = "Diario para estoicos" }, max, 0)
    record.active = true
    Reading.refresh(record, nil, 0)
    for k, v in pairs(extra or {}) do record[k] = v end
    return { key = "a218", record = record,
             link = link or { literal_id = BOOK, isbn13 = "9788429195828" } }
end

local PAGE_RECORD = { id = "rp1", bookId = BOOK, progress = 381,
                      capacity = 416, unit = "Page", completed = false }

describe("literal.reading_sync", function()
    it("makes no request when nothing changed", function()
        local engine, t = setup({})
        local e = entry(0.5, { sent = { fraction = 0.5,
                                        status = Reading.STATUS_READING } })
        local report = engine:run({ e })
        assert.equal(0, #t.requests)
        assert.equal(0, report.considered)
    end)

    it("updates the existing record in its own scale", function()
        local engine, t, ledger = setup({
            progresses({ PAGE_RECORD }),
            states({ [BOOK] = "IS_READING" }),
            updated(395),
        })
        local e = entry(0.95)
        local report = engine:run({ e })
        assert.equal(3, #t.requests)
        local vars = t.requests[3].body.variables
        assert.same({ bookId = BOOK, unit = "Page", capacity = 416,
                      progress = 395, readingProgressId = "rp1" }, vars)
        assert.equal(1, report.progress_updated)
        assert.equal(0, report.status_updated)
        assert.near(0.95, e.record.sent.fraction, 1e-9)
        assert.is_true(ledger.store.flushes > 0)
        -- Same values again: nothing to do, no request.
        local again = setup({})
        assert.equal(0, again:run({ e }).considered)
    end)

    it("reads all books in one request", function()
        local engine, t = setup({
            progresses({}),
            states({ [BOOK] = "IS_READING", other = "IS_READING" }),
            updated(50), updated(30),
        }, "Percent")
        local report = engine:run({ entry(0.5),
            entry(0.3, nil, { literal_id = "other" }) })
        assert.same({ BOOK, "other" }, t.requests[1].body.variables.bookIds)
        assert.is_true(t.requests[1].body.variables.active)
        assert.equal(2, report.progress_updated)
        assert.equal(4, #t.requests)
    end)

    it("marks a started book as Reading before sending progress", function()
        local engine, t = setup({
            progresses({}), states({}), stateSet("IS_READING"), updated(12),
        }, "Percent")
        local report = engine:run({ entry(0.12) })
        assert.equal("IS_READING", t.requests[3].body.variables.readingStatus)
        assert.same({ bookId = BOOK, unit = "Percent", capacity = 100,
                      progress = 12 }, t.requests[4].body.variables)
        assert.equal(1, report.status_updated)
    end)

    it("finishes a book: full bar, then Finished, reported once", function()
        local engine, t = setup({
            progresses({ PAGE_RECORD }), states({ [BOOK] = "IS_READING" }),
            updated(416), stateSet("FINISHED"),
        })
        local e = entry(0.97)
        Reading.refresh(e.record, "complete", 10)
        local report = engine:run({ e })
        assert.equal(416, t.requests[3].body.variables.progress)
        assert.equal("FINISHED", t.requests[4].body.variables.readingStatus)
        assert.same({ "Diario para estoicos" }, report.finished)
        assert.is_false(Reading.needsSync(e.record, ALL_ON))
    end)

    it("does not touch a book finished on Literal, and stops asking",
       function()
        local engine, t = setup({
            progresses({}), states({ [BOOK] = "FINISHED" }),
        }, "Percent")
        local e = entry(0.4)
        engine:run({ e })
        assert.equal(2, #t.requests)
        assert.is_false(Reading.needsSync(e.record, ALL_ON))
    end)

    it("keeps Literal's higher value and does not retry it", function()
        local engine, t = setup({
            progresses({ PAGE_RECORD }), states({ [BOOK] = "IS_READING" }),
        })
        local e = entry(0.5)
        engine:run({ e })
        assert.equal(2, #t.requests)
        assert.is_false(Reading.needsSync(e.record, ALL_ON))
        e.record.max = 0.95 -- read past Literal's value: sent next time
        assert.is_true(Reading.needsSync(e.record, ALL_ON))
    end)

    it("sends a reset value even when lower, and reopens the book",
       function()
        local engine, t = setup({
            progresses({ PAGE_RECORD }), states({ [BOOK] = "FINISHED" }),
            stateSet("IS_READING"), updated(21),
        })
        local e = entry(1)
        Reading.refresh(e.record, "complete", 1)
        e.record.sent = { fraction = 1, status = Reading.STATUS_FINISHED }
        Reading.reset(e.record, 0.05, "complete", 2)
        engine:run({ e })
        assert.equal("IS_READING", t.requests[3].body.variables.readingStatus)
        assert.equal(21, t.requests[4].body.variables.progress)
        assert.is_nil(e.record.reset_pending)
    end)

    it("sends Percent without asking the schema, and remembers it",
       function()
        local engine, t, __, units = setup({
            progresses({}), states({ [BOOK] = "IS_READING" }),
            updated(40),
        })
        local report = engine:run({ entry(0.4) })
        assert.is_nil(report.stopped)
        assert.equal(3, #t.requests)
        assert.equal("Percent", units())
        assert.same({ bookId = BOOK, unit = "Percent", capacity = 100,
                      progress = 40 }, t.requests[3].body.variables)
    end)

    it("a new book becomes Reading even before any progress exists",
       function()
        local engine, t = setup({
            progresses({}), states({}),
            { 200, { data = { updateReadingState = { id = "s" } } } },
            updated(12),
        })
        local report = engine:run({ entry(0.12) })
        assert.is_nil(report.stopped)
        assert.equal("IS_READING", t.requests[3].body.variables.readingStatus)
        assert.equal("Percent", t.requests[4].body.variables.unit)
        assert.equal(1, report.status_updated)
        assert.equal(1, report.progress_updated)
    end)

    -- Literal's real answer (2026-12-11) when a book has no progress yet.
    local NO_PROGRESS = "Cannot read properties of null (reading 'profile')"

    it("a book with no progress on Literal gets its first one", function()
        local engine, t = setup({
            graphqlError(NO_PROGRESS),            -- the batch
            graphqlError(NO_PROGRESS),            -- the book alone
            states({ [BOOK] = "IS_READING" }),
            updated(3),
        }, "Percent")
        local e = entry(0.03)
        local report = engine:run({ e })
        assert.is_nil(report.stopped)
        assert.equal(0, report.failed)
        assert.equal(1, report.progress_updated)
        assert.same({ bookId = BOOK, unit = "Percent", capacity = 100,
                      progress = 3 }, t.requests[4].body.variables)
        assert.is_nil(e.record.last_error)
    end)

    it("asks each book alone when the batch fails, keeping records",
       function()
        local other = { literal_id = "other", isbn13 = "9780000000002" }
        local engine, t = setup({
            graphqlError(NO_PROGRESS),
            progresses({ PAGE_RECORD }),          -- BOOK alone: has a record
            graphqlError(NO_PROGRESS),            -- other alone: none
            states({ [BOOK] = "IS_READING", other = "IS_READING" }),
            updated(395),
            updated(30),
        }, "Percent")
        local a, b = entry(0.95), entry(0.3, nil, other)
        b.key = "b2"
        local report = engine:run({ a, b })
        assert.is_nil(report.stopped)
        assert.equal(2, report.progress_updated)
        assert.same({ BOOK }, t.requests[2].body.variables.bookIds)
        assert.same({ "other" }, t.requests[3].body.variables.bookIds)
        -- The existing record keeps its own scale and id.
        assert.same({ bookId = BOOK, unit = "Page", capacity = 416,
                      progress = 395, readingProgressId = "rp1" },
                    t.requests[5].body.variables)
        assert.equal("Percent", t.requests[6].body.variables.unit)
    end)

    it("does not guess when Literal cannot answer for one book", function()
        local other = { literal_id = "other", isbn13 = "9780000000002" }
        local engine, t = setup({
            graphqlError(NO_PROGRESS),
            graphqlError("Something else went wrong"), -- BOOK alone
            graphqlError(NO_PROGRESS),                 -- other alone
            states({}),
            stateSet("IS_READING"),
            updated(30),
        }, "Percent")
        local a, b = entry(0.5), entry(0.3, nil, other)
        b.key = "b2"
        local report = engine:run({ a, b })
        assert.is_nil(report.stopped)
        assert.equal(1, report.failed)
        assert.equal(1, report.progress_updated)
        assert.truthy(a.record.last_error:find("Something else", 1, true))
        for __, r in ipairs(t.requests) do
            local v = r.body.variables
            assert.is_not.equal(BOOK, v.bookId) -- nothing sent for BOOK
        end
    end)

    it("a refused shelf-state query fails the books, without stopping",
       function()
        local engine, t, ledger = setup({
            progresses({}),
            graphqlError("Cannot return null for non-nullable field"),
        }, "Percent")
        local e = entry(0.4)
        local report = engine:run({ e })
        assert.is_nil(report.stopped)
        assert.equal(1, report.failed)
        assert.equal(2, #t.requests)
        assert.truthy(e.record.last_error:find("myReadingStates", 1, true))
        assert.equal("Cannot return null for non-nullable field",
                     report.error.message)
        assert.is_true(ledger.store.flushes > 0)
        -- Retried on later syncs, at most MAX_ATTEMPTS times for the same
        -- values (no request loop).
        assert.equal(1, e.record.failures)
        e.record.failures = Reading.MAX_ATTEMPTS
        assert.is_false(Reading.needsSync(e.record, ALL_ON))
    end)

    it("a refused book does not stop the others", function()
        local other = { literal_id = "other", isbn13 = "9780000000002" }
        local engine, t = setup({
            progresses({}), states({}),
            graphqlError("Book is not available"),
            { 200, { data = { updateReadingState = { id = "s2" } } } },
            updated(30),
        }, "Percent")
        local a, b = entry(0.4), entry(0.3, nil, other)
        b.key = "b2"
        local report = engine:run({ a, b })
        assert.is_nil(report.stopped)
        assert.equal(1, report.failed)
        assert.equal(1, report.progress_updated)
        assert.equal("other", t.requests[4].body.variables.bookId)
        assert.equal("Book is not available", report.error.message)
    end)

    it("a server error on the first percent progress tries pages once",
       function()
        local engine, t, __, units = setup({
            progresses({}), states({ [BOOK] = "IS_READING" }),
            { 500, { errors = { { message = "Internal server error" } } } },
            { 200, { data = { book = { id = BOOK, pageCount = 416 } } } },
            updated(166),
        })
        local report = engine:run({ entry(0.4) })
        assert.is_nil(report.stopped)
        assert.equal(1, report.progress_updated)
        assert.same({ bookId = BOOK, unit = "Page", capacity = 416,
                      progress = 166 }, t.requests[5].body.variables)
        assert.is_nil(units()) -- not remembered: it may work next time
    end)

    it("a failed status change is not retried as pages", function()
        local engine, t = setup({
            progresses({}), states({}),
            graphqlError("Cannot change the status"),
        })
        local e = entry(0.4)
        local report = engine:run({ e })
        assert.equal(3, #t.requests)
        assert.equal(1, report.failed)
        assert.is_nil(report.stopped)
    end)

    it("still stops on a network error", function()
        local engine = setup({ { nil, "timeout" } })
        local report = engine:run({ entry(0.4) })
        assert.equal(Sync.STOP_CONNECTION, report.stopped)
        assert.equal("readingProgresses", report.error.op)
    end)

    it("falls back to the edition's pages when percent is rejected",
       function()
        local engine, t, ledger, units = setup({
            progresses({}), states({ [BOOK] = "IS_READING" }),
            { 400, { errors = { { message = 'Variable "$unit" got invalid '
                .. 'value "Percent"; Value "Percent" does not exist in '
                .. '"ReadingProgressUnit" enum.',
                extensions = { code = "BAD_USER_INPUT" } } } } },
            { 200, { data = { book = { id = BOOK, pageCount = 416 } } } },
            updated(208),
        })
        local e = entry(0.5)
        engine:run({ e })
        assert.is_false(units())
        assert.same({ bookId = BOOK, unit = "Page", capacity = 416,
                      progress = 208 }, t.requests[5].body.variables)
        assert.equal(416, e.link.page_count)
        assert.equal(0, e.record.failures or 0)
        assert.is_true(ledger.store.flushes > 0)
    end)

    it("treats a missing pageCount field as no page count", function()
        local engine = setup({
            progresses({}), states({ [BOOK] = "IS_READING" }),
            graphqlError('Cannot query field "pageCount" on type "Book".'),
        }, false)
        local e = entry(0.5)
        local report = engine:run({ e })
        assert.equal(1, report.no_scale)
        assert.is_nil(report.stopped)
        assert.is_true(e.link.page_count_checked)
    end)

    it("reports books without any usable scale", function()
        local engine, t = setup({
            progresses({}), states({ [BOOK] = "IS_READING" }),
            { 200, { data = { book = Fakes.json.null } } },
        }, false)
        local e = entry(0.5)
        local report = engine:run({ e })
        assert.equal(1, report.no_scale)
        assert.equal(3, #t.requests)
        -- Not retried until the reading moves on.
        assert.is_false(Reading.needsSync(e.record, ALL_ON))
    end)

    it("stops on a rejected session and keeps everything pending",
       function()
        local engine = setup({ graphqlError("Unauthenticated user") })
        local e = entry(0.5)
        local report = engine:run({ e })
        assert.equal(Sync.STOP_AUTH, report.stopped)
        assert.is_nil(e.record.sent)
        assert.is_true(Reading.needsSync(e.record, ALL_ON))
    end)

    it("stops on a lost connection mid-run; the retry is harmless",
       function()
        local engine = setup({
            progresses({ PAGE_RECORD }), states({ [BOOK] = "IS_READING" }),
            { nil, "timeout" },
        })
        local e = entry(0.95)
        local report = engine:run({ e })
        assert.equal(Sync.STOP_CONNECTION, report.stopped)
        assert.is_true(Reading.needsSync(e.record, ALL_ON))
        -- Next run sends the same absolute value: no duplicate is possible.
        local retry, t = setup({
            progresses({ PAGE_RECORD }), states({ [BOOK] = "IS_READING" }),
            updated(395),
        })
        retry:run({ e })
        assert.equal(395, t.requests[3].body.variables.progress)
    end)

    it("stops on rate limiting and server errors", function()
        local engine = setup({ { 429, "" } })
        assert.equal(Sync.STOP_RATE_LIMIT, engine:run({ entry(0.5) }).stopped)
        local engine2 = setup({ { 503, "" } })
        assert.equal(Sync.STOP_CONNECTION, engine2:run({ entry(0.5) }).stopped)
    end)

    it("isolates an API error to its book and gives up after 3 tries",
       function()
        local function run()
            local engine, t = setup({
                progresses({}), states({ [BOOK] = "IS_READING",
                                         other = "IS_READING" }),
                graphqlError("Book not found"), updated(30),
            }, "Percent")
            local bad = entry(0.5)
            local good = entry(0.3, nil, { literal_id = "other" })
            return engine:run({ bad, good }), t, bad, good
        end
        local report, __, bad, good = run()
        assert.equal(1, report.failed)
        assert.equal(1, report.progress_updated)
        assert.equal(1, bad.record.failures)
        assert.is_false(Reading.needsSync(good.record, ALL_ON))
        bad.record.failures = Reading.MAX_ATTEMPTS
        assert.is_false(Reading.needsSync(bad.record, ALL_ON))
    end)

    it("cancels before any request when asked", function()
        local engine, t = setup({})
        engine.progress = function() return false end
        local report = engine:run({ entry(0.5) })
        assert.equal(Sync.STOP_CANCELLED, report.stopped)
        assert.equal(0, #t.requests)
    end)

    it("does not read states when status sync is off", function()
        local engine, t = setup({ progresses({}), updated(50) }, "Percent")
        engine.opts = { progress_sync = true, never_decrease = true }
        engine:run({ entry(0.5) })
        assert.equal(2, #t.requests)
    end)
end)
