local Api = require("literal/api")
local Books = require("literal/books")
local Ledger = require("literal/ledger")
local Fakes = require("fakes")

local DIARIO = {
    id = "cldajryig10724500hha1gb1qsg6", title = "Diario para estoicos",
    isbn13 = "9788429195828", publisher = "Reverte-Management",
    publishedDate = "2020-10-16T00:00:00.000Z",
    authors = { { name = "Ryan Holiday" }, { name = "Stephen Hanselman" } },
}

-- Titles returned by the real searchBookV2 on 2026-12-10 (public data).
local function realNoisyResults()
    local list = {
        { id = "x1", title = "Un diario para recordarte ",
          authors = { { name = "Jairo Guerrero" } } },
        { id = "x2", title = "Suporte diário para profissionais de saúde",
          isbn13 = "9786587506562",
          authors = { { name = "Ministérios Pão Diário" } } },
        { id = "x3", title = "Soy Una Niña Rebelde. Un Diario Para Iniciar Revoluciones",
          authors = { { name = "Elena Favilli" } } },
        { id = "x4", title = "Diario de Diabetes: Diabetes Journal in Spanish",
          authors = { { name = "Buzzler Publishing" } } },
        { id = "x5", title = "Diario Reflexivo para el Caballero de la Armadura Oxidada",
          authors = { { name = "Alexander Madrigal" } } },
    }
    table.insert(list, 3, DIARIO) -- not first on purpose
    return list
end

local INFO = {
    key = "a218c0d7", title = "Diario para estoicos",
    authors = { "Ryan Holiday", "Stephen Hanselman" },
    identifiers = "uuid:7c17bc9f\ncalibre:7c17bc9f",
}

describe("literal.books ISBN", function()
    it("validates ISBN-13 and ISBN-10 check digits", function()
        assert.is_true(Books.isValidIsbn13("9788429195828"))
        assert.is_false(Books.isValidIsbn13("9788429195829"))
        assert.is_true(Books.isValidIsbn10("0306406152"))
        assert.is_true(Books.isValidIsbn10("080442957X"))
        assert.is_false(Books.isValidIsbn10("0306406153"))
    end)

    it("converts ISBN-10 to ISBN-13", function()
        assert.equal("9780306406157", Books.isbn10To13("0306406152"))
    end)

    it("parses the identifier formats crengine/Calibre produce", function()
        assert.same({ "9788429195828" },
            Books.parseIsbns("uuid:7c17\ncalibre:7c17\nisbn:9788429195828"))
        assert.same({ "9788429195828" },
            Books.parseIsbns("ISBN:978-84-291-9582-8"))
        assert.same({ "9788429195828" },
            Books.parseIsbns("urn:isbn:9788429195828"))
        assert.same({ "9780306406157" }, Books.parseIsbns("0-306-40615-2"))
        assert.same({ "9788429195828" },
            Books.parseIsbns("isbn:9788429195828\nISBN:9788429195828"))
    end)

    it("ignores uuids, calibre ids and invalid numbers", function()
        assert.same({}, Books.parseIsbns(
            "uuid:7c17bc9f-dae9-4f54-8f6b-d73917011fc6\n"
            .. "calibre:7c17bc9f-dae9-4f54-8f6b-d73917011fc6"))
        assert.same({}, Books.parseIsbns("isbn:9788429195829"))
        assert.same({}, Books.parseIsbns("amazon:B08L5YJ3XQ"))
        assert.same({}, Books.parseIsbns(nil))
    end)
end)

describe("literal.books ranking", function()
    it("puts the right edition first among real noisy results", function()
        local ranked = Books.rank(realNoisyResults(), INFO)
        assert.equal(DIARIO.id, ranked[1].id)
        assert.is_true(#ranked <= Books.MAX_CANDIDATES)
    end)

    it("drops results without id and unrelated titles", function()
        local ranked = Books.rank({ { title = "Diario para estoicos" },
            { id = "z", title = "Cocina vegana", authors = {} } }, INFO)
        assert.same({}, ranked)
    end)

    it("builds the search query from title and first author", function()
        assert.equal("Diario para estoicos Ryan Holiday",
                     Books.searchQuery(INFO))
    end)

    it("describes an edition in one line", function()
        assert.equal("Diario para estoicos — Ryan Holiday, Stephen Hanselman"
            .. " · Reverte-Management · 2020 · ISBN 9788429195828",
            Books.describe(DIARIO))
    end)
end)

describe("literal.books resolve", function()
    local function setup(responses, store)
        local transport = Fakes.transport(responses)
        local api = Api:new{ transport = transport.call, json = Fakes.json }
        local ledger = Ledger:new{ store = store or Fakes.store() }
        return api, ledger, transport
    end

    local function run(api, ledger, info, prompt, extra)
        local result = {}
        local o = { api = api, ledger = ledger, info = info,
            now = function() return 1000 end, prompt = prompt,
            done = function(link, err, reason)
                result.called = true
                result.link, result.err, result.reason = link, err, reason
            end }
        for k, v in pairs(extra or {}) do o[k] = v end
        Books.resolve(o)
        return result
    end

    it("uses a saved link without any request", function()
        local api, ledger, t = setup({})
        ledger:setLink(INFO.key, { literal_id = "saved" })
        local r = run(api, ledger, INFO, {})
        assert.equal("saved", r.link.literal_id)
        assert.equal(0, #t.requests)
    end)

    it("links an exact ISBN match without asking", function()
        local info = { key = "k", title = "Diario para estoicos",
            authors = {}, identifiers = "isbn:9788429195828" }
        local api, ledger, t = setup({ { 200, { data = { book = DIARIO } } } })
        local r = run(api, ledger, info, {
            chooseCandidate = function() error("must not ask") end,
        })
        assert.equal(DIARIO.id, r.link.literal_id)
        assert.equal("isbn", r.link.source)
        assert.equal(DIARIO.id, ledger:getLink("k").literal_id)
        assert.equal(1, #t.requests)
    end)

    it("links an unambiguous title and author match without asking",
       function()
        local api, ledger = setup({
            { 200, { data = { searchBookV2 = realNoisyResults() } } } })
        local r = run(api, ledger, INFO, {
            chooseCandidate = function() error("must not ask") end,
        })
        assert.equal(DIARIO.id, r.link.literal_id)
        assert.equal("title_author", r.link.source)
    end)

    it("asks when two editions match title and author", function()
        local other = { id = "ed2", title = "Diario para estoicos",
            publisher = "Otra", authors = { { name = "Ryan Holiday" } } }
        local api, ledger = setup({
            { 200, { data = { searchBookV2 = { DIARIO, other } } } } })
        local shown
        local r = run(api, ledger, INFO, {
            chooseCandidate = function(candidates, _, pick)
                shown = candidates
                pick(nil)
            end,
        })
        assert.equal(2, #shown)
        assert.is_true(r.called)
        assert.is_nil(r.link)
        assert.is_nil(ledger:getLink(INFO.key))
    end)

    it("never asks in unattended mode: ambiguous books stay unlinked",
       function()
        local other = { id = "ed2", title = "Diario para estoicos",
            authors = { { name = "Ryan Holiday" } } }
        local api, ledger = setup({
            { 200, { data = { searchBookV2 = { DIARIO, other } } } } })
        local r = run(api, ledger, INFO, {}, { unattended = true })
        assert.is_nil(r.link)
        assert.is_nil(r.err)
        assert.equal("ambiguous", r.reason)
        assert.is_nil(ledger:getLink(INFO.key))
    end)

    it("does not auto-link a different title by the same author", function()
        local api, ledger = setup({ { 200, { data = { searchBookV2 = {
            { id = "o", title = "El obstáculo es el camino",
              authors = { { name = "Ryan Holiday" } } } } } } } })
        local r = run(api, ledger, INFO, {}, { unattended = true })
        assert.equal("ambiguous", r.reason)
    end)

    it("offers the ISBN match first when changing the edition", function()
        local info = { key = "k", title = "Diario para estoicos",
            authors = { "Ryan Holiday" }, identifiers = "isbn:9788429195828" }
        local api, ledger, t = setup({
            { 200, { data = { book = DIARIO } } },
            { 200, { data = { searchBookV2 = realNoisyResults() } } },
        })
        ledger:setLink("k", { literal_id = "old" })
        local first
        local r = run(api, ledger, info, {
            chooseCandidate = function(candidates, query, pick)
                assert.equal("Diario para estoicos Ryan Holiday", query)
                first = candidates[1]
                pick(candidates[2])
            end,
        }, { ignore_link = true })
        assert.equal(DIARIO.id, first.id)
        assert.equal("search", r.link.source)
        assert.equal(2, #t.requests)
    end)

    it("lets the user search again with other text", function()
        local api, ledger, t = setup({
            { 200, { data = { searchBookV2 = {} } } },
            { 200, { data = { searchBookV2 = { DIARIO } } } },
        })
        local rounds = 0
        local r = run(api, ledger, INFO, {
            chooseCandidate = function(candidates, _, pick, again)
                rounds = rounds + 1
                if rounds == 1 then
                    assert.same({}, candidates)
                    return again("Holiday estoicos")
                end
                pick(candidates[1])
            end,
        })
        assert.equal(DIARIO.id, r.link.literal_id)
        assert.equal("Holiday estoicos", t.requests[2].body.variables.query)
    end)

    it("falls through to search when the ISBN is unknown", function()
        local info = { key = "k", title = "Diario para estoicos",
            authors = {}, identifiers = "isbn:9780306406157" }
        local api, ledger = setup({
            { 200, { data = { book = Fakes.json.null } } },
            { 200, { data = { searchBookV2 = { DIARIO } } } },
        })
        local r = run(api, ledger, info, {
            chooseCandidate = function(c, _, pick) pick(c[1]) end })
        assert.equal("search", r.link.source)
    end)

    it("stops on API errors without linking", function()
        local api, ledger = setup({ { 200, { data = Fakes.json.null,
            errors = { { message = "Unauthenticated user" } } } } })
        local r = run(api, ledger, INFO, {})
        assert.equal(Api.ERR_AUTH, r.err.kind)
        assert.is_nil(ledger:getLink(INFO.key))
    end)

    it("chooses again when asked to ignore the saved link", function()
        local api, ledger = setup({
            { 200, { data = { searchBookV2 = { DIARIO } } } } })
        ledger:setLink(INFO.key, { literal_id = "old" })
        local r = run(api, ledger, INFO, {
            chooseCandidate = function(c, _, pick) pick(c[1]) end,
        }, { ignore_link = true })
        assert.equal(DIARIO.id, r.link.literal_id)
    end)
end)

describe("literal.ledger", function()
    it("persists links and highlight states", function()
        local store = Fakes.store()
        local ledger = Ledger:new{ store = store }
        ledger:setLink("k", { literal_id = "b", local_title = "Z" })
        ledger:setLink("j", { literal_id = "c", local_title = "A" })
        ledger:setHighlight("fp1", { book = "k", state = Ledger.SYNCED })
        ledger:flush()
        local reopened = Ledger:new{ store = store }
        assert.equal("b", reopened:getLink("k").literal_id)
        assert.is_true(reopened:isSynced("fp1"))
        local links = reopened:links()
        assert.equal("j", links[1].key)
        reopened:removeLink("k")
        assert.is_nil(reopened:getLink("k"))
    end)

    it("derives pending items from the synced state", function()
        local ledger = Ledger:new{ store = Fakes.store() }
        ledger:setHighlight("a", { state = Ledger.SYNCED })
        ledger:setHighlight("b", { state = Ledger.IN_FLIGHT })
        ledger:setHighlight("c", { state = Ledger.FAILED })
        local pending = ledger:pendingOf({ { fingerprint = "a" },
            { fingerprint = "b" }, { fingerprint = "c" }, { fingerprint = "d" } })
        assert.equal(3, #pending)
    end)
end)
