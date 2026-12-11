--[[--
GraphQL client for Literal (https://literal.club/graphql/).

Operations and where they come from (nothing is guessed):
  - login, book, searchBookV2, createMoment, momentsByHandleAndBookId:
    validated against the real API on 2026-12-10 (docs/01-research.md, §6).
  - readingProgresses, updateReadingProgress: captured from literal.club's own
    web app by the user on 2026-12-10 (docs/04-reading-sync.md).
  - myReadingStates, updateReadingState, Book.pageCount: used by two
    independent open-source clients (raycast/extensions, Rabrg).

Dependencies are injected so the module can be tested without KOReader:

    local api = Api:new{
        transport = function(request) return status, body end, -- or nil, err
        json = { encode = f, decode = f, null = sentinel },
        clock = function() return seconds end,                  -- optional
        sleep = function(seconds) end,                          -- optional
        token = "…",                                            -- optional
    }

Every call returns `result` on success or `nil, err`, where `err` is a table
`{ kind = Api.ERR_*, message = string, http_status = number|nil }`.
Requests and responses are never logged: they contain credentials and
personal text. `on_error` (optional) receives each error, with the operation
name in `err.op`, for KOReader's log (see Api.describe).

@module literal.api
]]

local Api = {
    ENDPOINT = "https://literal.club/graphql/",
    -- ReadingStatus values (raycast/extensions, Rabrg).
    STATUS_WANTS_TO_READ = "WANTS_TO_READ",
    STATUS_IS_READING = "IS_READING",
    STATUS_FINISHED = "FINISHED",
    STATUS_DROPPED = "DROPPED",
    STATUS_NONE = "NONE",
    -- ReadingProgressUnit values: "Page" seen in the web app; "Percent"
    -- accepted by the server's validation (checked 2026-12-11).
    UNIT_PAGE = "Page",
    UNIT_PERCENT = "Percent",
    USER_AGENT = "literal.koplugin",
    -- Minimum seconds between two requests (conservative; limits unknown).
    PACING_SECONDS = 1,

    -- Error kinds. `ambiguous` kinds mean the server may have applied the
    -- request even though we did not get a valid answer.
    ERR_NETWORK = "network",       -- ambiguous
    ERR_RESPONSE = "response",     -- ambiguous: unreadable or unexpected body
    ERR_AUTH = "auth",             -- token missing, invalid or expired
    ERR_RATE_LIMIT = "rate_limit", -- HTTP 429
    ERR_SERVER = "server",         -- HTTP 5xx, ambiguous
    ERR_HTTP = "http",             -- other non-200 status
    ERR_GRAPHQL = "graphql",       -- GraphQL error not related to auth
}

-- Literal answers HTTP 200 + this message for a bad token (validated).
local AUTH_ERROR_PATTERNS = {
    "unauthenticated",
    "not authenticated",
    "unauthorized",
    "unauthorised",
    "jwt",
}

local BOOK_FIELDS = [[
    id slug title subtitle isbn10 isbn13 publisher publishedDate language
    authors { name }
]]

local MOMENT_FIELDS = "id quote note where spoiler bookId createdAt"

local QUERY_LOGIN = [[
mutation login($email: String!, $password: String!) {
  login(email: $email, password: $password) {
    token
    profile { id handle }
  }
}]]

local QUERY_BOOK_BY_ISBN = [[
query GetBookByIsbn($isbn13: String!) {
  book(where: { isbn13: $isbn13 }) {]] .. BOOK_FIELDS .. [[}
}]]

-- Separate from BOOK_FIELDS on purpose: if this field ever fails, linking
-- (which only needs the validated fields) keeps working.
local QUERY_BOOK_PAGES = [[
query GetBookPages($isbn13: String!) {
  book(where: { isbn13: $isbn13 }) { id pageCount }
}]]

local QUERY_SEARCH = [[
query SearchBooks($query: String!) {
  searchBookV2(query: $query) {]] .. BOOK_FIELDS .. [[}
}]]

local QUERY_MOMENTS = [[
query momentsByHandleAndBookId($bookId: String!, $handle: String) {
  momentsByHandleAndBookId(bookId: $bookId, handle: $handle) {]]
    .. MOMENT_FIELDS .. [[}
}]]

local PROGRESS_FIELDS = "id bookId progress capacity unit completed createdAt"

local QUERY_READING_PROGRESSES = [[
query readingProgresses($bookIds: [String!]!, $active: Boolean) {
  readingProgresses(bookIds: $bookIds, active: $active) {]]
    .. PROGRESS_FIELDS .. [[}
}]]

local QUERY_UPDATE_PROGRESS = [[
mutation updateReadingProgress($bookId: String!, $unit: ReadingProgressUnit!,
    $capacity: Int, $progress: Int!, $readingProgressId: String) {
  updateReadingProgress(bookId: $bookId, unit: $unit, capacity: $capacity,
      progress: $progress, readingProgressId: $readingProgressId) {]]
    .. PROGRESS_FIELDS .. [[}
}]]

local QUERY_MY_READING_STATES = [[
query myReadingStates {
  myReadingStates { id status bookId }
}]]

local QUERY_UPDATE_READING_STATE = [[
mutation updateReadingState($bookId: String!, $readingStatus: ReadingStatus!) {
  updateReadingState(bookId: $bookId, readingStatus: $readingStatus) {
    id status bookId
  }
}]]

local QUERY_CREATE_MOMENT = [[
mutation createMoment($note: String, $quote: String, $spoiler: Boolean,
                      $bookId: String!, $where: String) {
  createMoment(note: $note, quote: $quote, spoiler: $spoiler,
               bookId: $bookId, where: $where) {]] .. MOMENT_FIELDS .. [[}
}]]

function Api:new(o)
    o = o or {}
    assert(type(o.transport) == "function", "transport is mandatory")
    assert(type(o.json) == "table", "json codec is mandatory")
    setmetatable(o, self)
    self.__index = self
    o.endpoint = o.endpoint or Api.ENDPOINT
    o.clock = o.clock or os.time
    o.sleep = o.sleep or function() end
    o._last_request = nil
    return o
end

local function makeError(kind, message, http_status)
    return { kind = kind, message = message, http_status = http_status }
end

--- Returns true when a failed request may still have reached Literal.
function Api.isAmbiguous(err)
    return err ~= nil and (err.kind == Api.ERR_NETWORK
        or err.kind == Api.ERR_RESPONSE
        or err.kind == Api.ERR_SERVER)
end

-- Recursively replaces the codec's JSON null sentinel with nil.
local function stripNull(value, null)
    if value == null then
        return nil
    end
    if type(value) == "table" then
        local out = {}
        for k, v in pairs(value) do
            out[k] = stripNull(v, null)
        end
        return out
    end
    return value
end

local function isAuthMessage(message)
    local lower = string.lower(message)
    for _, pattern in ipairs(AUTH_ERROR_PATTERNS) do
        if lower:find(pattern, 1, true) then
            return true
        end
    end
    return false
end

local function joinMessages(errors)
    local messages = {}
    for _, e in ipairs(errors) do
        local message = type(e) == "table" and e.message or e
        table.insert(messages, tostring(message))
    end
    return table.concat(messages, "; ")
end

function Api:_pace()
    if self._last_request then
        local wait = Api.PACING_SECONDS - (self.clock() - self._last_request)
        if wait > 0 then
            self.sleep(wait)
        end
    end
    self._last_request = self.clock()
end

-- The request itself; Api:request adds the operation name and the hook.
local function doRequest(self, query, variables, opts)
    opts = opts or {}
    local body, encode_err = self.json.encode({
        query = query,
        variables = variables or {},
    })
    if not body then
        return nil, makeError(Api.ERR_RESPONSE,
            "cannot encode request: " .. tostring(encode_err))
    end

    local headers = {
        ["Content-Type"] = "application/json",
        ["Accept"] = "application/json",
        ["User-Agent"] = Api.USER_AGENT,
    }
    if self.token and not opts.anonymous then
        headers["Authorization"] = "Bearer " .. self.token
    end

    self:_pace()
    local status, response = self.transport{
        url = self.endpoint,
        method = "POST",
        headers = headers,
        body = body,
    }
    if type(status) ~= "number" then
        return nil, makeError(Api.ERR_NETWORK, tostring(response or status))
    end

    local ok, payload = pcall(self.json.decode, response or "")
    payload = ok and stripNull(payload, self.json.null) or nil

    if type(payload) == "table" and type(payload.errors) == "table"
            and #payload.errors > 0 then
        local message = joinMessages(payload.errors)
        if isAuthMessage(message) then
            return nil, makeError(Api.ERR_AUTH, message, status)
        end
        -- 200: an error while executing. 400: the request was rejected by
        -- validation (unknown field, invalid enum value) before anything
        -- ran. Neither is a connection problem.
        if status == 200 or status == 400 then
            return nil, makeError(Api.ERR_GRAPHQL, message, status)
        end
    end

    if status == 401 or status == 403 then
        return nil, makeError(Api.ERR_AUTH, "HTTP " .. status, status)
    end
    if status == 429 then
        return nil, makeError(Api.ERR_RATE_LIMIT, "HTTP 429", status)
    end
    if status >= 500 then
        return nil, makeError(Api.ERR_SERVER, "HTTP " .. status, status)
    end
    if status ~= 200 then
        return nil, makeError(Api.ERR_HTTP, "HTTP " .. status, status)
    end
    if type(payload) ~= "table" or type(payload.data) ~= "table" then
        return nil, makeError(Api.ERR_RESPONSE, "unexpected response", status)
    end
    return payload.data
end

-- Operation name of a GraphQL document ("query GetBookByIsbn(…" → GetBookByIsbn).
local function operationName(query)
    return query:match("^%s*%a+%s+([%w_]+)") or "request"
end

--[[--
Sends one GraphQL operation.

@tparam string query
@tparam table variables
@tparam[opt] table opts `{ anonymous = true }` to omit the token
@treturn table|nil `data` field of the response
@treturn table|nil error, see module doc; it also carries `op`, the
  operation name
]]
function Api:request(query, variables, opts)
    local data, err = doRequest(self, query, variables, opts)
    if err then
        err.op = operationName(query)
        if self.on_error then
            local logged = err
            if err.op == "login" then
                -- Validation messages can quote variable values: the
                -- sign-in's message is never passed on.
                logged = { op = err.op, kind = err.kind,
                           http_status = err.http_status }
            end
            pcall(self.on_error, logged)
        end
    end
    return data, err
end

--- One line for a report or a log: operation, kind, HTTP status and
-- Literal's message, shortened. Never contains credentials.
function Api.describe(err)
    if type(err) ~= "table" then
        return tostring(err)
    end
    local parts = { err.op or "request", err.kind or "error" }
    if err.http_status then
        table.insert(parts, "HTTP " .. tostring(err.http_status))
    end
    local text = table.concat(parts, " · ")
    local message = tostring(err.message or "")
    if message ~= "" and message ~= err.kind then
        if #message > 160 then
            message = message:sub(1, 157) .. "..."
        end
        text = text .. ": " .. message
    end
    return text
end

--- Logs in. The password is only used for this request.
-- @treturn table|nil `{ token, handle, profile_id }`
function Api:login(email, password)
    local data, err = self:request(QUERY_LOGIN,
        { email = email, password = password }, { anonymous = true })
    if not data then
        -- Wrong credentials come back as a plain GraphQL error.
        return nil, err
    end
    local login = data.login
    local profile = type(login) == "table" and login.profile or nil
    if type(login) ~= "table" or type(login.token) ~= "string"
            or login.token == "" or type(profile) ~= "table"
            or type(profile.handle) ~= "string" then
        return nil, makeError(Api.ERR_RESPONSE, "login: incomplete response")
    end
    return {
        token = login.token,
        handle = profile.handle,
        profile_id = profile.id,
    }
end

--- @treturn table|nil book, or nil without error when not found
function Api:bookByIsbn(isbn13)
    local data, err = self:request(QUERY_BOOK_BY_ISBN, { isbn13 = isbn13 })
    if not data then
        return nil, err
    end
    return type(data.book) == "table" and data.book or nil
end

--- Page count of an edition, or nil when Literal has none.
function Api:bookPageCount(isbn13)
    local data, err = self:request(QUERY_BOOK_PAGES, { isbn13 = isbn13 })
    if not data then
        return nil, err
    end
    local book = type(data.book) == "table" and data.book or nil
    return book and tonumber(book.pageCount) or nil
end

--- @treturn table|nil array of books (possibly empty)
function Api:searchBooks(text)
    local data, err = self:request(QUERY_SEARCH, { query = text })
    if not data then
        return nil, err
    end
    if type(data.searchBookV2) ~= "table" then
        return nil, makeError(Api.ERR_RESPONSE, "search: unexpected response")
    end
    return data.searchBookV2
end

--- @treturn table|nil array of moments (possibly empty)
function Api:momentsForBook(book_id, handle)
    local data, err = self:request(QUERY_MOMENTS,
        { bookId = book_id, handle = handle })
    if not data then
        return nil, err
    end
    if type(data.momentsByHandleAndBookId) ~= "table" then
        return nil, makeError(Api.ERR_RESPONSE, "moments: unexpected response")
    end
    return data.momentsByHandleAndBookId
end

--- Publishes one highlight. Never retried automatically: see Api.isAmbiguous.
-- @tparam table moment `{ book_id, quote, note?, where? }`
-- @treturn table|nil created moment (with `id`)
function Api:createMoment(moment)
    local data, err = self:request(QUERY_CREATE_MOMENT, {
        bookId = moment.book_id,
        quote = moment.quote,
        note = moment.note,
        where = moment.where,
        spoiler = false,
    })
    if not data then
        return nil, err
    end
    local created = data.createMoment
    if type(created) ~= "table" or type(created.id) ~= "string" then
        -- The request may have been applied: treat as ambiguous.
        return nil, makeError(Api.ERR_RESPONSE, "createMoment: no id returned")
    end
    return created
end

--- True when a GraphQL error rejected a ReadingProgressUnit value. Such
-- validation errors are raised before anything is applied.
function Api.isUnitError(err)
    if not err or err.kind ~= Api.ERR_GRAPHQL then
        return false
    end
    local message = err.message or ""
    return message:find("ReadingProgressUnit", 1, true) ~= nil
        or message:find("$unit", 1, true) ~= nil
end

--- True for Literal's answer to readingProgresses for a book that has no
-- progress record yet: its server fails with a JavaScript TypeError
-- ("Cannot read properties of null (reading 'profile')", seen 2026-12-11)
-- instead of returning an empty list.
function Api.isNoProgressError(err)
    return err ~= nil and err.kind == Api.ERR_GRAPHQL
        and tostring(err.message or ""):find("Cannot read properties of null",
                                             1, true) ~= nil
end

--- Progress records for several books in one request.
-- @treturn table|nil array of `{ id, bookId, progress, capacity, unit, completed }`
function Api:readingProgresses(book_ids, active)
    local data, err = self:request(QUERY_READING_PROGRESSES,
        { bookIds = book_ids, active = active })
    if not data then
        return nil, err
    end
    if type(data.readingProgresses) ~= "table" then
        return nil, makeError(Api.ERR_RESPONSE,
            "readingProgresses: unexpected response")
    end
    return data.readingProgresses
end

--- Sets the progress of a book (an absolute value: safe to repeat).
-- @tparam table p `{ book_id, unit, progress, capacity?, progress_id? }`
function Api:updateReadingProgress(p)
    local data, err = self:request(QUERY_UPDATE_PROGRESS, {
        bookId = p.book_id,
        unit = p.unit,
        capacity = p.capacity,
        progress = p.progress,
        readingProgressId = p.progress_id,
    })
    if not data then
        return nil, err
    end
    if type(data.updateReadingProgress) ~= "table" then
        return nil, makeError(Api.ERR_RESPONSE,
            "updateReadingProgress: unexpected response")
    end
    return data.updateReadingProgress
end

--- All reading states of the signed-in user (one request).
-- @treturn table|nil map bookId → status
function Api:readingStates()
    local data, err = self:request(QUERY_MY_READING_STATES, {})
    if not data then
        return nil, err
    end
    if type(data.myReadingStates) ~= "table" then
        return nil, makeError(Api.ERR_RESPONSE,
            "myReadingStates: unexpected response")
    end
    local map = {}
    for _, state in ipairs(data.myReadingStates) do
        if type(state) == "table" and state.bookId then
            map[state.bookId] = state.status
        end
    end
    return map
end

--- Sets the shelf status of a book (absolute value: safe to repeat).
function Api:updateReadingState(book_id, status)
    local data, err = self:request(QUERY_UPDATE_READING_STATE,
        { bookId = book_id, readingStatus = status })
    if not data then
        return nil, err
    end
    if type(data.updateReadingState) ~= "table" then
        return nil, makeError(Api.ERR_RESPONSE,
            "updateReadingState: unexpected response")
    end
    return data.updateReadingState
end

return Api
