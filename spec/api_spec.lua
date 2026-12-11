local Api = require("literal/api")
local Fakes = require("fakes")

local function newApi(responses, extra)
    local transport = Fakes.transport(responses)
    local o = { transport = transport.call, json = Fakes.json }
    for k, v in pairs(extra or {}) do o[k] = v end
    return Api:new(o), transport
end

local BOOK = {
    id = "cldajryig10724500hha1gb1qsg6", title = "Diario para estoicos",
    isbn13 = "9788429195828", isbn10 = Fakes.json.null,
    authors = { { name = "Ryan Holiday" }, { name = "Stephen Hanselman" } },
}

describe("literal.api", function()
    describe("login", function()
        it("returns token and handle, and sends no Authorization", function()
            local api, t = newApi({ { 200, { data = { login = {
                token = "tok", profile = { id = "p1", handle = "reader" },
            } } } } }, { token = "old" })
            local session = assert(api:login("a@b.c", "pw"))
            assert.same({ token = "tok", handle = "reader", profile_id = "p1" },
                        session)
            assert.is_nil(t.requests[1].headers["Authorization"])
            assert.same({ email = "a@b.c", password = "pw" },
                        t.requests[1].body.variables)
        end)

        it("reports wrong credentials as a GraphQL error", function()
            local api = newApi({ { 200, { data = Fakes.json.null,
                errors = { { message = "Invalid email or password" } } } } })
            local session, err = api:login("a@b.c", "bad")
            assert.is_nil(session)
            assert.equal(Api.ERR_GRAPHQL, err.kind)
            assert.equal("Invalid email or password", err.message)
        end)

        it("rejects a response without token", function()
            local api = newApi({ { 200, { data = { login = {
                token = Fakes.json.null, profile = { handle = "x" } } } } } })
            local _, err = api:login("a@b.c", "pw")
            assert.equal(Api.ERR_RESPONSE, err.kind)
        end)
    end)

    describe("error classification", function()
        it("detects Literal's real auth error (HTTP 200 + errors)", function()
            local api = newApi({ { 200, { data = { book = Fakes.json.null },
                errors = { { message = "Unauthenticated user" } } } } },
                { token = "bad" })
            local _, err = api:bookByIsbn("9788429195828")
            assert.equal(Api.ERR_AUTH, err.kind)
            assert.is_false(Api.isAmbiguous(err))
        end)

        it("maps HTTP 401 to auth", function()
            local api = newApi({ { 401, "nope" } })
            local _, err = api:searchBooks("x")
            assert.equal(Api.ERR_AUTH, err.kind)
        end)

        it("maps 429 to rate limit and 5xx to an ambiguous server error",
           function()
            local api = newApi({ { 429, "" }, { 503, "<html>" } })
            local _, err1 = api:searchBooks("x")
            local _, err2 = api:createMoment{ book_id = "b", quote = "q" }
            assert.equal(Api.ERR_RATE_LIMIT, err1.kind)
            assert.equal(Api.ERR_SERVER, err2.kind)
            assert.is_true(Api.isAmbiguous(err2))
        end)

        it("treats a network failure as ambiguous", function()
            local api = newApi({ { nil, "timeout" } })
            local _, err = api:createMoment{ book_id = "b", quote = "q" }
            assert.equal(Api.ERR_NETWORK, err.kind)
            assert.equal("timeout", err.message)
            assert.is_true(Api.isAmbiguous(err))
        end)

        it("treats a non-JSON 200 body as an ambiguous response error",
           function()
            local api = newApi({ { 200, "<html>captive portal</html>" } })
            local _, err = api:momentsForBook("b", "h")
            assert.equal(Api.ERR_RESPONSE, err.kind)
            assert.is_true(Api.isAmbiguous(err))
        end)

        it("treats createMoment without id as ambiguous", function()
            local api = newApi({ { 200, { data = {
                createMoment = Fakes.json.null } } } })
            local _, err = api:createMoment{ book_id = "b", quote = "q" }
            assert.is_true(Api.isAmbiguous(err))
        end)

        it("treats a 400 with GraphQL errors as a GraphQL error", function()
            -- Literal's real answer to an invalid enum value (2026-12-11).
            local api = newApi({ { 400, { errors = { {
                message = 'Variable "$unit" got invalid value "Percentage"; '
                    .. 'Value "Percentage" does not exist in '
                    .. '"ReadingProgressUnit" enum.',
                extensions = { code = "BAD_USER_INPUT" } } } } } })
            local _, err = api:updateReadingProgress{ book_id = "b",
                unit = "Percentage", progress = 5, capacity = 100 }
            assert.equal(Api.ERR_GRAPHQL, err.kind)
            assert.is_true(Api.isUnitError(err))
            assert.is_false(Api.isAmbiguous(err))
        end)

        it("names the operation and passes errors to on_error", function()
            local seen = {}
            local api = newApi({ { 200, { data = Fakes.json.null,
                errors = { { message = "Book not found" } } } } })
            api.on_error = function(e) table.insert(seen, e) end
            local _, err = api:searchBooks("x")
            assert.equal("SearchBooks", err.op)
            assert.equal(err, seen[1])
            assert.equal("SearchBooks · graphql · HTTP 200: Book not found",
                         Api.describe(err))
        end)

        it("never passes the sign-in's message to on_error", function()
            local seen = {}
            local api = newApi({ { 400, { errors = { { message =
                'Variable "$password" got invalid value "secret"' } } } } })
            api.on_error = function(e) table.insert(seen, e) end
            local _, err = api:login("a@b.c", "secret")
            assert.equal("login", seen[1].op)
            assert.is_nil(seen[1].message)
            assert.falsy(Api.describe(seen[1]):find("secret", 1, true))
            assert.truthy(err.message) -- the dialog still gets Literal's text
        end)

        it("shortens long messages in describe", function()
            local text = Api.describe{ op = "x", kind = "graphql",
                                       message = string.rep("a", 400) }
            assert.is_true(#text < 200)
        end)

        it("reports other 4xx as HTTP errors", function()
            local api = newApi({ { 400, "bad request" } })
            local _, err = api:searchBooks("x")
            assert.equal(Api.ERR_HTTP, err.kind)
            assert.equal(400, err.http_status)
        end)
    end)

    describe("queries", function()
        it("finds a book by ISBN and strips JSON nulls", function()
            local api, t = newApi({ { 200, { data = { book = BOOK } } } },
                                  { token = "tok" })
            local book = assert(api:bookByIsbn("9788429195828"))
            assert.equal(BOOK.id, book.id)
            assert.is_nil(book.isbn10)
            assert.equal("Bearer tok", t.requests[1].headers["Authorization"])
            assert.equal("9788429195828", t.requests[1].body.variables.isbn13)
        end)

        it("returns nil without error when the ISBN is unknown", function()
            local api = newApi({ { 200, { data = {
                book = Fakes.json.null } } } })
            local book, err = api:bookByIsbn("9780000000000")
            assert.is_nil(book)
            assert.is_nil(err)
        end)

        it("searches with the validated `query` argument", function()
            local api, t = newApi({ { 200, { data = {
                searchBookV2 = { BOOK } } } } })
            local books = assert(api:searchBooks("Diario para estoicos"))
            assert.equal(1, #books)
            assert.equal("Diario para estoicos",
                         t.requests[1].body.variables.query)
            assert.truthy(t.requests[1].body.query:find("searchBookV2", 1, true))
        end)

        it("lists moments for a book and handle", function()
            local api, t = newApi({ { 200, { data = {
                momentsByHandleAndBookId = { { id = "m1", quote = "q" } },
            } } } })
            local moments = assert(api:momentsForBook("b1", "reader"))
            assert.equal("m1", moments[1].id)
            assert.same({ bookId = "b1", handle = "reader" },
                        t.requests[1].body.variables)
        end)
    end)

    describe("createMoment", function()
        it("sends Unicode and line breaks untouched, spoiler false", function()
            local quote = "«Si todos tus instintos están equivocados»\n—Séneca"
            local api, t = newApi({ { 200, { data = { createMoment = {
                id = "m1", quote = quote } } } } })
            local moment = assert(api:createMoment{
                book_id = "b1", quote = quote, where = "p. 377" })
            assert.equal("m1", moment.id)
            local vars = t.requests[1].body.variables
            assert.equal(quote, vars.quote)
            assert.equal("p. 377", vars.where)
            assert.is_false(vars.spoiler)
            assert.is_nil(vars.note)
            -- Raw UTF-8 bytes, not \u escapes or a re-encoding.
            assert.truthy(t.requests[1].raw_body:find("están", 1, true))
        end)
    end)

    describe("pacing", function()
        it("waits between consecutive requests", function()
            local now, slept = 100, {}
            local api = newApi({
                { 200, { data = { searchBookV2 = {} } } },
                { 200, { data = { searchBookV2 = {} } } },
            }, {
                clock = function() return now end,
                sleep = function(s) table.insert(slept, s) now = now + s end,
            })
            api:searchBooks("a")
            now = now + 0.25
            api:searchBooks("b")
            assert.same({ Api.PACING_SECONDS - 0.25 }, slept)
        end)
    end)

    describe("reading progress and status", function()
        it("sends updateReadingProgress exactly like Literal's web app",
           function()
            local api, t = newApi({ { 200, { data = { updateReadingProgress = {
                id = "rp1", bookId = "b", progress = 381, capacity = 416,
                unit = "Page", completed = false } } } } }, { token = "tok" })
            local result = api:updateReadingProgress{ book_id = "b",
                unit = "Page", capacity = 416, progress = 381,
                progress_id = "rp1" }
            assert.equal(381, result.progress)
            local body = t.requests[1].body
            assert.truthy(body.query:find("updateReadingProgress(bookId: $bookId, unit: $unit, capacity: $capacity,", 1, true))
            assert.truthy(body.query:find("readingProgressId: $readingProgressId", 1, true))
            assert.same({ bookId = "b", unit = "Page", capacity = 416,
                          progress = 381, readingProgressId = "rp1" },
                        body.variables)
        end)

        it("reads progress of several books and the reading states",
           function()
            local api, t = newApi({
                { 200, { data = { readingProgresses = {} } } },
                { 200, { data = { myReadingStates = {
                    { id = "s", bookId = "b", status = "IS_READING" } } } } },
                { 200, { data = { updateReadingState = Fakes.json.null } } },
            }, { token = "tok" })
            assert.same({}, api:readingProgresses({ "a", "b" }, true))
            assert.same({ a = nil, b = "IS_READING" }, api:readingStates())
            local ok, err = api:updateReadingState("b", "FINISHED")
            assert.is_nil(ok)
            assert.equal(Api.ERR_RESPONSE, err.kind)
            assert.same({ bookIds = { "a", "b" }, active = true },
                        t.requests[1].body.variables)
            assert.same({ bookId = "b", readingStatus = "FINISHED" },
                        t.requests[3].body.variables)
        end)

        it("recognises a rejected progress unit", function()
            assert.is_true(Api.isUnitError({ kind = Api.ERR_GRAPHQL,
                message = 'Value "Percent" does not exist in "ReadingProgressUnit" enum.' }))
            assert.is_false(Api.isUnitError({ kind = Api.ERR_NETWORK,
                message = "ReadingProgressUnit" }))
            assert.is_false(Api.isUnitError({ kind = Api.ERR_GRAPHQL,
                message = "Book not found" }))
        end)
    end)
end)
