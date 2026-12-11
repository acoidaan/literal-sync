-- Integration test of main.lua with simulated KOReader modules.
-- SIMULATED: this proves the wiring, not behaviour on a real Kindle.
local cjson = require("cjson")
local Fakes = require("fakes")

local EXP = os.time() + 182 * 24 * 3600
local AUTH_PATH = "/settings/literal_sync_auth.lua"
local LEDGER_PATH = "/settings/literal_sync_ledger.lua"

local DIARIO = {
    id = "cldajryig10724500hha1gb1qsg6", title = "Diario para estoicos",
    isbn13 = "9788429195828", publisher = "Reverte-Management",
    publishedDate = "2020-10-16T00:00:00.000Z",
    authors = { { name = "Ryan Holiday" }, { name = "Stephen Hanselman" } },
}

local function installKoreaderStubs(env)
    local function stub(name, value)
        package.loaded[name] = nil
        package.preload[name] = function() return value end
    end

    stub("gettext", function(s) return s end)
    stub("datastorage", { getSettingsDir = function() return "/settings" end })
    stub("logger", {
        info = function(...) table.insert(env.logs, { ... }) end,
        warn = function(...) table.insert(env.logs, { ... }) end,
        dbg = function(...) table.insert(env.logs, { ... }) end,
    })
    stub("luasettings", {
        open = function(_, path)
            env.files[path] = env.files[path] or Fakes.store()
            return env.files[path]
        end,
    })
    stub("rapidjson", { encode = cjson.encode, decode = cjson.decode,
                        null = cjson.null })
    stub("ui/time", { now = function() return 0 end,
                      to_s = function(t) return t end })
    stub("ffi/sha2", { md5 = function(s) return "md5:" .. s end })
    stub("ffi/util", {
        usleep = function() end,
        template = function(s, ...)
            local args = { ... }
            return (s:gsub("%%(%d)", function(i)
                return tostring(args[tonumber(i)])
            end))
        end,
    })
    stub("ui/network/manager", {
        runWhenOnline = function(_, cb)
            env.online_calls = env.online_calls + 1
            cb()
        end,
        isConnected = function() return env.connected ~= false end,
        -- KOReader's own Wi-Fi handling (prompt / turn on / turn off).
        beforeWifiAction = function(_, cb)
            env.wifi_before = env.wifi_before + 1
            env.connected = true
            if cb then cb() end
        end,
        afterWifiAction = function()
            env.wifi_after = env.wifi_after + 1
        end,
    })
    -- Timers are queued; tests run them explicitly with runTimers().
    stub("ui/uimanager", {
        show = function(_, w) table.insert(env.shown, w) end,
        close = function(_, w) env.closed[w] = true end,
        forceRePaint = function() end,
        scheduleIn = function(_, seconds, fn)
            table.insert(env.timers, { seconds = seconds, fn = fn })
        end,
        unschedule = function(_, fn)
            for i = #env.timers, 1, -1 do
                if env.timers[i].fn == fn then table.remove(env.timers, i) end
            end
        end,
    })
    stub("ui/widget/notification", {
        SOURCE_ALWAYS_SHOW = 0x8000,
        notify = function(_, text, source)
            table.insert(env.notifications, { text = text, source = source })
        end,
    })
    stub("ui/elements/reader_menu_order", env.reader_order)
    stub("ui/elements/filemanager_menu_order", env.filemanager_order)
    stub("readhistory", { hist = env.history })
    stub("ui/trapper", {
        wrap = function(_, fn) fn() end,
        info = function(_, text)
            table.insert(env.progress, text)
            return env.trapper_continue ~= false
        end,
        clear = function() end,
    })
    stub("dispatcher", {
        registerAction = function(_, name, value) env.actions[name] = value end,
    })
    stub("ui/widget/booklist", {
        hasBookBeenOpened = function(file) return env.sidecars[file] ~= nil end,
        getDocSettings = function(file) return Fakes.store(env.sidecars[file]) end,
    })
    local function widget(kind)
        local W = {}
        function W:new(o)
            o.kind = kind
            if kind == "dialog" then
                function o:getFields() return env.dialog_input end
            end
            if kind == "input" then
                function o:getInputText() return env.input_text end
            end
            function o:onShowKeyboard() end
            return o
        end
        return W
    end
    stub("ui/widget/infomessage", widget("info"))
    stub("ui/widget/confirmbox", widget("confirm"))
    stub("ui/widget/multiinputdialog", widget("dialog"))
    stub("ui/widget/inputdialog", widget("input"))
    stub("ui/widget/menu", widget("menu"))
    stub("ui/widget/container/widgetcontainer", {
        extend = function(self, o)
            o.new = function(cls, args)
                local inst = setmetatable(args or {}, { __index = cls })
                if inst.init then inst:init() end
                return inst
            end
            return setmetatable(o, { __index = self })
        end,
    })
    stub("literal/transport", function(request)
        return env.transport.call(request)
    end)
end

local function findItem(items, text)
    for _, item in ipairs(items) do
        local label = item.text or (item.text_func and item.text_func())
        if label and label:find(text, 1, true) then
            return item
        end
    end
    error("menu item not found: " .. text)
end

local function lastShown(env, kind)
    for i = #env.shown, 1, -1 do
        if env.shown[i].kind == kind then return env.shown[i] end
    end
end

local function pressButton(dialog, text)
    for _, row in ipairs(dialog.buttons) do
        for _, button in ipairs(row) do
            if button.text == text then return button.callback() end
        end
    end
    error("button not found: " .. text)
end

local function signedInStore()
    return Fakes.store{ token = Fakes.jwt{ exp = EXP }, handle = "reader",
                        expires_at = EXP }
end

describe("main.lua (simulated KOReader)", function()
    local env, plugin, menu

    local function load(ui_extra, files)
        env = { logs = {}, files = files or {}, shown = {}, closed = {},
                online_calls = 0, transport = Fakes.transport({}),
                history = {}, sidecars = {}, progress = {}, actions = {},
                timers = {}, notifications = {}, wifi_before = 0,
                wifi_after = 0, page = 10, pages = 100,
                reader_order = { tools = { "read_timer", "calibre" } },
                filemanager_order = { tools = { "calibre" } } }
        installKoreaderStubs(env)
        for _, m in ipairs({ "main", "literal/api", "literal/auth",
                "literal/books", "literal/ledger", "literal/ui",
                "literal/annotations", "literal/text", "literal/sync",
                "literal/background", "literal/reading",
                "literal/reading_sync" }) do
            package.loaded[m] = nil
        end
        local LiteralSync = require("main")
        local ui = { menu = { registerToMainMenu = function() end } }
        for k, v in pairs(ui_extra or {}) do ui[k] = v end
        plugin = LiteralSync:new{ ui = ui }
        local items = {}
        plugin:addToMainMenu(items)
        menu = items.literal_sync
    end

    -- Simulated ReaderUI: screen pages env.page of env.pages.
    local function readerUi(identifiers, annotations, status)
        return {
            document = {
                file = "/mnt/us/Books/Diario.epub",
                getPageCount = function() return env.pages end,
                hasHiddenFlows = function() return false end,
            },
            getCurrentPage = function() return env.page end,
            doc_settings = Fakes.store{
                partial_md5_checksum = "a218",
                doc_props = { title = "Diario para estoicos",
                    authors = "Ryan Holiday\nStephen Hanselman",
                    identifiers = identifiers },
                summary = status and { status = status } or nil,
            },
            annotation = { annotations = annotations or {} },
        }
    end

    local function account()
        return findItem(findItem(menu.sub_item_table, "Settings").sub_item_table,
                        "Account")
    end

    local function signInWith(email, password, response)
        env.transport = Fakes.transport({ response })
        env.dialog_input = { email, password }
        findItem(account().sub_item_table, "Sign in").callback()
        local dialog = lastShown(env, "dialog")
        assert.equal("password", dialog.fields[2].text_type)
        pressButton(dialog, "Sign in")
        return lastShown(env, "info")
    end

    describe("account", function()
        before_each(function() load() end)

        it("registers a Tools menu", function()
            assert.equal("Literal Sync", menu.text)
            assert.equal("tools", menu.sorting_hint)
            -- First item of the Tools tab, page 1, in reader and file browser.
            assert.same({ "literal_sync", "read_timer", "calibre" },
                        env.reader_order.tools)
            assert.same({ "literal_sync", "calibre" },
                        env.filemanager_order.tools)
            assert.equal("Account: Not signed in", account().text_func())
            assert.is_false(findItem(menu.sub_item_table, "Link this book")
                .enabled_func())
            findItem(menu.sub_item_table, "About").callback()
            assert.truthy(lastShown(env, "info").text:find("public", 1, true))
        end)

        it("signs in and stores only the session", function()
            local token = Fakes.jwt{ exp = EXP }
            local msg = signInWith("me@example.com", "pw-123", { 200, { data = {
                login = { token = token, profile = { id = "p", handle = "reader" } },
            } } })
            assert.equal(1, env.online_calls)
            assert.truthy(msg.text:find("Signed in as @reader", 1, true))
            assert.equal("Account: @reader", account().text_func())
            local store = env.files[AUTH_PATH]
            assert.equal(token, store.data.token)
            for _, v in pairs(store.data) do
                assert.not_equal("pw-123", v)
                assert.not_equal("me@example.com", v)
            end
        end)

        it("never logs credentials or the token", function()
            local token = Fakes.jwt{ exp = EXP }
            signInWith("me@example.com", "pw-123", { 200, { data = { login = {
                token = token, profile = { id = "p", handle = "reader" } } } } })
            signInWith("me@example.com", "bad", { 200, { data = cjson.null,
                errors = { { message = "Invalid credentials" } } } })
            for _, entry in ipairs(env.logs) do
                for _, part in ipairs(entry) do
                    local s = tostring(part)
                    assert.falsy(s:find("pw-123", 1, true))
                    assert.falsy(s:find("me@example.com", 1, true))
                    assert.falsy(s:find(token, 1, true))
                end
            end
        end)

        it("explains wrong credentials and network failures", function()
            local msg = signInWith("me@example.com", "bad", { 200, {
                data = cjson.null,
                errors = { { message = "Invalid credentials" } } } })
            assert.truthy(msg.text:find("did not accept", 1, true))
            msg = signInWith("me@example.com", "pw", { nil, "timeout" })
            assert.truthy(msg.text:find("Could not reach Literal", 1, true))
            assert.equal("Account: Not signed in", account().text_func())
        end)

        it("asks for confirmation and signs out", function()
            signInWith("me@example.com", "pw", { 200, { data = { login = {
                token = Fakes.jwt{ exp = EXP },
                profile = { id = "p", handle = "reader" } } } } })
            findItem(account().sub_item_table, "Sign out").callback{
                updateItems = function() end }
            local box = lastShown(env, "confirm")
            assert.truthy(box.text:find("Nothing is deleted", 1, true))
            box.ok_callback()
            assert.same({}, env.files[AUTH_PATH].data)
        end)
    end)

    describe("linking", function()
        it("requires a session and makes no request without one", function()
            load(readerUi("isbn:9788429195828"))
            findItem(menu.sub_item_table, "Link this book").callback()
            assert.truthy(lastShown(env, "info").text:find("Sign in", 1, true))
            assert.equal(0, #env.transport.requests)
        end)

        it("links the open book by ISBN without asking", function()
            load(readerUi("uuid:x\nisbn:9788429195828"),
                 { [AUTH_PATH] = signedInStore() })
            env.transport = Fakes.transport({
                { 200, { data = { book = DIARIO } } } })
            local item = findItem(menu.sub_item_table, "Link this book")
            assert.is_true(item.enabled_func())
            item.callback{ updateItems = function() end }

            assert.is_nil(lastShown(env, "confirm"))
            assert.truthy(lastShown(env, "info").text:find(
                "Reverte-Management · 2020", 1, true))
            local saved = env.files[LEDGER_PATH].data.books["a218"]
            assert.equal(DIARIO.id, saved.literal_id)
            assert.equal("isbn", saved.source)
            assert.equal("This book: Diario para estoicos", item.text_func())
        end)

        it("links by title and author when only one edition matches",
           function()
            load(readerUi("uuid:x"), { [AUTH_PATH] = signedInStore() })
            env.transport = Fakes.transport({
                { 200, { data = { searchBookV2 = { DIARIO } } } } })
            findItem(menu.sub_item_table, "Link this book").callback()
            assert.is_nil(lastShown(env, "menu"))
            assert.equal("title_author",
                env.files[LEDGER_PATH].data.books["a218"].source)
        end)

        local OTHER_EDITION = { id = "ed2", title = "Diario para estoicos",
            publisher = "Otra", authors = { { name = "Ryan Holiday" } } }

        it("lets the user pick when several editions match", function()
            load(readerUi("uuid:x"), { [AUTH_PATH] = signedInStore() })
            env.transport = Fakes.transport({ { 200, { data = {
                searchBookV2 = { DIARIO, OTHER_EDITION } } } } })
            findItem(menu.sub_item_table, "Link this book").callback()
            local list = lastShown(env, "menu")
            assert.equal("Diario para estoicos Ryan Holiday", list.subtitle)
            list.onMenuSelect(list, list.item_table[1])
            assert.equal(DIARIO.id,
                env.files[LEDGER_PATH].data.books["a218"].literal_id)
        end)

        it("closing the edition list links nothing", function()
            load(readerUi("uuid:x"), { [AUTH_PATH] = signedInStore() })
            env.transport = Fakes.transport({ { 200, { data = {
                searchBookV2 = { DIARIO, OTHER_EDITION } } } } })
            findItem(menu.sub_item_table, "Link this book").callback()
            local list = lastShown(env, "menu")
            list.close_callback()
            local data = env.files[LEDGER_PATH].data
            assert.is_nil(data.books and data.books["a218"])
        end)

        it("marks the session rejected when Literal refuses it", function()
            load(readerUi("isbn:9788429195828"),
                 { [AUTH_PATH] = signedInStore() })
            env.transport = Fakes.transport({ { 200, { data = cjson.null,
                errors = { { message = "Unauthenticated user" } } } } })
            findItem(menu.sub_item_table, "Link this book").callback()
            assert.truthy(lastShown(env, "info").text:find("sign in again", 1, true))
            assert.equal("Account: Session rejected, sign in again",
                         account().text_func())
        end)
    end)

    describe("lists", function()
        it("shows pending highlights from the open book and history", function()
            load(readerUi(nil, {
                { datetime = "1", drawer = "lighten", text = "Frase uno.",
                  pageno = 10 },
                { datetime = "2", drawer = "lighten", text = " Frase uno. ",
                  pageno = 11 },                               -- duplicate
                { datetime = "3", page = 12 },                 -- bookmark
            }))
            env.history[1] = { file = "/mnt/us/Books/Diario.epub" } -- open one
            env.history[2] = { file = "/mnt/us/Books/Kafka.epub" }
            env.history[3] = { file = "/gone.epub", dim = true }
            env.sidecars["/mnt/us/Books/Kafka.epub"] = {
                partial_md5_checksum = "k1",
                doc_props = { title = "La metamorfosis", authors = "Franz Kafka" },
                annotations = { { datetime = "9", drawer = "lighten",
                                  text = "Gregorio Samsa", pageno = 1 } },
            }
            env.sidecars["/gone.epub"] = { annotations = {} }

            findItem(menu.sub_item_table, "Pending highlights").callback()
            local list = lastShown(env, "menu")
            assert.equal(2, #list.item_table)
            assert.equal("Diario para estoicos (not linked)",
                         list.item_table[1].text)
            assert.equal("1", list.item_table[1].mandatory)
            assert.equal("La metamorfosis (not linked)", list.item_table[2].text)
            local first = list.item_table[1].sub_item_table[1]
            assert.equal("p. 10 · Frase uno.", first.text)
        end)

        it("reports when nothing is pending", function()
            load()
            findItem(menu.sub_item_table, "Pending highlights").callback()
            assert.equal("No pending highlights.", lastShown(env, "info").text)
        end)

        it("unlinks a book with hold + confirmation", function()
            load(nil, { [LEDGER_PATH] = Fakes.store{ books = { a218 = {
                literal_id = DIARIO.id, title = "Diario para estoicos",
                local_title = "Diario para estoicos", source = "isbn",
                description = "Diario para estoicos — Ryan Holiday" } } } })
            findItem(menu.sub_item_table, "Linked books").callback()
            local list = lastShown(env, "menu")
            assert.equal("ISBN", list.item_table[1].mandatory)
            list.onMenuHold(list, list.item_table[1])
            local box = lastShown(env, "confirm")
            assert.truthy(box.text:find("stay there", 1, true))
            box.ok_callback()
            assert.same({}, env.files[LEDGER_PATH].data.books)
        end)
    end)

    describe("synchronisation", function()
        local function linkedLedger()
            return Fakes.store{ books = { a218 = { literal_id = DIARIO.id,
                title = "Diario para estoicos", description = "Diario",
                local_title = "Diario para estoicos", source = "isbn" } } }
        end

        local REAL_LOCAL = "«Si todos tus instintos están equivocados, "
            .. "entonces lo opuesto tendría que estar bien»,"

        it("registers gesture actions", function()
            load()
            assert.equal("LiteralSyncBook", env.actions.literal_sync_book.event)
            assert.is_true(env.actions.literal_sync_all.filemanager)
        end)

        it("syncs the open book: adopts the existing one, uploads the new",
           function()
            load(readerUi("isbn:9788429195828", {
                { datetime = "2026-12-10 10:59:09", drawer = "lighten",
                  text = REAL_LOCAL, pageno = 377, pos0 = "a", pos1 = "b" },
                { datetime = "2026-12-11 08:00:00", drawer = "lighten",
                  text = "El obstáculo es el camino.", pageno = 400,
                  pos0 = "c", pos1 = "d", note = "privada" },
            }), { [AUTH_PATH] = signedInStore(), [LEDGER_PATH] = linkedLedger() })
            env.transport = Fakes.transport({
                { 200, { data = { momentsByHandleAndBookId = { {
                    id = "cmxheknb416385905vs9eeg1j7ny",
                    quote = REAL_LOCAL:gsub(",$", "") } } } } },
                { 200, { data = { createMoment = { id = "m2" } } } },
            })
            findItem(menu.sub_item_table, "Sync this book").callback()

            assert.equal(2, #env.transport.requests)
            local vars = env.transport.requests[2].body.variables
            assert.equal("El obstáculo es el camino.", vars.quote)
            assert.equal("p. 400", vars.where)
            assert.is_nil(vars.note)
            local result = lastShown(env, "info").text
            assert.truthy(result:find("Synchronization complete\n\nUploaded: 1\n"
                .. "Already synchronized: 1\nPending: 0\nFailed: 0", 1, true))
            assert.truthy(findItem(menu.sub_item_table, "Last sync")
                .text_func():find("1 uploaded", 1, true))
            assert.truthy(env.progress[1]:find("Checking Literal", 1, true))

            -- Second sync: nothing to do, no request at all.
            env.transport = Fakes.transport({})
            findItem(menu.sub_item_table, "Sync this book").callback()
            assert.equal(0, #env.transport.requests)
            assert.truthy(lastShown(env, "info").text:find(
                "Uploaded: 0\nAlready synchronized: 2", 1, true))
        end)

        it("links an unlinked book first, then syncs it", function()
            load(readerUi("isbn:9788429195828", { { datetime = "1",
                drawer = "lighten", text = "Uno.", pageno = 1 } }),
                { [AUTH_PATH] = signedInStore() })
            env.transport = Fakes.transport({
                { 200, { data = { book = DIARIO } } },
                { 200, { data = { momentsByHandleAndBookId = {} } } },
                { 200, { data = { createMoment = { id = "m1" } } } },
            })
            findItem(menu.sub_item_table, "Sync this book").callback()
            assert.equal(3, #env.transport.requests)
            assert.truthy(lastShown(env, "info").text:find("Uploaded: 1", 1, true))
        end)

        it("does not sync when the edition choice is dismissed", function()
            load(readerUi(nil, { { datetime = "1",
                drawer = "lighten", text = "Uno." } }),
                { [AUTH_PATH] = signedInStore() })
            env.transport = Fakes.transport({ { 200, { data = {
                searchBookV2 = { DIARIO, { id = "ed2",
                    title = "Diario para estoicos",
                    authors = { { name = "Ryan Holiday" } } } } } } } })
            findItem(menu.sub_item_table, "Sync this book").callback()
            lastShown(env, "menu").close_callback()
            assert.equal(1, #env.transport.requests)
        end)

        it("syncs all books and reports the unlinked ones", function()
            load(readerUi(nil, { { datetime = "1", drawer = "lighten",
                text = "Uno.", pageno = 1 } }),
                { [AUTH_PATH] = signedInStore(), [LEDGER_PATH] = linkedLedger() })
            env.history[1] = { file = "/mnt/us/Books/Kafka.epub" }
            env.sidecars["/mnt/us/Books/Kafka.epub"] = {
                partial_md5_checksum = "k1",
                doc_props = { title = "La metamorfosis" },
                annotations = { { datetime = "9", drawer = "lighten",
                                  text = "Gregorio Samsa" } },
            }
            env.transport = Fakes.transport({
                { 200, { data = { momentsByHandleAndBookId = {} } } },
                { 200, { data = { createMoment = { id = "m1" } } } },
            })
            findItem(menu.sub_item_table, "Sync now").callback()
            local text = lastShown(env, "info").text
            assert.truthy(text:find("Uploaded: 1\nAlready synchronized: 0\n"
                .. "Pending: 1", 1, true))
            assert.truthy(text:find("Books not linked yet: 1", 1, true))
        end)

        it("stops on a rejected session and asks to sign in again", function()
            load(readerUi(nil, { { datetime = "1", drawer = "lighten",
                text = "Uno." } }),
                { [AUTH_PATH] = signedInStore(), [LEDGER_PATH] = linkedLedger() })
            env.transport = Fakes.transport({ { 200, { data = cjson.null,
                errors = { { message = "Unauthenticated user" } } } } })
            findItem(menu.sub_item_table, "Sync this book").callback()
            local text = lastShown(env, "info").text
            assert.truthy(text:find("Synchronization stopped", 1, true))
            assert.truthy(text:find("Sign in again", 1, true))
            assert.equal("Account: Session rejected, sign in again",
                         account().text_func())
        end)

        it("is cancelled when the progress message is dismissed", function()
            load(readerUi(nil, { { datetime = "1", drawer = "lighten",
                text = "Uno." } }),
                { [AUTH_PATH] = signedInStore(), [LEDGER_PATH] = linkedLedger() })
            env.trapper_continue = false
            findItem(menu.sub_item_table, "Sync this book").callback()
            assert.equal(0, #env.transport.requests)
            assert.truthy(lastShown(env, "info").text:find(
                "Synchronization cancelled", 1, true))
        end)

        it("sends notes only after the user confirms the setting", function()
            load(readerUi(nil, { { datetime = "1", drawer = "lighten",
                text = "Uno.", note = "mi nota" } }),
                { [AUTH_PATH] = signedInStore(), [LEDGER_PATH] = linkedLedger() })
            local item = findItem(findItem(menu.sub_item_table, "Settings")
                .sub_item_table, "Export personal notes")
            assert.is_false(item.checked_func())
            item.callback()
            local box = lastShown(env, "confirm")
            assert.truthy(box.text:find("public", 1, true))
            -- Dismissed (ConfirmBox's default cancel does nothing).
            if box.cancel_callback then box.cancel_callback() end
            assert.is_false(item.checked_func())
            item.callback()
            lastShown(env, "confirm").ok_callback()
            assert.is_true(item.checked_func())

            env.transport = Fakes.transport({
                { 200, { data = { momentsByHandleAndBookId = {} } } },
                { 200, { data = { createMoment = { id = "m1" } } } },
            })
            findItem(menu.sub_item_table, "Sync this book").callback()
            assert.equal("mi nota", env.transport.requests[2].body.variables.note)
        end)

        it("requires a session to sync", function()
            load(readerUi(nil, { { datetime = "1", drawer = "lighten",
                text = "Uno." } }))
            findItem(menu.sub_item_table, "Sync this book").callback()
            assert.truthy(lastShown(env, "info").text:find("Sign in", 1, true))
            assert.equal(0, #env.transport.requests)
        end)
    end)

    describe("automatic sync", function()
        local SETTINGS_PATH = "/settings/literal_sync.lua"
        local PAGE_RECORD = { id = "rp1", bookId = DIARIO.id, progress = 381,
                              capacity = 416, unit = "Page", completed = false }

        local function linkedLedger(extra)
            local data = { books = { a218 = { literal_id = DIARIO.id,
                title = "Diario para estoicos", description = "Diario",
                isbn13 = "9788429195828",
                local_title = "Diario para estoicos", source = "isbn" } } }
            for k, v in pairs(extra or {}) do data[k] = v end
            return Fakes.store(data)
        end

        local function settings(values)
            return Fakes.store(values or {})
        end

        local function progresses(list)
            return { 200, { data = { readingProgresses = list } } }
        end

        local function states(status)
            return { 200, { data = { myReadingStates = status and {
                { id = "s1", bookId = DIARIO.id, status = status } } or {} } } }
        end

        local function updated(value)
            return { 200, { data = { updateReadingProgress = {
                id = "rp1", bookId = DIARIO.id, progress = value } } } }
        end

        local function stateSet(status)
            return { 200, { data = { updateReadingState = {
                id = "s1", bookId = DIARIO.id, status = status } } } }
        end

        -- Opens the book (ReaderReady) in a fresh KOReader process, at
        -- screen page `page` of 100 (default 10, i.e. already 10 % read).
        local function open(files, annotations, status, page)
            load(readerUi(nil, annotations, status), files)
            env.page = page or 10
            plugin:onReaderReady()
        end

        -- Fires the 15-minute check as UIManager would (removing it first).
        local function firePeriodic()
            for i, t in ipairs(env.timers) do
                if t.seconds == 15 * 60 then
                    table.remove(env.timers, i).fn()
                    return
                end
            end
            error("no periodic check scheduled")
        end

        -- Runs queued timers (delays, pacing) until none remain, except the
        -- 15-minute periodic check, which re-arms itself.
        local function runTimers()
            local guard = 0
            local i = 1
            while i <= #env.timers do
                guard = guard + 1
                assert(guard < 200, "timer loop")
                if env.timers[i].seconds == 15 * 60 then
                    i = i + 1
                else
                    table.remove(env.timers, i).fn()
                    i = 1
                end
            end
        end

        local function readTo(page)
            for p = env.page + 1, page do
                env.page = p
                plugin:onPageUpdate(p)
            end
        end

        local function reading()
            return env.files[LEDGER_PATH].data.reading.a218
        end

        local function files(extra)
            local f = { [AUTH_PATH] = signedInStore(),
                        [LEDGER_PATH] = linkedLedger(),
                        [SETTINGS_PATH] = settings() }
            for k, v in pairs(extra or {}) do f[k] = v end
            return f
        end

        local function settingsItem(text)
            return findItem(findItem(menu.sub_item_table, "Settings")
                .sub_item_table, text)
        end

        it("offers the requested options, on by default except Wi-Fi",
           function()
            load()
            for __, name in ipairs({ "Automatic progress sync",
                    "Sync reading status", "Mark started books as reading",
                    "Mark finished books automatically",
                    "Never decrease progress", "Sync on book close",
                    "Sync when connection is available" }) do
                assert.is_true(settingsItem(name).checked_func(), name)
            end
            local wifi = settingsItem("Enable Wi-Fi automatically")
            assert.is_false(wifi.checked_func())
            wifi.callback()
            assert.is_true(wifi.checked_func())
            -- Actions, not switches.
            assert.is_nil(findItem(menu.sub_item_table, "Sync now").checked_func)
            assert.is_nil(findItem(menu.sub_item_table,
                "Reset reading progress").checked_func)
            assert.equal("Literal Sync: sync now",
                         env.actions.literal_sync_all.title)
        end)

        it("migrates 1.0.0 data without losing anything", function()
            local old_ledger = Fakes.store{
                books = { a218 = { literal_id = DIARIO.id, title = "Diario" } },
                highlights = { fp1 = { book = "a218", state = "synced",
                                       moment_id = "m1" } },
            }
            local auth = signedInStore()
            local token = auth.data.token
            load(nil, { [AUTH_PATH] = auth, [LEDGER_PATH] = old_ledger,
                        [SETTINGS_PATH] = settings{ auto_sync_on_wifi = false,
                            export_notes = true,
                            last_sync = { time = 1, uploaded = 1 } } })
            local data = old_ledger.data
            assert.equal(2, data.schema)
            assert.equal(DIARIO.id, data.books.a218.literal_id)
            assert.equal("m1", data.highlights.fp1.moment_id)
            assert.same({}, data.reading)
            local s = env.files[SETTINGS_PATH].data
            assert.is_false(s.sync_when_online) -- the user's choice is kept
            assert.is_nil(s.auto_sync_on_wifi)
            assert.is_true(s.export_notes)
            assert.equal(token, auth.data.token)
            assert.equal("Account: @reader", account().text_func())
            -- Running again changes nothing.
            local flushes = old_ledger.flushes
            load(nil, { [AUTH_PATH] = auth, [LEDGER_PATH] = old_ledger,
                        [SETTINGS_PATH] = env.files[SETTINGS_PATH] })
            assert.equal(flushes, old_ledger.flushes)
        end)

        it("tracks the furthest point in memory: no I/O, no requests per page",
           function()
            open(files())
            local ledger = env.files[LEDGER_PATH]
            local flushes = ledger.flushes
            readTo(65)
            plugin:onPageUpdate(20) -- back to a highlight at 20 %
            env.page = 20
            readTo(30)
            assert.equal(flushes, ledger.flushes)
            assert.equal(0, #env.transport.requests)
            plugin:onSaveSettings() -- KOReader's own save points
            assert.equal(flushes + 1, ledger.flushes)
            assert.near(0.65, reading().max, 1e-9)
            assert.equal("Reading progress: 65 %",
                findItem(menu.sub_item_table, "Reading progress").text_func())
        end)

        it("survives a restart and keeps the maximum, not the position",
           function()
            local f = files()
            open(f)
            readTo(65)
            plugin:onSuspend()
            env = nil
            -- KOReader restarts, the book reopens at 30 %.
            load(readerUi(), f)
            env.page = 30
            plugin:onReaderReady()
            assert.near(0.65, reading().max, 1e-9)
        end)

        it("syncs on close: one read, then only what changed", function()
            open(files())
            readTo(95)
            env.transport = Fakes.transport({
                progresses({ PAGE_RECORD }), states("IS_READING"),
                updated(395),
            })
            plugin:onCloseDocument()
            runTimers()
            local vars = env.transport.requests[3].body.variables
            assert.same({ bookId = DIARIO.id, unit = "Page", capacity = 416,
                          progress = 395, readingProgressId = "rp1" }, vars)
            assert.equal(0, #env.notifications) -- progress is silent
            assert.equal(0, #env.shown)         -- no dialogs
            -- Close again without reading: nothing is sent at all.
            open(env.files)
            env.transport = Fakes.transport({})
            plugin:onCloseDocument()
            runTimers()
            assert.equal(0, #env.transport.requests)
        end)

        it("reads offline and sends when the connection comes back",
           function()
            open(files())
            env.connected = false
            readTo(50)
            plugin:onCloseDocument()
            runTimers()
            assert.equal(0, #env.transport.requests)
            assert.equal(0, env.wifi_before) -- Wi-Fi is not turned on

            -- Later, in the file browser, Wi-Fi connects.
            local f = env.files
            load(nil, f)
            env.connected = true
            env.transport = Fakes.transport({
                progresses({}), states("IS_READING"),
                updated(50),
            })
            plugin:onNetworkConnected()
            plugin:onNetworkConnected() -- flapping: one sync only
            runTimers()
            assert.equal(3, #env.transport.requests)
            assert.same({ bookId = DIARIO.id, unit = "Percent",
                          capacity = 100, progress = 50 },
                        env.transport.requests[3].body.variables)
        end)

        it("never lowers Literal's progress", function()
            open(files())
            readTo(50)
            env.transport = Fakes.transport({
                progresses({ PAGE_RECORD }), states("IS_READING") })
            plugin:onCloseDocument()
            runTimers()
            assert.equal(2, #env.transport.requests)
            local record = reading()
            assert.is_true(record.sent.ahead)

            -- Sync now says why nothing changed, instead of only "up to date".
            env.transport = Fakes.transport({})
            plugin:syncNow()
            local text = lastShown(env, "info").text
            assert.truthy(text:find("up to date", 1, true))
            assert.truthy(text:find("Reset reading progress", 1, true))
            assert.equal(0, #env.transport.requests)
        end)

        it("does not mark books as started just for opening them", function()
            env = nil
            load(readerUi(), files())
            env.page = 0
            plugin:onReaderReady()
            env.transport = Fakes.transport({})
            plugin:onCloseDocument()
            runTimers()
            assert.equal(0, #env.transport.requests)
            -- Books in the history that were never opened since 1.1 are not
            -- touched either (no reading record).
            assert.is_nil(env.files[LEDGER_PATH].data.reading.other)
        end)

        it("marks a book as Reading when it is started", function()
            open(files())
            env.transport = Fakes.transport({
                progresses({}), states(nil), stateSet("IS_READING"),
                updated(12),
            })
            env.files[SETTINGS_PATH]:saveSetting("percent_unit", "Percent")
            readTo(12)
            plugin:onCloseDocument()
            runTimers()
            assert.equal("IS_READING",
                env.transport.requests[3].body.variables.readingStatus)
            assert.equal(12, env.transport.requests[4].body.variables.progress)
            assert.truthy(reading().started_at)
        end)

        it("marks a finished book as Finished, with a short notice", function()
            open(files(), nil, "complete")
            env.transport = Fakes.transport({
                progresses({ PAGE_RECORD }), states("IS_READING"),
                updated(416), stateSet("FINISHED"),
            })
            plugin:onCloseDocument()
            runTimers()
            assert.equal("FINISHED",
                env.transport.requests[4].body.variables.readingStatus)
            assert.equal(1, #env.notifications)
            assert.truthy(env.notifications[1].text:find(
                "Diario para estoicos marked as finished", 1, true))
            assert.truthy(reading().finished_at)
        end)

        it("resets progress for a re-read, on request only", function()
            open(files(), nil, "complete")
            reading().sent = { fraction = 1, status = "FINISHED" }
            env.page = 5
            env.connected = false
            findItem(menu.sub_item_table, "Reset reading progress")
                .callback{ updateItems = function() end }
            lastShown(env, "confirm").ok_callback()
            assert.is_true(reading().reset_pending)
            assert.truthy(lastShown(env, "info").text:find("next sync", 1, true))
            env.connected = true
            env.transport = Fakes.transport({
                progresses({ PAGE_RECORD }), states("FINISHED"),
                stateSet("IS_READING"), updated(21),
            })
            plugin:onCloseDocument()
            runTimers()
            assert.equal("IS_READING",
                env.transport.requests[3].body.variables.readingStatus)
            assert.equal(21, env.transport.requests[4].body.variables.progress)
        end)

        it("respects the switches", function()
            open(files{ [SETTINGS_PATH] = settings{ sync_on_close = false } })
            readTo(50)
            plugin:onCloseDocument()
            runTimers()
            assert.equal(0, #env.transport.requests)

            open(files{ [SETTINGS_PATH] = settings{ sync_when_online = false } })
            plugin:onNetworkConnected()
            assert.equal(0, #env.timers - 1) -- only the periodic check
        end)

        it("turns Wi-Fi on at close only when enabled, then hands it back",
           function()
            open(files{ [SETTINGS_PATH] = settings{ auto_wifi = true } })
            readTo(95)
            env.connected = false
            env.transport = Fakes.transport({
                progresses({ PAGE_RECORD }), states("IS_READING"),
                updated(395),
            })
            plugin:onCloseDocument()
            runTimers()
            assert.equal(1, env.wifi_before)
            assert.equal(1, env.wifi_after)
            assert.equal(3, #env.transport.requests)
        end)

        it("does not turn Wi-Fi on when there is nothing to send", function()
            open(files{ [SETTINGS_PATH] = settings{ auto_wifi = true } },
                 nil, nil, 0)
            env.connected = false
            plugin:onCloseDocument()
            runTimers()
            assert.equal(0, env.wifi_before)
        end)

        it("checks every 15 minutes while reading, only when connected",
           function()
            open(files())
            readTo(95)
            env.connected = false
            env.transport = Fakes.transport({})
            firePeriodic()
            runTimers()
            assert.equal(0, #env.transport.requests)
            assert.equal(0, env.wifi_before)
            env.connected = true
            env.transport = Fakes.transport({
                progresses({ PAGE_RECORD }), states("IS_READING"),
                updated(395),
            })
            firePeriodic()
            runTimers()
            assert.equal(3, #env.transport.requests)
            -- Nothing new: the next check makes no request.
            env.transport = Fakes.transport({})
            firePeriodic()
            runTimers()
            assert.equal(0, #env.transport.requests)
            plugin:onCloseWidget()
            assert.equal(0, #env.timers)
        end)

        it("links a started book in the background when unambiguous",
           function()
            open({ [AUTH_PATH] = signedInStore(),
                   [SETTINGS_PATH] = settings{ percent_unit = "Percent" } })
            readTo(30)
            env.transport = Fakes.transport({
                { 200, { data = { searchBookV2 = { DIARIO } } } },
                progresses({}), states("IS_READING"), updated(30),
            })
            plugin:onCloseDocument()
            runTimers()
            assert.equal(DIARIO.id,
                env.files[LEDGER_PATH].data.books.a218.literal_id)
            assert.equal(30, env.transport.requests[4].body.variables.progress)
        end)

        it("a book Literal cannot look up does not stop the sync",
           function()
            open({ [AUTH_PATH] = signedInStore(),
                   [SETTINGS_PATH] = settings{ percent_unit = "Percent" } })
            readTo(30)
            env.transport = Fakes.transport({
                { 200, { data = Fakes.json.null,
                         errors = { { message = "Search is unavailable" } } } },
            })
            findItem(menu.sub_item_table, "Sync now").callback()
            local text = lastShown(env, "info").text
            assert.falsy(text:find("stopped", 1, true))
            assert.falsy(text:find("connection", 1, true))
            assert.truthy(text:find("could not look up: 1", 1, true))
            assert.truthy(text:find(
                "Details: SearchBooks · graphql · HTTP 200: Search is unavailable",
                1, true))
            -- Kept for the "Last sync" item, and logged for crash.log.
            local last = env.files[SETTINGS_PATH].data.last_sync
            assert.truthy(last.error:find("Search is unavailable", 1, true))
            local logged = false
            for __, entry in ipairs(env.logs) do
                local parts = {}
                for i = 1, select("#", unpack(entry)) do
                    parts[i] = tostring(entry[i])
                end
                if table.concat(parts, " "):find("SearchBooks", 1, true) then
                    logged = true
                end
            end
            assert.is_true(logged)
            -- Not looked up again until tomorrow.
            assert.truthy(reading().link_error)
        end)

        it("syncs a book that has no progress on Literal yet (1984 case)",
           function()
            open(files())
            readTo(30)
            local no_progress = { 200, { data = Fakes.json.null, errors = { {
                message = "Cannot read properties of null (reading 'profile')",
                path = { "readingProgresses" } } } } }
            env.transport = Fakes.transport({
                no_progress, no_progress, states("IS_READING"), updated(30),
            })
            findItem(menu.sub_item_table, "Sync now").callback()
            local text = lastShown(env, "info").text
            assert.truthy(text:find("Synchronization complete", 1, true))
            assert.truthy(text:find("Reading progress updated: 1", 1, true))
            assert.falsy(text:find("Details", 1, true))
            assert.same({ bookId = DIARIO.id, unit = "Percent",
                          capacity = 100, progress = 30 },
                        env.transport.requests[4].body.variables)
        end)

        it("shows Literal's answer when progress is refused", function()
            open(files())
            readTo(60)
            env.transport = Fakes.transport({
                progresses({}), states("IS_READING"),
                { 400, { errors = { { message = 'Variable "$progress" got invalid value' } } } },
            })
            env.files[SETTINGS_PATH]:saveSetting("percent_unit", "Percent")
            findItem(menu.sub_item_table, "Sync now").callback()
            local text = lastShown(env, "info").text
            assert.truthy(text:find("Synchronization complete", 1, true))
            assert.truthy(text:find("Details: updateReadingProgress", 1, true))
            assert.truthy(text:find("retried on the next sync", 1, true))
        end)

        it("asks for the edition once, while reading, when ambiguous",
           function()
            local f = { [AUTH_PATH] = signedInStore(),
                        [SETTINGS_PATH] = settings() }
            open(f)
            readTo(30)
            local other = { id = "ed2", title = "Diario para estoicos",
                            authors = { { name = "Ryan Holiday" } } }
            env.transport = Fakes.transport({ { 200, { data = {
                searchBookV2 = { DIARIO, other } } } } })
            plugin:onCloseDocument()
            runTimers()
            assert.equal(0, #env.shown) -- never a dialog in the background
            assert.is_true(reading().needs_choice)

            -- Next time the book is opened (online): the list, once.
            open(f)
            env.transport = Fakes.transport({ { 200, { data = {
                searchBookV2 = { DIARIO, other } } } } })
            runTimers()
            local list = lastShown(env, "menu")
            assert.truthy(list)
            list.close_callback()
            open(f)
            runTimers()
            assert.is_nil(lastShown(env, "menu"))
        end)

        it("keeps syncing highlights in the same run", function()
            open(files(), { { datetime = "1", drawer = "lighten",
                              text = "Uno.", pageno = 3 } })
            readTo(95)
            env.transport = Fakes.transport({
                { 200, { data = { momentsByHandleAndBookId = {} } } },
                { 200, { data = { createMoment = { id = "m1" } } } },
                progresses({ PAGE_RECORD }), states("IS_READING"),
                updated(395),
            })
            plugin:onCloseDocument()
            runTimers()
            assert.equal(5, #env.transport.requests)
            assert.equal("Literal Sync: 1 highlights uploaded.",
                         env.notifications[1].text)
            assert.truthy(findItem(menu.sub_item_table, "Last sync")
                .text_func():find("(auto)", 1, true))
        end)

        it("handles a rejected session without dialogs", function()
            open(files())
            readTo(95)
            env.transport = Fakes.transport({ { 200, { data = cjson.null,
                errors = { { message = "Unauthenticated user" } } } } })
            plugin:onCloseDocument()
            runTimers()
            assert.equal(0, #env.shown)
            assert.truthy(env.notifications[1].text:find("sign in again", 1, true))
            assert.equal("Account: Session rejected, sign in again",
                         account().text_func())
            -- Nothing was marked as sent: it goes out after signing in again.
            assert.is_nil(reading().sent)
        end)

        it("waits through UI timers instead of blocking", function()
            open(files(), { { datetime = "1", drawer = "lighten", text = "Uno." },
                            { datetime = "2", drawer = "lighten", text = "Dos." } },
                 nil, 0)
            env.transport = Fakes.transport({
                { 200, { data = { momentsByHandleAndBookId = {} } } },
                { 200, { data = { createMoment = { id = "m1" } } } },
                { 200, { data = { createMoment = { id = "m2" } } } },
            })
            plugin:onCloseDocument()
            table.remove(env.timers, 1).fn() -- the close delay
            assert.is_true(#env.transport.requests < 3) -- yielded to the UI
            runTimers()
            assert.equal(3, #env.transport.requests)
        end)

        it("keeps a manual sync from overlapping a background one", function()
            open(files(), { { datetime = "1", drawer = "lighten", text = "Uno." } },
                 nil, 0)
            env.transport = Fakes.transport({
                { 200, { data = { momentsByHandleAndBookId = {} } } },
                { 200, { data = { createMoment = { id = "m1" } } } },
            })
            plugin:onNetworkConnected()
            local delay
            for i, t in ipairs(env.timers) do
                if t.seconds == 5 then delay = table.remove(env.timers, i) end
            end
            delay.fn() -- starts, then waits on pacing
            findItem(menu.sub_item_table, "Sync this book").callback()
            assert.truthy(lastShown(env, "info").text:find(
                "already running", 1, true))
            runTimers()
            assert.equal(2, #env.transport.requests)
            -- Finished: manual sync works again, with nothing left to send.
            env.transport = Fakes.transport({})
            findItem(menu.sub_item_table, "Sync this book").callback()
            assert.equal(0, #env.transport.requests)
            assert.truthy(lastShown(env, "info").text:find(
                "Uploaded: 0\nAlready synchronized: 1", 1, true))
        end)

        it("Sync now sends progress, status and highlights with a report",
           function()
            open(files(), nil, "complete")
            env.transport = Fakes.transport({
                progresses({ PAGE_RECORD }), states("IS_READING"),
                updated(416), stateSet("FINISHED"),
            })
            findItem(menu.sub_item_table, "Sync now").callback()
            local text = lastShown(env, "info").text
            assert.truthy(text:find("Reading progress updated: 1", 1, true))
            assert.truthy(text:find("Marked as finished: Diario para estoicos",
                                    1, true))
        end)
    end)
end)
