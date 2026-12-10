--[[--
Literal Sync for KOReader.

Sends KOReader highlights to Literal: manually from the menu or a gesture,
and optionally in the background whenever Wi-Fi connects.

@module koplugin.literal
]]

local BookList = require("ui/widget/booklist")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local LuaSettings = require("luasettings")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local ReadHistory = require("readhistory")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffiUtil = require("ffi/util")
local logger = require("logger")
local md5 = require("ffi/sha2").md5
local rapidjson = require("rapidjson")
local time = require("ui/time")
local T = ffiUtil.template
local _ = require("gettext")

local Annotations = require("literal/annotations")
local Api = require("literal/api")
local Auth = require("literal/auth")
local Background = require("literal/background")
local Books = require("literal/books")
local Ledger = require("literal/ledger")
local Sync = require("literal/sync")
local Ui = require("literal/ui")
local transport = require("literal/transport")

local VERSION = "1.0.0"
local MENU_ID = "literal_sync"
local AUTH_FILE = "literal_sync_auth.lua"
local LEDGER_FILE = "literal_sync_ledger.lua"
local SETTINGS_FILE = "literal_sync.lua"
-- Wait after Wi-Fi connects before an automatic sync (lets DNS settle).
local AUTO_SYNC_DELAY_SECONDS = 5
-- Minimum time between two automatic syncs (Wi-Fi may flap).
local AUTO_SYNC_MIN_INTERVAL_SECONDS = 15 * 60

local JSON = {
    encode = rapidjson.encode,
    decode = rapidjson.decode,
    null = rapidjson.null,
}

local function blockingSleep(seconds)
    ffiUtil.usleep(math.floor(seconds * 1000000))
end

local function monotonicSeconds()
    return time.to_s(time.now())
end

--[[--
Puts Literal Sync first in the Tools tab (page 1) of the reader and the file
browser. KOReader caches these order tables through `require`, and its own
`ui/plugin/insert_menu` helper edits them the same way; no file is modified.
A custom `settings/*_menu_order.lua` written by the user still takes priority.
]]
local function placeFirstInTools(order_module)
    local ok, order = pcall(require, order_module)
    if not ok or type(order) ~= "table" or type(order.tools) ~= "table" then
        return
    end
    for __, id in ipairs(order.tools) do
        if id == MENU_ID then
            return
        end
    end
    table.insert(order.tools, 1, MENU_ID)
end

placeFirstInTools("ui/elements/reader_menu_order")
placeFirstInTools("ui/elements/filemanager_menu_order")

-- State shared by the reader and file browser instances of the plugin (the
-- module is loaded once): one copy of the ledger in memory, one sync at a time.
local shared

local function sharedState()
    if shared then
        return shared
    end
    local settings_dir = DataStorage:getSettingsDir()
    local api = Api:new{
        transport = transport,
        json = JSON,
        clock = monotonicSeconds,
        sleep = blockingSleep,
    }
    shared = {
        api = api,
        auth = Auth:new{
            api = api,
            store = LuaSettings:open(settings_dir .. "/" .. AUTH_FILE),
            json_decode = rapidjson.decode,
        },
        ledger = Ledger:new{
            store = LuaSettings:open(settings_dir .. "/" .. LEDGER_FILE),
        },
        settings = LuaSettings:open(settings_dir .. "/" .. SETTINGS_FILE),
        sync_running = false,
    }
    return shared
end

local LiteralSync = WidgetContainer:extend{
    name = "literal",
}

function LiteralSync:init()
    self.shared = sharedState()
    self.api = self.shared.api
    self.auth = self.shared.auth
    self.ledger = self.shared.ledger
    self.settings = self.shared.settings
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function LiteralSync:onCloseWidget()
    if self.auto_sync_task then
        UIManager:unschedule(self.auto_sync_task)
        self.auto_sync_task = nil
    end
end

function LiteralSync:onDispatcherRegisterActions()
    Dispatcher:registerAction("literal_sync_book", {
        category = "none", event = "LiteralSyncBook",
        title = _("Literal Sync: sync this book"), reader = true,
    })
    Dispatcher:registerAction("literal_sync_all", {
        category = "none", event = "LiteralSyncAll",
        title = _("Literal Sync: sync all books"),
        reader = true, filemanager = true,
    })
end

function LiteralSync:onLiteralSyncBook()
    self:syncCurrentBook()
    return true
end

function LiteralSync:onLiteralSyncAll()
    self:syncAllBooks()
    return true
end

local function formatDate(epoch)
    return os.date("%d %b %Y", epoch)
end

local function formatDateTime(epoch)
    return os.date("%d %b, %H:%M", epoch)
end

-- User-facing text for an error from literal.api / literal.auth.
local function describeError(err, context)
    local kind = err and err.kind
    if kind == "input" then
        return _("Please enter your e-mail and password.")
    elseif kind == Api.ERR_GRAPHQL and context == "sign_in" then
        return T(_("Literal did not accept the sign-in:\n%1"), err.message)
    elseif kind == Api.ERR_GRAPHQL then
        return T(_("Literal returned an error:\n%1"), err.message)
    elseif kind == Api.ERR_AUTH then
        return _("Literal rejected the session. Please sign in again in Settings → Account.")
    elseif kind == Api.ERR_NETWORK then
        return _("Could not reach Literal. Check the Wi-Fi connection and try again.")
    elseif kind == Api.ERR_RATE_LIMIT then
        return _("Literal is limiting requests. Please try again later.")
    elseif kind == Api.ERR_SERVER then
        return _("Literal is not responding right now. Please try again later.")
    end
    return _("Unexpected answer from Literal. Please try again later.")
end

function LiteralSync:isReader()
    return self.ui.document ~= nil and self.ui.annotation ~= nil
end

function LiteralSync:currentBookInfo()
    if not self:isReader() then
        return nil
    end
    return Annotations.bookInfo(self.ui.doc_settings, self.ui.document.file)
end

-- Book of the open document, with its live (possibly unsaved) highlights.
function LiteralSync:currentBook()
    local info = self:currentBookInfo()
    if not info then
        return nil
    end
    return info, Annotations.extract(self.ui.annotation.annotations, md5)
end

--- Books from KOReader history (plus the open one) with their highlights.
function LiteralSync:collectBooks()
    local books, seen = {}, {}
    local info, items = self:currentBook()
    if info then
        table.insert(books, { info = info, items = items })
        seen[info.file] = true
    end
    for __, entry in ipairs(ReadHistory.hist) do
        local file = entry.file
        if not entry.dim and not seen[file]
                and BookList.hasBookBeenOpened(file) then
            seen[file] = true
            local ok, book = pcall(function()
                local doc_settings = BookList.getDocSettings(file)
                return {
                    info = Annotations.bookInfo(doc_settings, file),
                    items = Annotations.extract(
                        Annotations.fromSidecar(doc_settings), md5),
                }
            end)
            if ok then
                table.insert(books, book)
            else
                logger.warn("literal: cannot read sidecar of a history entry")
            end
        end
    end
    return books
end

function LiteralSync:requireSession()
    if self.auth:isUsable() then
        return true
    end
    Ui.info(_("Sign in to Literal first: Settings → Account."))
    return false
end

-- ── Account ─────────────────────────────────────────────────────────────

function LiteralSync:getAccountSummary()
    local state = self.auth:getState()
    local handle = self.auth:getHandle()
    if state == Auth.STATE_SIGNED_OUT then
        return _("Not signed in")
    elseif state == Auth.STATE_EXPIRED then
        return _("Session expired")
    elseif state == Auth.STATE_REJECTED then
        return _("Session rejected, sign in again")
    elseif state == Auth.STATE_EXPIRING then
        return T(_("@%1 · expires %2"), handle,
                 formatDate(self.auth:getExpiresAt()))
    end
    return T(_("@%1"), handle)
end

function LiteralSync:showSignInDialog()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Sign in to Literal"),
        fields = {
            { text = "", hint = _("E-mail") },
            { text = "", hint = _("Password"), text_type = "password" },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Sign in"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dialog:getFields()
                        UIManager:close(dialog)
                        local email, password = fields[1], fields[2]
                        NetworkMgr:runWhenOnline(function()
                            self:signIn(email, password)
                        end)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function LiteralSync:signIn(email, password)
    local idle = Ui.busy(_("Signing in…"))
    local ok, err = self.auth:signIn(email, password)
    idle()
    if not ok then
        logger.warn("literal: sign-in failed:", err and err.kind)
        Ui.info(describeError(err, "sign_in"))
        return
    end
    logger.info("literal: signed in")
    local expires_at = self.auth:getExpiresAt()
    Ui.info(T(_("Signed in as @%1.\n\nSession valid until %2.\n\nHighlights you sync will be public on your Literal profile."),
              self.auth:getHandle(),
              expires_at and formatDate(expires_at) or _("unknown")))
end

function LiteralSync:confirmSignOut(touchmenu_instance)
    UIManager:show(ConfirmBox:new{
        text = _("Sign out of Literal on this device?\n\nNothing is deleted from Literal."),
        ok_text = _("Sign out"),
        ok_callback = function()
            self.auth:signOut()
            logger.info("literal: signed out")
            if touchmenu_instance then
                touchmenu_instance:updateItems()
            end
        end,
    })
end

-- ── Linking ─────────────────────────────────────────────────────────────

--[[--
Resolves the Literal edition of a book (link → ISBN → search → choice).
`on_done(link|nil)` is called only when a link exists at the end.
]]
function LiteralSync:resolveBook(info, ignore_link, on_done)
    local idle = function() end
    local function busy()
        idle()
        idle = Ui.busy(_("Looking up the book on Literal…"))
    end
    busy()
    Books.resolve{
        api = self.api,
        ledger = self.ledger,
        info = info,
        now = os.time,
        ignore_link = ignore_link,
        prompt = {
            confirmIsbn = function(book, on_link, on_search, on_skip)
                idle()
                Ui.confirmIsbn(book, on_link,
                    function() busy() on_search() end, on_skip)
            end,
            chooseCandidate = function(candidates, query, on_pick, on_search)
                idle()
                Ui.chooseCandidate(candidates, query, on_pick,
                    function(text) busy() on_search(text) end)
            end,
        },
        done = function(link, err)
            idle()
            if err then
                if err.kind == Api.ERR_AUTH then
                    self.auth:markRejected()
                end
                logger.warn("literal: resolve failed:", err.kind)
                Ui.info(describeError(err))
                return
            end
            if link and on_done then
                on_done(link)
            end
        end,
    }
end

function LiteralSync:linkCurrentBook(touchmenu_instance)
    local info = self:currentBookInfo()
    if not info or not self:requireSession() then
        return
    end
    local function run(ignore_link)
        NetworkMgr:runWhenOnline(function()
            self:resolveBook(info, ignore_link, function(link)
                Ui.info(T(_("Linked to:\n\n%1"), link.description))
                if touchmenu_instance then
                    touchmenu_instance:updateItems()
                end
            end)
        end)
    end
    local link = self.ledger:getLink(info.key)
    if not link then
        return run(false)
    end
    UIManager:show(ConfirmBox:new{
        text = T(_("This book is linked to:\n\n%1\n\nChoose another edition?"),
                 link.description or link.title),
        ok_text = _("Change"),
        ok_callback = function() run(true) end,
    })
end

-- ── Synchronisation ─────────────────────────────────────────────────────

function LiteralSync:exportNotes()
    return self.settings:isTrue("export_notes")
end

local STOP_MESSAGES = {
    [Sync.STOP_AUTH] = _("Literal rejected the session. Sign in again in Settings → Account."),
    [Sync.STOP_CONNECTION] = _("The connection was interrupted. Pending highlights will be checked against Literal and sent next time."),
    [Sync.STOP_RATE_LIMIT] = _("Literal is limiting requests. Please try again later."),
}

function LiteralSync:formatReport(report)
    local title = _("Synchronization complete")
    if report.stopped == Sync.STOP_CANCELLED then
        title = _("Synchronization cancelled")
    elseif report.stopped then
        title = _("Synchronization stopped")
    end
    local lines = {
        title,
        "",
        T(_("Uploaded: %1"), report.uploaded),
        T(_("Already synchronized: %1"), report.already),
        T(_("Pending: %1"), report.pending),
        T(_("Failed: %1"), report.failed),
    }
    local notes = {}
    if STOP_MESSAGES[report.stopped] then
        table.insert(notes, STOP_MESSAGES[report.stopped])
    end
    if report.not_linked > 0 then
        table.insert(notes, T(_("Books not linked yet: %1. Open each one and use Link this book."),
                              report.not_linked))
    end
    if report.failed > 0 then
        table.insert(notes, _("Failed highlights are retried on the next sync."))
    end
    if self.auth:getState() == Auth.STATE_EXPIRING then
        table.insert(notes, T(_("Your Literal session expires on %1. Sign in again soon."),
                              formatDate(self.auth:getExpiresAt())))
    end
    if #notes > 0 then
        table.insert(lines, "")
        table.insert(lines, table.concat(notes, "\n\n"))
    end
    return table.concat(lines, "\n")
end

--- Runs the engine with progress and cancel (tap the message to cancel).
--- Saves the result of a sync (manual or automatic).
function LiteralSync:recordSync(report, automatic)
    if report.stopped == Sync.STOP_AUTH then
        self.auth:markRejected()
    end
    logger.info("literal: sync finished", automatic and "auto" or "manual",
                report.uploaded, report.already, report.pending,
                report.failed, report.stopped)
    self.settings:saveSetting("last_sync", {
        time = os.time(),
        uploaded = report.uploaded,
        already = report.already,
        pending = report.pending,
        failed = report.failed,
        stopped = report.stopped,
        automatic = automatic or nil,
    })
    self.settings:flush()
end

function LiteralSync:runSync(books)
    if self.shared.sync_running then
        Ui.info(_("A sync is already running. Please wait a moment."))
        return
    end
    self.shared.sync_running = true
    Trapper:wrap(function()
        local sync = Sync:new{
            api = self.api,
            ledger = self.ledger,
            handle = self.auth:getHandle(),
            export_notes = self:exportNotes(),
            now = os.time,
            sleep = blockingSleep,
            progress = function(title, index, total)
                if index then
                    return Trapper:info(T(_("Uploading to Literal…\n\n%1\n%2 of %3\n\nTap to cancel."),
                                          title, index, total))
                end
                return Trapper:info(T(_("Checking Literal…\n\n%1\n\nTap to cancel."), title))
            end,
        }
        local ok, report = pcall(sync.run, sync, books)
        self.shared.sync_running = false
        Trapper:clear()
        if not ok then
            logger.warn("literal: sync error:", report)
            Ui.info(_("Unexpected error during the sync. Nothing was marked as synchronized without Literal's confirmation."))
            return
        end
        self:recordSync(report, false)
        Ui.info(self:formatReport(report))
    end)
end

function LiteralSync:syncCurrentBook()
    local info, items = self:currentBook()
    if not info or not self:requireSession() then
        return
    end
    if #items == 0 then
        Ui.info(_("This book has no highlights to sync."))
        return
    end
    NetworkMgr:runWhenOnline(function()
        local link = self.ledger:getLink(info.key)
        if link then
            return self:runSync({ { info = info, items = items, link = link } })
        end
        self:resolveBook(info, false, function(new_link)
            self:runSync({ { info = info, items = items, link = new_link } })
        end)
    end)
end

function LiteralSync:syncAllBooks()
    if not self:requireSession() then
        return
    end
    local idle = Ui.busy(_("Reading highlights…"))
    local books = {}
    for __, book in ipairs(self:collectBooks()) do
        if #book.items > 0 then
            book.link = self.ledger:getLink(book.info.key)
            table.insert(books, book)
        end
    end
    idle()
    if #books == 0 then
        Ui.info(_("No highlights to sync."))
        return
    end
    NetworkMgr:runWhenOnline(function()
        self:runSync(books)
    end)
end

-- ── Automatic sync when Wi-Fi connects ─────────────────────────────────

function LiteralSync:autoSyncEnabled()
    return self.settings:isTrue("auto_sync_on_wifi")
end

function LiteralSync:toggleAutoSync()
    if self:autoSyncEnabled() then
        self.settings:makeFalse("auto_sync_on_wifi")
    else
        self.settings:makeTrue("auto_sync_on_wifi")
    end
    self.settings:flush()
end

--- KOReader broadcasts this event each time Wi-Fi connects.
function LiteralSync:onNetworkConnected()
    if not self:autoSyncEnabled() then
        return
    end
    if self.auto_sync_task then
        UIManager:unschedule(self.auto_sync_task)
    end
    self.auto_sync_task = function()
        self.auto_sync_task = nil
        self:autoSync()
    end
    UIManager:scheduleIn(AUTO_SYNC_DELAY_SECONDS, self.auto_sync_task)
end

-- Linked books with highlights; unlinked books wait for a manual link.
function LiteralSync:collectLinkedBooks()
    local books = {}
    for __, book in ipairs(self:collectBooks()) do
        local link = self.ledger:getLink(book.info.key)
        if link and #book.items > 0 then
            book.link = link
            table.insert(books, book)
        end
    end
    return books
end

local function hasPending(ledger, books)
    for __, book in ipairs(books) do
        local pending = ledger:pendingOf(Annotations.uniqueByQuote(book.items))
        if #pending > 0 then
            return true
        end
    end
    return false
end

--[[--
Background sync of linked books, started by `onNetworkConnected`.
Never turns Wi-Fi on, never shows dialogs, never links books. Requests are
paced through UIManager timers so KOReader stays usable meanwhile. Shows a
short notification only when something was uploaded or needs attention.
]]
function LiteralSync:autoSync()
    local state = self.shared
    if state.sync_running or not self:autoSyncEnabled()
            or not self.auth:isUsable() or not NetworkMgr:isConnected() then
        return false
    end
    local last = self.settings:readSetting("last_auto_sync")
    local now = os.time()
    if last and now >= last and now - last < AUTO_SYNC_MIN_INTERVAL_SECONDS then
        return false
    end
    local books = self:collectLinkedBooks()
    if not hasPending(self.ledger, books) then
        return false
    end
    state.sync_running = true
    self.settings:saveSetting("last_auto_sync", now)
    self.settings:flush()
    local api = Api:new{
        transport = transport,
        json = JSON,
        clock = monotonicSeconds,
        token = self.auth:getToken(),
    }
    local report
    Background.start(function(sleep)
        api.sleep = sleep
        local sync = Sync:new{
            api = api,
            ledger = self.ledger,
            handle = self.auth:getHandle(),
            export_notes = self:exportNotes(),
            now = os.time,
            sleep = sleep,
        }
        report = sync:run(books)
    end, function(seconds, step)
        UIManager:scheduleIn(seconds, step)
    end, function(ok, err)
        state.sync_running = false
        if not ok then
            logger.warn("literal: auto sync error:", err)
            return
        end
        self:recordSync(report, true)
        local text
        if report.stopped == Sync.STOP_AUTH then
            text = _("Literal Sync: sign in again in Settings → Account.")
        elseif report.uploaded > 0 then
            text = T(_("Literal Sync: %1 highlights uploaded."), report.uploaded)
        end
        if text then
            Notification:notify(text, Notification.SOURCE_ALWAYS_SHOW)
        end
    end)
    return true
end

function LiteralSync:getLastSyncText()
    local last = self.settings:readSetting("last_sync")
    if not last then
        return _("Last sync: never")
    end
    local suffix = T(_("%1 uploaded"), last.uploaded)
    if last.stopped == Sync.STOP_CANCELLED then
        suffix = _("cancelled")
    elseif last.stopped then
        suffix = _("stopped")
    end
    if last.automatic then
        suffix = T(_("%1 (auto)"), suffix)
    end
    return T(_("Last sync: %1 · %2"), formatDateTime(last.time), suffix)
end

function LiteralSync:toggleExportNotes(touchmenu_instance)
    if self:exportNotes() then
        self.settings:makeFalse("export_notes")
        self.settings:flush()
        if touchmenu_instance then touchmenu_instance:updateItems() end
        return
    end
    UIManager:show(ConfirmBox:new{
        text = _("Send personal notes with highlights?\n\nNotes will be public on your Literal profile. Highlights already synced are not updated."),
        ok_text = _("Send notes"),
        ok_callback = function()
            self.settings:makeTrue("export_notes")
            self.settings:flush()
            if touchmenu_instance then touchmenu_instance:updateItems() end
        end,
    })
end

-- ── Lists ───────────────────────────────────────────────────────────────

function LiteralSync:showPending()
    local idle = Ui.busy(_("Reading highlights…"))
    local books = {}
    for __, book in ipairs(self:collectBooks()) do
        local unique = Annotations.uniqueByQuote(book.items)
        local pending = self.ledger:pendingOf(unique)
        if #pending > 0 then
            table.insert(books, {
                info = book.info,
                pending = pending,
                link = self.ledger:getLink(book.info.key),
            })
        end
    end
    idle()
    Ui.showPending(books)
end

function LiteralSync:showLinks()
    Ui.showLinks(self.ledger:links(), function(key)
        self.ledger:removeLink(key)
        self.ledger:flush()
    end)
end

function LiteralSync:showAbout()
    Ui.info(T(_([[Literal Sync %1

Sends your KOReader highlights to your Literal account.

· Highlights synced to Literal are public on your profile.
· Personal notes are only sent if you enable it.
· Deleting a highlight here never deletes it from Literal.
· Wi-Fi is only turned on when you start an action.
· Sync when Wi-Fi connects (off by default) only uses a
  connection that is already on, and only for linked books.

Sync this book: uploads the open book's new highlights.
Sync all books: every book in KOReader's history.
A highlight is never published twice.

Tip: assign "Literal Sync: sync this book" to a gesture
in Settings → Taps and gestures.]]),
              VERSION))
end

-- ── Menu ────────────────────────────────────────────────────────────────

function LiteralSync:getAccountMenu()
    return {
        text_func = function()
            return T(_("Account: %1"), self:getAccountSummary())
        end,
        sub_item_table = {
            {
                text_func = function()
                    local expires_at = self.auth:getExpiresAt()
                    if self.auth:isUsable() and expires_at then
                        return T(_("Session valid until %1"),
                                 formatDate(expires_at))
                    end
                    return self:getAccountSummary()
                end,
                enabled_func = function() return false end,
                separator = true,
            },
            {
                text_func = function()
                    if self.auth:getState() == Auth.STATE_SIGNED_OUT then
                        return _("Sign in")
                    end
                    return _("Sign in again")
                end,
                keep_menu_open = true,
                callback = function()
                    self:showSignInDialog()
                end,
            },
            {
                text = _("Sign out"),
                keep_menu_open = true,
                enabled_func = function()
                    return self.auth:getState() ~= Auth.STATE_SIGNED_OUT
                end,
                callback = function(touchmenu_instance)
                    self:confirmSignOut(touchmenu_instance)
                end,
            },
        },
    }
end

function LiteralSync:addToMainMenu(menu_items)
    menu_items[MENU_ID] = {
        text = _("Literal Sync"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Sync this book"),
                enabled_func = function() return self:isReader() end,
                callback = function()
                    self:syncCurrentBook()
                end,
            },
            {
                text = _("Sync all books"),
                callback = function()
                    self:syncAllBooks()
                end,
                separator = true,
            },
            {
                text_func = function()
                    local info = self:currentBookInfo()
                    local link = info and self.ledger:getLink(info.key)
                    if link then
                        return T(_("This book: %1"), link.title)
                    end
                    return _("Link this book")
                end,
                enabled_func = function() return self:isReader() end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self:linkCurrentBook(touchmenu_instance)
                end,
            },
            {
                text = _("Pending highlights"),
                keep_menu_open = true,
                callback = function()
                    self:showPending()
                end,
            },
            {
                text = _("Linked books"),
                keep_menu_open = true,
                callback = function()
                    self:showLinks()
                end,
            },
            {
                text_func = function()
                    return self:getLastSyncText()
                end,
                enabled_func = function() return false end,
                separator = true,
            },
            {
                text = _("Settings"),
                sub_item_table = {
                    self:getAccountMenu(),
                    {
                        text = _("Export personal notes"),
                        help_text = _("Off by default. When on, notes attached to new highlights are sent too, and are public on Literal."),
                        checked_func = function()
                            return self:exportNotes()
                        end,
                        callback = function(touchmenu_instance)
                            self:toggleExportNotes(touchmenu_instance)
                        end,
                    },
                    {
                        text = _("Sync when Wi-Fi connects"),
                        help_text = _("Off by default. When on, each time Wi-Fi connects the new highlights of linked books are uploaded in the background. Wi-Fi is never turned on for this, and at most one automatic sync runs every 15 minutes."),
                        checked_func = function()
                            return self:autoSyncEnabled()
                        end,
                        callback = function()
                            self:toggleAutoSync()
                        end,
                    },
                },
            },
            {
                text = _("About"),
                keep_menu_open = true,
                callback = function()
                    self:showAbout()
                end,
            },
        },
    }
end

return LiteralSync
