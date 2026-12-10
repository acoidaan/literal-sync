--[[--
Book identification: ISBN parsing, search ranking and edition resolution.

Resolution order (docs/02-architecture.md, section 5):
  1. saved link → 2. ISBN (confirmed once) → 3. title/author search with
  manual choice → 4. skip. A search result is never linked automatically.

@module literal.books
]]

local Text = require("literal/text")

local Books = {
    MAX_CANDIDATES = 8,
}

local function digitsOf(s)
    return (s:upper():gsub("[%s%-]", ""))
end

function Books.isValidIsbn13(d)
    if type(d) ~= "string" or not d:match("^%d%d%d%d%d%d%d%d%d%d%d%d%d$") then
        return false
    end
    local sum = 0
    for i = 1, 13 do
        sum = sum + tonumber(d:sub(i, i)) * (i % 2 == 1 and 1 or 3)
    end
    return sum % 10 == 0
end

function Books.isValidIsbn10(d)
    if type(d) ~= "string" or not d:match("^%d%d%d%d%d%d%d%d%d[%dX]$") then
        return false
    end
    local sum = 0
    for i = 1, 10 do
        local c = d:sub(i, i)
        local v = c == "X" and 10 or tonumber(c)
        sum = sum + v * (11 - i)
    end
    return sum % 11 == 0
end

function Books.isbn10To13(d)
    local core = "978" .. d:sub(1, 9)
    local sum = 0
    for i = 1, 12 do
        sum = sum + tonumber(core:sub(i, i)) * (i % 2 == 1 and 1 or 3)
    end
    return core .. tostring((10 - sum % 10) % 10)
end

--[[--
Extracts valid ISBN-13s from KOReader's `doc_props.identifiers` (one
`scheme:value` per line, as written by crengine from the EPUB metadata).
Accepts `isbn:…`, `urn:isbn:…`, any scheme containing "isbn", and bare
numbers. ISBN-10 is converted. Order is kept, duplicates removed.
]]
function Books.parseIsbns(identifiers)
    local found, seen = {}, {}
    if type(identifiers) ~= "string" then
        return found
    end
    for line in identifiers:gmatch("[^\r\n]+") do
        local lower = line:lower()
        local value
        if lower:find("isbn", 1, true) then
            value = line:match("[%d][%d%s%-]*[%dXx]")
        elseif not line:find(":", 1, true) then
            value = line
        end
        if value then
            local d = digitsOf(value)
            local isbn13
            if Books.isValidIsbn13(d) then
                isbn13 = d
            elseif Books.isValidIsbn10(d) then
                isbn13 = Books.isbn10To13(d)
            end
            if isbn13 and not seen[isbn13] then
                seen[isbn13] = true
                table.insert(found, isbn13)
            end
        end
    end
    return found
end

--- Free-text query for searchBookV2: title + first author.
function Books.searchQuery(info)
    local query = info.title or ""
    if info.authors and info.authors[1] then
        query = query .. " " .. info.authors[1]
    end
    return Text.trim(query)
end

local function authorNames(book)
    local names = {}
    for _, a in ipairs(book.authors or {}) do
        if type(a) == "table" and a.name then
            table.insert(names, a.name)
        end
    end
    return names
end

--- One line describing a Literal edition: "Title — Authors · Publisher · Year".
function Books.describe(book)
    local parts = { book.title or "?" }
    local authors = authorNames(book)
    if #authors > 0 then
        parts[1] = parts[1] .. " — " .. table.concat(authors, ", ")
    end
    if book.publisher then
        table.insert(parts, book.publisher)
    end
    if type(book.publishedDate) == "string" then
        table.insert(parts, book.publishedDate:sub(1, 4))
    end
    if book.isbn13 then
        table.insert(parts, "ISBN " .. book.isbn13)
    end
    return table.concat(parts, " · ")
end

-- Fraction of `a` words present in `b`, and Jaccard index.
local function overlap(a, na, b, nb)
    if na == 0 or nb == 0 then
        return 0, 0
    end
    local common = 0
    for word in pairs(a) do
        if b[word] then
            common = common + 1
        end
    end
    return common / na, common / (na + nb - common)
end

--- Similarity score between the local book and a Literal result (0..3.1).
function Books.score(info, book)
    local local_title, n_local = Text.tokens(info.title)
    local remote_title, n_remote = Text.tokens(
        (book.title or "") .. " " .. (book.subtitle or ""))
    local coverage, jaccard = overlap(local_title, n_local,
                                      remote_title, n_remote)
    local score = 2 * (0.7 * coverage + 0.3 * jaccard)

    local remote_authors = Text.tokens(table.concat(authorNames(book), " "))
    for _, name in ipairs(info.authors or {}) do
        local words = Text.tokens(name)
        local matched = false
        for word in pairs(words) do
            if #word > 2 and remote_authors[word] then
                matched = true
                break
            end
        end
        if matched then
            score = score + 1
            break
        end
    end

    if book.isbn13 then
        score = score + 0.1
    end
    return score
end

--- Best candidates for manual selection, highest score first.
function Books.rank(results, info)
    local scored = {}
    for index, book in ipairs(results or {}) do
        if type(book) == "table" and book.id then
            local s = Books.score(info, book)
            if s > 0.1 then
                table.insert(scored, { book = book, score = s, index = index })
            end
        end
    end
    table.sort(scored, function(a, b)
        if a.score ~= b.score then
            return a.score > b.score
        end
        return a.index < b.index
    end)
    local out = {}
    for i = 1, math.min(#scored, Books.MAX_CANDIDATES) do
        out[i] = scored[i].book
    end
    return out
end

--[[--
Resolves the Literal edition of a local book. Asynchronous in style because
KOReader dialogs are; tests drive the callbacks synchronously.

@tparam table o
  - api: literal.api instance
  - ledger: literal.ledger instance
  - info: result of Annotations.bookInfo
  - now: function returning epoch seconds
  - ignore_link: bool, true to choose again
  - prompt: {
      confirmIsbn(book, on_yes, on_search, on_skip),
      chooseCandidate(candidates, query, on_pick(book|nil), on_search(text)),
    }
  - done(link|nil, err|nil): `nil, nil` means skipped by the user
]]
function Books.resolve(o)
    if not o.ignore_link then
        local link = o.ledger:getLink(o.info.key)
        if link then
            return o.done(link)
        end
    end

    local function save(book, source)
        local link = {
            literal_id = book.id,
            title = book.title,
            description = Books.describe(book),
            isbn13 = book.isbn13,
            source = source,
            local_title = o.info.title,
            linked_at = o.now(),
        }
        o.ledger:setLink(o.info.key, link)
        o.ledger:flush()
        return o.done(link)
    end

    local search
    search = function(query)
        local results, err = o.api:searchBooks(query)
        if not results then
            return o.done(nil, err)
        end
        o.prompt.chooseCandidate(Books.rank(results, o.info), query,
            function(book)
                if book then
                    return save(book, "search")
                end
                return o.done(nil, nil)
            end,
            search)
    end

    for _, isbn in ipairs(Books.parseIsbns(o.info.identifiers)) do
        local book, err = o.api:bookByIsbn(isbn)
        if err then
            return o.done(nil, err)
        end
        if book then
            return o.prompt.confirmIsbn(book,
                function() return save(book, "isbn") end,
                function() return search(Books.searchQuery(o.info)) end,
                function() return o.done(nil, nil) end)
        end
    end
    return search(Books.searchQuery(o.info))
end

return Books
