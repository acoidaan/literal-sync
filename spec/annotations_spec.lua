local Annotations = require("literal/annotations")
local Text = require("literal/text")
local Fakes = require("fakes")

local function identity(s) return s end

-- Shape copied from a real KOReader v2026.07.1 sidecar (text replaced).
local REAL_SHAPE = {
    chapter = "JUNIO: RESOLUCIÓN DE PROBLEMAS",
    color = "gray",
    datetime = "2026-12-10 10:59:09",
    drawer = "lighten",
    page = "/body/DocFragment[3]/body/p[682]/text()[2].159",
    pageno = 377,
    pos0 = "/body/DocFragment[3]/body/p[682]/text()[2].159",
    pos1 = "/body/DocFragment[3]/body/p[682]/text()[2].246",
    text = "«Lo que se interpone en el camino se convierte en el camino»,",
}

describe("literal.text", function()
    it("normalizes whitespace, soft hyphens and no-break spaces", function()
        assert.equal("a b c", Text.normalize("  a\n\tb\194\160 c  "))
        assert.equal("instinto", Text.normalize("ins\194\173tinto"))
        assert.equal("", Text.normalize(nil))
    end)

    it("compares quotes ignoring edge punctuation and quote marks", function()
        -- Real case: local selection ends in "»," and Literal holds "»".
        local local_quote = "«Si todos tus instintos están equivocados, "
            .. "entonces lo opuesto tendría que estar bien»,"
        local remote_quote = "«Si todos tus instintos están equivocados, "
            .. "entonces lo opuesto tendría que estar bien»"
        assert.equal(Text.comparable(local_quote),
                     Text.comparable(remote_quote))
        assert.equal("Si todos tus instintos están equivocados, entonces "
            .. "lo opuesto tendría que estar bien",
            Text.comparable(local_quote))
        assert.equal("Hola", Text.comparable("“Hola…”"))
    end)

    it("keeps inner punctuation and an opening ¿ when comparing", function()
        assert.equal("¿Por qué, Dios mío",
                     Text.comparable("  ¿Por qué, Dios mío?  "))
        assert.equal("a, b", Text.comparable("...a, b..."))
        assert.not_equal(Text.comparable("No."), Text.comparable("No, no."))
        assert.equal("", Text.comparable("«»,."))
    end)

    it("folds accents and punctuation for search", function()
        assert.equal("dostoievski noches blancas",
                     Text.fold("Dostoievski: Noches «blancas»"))
        assert.equal("resolucion nino", Text.fold("RESOLUCIÓN niño"))
    end)

    it("ignores stop words in tokens", function()
        local set, n = Text.tokens("Diario para estoicos")
        assert.equal(2, n)
        assert.is_true(set["diario"] and set["estoicos"])
    end)
end)

describe("literal.annotations", function()
    it("extracts a real-shaped highlight", function()
        local items = Annotations.extract({ REAL_SHAPE }, identity)
        assert.equal(1, #items)
        local item = items[1]
        assert.equal(REAL_SHAPE.text, item.quote)
        assert.equal(377, item.page)
        assert.is_nil(item.note)
        assert.equal("2026-12-10 10:59:09|" .. REAL_SHAPE.pos0 .. "|"
                     .. REAL_SHAPE.pos1, item.fingerprint)
    end)

    it("keeps the fingerprint when text or note are edited", function()
        local edited = {}
        for k, v in pairs(REAL_SHAPE) do edited[k] = v end
        edited.text = "texto editado"
        edited.note = "una nota"
        edited.datetime_updated = "2026-12-11 08:00:00"
        assert.equal(Annotations.fingerprint(REAL_SHAPE, identity),
                     Annotations.fingerprint(edited, identity))
    end)

    it("distinguishes two highlights created at the same second", function()
        local other = {}
        for k, v in pairs(REAL_SHAPE) do other[k] = v end
        other.pos0 = "/body/DocFragment[3]/body/p[690]/text().0"
        assert.not_equal(Annotations.fingerprint(REAL_SHAPE, identity),
                         Annotations.fingerprint(other, identity))
    end)

    it("serializes PDF positions", function()
        local fp = Annotations.fingerprint({ datetime = "d",
            pos0 = { page = 3, x = 10.5, y = 20 },
            pos1 = { page = 3, x = 99, y = 40 } }, identity)
        assert.equal("d|3:10.5:20|3:99:40", fp)
    end)

    it("skips bookmarks, empty and image highlights", function()
        local items = Annotations.extract({
            { datetime = "1", page = 5 },                         -- bookmark
            { datetime = "2", drawer = "lighten", text = "   " }, -- empty
            { datetime = "3", drawer = "lighten", text = "" },    -- image
            { datetime = "4", drawer = "underscore", text = "ok",
              note = "  mi nota \n" },
        }, identity)
        assert.equal(1, #items)
        assert.equal("ok", items[1].quote)
        assert.equal("mi nota", items[1].note)
    end)

    it("keeps Unicode and inner line breaks in the quote", function()
        local items = Annotations.extract({ { datetime = "1",
            drawer = "lighten", text = "  Él dijo:\n«¿Por qué?» — 你好 \n" },
        }, identity)
        assert.equal("Él dijo:\n«¿Por qué?» — 你好", items[1].quote)
    end)

    it("prefers the stable page label", function()
        local items = Annotations.extract({ { datetime = "1",
            drawer = "lighten", text = "x", pageno = 377, pageref = "201" },
        }, identity)
        assert.equal("201", items[1].page)
    end)

    it("reads the current sidecar format first", function()
        local store = Fakes.store{ annotations = { REAL_SHAPE },
            highlight = { [1] = { { text = "legacy", drawer = "lighten" } } } }
        assert.same({ REAL_SHAPE }, Annotations.fromSidecar(store))
    end)

    it("converts the legacy format, sorted by page", function()
        local store = Fakes.store{ highlight = {
            [12] = { { datetime = "b", text = "second", drawer = "lighten",
                       pos0 = "p0", pos1 = "p1" } },
            [3] = { { datetime = "a", text = "first", drawer = "lighten" } },
        } }
        local items = Annotations.extract(Annotations.fromSidecar(store),
                                          identity)
        assert.equal(2, #items)
        assert.equal("first", items[1].quote)
        assert.equal(3, items[1].page)
        assert.equal("b|p0|p1", items[2].fingerprint)
    end)

    it("returns nothing for a sidecar without highlights", function()
        assert.same({}, Annotations.fromSidecar(Fakes.store{}))
    end)

    it("detects repeated quotes inside a book", function()
        local items = Annotations.extract({
            { datetime = "1", drawer = "lighten", text = "Misma frase." },
            { datetime = "2", drawer = "lighten", text = "Otra." },
            { datetime = "3", drawer = "lighten", text = " Misma\nfrase. " },
        }, identity)
        local unique, dups = Annotations.uniqueByQuote(items)
        assert.equal(2, #unique)
        assert.equal(items[1], dups[items[3].fingerprint])
    end)

    describe("bookInfo", function()
        it("uses doc_props and partial md5", function()
            local info = Annotations.bookInfo(Fakes.store{
                partial_md5_checksum = "a218c0d7",
                doc_props = { title = "Diario para estoicos",
                    authors = "Ryan Holiday\nStephen Hanselman",
                    identifiers = "uuid:7c17\ncalibre:7c17" } },
                "/mnt/us/Books/Diario.epub")
            assert.equal("a218c0d7", info.key)
            assert.equal("Diario para estoicos", info.title)
            assert.same({ "Ryan Holiday", "Stephen Hanselman" }, info.authors)
            assert.equal("uuid:7c17\ncalibre:7c17", info.identifiers)
        end)

        it("falls back to 'Title - Author' file names", function()
            local info = Annotations.bookInfo(Fakes.store{},
                "/mnt/us/Books/Noches blancas - Fiódor Dostoievski.epub")
            assert.equal("Noches blancas", info.title)
            assert.same({ "Fiódor Dostoievski" }, info.authors)
            assert.equal("file:/mnt/us/Books/Noches blancas - Fiódor Dostoievski.epub",
                         info.key)
        end)
    end)
end)
