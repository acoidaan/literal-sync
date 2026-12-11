local Api = require("literal/api")
local Annotations = require("literal/annotations")
local Ledger = require("literal/ledger")
local Sync = require("literal/sync")
local Fakes = require("fakes")

local BOOK_ID = "cldajryig10724500hha1gb1qsg6"
local LINK = { literal_id = BOOK_ID, title = "Diario para estoicos" }

local function identity(s) return s end

local function hl(datetime, text, extra)
    local a = { datetime = datetime, drawer = "lighten", text = text,
                pos0 = "p0-" .. datetime, pos1 = "p1-" .. datetime,
                pageno = 377 }
    for k, v in pairs(extra or {}) do a[k] = v end
    return a
end

local function book(annotations, link, key)
    return {
        info = { key = key or "a218", title = "Diario para estoicos" },
        items = Annotations.extract(annotations, identity),
        link = link == nil and LINK or link or nil,
    }
end

local function ok_moments(list)
    return { 200, { data = { momentsByHandleAndBookId = list or {} } } }
end

local function ok_created(id, quote)
    return { 200, { data = { createMoment = { id = id, quote = quote } } } }
end

local function setup(responses, opts)
    opts = opts or {}
    local transport = Fakes.transport(responses)
    local api = Api:new{ transport = transport.call, json = Fakes.json,
                         token = "tok" }
    local store = opts.store or Fakes.store()
    local ledger = Ledger:new{ store = store }
    local slept = {}
    local sync = Sync:new{
        api = api, ledger = ledger, handle = "reader",
        export_notes = opts.export_notes,
        now = function() return 1000 end,
        sleep = function(s) table.insert(slept, s) end,
        progress = opts.progress,
    }
    return sync, transport, ledger, store, slept
end

local function ops(transport)
    local names = {}
    for _, r in ipairs(transport.requests) do
        table.insert(names, r.body.query:match("(%a+)%(") )
    end
    return names
end

describe("literal.sync", function()
    it("uploads new highlights and reports real counters", function()
        local sync, t, ledger = setup({ ok_moments(),
            ok_created("m1"), ok_created("m2") })
        local report = sync:run({ book({ hl("1", "Uno."), hl("2", "Dos.") }) })
        assert.same({ uploaded = 2, already = 0, pending = 0, failed = 0,
                      not_linked = 0 }, report)
        assert.equal("m1", ledger:getHighlight("1|p0-1|p1-1").moment_id)
        assert.equal(Ledger.SYNCED, ledger:getHighlight("2|p0-2|p1-2").state)
        local vars = t.requests[2].body.variables
        assert.equal(BOOK_ID, vars.bookId)
        assert.equal("Uno.", vars.quote)
        assert.equal("p. 377", vars.where)
        assert.equal("reader", t.requests[1].body.variables.handle)
    end)

    it("does not send personal notes unless enabled", function()
        local sync, t = setup({ ok_moments(), ok_created("m1") })
        sync:run({ book({ hl("1", "Uno.", { note = "privada" }) }) })
        assert.is_nil(t.requests[2].body.variables.note)

        local sync2, t2 = setup({ ok_moments(), ok_created("m1") },
                                { export_notes = true })
        sync2:run({ book({ hl("1", "Uno.", { note = "  mía " }) }) })
        assert.equal("mía", t2.requests[2].body.variables.note)
    end)

    it("sends Unicode and line breaks exactly", function()
        local quote = "«Él dijo:\n¿Por qué?» — 你好"
        local sync, t = setup({ ok_moments(), ok_created("m1") })
        sync:run({ book({ hl("1", quote) }) })
        assert.equal(quote, t.requests[2].body.variables.quote)
    end)

    it("adopts highlights already on Literal (real case »， vs »)", function()
        local local_text = "«Si todos tus instintos están equivocados, "
            .. "entonces lo opuesto tendría que estar bien»,"
        local remote_text = "«Si todos tus instintos están equivocados, "
            .. "entonces lo opuesto tendría que estar bien»"
        local sync, t, ledger = setup({ ok_moments({
            { id = "cmxheknb416385905vs9eeg1j7ny", quote = remote_text } }) })
        local report = sync:run({ book({ hl("2026-12-10 10:59:09", local_text) }) })
        assert.same({ "momentsByHandleAndBookId" }, ops(t))
        assert.equal(1, report.already)
        assert.equal(0, report.uploaded)
        local record = ledger:getHighlight(
            "2026-12-10 10:59:09|p0-2026-12-10 10:59:09|p1-2026-12-10 10:59:09")
        assert.equal("cmxheknb416385905vs9eeg1j7ny", record.moment_id)
        assert.is_true(record.adopted)
    end)

    it("is idempotent: a second run makes no request at all", function()
        local store = Fakes.store()
        local sync = setup({ ok_moments(), ok_created("m1") }, { store = store })
        sync:run({ book({ hl("1", "Uno.") }) })
        local again, t2 = setup({}, { store = store })
        local report = again:run({ book({ hl("1", "Uno.") }) })
        assert.equal(0, #t2.requests)
        assert.same({ uploaded = 0, already = 1, pending = 0, failed = 0,
                      not_linked = 0 }, report)
    end)

    it("uploads only the new highlight after earlier syncs", function()
        local store = Fakes.store()
        setup({ ok_moments(), ok_created("m1") }, { store = store })
            :run({ book({ hl("1", "Uno.") }) })
        local sync, t = setup({ ok_moments({ { id = "m1", quote = "Uno." } }),
            ok_created("m2") }, { store = store })
        local report = sync:run({ book({ hl("1", "Uno."), hl("2", "Dos.") }) })
        assert.equal("Dos.", t.requests[2].body.variables.quote)
        assert.equal(1, report.uploaded)
        assert.equal(1, report.already)
    end)

    it("publishes a quote highlighted twice only once", function()
        local sync, t, ledger = setup({ ok_moments(), ok_created("m1") })
        local report = sync:run({ book({ hl("1", "Misma frase."),
                                         hl("2", " Misma\nfrase. ") }) })
        assert.equal(2, #t.requests)
        assert.equal(1, report.uploaded)
        local dup = ledger:getHighlight("2|p0-2|p1-2")
        assert.equal(Ledger.SYNCED, dup.state)
        assert.equal("m1", dup.moment_id)
    end)

    describe("interrupted connection", function()
        it("keeps an unanswered upload in_flight and stops", function()
            local sync, t, ledger = setup({ ok_moments(), ok_created("m1"),
                { nil, "timeout" } })
            local report = sync:run({ book({ hl("1", "Uno."), hl("2", "Dos."),
                                             hl("3", "Tres.") }) })
            assert.equal(3, #t.requests)            -- "Tres." never sent
            assert.equal(Sync.STOP_CONNECTION, report.stopped)
            assert.equal(Ledger.IN_FLIGHT, ledger:getHighlight("2|p0-2|p1-2").state)
            assert.same({ 1, 2, 0 }, { report.uploaded, report.pending,
                                       report.failed })
        end)

        it("next run adopts it if Literal had received it", function()
            local store = Fakes.store()
            setup({ ok_moments(), { nil, "timeout" } }, { store = store })
                :run({ book({ hl("1", "Uno.") }) })
            local sync, t, ledger = setup({ ok_moments({
                { id = "m-late", quote = "Uno." } }) }, { store = store })
            local report = sync:run({ book({ hl("1", "Uno.") }) })
            assert.equal(1, #t.requests)              -- no second upload
            assert.equal("m-late", ledger:getHighlight("1|p0-1|p1-1").moment_id)
            assert.equal(1, report.already)
        end)

        it("next run uploads it if Literal had not received it", function()
            local store = Fakes.store()
            setup({ ok_moments(), { 503, "down" } }, { store = store })
                :run({ book({ hl("1", "Uno.") }) })
            local sync, t = setup({ ok_moments(), ok_created("m1") },
                                  { store = store })
            local report = sync:run({ book({ hl("1", "Uno.") }) })
            assert.equal(2, #t.requests)
            assert.equal(1, report.uploaded)
        end)

        it("treats a createMoment answer without id as in_flight", function()
            local sync, _, ledger = setup({ ok_moments(), { 200, { data = {
                createMoment = Fakes.json.null } } } })
            local report = sync:run({ book({ hl("1", "Uno.") }) })
            assert.equal(Sync.STOP_CONNECTION, report.stopped)
            assert.equal(Ledger.IN_FLIGHT, ledger:getHighlight("1|p0-1|p1-1").state)
        end)
    end)

    it("survives a KOReader restart: state is flushed after each step", function()
        local store = Fakes.store()
        local sync = setup({ ok_moments(), ok_created("m1"),
            { nil, "killed" } }, { store = store })
        sync:run({ book({ hl("1", "Uno."), hl("2", "Dos.") }) })
        -- "Restart": a new ledger reads only what was flushed to the store.
        local reopened = Ledger:new{ store = Fakes.store(store.data) }
        assert.is_true(reopened:isSynced("1|p0-1|p1-1"))
        assert.equal(Ledger.IN_FLIGHT, reopened:getHighlight("2|p0-2|p1-2").state)
    end)

    describe("errors", function()
        it("stops on an auth error without marking anything failed", function()
            local sync, _, ledger = setup({ ok_moments(), { 200, {
                data = Fakes.json.null,
                errors = { { message = "Unauthenticated user" } } } } })
            local report = sync:run({ book({ hl("1", "Uno.") }) })
            assert.equal(Sync.STOP_AUTH, report.stopped)
            assert.is_nil(ledger:getHighlight("1|p0-1|p1-1"))
            assert.same({ 0, 1, 0 }, { report.uploaded, report.pending,
                                       report.failed })
        end)

        it("stops on rate limiting while reading", function()
            local sync = setup({ { 429, "" } })
            local report = sync:run({ book({ hl("1", "Uno.") }) })
            assert.equal(Sync.STOP_RATE_LIMIT, report.stopped)
            assert.equal(1, report.pending)
        end)

        it("retries reads twice with backoff, then stops", function()
            local sync, t, _, _, slept = setup({ { nil, "a" }, { nil, "b" },
                { nil, "c" } })
            local report = sync:run({ book({ hl("1", "Uno.") }) })
            assert.equal(3, #t.requests)
            assert.same({ 2, 4 }, slept)
            assert.equal(Sync.STOP_CONNECTION, report.stopped)
        end)

        it("recovers when a read retry succeeds", function()
            local sync, _, _, _, slept = setup({ { nil, "a" }, ok_moments(),
                ok_created("m1") })
            local report = sync:run({ book({ hl("1", "Uno.") }) })
            assert.same({ 2 }, slept)
            assert.equal(1, report.uploaded)
        end)

        it("skips a book whose moments Literal refuses, and goes on",
           function()
            local other = { literal_id = "other-book", title = "Otro" }
            local sync, t = setup({
                { 200, { data = Fakes.json.null,
                         errors = { { message = "Book not found" } } } },
                ok_moments(), ok_created("m9"),
            })
            local report = sync:run({
                book({ hl("1", "Uno.") }),
                book({ hl("2", "Dos.") }, other, "b2"),
            })
            assert.is_nil(report.stopped)
            assert.equal(1, report.uploaded)
            assert.equal(1, report.pending) -- the refused book stays pending
            assert.equal("Book not found", report.error.message)
            assert.equal(3, #t.requests)
        end)

        it("marks a rejected highlight failed and continues", function()
            local sync, _, ledger = setup({ ok_moments(),
                { 200, { data = Fakes.json.null,
                         errors = { { message = "quote too long" } } } },
                ok_created("m2") })
            local report = sync:run({ book({ hl("1", "Uno."), hl("2", "Dos.") }) })
            local record = ledger:getHighlight("1|p0-1|p1-1")
            assert.equal(Ledger.FAILED, record.state)
            assert.equal("createMoment · graphql · HTTP 200: quote too long",
                         record.last_error)
            assert.same({ 1, 0, 1 }, { report.uploaded, report.pending,
                                       report.failed })
            assert.is_nil(report.stopped)
            assert.equal("quote too long", report.error.message)
        end)

        it("gives up on a highlight after MAX_ATTEMPTS failures", function()
            local store = Fakes.store{ highlights = {
                ["1|p0-1|p1-1"] = { state = Ledger.FAILED,
                                    attempts = Sync.MAX_ATTEMPTS } } }
            local sync, t = setup({}, { store = store })
            local report = sync:run({ book({ hl("1", "Uno.") }) })
            assert.equal(0, #t.requests)
            assert.equal(1, report.failed)
        end)

        it("handles an unexpected moments response", function()
            local sync = setup({ { 200, { data = { other = true } } },
                { 200, "<html>" }, { 200, "{}" } })
            local report = sync:run({ book({ hl("1", "Uno.") }) })
            assert.equal(Sync.STOP_CONNECTION, report.stopped)
            assert.equal(1, report.pending)
        end)
    end)

    it("counts unlinked books as pending without any request", function()
        local sync, t = setup({})
        local report = sync:run({
            book({ hl("1", "Uno."), hl("2", "Dos.") }, false, "k1"),
            book({}, false, "k2"),
        })
        assert.equal(0, #t.requests)
        assert.same({ uploaded = 0, already = 0, pending = 2, failed = 0,
                      not_linked = 1 }, report)
    end)

    it("syncs several books and stops all of them on a connection loss",
       function()
        local sync, t = setup({ ok_moments(), ok_created("m1"),
            { nil, "wifi off" }, { nil, "wifi off" }, { nil, "wifi off" } })
        local report = sync:run({
            book({ hl("1", "Uno.") }, nil, "k1"),
            book({ hl("2", "Dos.") }, { literal_id = "other" }, "k2"),
            book({ hl("3", "Tres.") }, { literal_id = "third" }, "k3"),
        })
        -- k1: read + upload; k2: read + 2 retries; k3: never contacted.
        assert.equal(5, #t.requests)
        for i = 3, 5 do
            assert.equal("other", t.requests[i].body.variables.bookId)
        end
        assert.equal(Sync.STOP_CONNECTION, report.stopped)
        assert.same({ 1, 2 }, { report.uploaded, report.pending })
    end)

    it("can be cancelled between highlights", function()
        local calls = 0
        local sync, t = setup({ ok_moments(), ok_created("m1") }, {
            progress = function()
                calls = calls + 1
                return calls < 3
            end,
        })
        local report = sync:run({ book({ hl("1", "Uno."), hl("2", "Dos.") }) })
        assert.equal(Sync.STOP_CANCELLED, report.stopped)
        assert.equal(2, #t.requests)
        assert.same({ 1, 1 }, { report.uploaded, report.pending })
    end)

    it("never modifies the local annotations", function()
        local annotations = { hl("1", "Uno.", { note = "n" }) }
        local snapshot = Fakes.json.encode(annotations)
        local sync = setup({ ok_moments(), ok_created("m1") })
        sync:run({ book(annotations) })
        assert.equal(snapshot, Fakes.json.encode(annotations))
    end)
end)
