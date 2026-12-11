--[[--
Literal Sync for KOReader.

Sends highlights, reading progress and reading status to Literal: from the
menu or a gesture, when a book is closed, periodically while reading (only
when already online) and whenever a connection becomes available.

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
local Reading = require("literal/reading")
local ReadingSync = require("literal/reading_sync")
local Sync = require("literal/sync")
local Ui = require("literal/ui")
local transport = require("literal/transport")

local VERSION = "1.1.4"
local MENU_ID = "literal_sync"
local AUTH_FILE = "literal_sync_auth.lua"
local LEDGER_FILE = "literal_sync_ledger.lua"
local LEDGER_BACKUP_FILE = "literal_sync_ledger.v1.bak.lua"
local SETTINGS_FILE = "literal_sync.lua"
-- Wait after a connection comes up before syncing (lets DNS settle).
local ONLINE_DELAY_SECONDS = 5
-- Connections that flap within this time trigger one sync only.
local ONLINE_MIN_INTERVAL_SECONDS = 60
-- While reading, check every so often whether progress is worth sending.
local PERIODIC_SECONDS = 15 * 60
-- Unattended linking of an ambiguous book is retried at most once a day.
local LINK_RETRY_SECONDS = 24 * 3600

--[[--
Options of Settings. All on by default except Wi-Fi; when that one is on,
KOReader's own Wi-Fi settings decide how (prompt or turn on) and what
happens afterwards.
]]
local OPTIONS = {
    progress_sync = true,     -- Automatic progress sync
    status_sync = true,       -- Sync reading status
    mark_reading = true,      -- Mark started books as reading
    mark_finished = true,     -- Mark finished books automatically
    never_decrease = true,    -- Never decrease progress
    sync_on_close = true,     -- Sync on book close
    sync_when_online = true,  -- Sync when connection is available
    auto_wifi = false,        -- Enable Wi-Fi automatically
}

local JSON = {
    encode = rapidjson.encode,
    decode = rapidjson.decode,
    null = rapidjson.null,
}

-- Every error Literal returns goes to KOReader's log (crash.log), with the
-- operation's name: enough to diagnose a failed sync from the device.
local function logApiError(err)
    logger.warn("literal: request failed:", Api.describe(err))
end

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

-- ── Shared state and migration ─────────────────────────────────────────

local function copyFile(from, to)
    local input = io.open(from, "rb")
    if not input then
        return false
    end
    local content = input:read("*a")
    input:close()
    local output = io.open(to, "wb")
    if not output then
        return false
    end
    output:write(content)
    output:close()
    return true
end

local function fileExists(path)
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

--[[--
Upgrades data from 0.1.0–1.0.0. Credentials, links, highlight states and
settings are kept as they are; only new keys are added. The ledger is copied
to literal_sync_ledger.v1.bak.lua before its first change.
]]
local function migrate(state, settings_dir)
    local ledger_path = settings_dir .. "/" .. LEDGER_FILE
    local backup_path = settings_dir .. "/" .. LEDGER_BACKUP_FILE
    local migrated = state.ledger:migrate(function()
        if fileExists(ledger_path) and not fileExists(backup_path) then
            copyFile(ledger_path, backup_path)
        end
    end)
    local settings = state.settings
    local changed = false
    -- 1.0.0 "Sync when Wi-Fi connects" became "Sync when connection is
    -- available": the user's choice is kept.
    local old = settings:readSetting("auto_sync_on_wifi")
    if old ~= nil then
        if settings:readSetting("sync_when_online") == nil then
            settings:saveSetting("sync_when_online", old == true)
        end
        settings:delSetting("auto_sync_on_wifi")
        changed = true
    end
    if changed then
        settings:flush()
    end
    if migrated then
        logger.info("literal: storage migrated to schema", Ledger.SCHEMA)
    end
end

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
        on_error = logApiError,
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
        rerun = false,
    }
    migrate(shared, settings_dir)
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

function LiteralSync:onDispatcherRegisterActions()
    Dispatcher:registerAction("literal_sync_book", {
        category = "none", event = "LiteralSyncBook",
        title = _("Literal Sync: sync this book"), reader = true,
    })
    -- Id kept from 1.0.0 so existing gestures keep working.
    Dispatcher:registerAction("literal_sync_all", {
        category = "none", event = "LiteralSyncAll",
        title = _("Literal Sync: sync now"),
        reader = true, filemanager = true,
    })
end

function LiteralSync:onLiteralSyncBook()
    self:syncCurrentBook()
    return true
end

function LiteralSync:onLiteralSyncAll()
    self:syncNow()
    return true
end

local function formatDate(epoch)
    return os.date("%d %b %Y", epoch)
end

local function formatDateTime(epoch)
    return os.date("%d %b, %H:%M", epoch)
end

local function percent(fraction)
    return math.floor((fraction or 0) * 100 + 0.5)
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

-- ── Options ────────────────────────────────────────────────────────────

local function optionOf(settings, key)
    local value = settings:readSetting(key)
    if value == nil then
        return OPTIONS[key] == true
    end
    return value == true
end

local function readingOptionsOf(settings)
    return {
        progress_sync = optionOf(settings, "progress_sync"),
        status_sync = optionOf(settings, "status_sync"),
        mark_reading = optionOf(settings, "mark_reading"),
        mark_finished = optionOf(settings, "mark_finished"),
        never_decrease = optionOf(settings, "never_decrease"),
    }
end

function LiteralSync:option(key)
    return optionOf(self.settings, key)
end

function LiteralSync:toggleOption(key)
    self.settings:saveSetting(key, not self:option(key))
    self.settings:flush()
end

function LiteralSync:readingOptions()
    return readingOptionsOf(self.settings)
end

function LiteralSync:exportNotes()
    return self.settings:isTrue("export_notes")
end

-- ── Books ──────────────────────────────────────────────────────────────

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

local function sidecarStatus(doc_settings)
    local summary = doc_settings:readSetting("summary")
    return type(summary) == "table" and summary.status or nil
end

local function readSidecar(file)
    local ok, book = pcall(function()
        local doc_settings = BookList.getDocSettings(file)
        return {
            info = Annotations.bookInfo(doc_settings, file),
            items = Annotations.extract(
                Annotations.fromSidecar(doc_settings), md5),
            status = sidecarStatus(doc_settings),
        }
    end)
    if not ok then
        logger.warn("literal: cannot read a sidecar")
        return nil
    end
    return book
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
            local book = readSidecar(file)
            if book then
                table.insert(books, book)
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

-- ── Reading progress tracking (reader only) ────────────────────────────

function LiteralSync:currentPage()
    local ok, page = pcall(function() return self.ui:getCurrentPage() end)
    return ok and tonumber(page) or nil
end

--- Fraction of the book at a screen page, as KOReader's footer computes it.
function LiteralSync:fractionAt(page)
    local doc = self.ui.document
    if not doc or type(page) ~= "number" then
        return nil
    end
    local ok, fraction = pcall(function()
        if doc.hasHiddenFlows and doc:hasHiddenFlows() then
            local flow = doc:getPageFlow(page)
            return doc:getPageNumberInFlow(page) / doc:getTotalPagesInFlow(flow)
        end
        return page / doc:getPageCount()
    end)
    if ok and type(fraction) == "number" then
        return Reading.clamp(fraction)
    end
    return nil
end

function LiteralSync:koreaderStatus()
    return sidecarStatus(self.ui.doc_settings)
end

function LiteralSync:onReaderReady()
    local info = self:currentBookInfo()
    if not info then
        return
    end
    local now = os.time()
    local page = self:currentPage()
    local record = self.ledger:getReading(info.key)
    if not record then
        -- First time: start from KOReader's last known position.
        local fraction = self:fractionAt(page)
            or self.ui.doc_settings:readSetting("percent_finished")
        record = Reading.newRecord(info, fraction, now)
    end
    record.active = true
    record.file = info.file
    record.title = info.title
    Reading.refresh(record, self:koreaderStatus(), now)
    self.ledger:setReading(info.key, record)
    self.ledger:flush()
    self.tracker = Reading.Tracker.new(record, page, os.time)
    self.reading_dirty = false
    self:schedulePeriodic()
    if record.needs_choice and not record.choice_prompted
            and NetworkMgr:isConnected() then
        self:scheduleEditionChoice()
    end
end

-- Page turns only update memory: no file is written, no request is made.
function LiteralSync:onPageUpdate(page)
    if self.tracker and self.tracker:onPage(page, self:fractionAt(page)) then
        self.reading_dirty = true
    end
end

function LiteralSync:onPosUpdate(pos, page)
    self:onPageUpdate(page)
end

--- Saves the reading record if it changed (no network).
function LiteralSync:persistReading()
    if not self.tracker or not self:isReader() then
        return
    end
    local changed = Reading.refresh(self.tracker.record, self:koreaderStatus(),
                                    os.time())
    if changed or self.reading_dirty then
        self.reading_dirty = false
        self.ledger:flush()
    end
end

-- KOReader saves the book's settings periodically, on suspend and on close.
function LiteralSync:onSaveSettings()
    self:persistReading()
end

function LiteralSync:onSuspend()
    self:persistReading()
end

function LiteralSync:onCloseDocument()
    self:persistReading()
    self:cancelTimers()
    if self.tracker and self:option("sync_on_close") then
        local snapshot = self:snapshotCurrent()
        UIManager:scheduleIn(1, function()
            LiteralSync.startBackground("close", snapshot)
        end)
    end
    self.tracker = nil
end

function LiteralSync:onCloseWidget()
    self:cancelTimers()
end

function LiteralSync:cancelTimers()
    for __, key in ipairs({ "online_task", "periodic_task", "choice_task" }) do
        if self[key] then
            UIManager:unschedule(self[key])
            self[key] = nil
        end
    end
end

function LiteralSync:schedulePeriodic()
    if self.periodic_task then
        UIManager:unschedule(self.periodic_task)
    end
    self.periodic_task = function()
        self.periodic_task = nil
        if not self.tracker then
            return
        end
        self:persistReading()
        -- Only when already connected: the periodic sync never turns Wi-Fi on.
        if self:option("progress_sync") and self:option("sync_when_online")
                and NetworkMgr:isConnected() then
            LiteralSync.startBackground("periodic", self:snapshotCurrent())
        end
        self:schedulePeriodic()
    end
    UIManager:scheduleIn(PERIODIC_SECONDS, self.periodic_task)
end

--- The open book as plain data, usable after the reader has closed.
function LiteralSync:snapshotCurrent()
    local info, items = self:currentBook()
    if not info then
        return nil
    end
    return { info = info, items = items, status = self:koreaderStatus() }
end

function LiteralSync:resetReadingProgress(touchmenu_instance)
    if not self.tracker then
        return
    end
    local fraction = self:fractionAt(self:currentPage())
        or self.tracker.record.max or 0
    UIManager:show(ConfirmBox:new{
        text = T(_("Reset reading progress for this book?\n\nProgress will be tracked again from here (%1 %). At the next sync Literal is set to this value even if it is lower, and a finished book goes back to Reading.\n\nUse it when you re-read a book."),
                 percent(fraction)),
        ok_text = _("Reset"),
        ok_callback = function()
            if not self.tracker then
                return
            end
            Reading.reset(self.tracker.record, fraction, self:koreaderStatus(),
                          os.time())
            self.tracker.streak = 0
            self.ledger:flush()
            logger.info("literal: reading progress reset")
            if touchmenu_instance then touchmenu_instance:updateItems() end
            if not (NetworkMgr:isConnected()
                    and LiteralSync.startBackground("reset",
                                                    self:snapshotCurrent())) then
                Ui.info(_("Reading progress reset. Literal will be updated at the next sync."))
            end
        end,
    })
end

function LiteralSync:getReadingText()
    local record = self.tracker and self.tracker.record
    if not record then
        return _("Reading progress")
    end
    if record.finished then
        return _("Reading progress: finished")
    end
    return T(_("Reading progress: %1 %"), percent(record.max))
end

function LiteralSync:showReadingDetails()
    local record = self.tracker and self.tracker.record
    if not record then
        return
    end
    local lines = {
        T(_("Furthest point read: %1 %"), percent(record.max)),
        T(_("Started: %1"), record.started_at
            and formatDate(record.started_at) or _("not yet (below 1 %)")),
        T(_("Finished: %1"), record.finished_at
            and formatDate(record.finished_at) or _("no")),
    }
    local sent = record.sent
    if sent and sent.fraction then
        table.insert(lines, "")
        table.insert(lines, T(_("On Literal: %1 % · %2"),
            percent(sent.fraction), formatDateTime(sent.at or os.time())))
        if sent.ahead and sent.fraction > (record.max or 0) then
            table.insert(lines, _("Literal is further than this device, so it is not lowered. Use Reset reading progress to replace it with your position here."))
        end
    end
    if record.reset_pending then
        table.insert(lines, "")
        table.insert(lines, _("Reset pending: sent at the next sync."))
    end
    if record.needs_choice then
        table.insert(lines, "")
        table.insert(lines, _("Not linked: several Literal editions match. Use Link this book."))
    end
    local last_error = record.last_error or record.link_error
    if last_error then
        table.insert(lines, "")
        table.insert(lines, T(_("Last error from Literal: %1"), last_error))
    end
    Ui.info(table.concat(lines, "\n"))
end

-- ── Account ────────────────────────────────────────────────────────────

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

-- ── Linking ────────────────────────────────────────────────────────────

--[[--
Resolves the Literal edition of a book (link → ISBN → title and author →
choice). Asks only when no match is unambiguous. `on_done(link)` is called
only when a link exists at the end.
]]
function LiteralSync:resolveBook(info, ignore_link, on_done)
    local idle = function() end
    local function busy()
        idle()
        idle = Ui.busy(_("Looking up the book on Literal…"))
    end
    busy()
    local old_link = self.ledger:getLink(info.key)
    local old_id = old_link and old_link.literal_id
    Books.resolve{
        api = self.api,
        ledger = self.ledger,
        info = info,
        now = os.time,
        ignore_link = ignore_link,
        prompt = {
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
            if link then
                local record = self.ledger:getReading(info.key)
                if record and record.needs_choice then
                    record.needs_choice = nil
                    self.ledger:flush()
                end
                if record and old_id and old_id ~= link.literal_id then
                    -- Another edition: what was sent went to the old one.
                    -- Progress and status are sent again to the new one.
                    record.sent = nil
                    record.failures = nil
                    record.failed_signature = nil
                    record.last_error = nil
                    self.ledger:flush()
                end
                if on_done then
                    on_done(link)
                end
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

--- Asks once for the edition of the open book when several match.
function LiteralSync:scheduleEditionChoice()
    if self.choice_task then
        return
    end
    self.choice_task = function()
        self.choice_task = nil
        local info = self:currentBookInfo()
        local record = info and self.ledger:getReading(info.key)
        if not record or not record.needs_choice or record.choice_prompted
                or self.ledger:getLink(info.key) or self.shared.sync_running
                or not self.auth:isUsable() then
            return
        end
        record.choice_prompted = true
        self.ledger:flush()
        self:resolveBook(info, false, function(link)
            Ui.info(T(_("Linked to:\n\n%1"), link.description))
        end)
    end
    UIManager:scheduleIn(3, self.choice_task)
end

-- ── Reports ────────────────────────────────────────────────────────────

local STOP_MESSAGES = {
    [Sync.STOP_AUTH] = _("Literal rejected the session. Sign in again in Settings → Account."),
    [Sync.STOP_CONNECTION] = _("The connection was interrupted. Everything pending is sent next time."),
    [Sync.STOP_RATE_LIMIT] = _("Literal is limiting requests. Please try again later."),
}

local function newReport()
    return {
        highlights = { uploaded = 0, already = 0, pending = 0, failed = 0,
                       not_linked = 0 },
        reading = { progress_updated = 0, status_updated = 0, finished = {},
                    failed = 0, no_scale = 0, kept_ahead = 0,
                    considered = 0 },
        to_choose = 0,
        link_failed = 0,
    }
end

function LiteralSync:formatReport(report)
    local h, r = report.highlights, report.reading
    local title = _("Synchronization complete")
    if report.stopped == Sync.STOP_CANCELLED then
        title = _("Synchronization cancelled")
    elseif report.stopped then
        title = _("Synchronization stopped")
    end
    local lines = {
        title,
        "",
        T(_("Uploaded: %1"), h.uploaded),
        T(_("Already synchronized: %1"), h.already),
        T(_("Pending: %1"), h.pending),
        T(_("Failed: %1"), h.failed),
    }
    if r.progress_updated > 0 or r.status_updated > 0 then
        table.insert(lines, T(_("Reading progress updated: %1"),
                              r.progress_updated))
        table.insert(lines, T(_("Reading status updated: %1"),
                              r.status_updated))
    end
    local notes = {}
    if STOP_MESSAGES[report.stopped] then
        table.insert(notes, STOP_MESSAGES[report.stopped])
    end
    if #r.finished > 0 then
        table.insert(notes, T(_("Marked as finished: %1"),
                              table.concat(r.finished, ", ")))
    end
    if h.not_linked > 0 then
        table.insert(notes, T(_("Books not linked yet: %1. Open each one and use Link this book."),
                              h.not_linked))
    end
    if report.to_choose > 0 then
        table.insert(notes, T(_("Books with several matching editions: %1. Open each one and use Link this book."),
                              report.to_choose))
    end
    if h.failed > 0 or r.failed > 0 then
        table.insert(notes, _("Failed items are retried on the next sync."))
    end
    if r.no_scale > 0 then
        table.insert(notes, T(_("Progress not sent for %1 book(s): Literal has no page count for that edition."),
                              r.no_scale))
    end
    if (report.link_failed or 0) > 0 then
        table.insert(notes, T(_("Books Literal could not look up: %1. They are tried again tomorrow."),
                              report.link_failed))
    end
    if report.error then
        table.insert(notes, T(_("Details: %1"), Api.describe(report.error)))
    end
    if (r.kept_ahead or 0) > 0 then
        table.insert(notes, T(_("Literal is further than this device for %1 book(s), so it was not lowered. To lower it, open the book and use Reset reading progress."),
                              r.kept_ahead))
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

--- Saves the result of a sync (manual or automatic). Shared state only.
local function recordSync(state, report, automatic)
    if report.stopped == Sync.STOP_AUTH then
        state.auth:markRejected()
    end
    local h, r = report.highlights, report.reading
    logger.info("literal: sync finished", automatic and "auto" or "manual",
                h.uploaded, h.already, h.pending, h.failed,
                r.progress_updated, r.status_updated, r.failed,
                report.stopped, report.error and Api.describe(report.error))
    state.settings:saveSetting("last_sync", {
        time = os.time(),
        uploaded = h.uploaded,
        already = h.already,
        pending = h.pending,
        failed = h.failed,
        progress = r.progress_updated,
        status = r.status_updated,
        stopped = report.stopped,
        error = report.error and Api.describe(report.error) or nil,
        automatic = automatic or nil,
    })
    state.settings:flush()
end

-- ── What needs syncing (decided locally, no network) ───────────────────

--[[--
Collects the work of a sync. `scope` "book" only looks at the given snapshot
(closing, periodic, reset); "all" also reads every book in the history.
@treturn table `{ highlight_books, reading_entries, to_link }`
]]
local function collectWork(state, snapshot, scope)
    local ledger = state.ledger
    local opts = readingOptionsOf(state.settings)
    local now = os.time()
    local work = { highlight_books = {}, reading_entries = {}, to_link = {},
                   unlinked = { books = 0, pending = 0 } }

    local books, seen = {}, {}
    if snapshot then
        table.insert(books, snapshot)
        seen[snapshot.info.file] = true
    end
    if scope == "all" then
        for __, entry in ipairs(ReadHistory.hist) do
            local file = entry.file
            if not entry.dim and not seen[file]
                    and BookList.hasBookBeenOpened(file) then
                seen[file] = true
                local book = readSidecar(file)
                if book then
                    table.insert(books, book)
                end
            end
        end
    end
    local by_key = {}
    for __, book in ipairs(books) do
        by_key[book.info.key] = book
        local link = ledger:getLink(book.info.key)
        local pending = #ledger:pendingOf(Annotations.uniqueByQuote(book.items))
        if link and pending > 0 then
            table.insert(work.highlight_books, {
                info = book.info, items = book.items, link = link })
        elseif not link and pending > 0 then
            -- Only reported: nothing can be sent before the book is linked.
            work.unlinked.books = work.unlinked.books + 1
            work.unlinked.pending = work.unlinked.pending + pending
        end
    end

    local refreshed = false
    for __, item in ipairs(ledger:readingRecords()) do
        local record = item.record
        local book = by_key[item.key]
        if book and Reading.refresh(record, book.status, now) then
            refreshed = true
        end
        if record.active and (scope == "all" or book) then
            local link = ledger:getLink(item.key)
            if link then
                if Reading.needsSync(record, opts) then
                    table.insert(work.reading_entries,
                                 { key = item.key, record = record,
                                   link = link })
                end
            elseif Reading.isStarted(record)
                    and (opts.progress_sync or opts.status_sync)
                    and (not record.link_checked_at
                         or now - record.link_checked_at
                            >= LINK_RETRY_SECONDS) then
                local info = book and book.info
                if not info and record.file then
                    local sidecar = readSidecar(record.file)
                    info = sidecar and sidecar.info
                end
                if info then
                    table.insert(work.to_link, { key = item.key,
                        record = record, info = info })
                end
            end
        end
    end
    if refreshed then
        ledger:flush()
    end
    return work
end

--- True when Literal was left further than this device for that record.
local function literalAhead(record)
    local sent = record and record.sent
    return sent ~= nil and sent.ahead == true
        and (sent.fraction or 0) > (record.max or 0)
end

local AHEAD_HINT = _("Literal is further than this device, so it is not lowered. To lower it, open the book and use Reset reading progress.")

local function hasWork(work)
    return #work.highlight_books > 0 or #work.reading_entries > 0
        or #work.to_link > 0
end

--[[--
Runs a whole sync: unattended linking, highlights, reading progress and
status. Used by the background job and by the manual sync (`api` decides
whether waits block or yield). Never shows dialogs.
]]
local function runWork(state, api, work, sleep, progress)
    local opts = readingOptionsOf(state.settings)
    local report = newReport()
    -- 1. Link books started since the last run, only when unambiguous.
    for __, item in ipairs(work.to_link) do
        local result = {}
        Books.resolve{
            api = api, ledger = state.ledger, info = item.info,
            now = os.time, unattended = true,
            done = function(link, err, reason)
                result.link, result.err, result.reason = link, err, reason
            end,
        }
        local err = result.err
        if err and (err.kind == Api.ERR_AUTH or err.kind == Api.ERR_RATE_LIMIT
                or err.kind == Api.ERR_NETWORK) then
            report.stopped = err.kind == Api.ERR_AUTH and Sync.STOP_AUTH
                or err.kind == Api.ERR_RATE_LIMIT and Sync.STOP_RATE_LIMIT
                or Sync.STOP_CONNECTION
            report.error = err
            return report
        end
        -- Any other answer about this book: tried again tomorrow, and the
        -- other books go on.
        item.record.link_checked_at = os.time()
        if err then
            item.record.link_error = Api.describe(err)
            report.link_failed = report.link_failed + 1
            report.error = err
        else
            item.record.link_error = nil
        end
        if result.link then
            item.record.needs_choice = nil
            if Reading.needsSync(item.record, opts) then
                table.insert(work.reading_entries, { key = item.key,
                    record = item.record, link = result.link })
            end
        elseif result.reason == "ambiguous" then
            item.record.needs_choice = true
            report.to_choose = report.to_choose + 1
        end
        state.ledger:flush()
    end

    -- 2. Highlights (the 1.0 engine, unchanged).
    if #work.highlight_books > 0 then
        local sync = Sync:new{
            api = api,
            ledger = state.ledger,
            handle = state.auth:getHandle(),
            export_notes = state.settings:isTrue("export_notes"),
            now = os.time,
            sleep = sleep,
            progress = progress and progress.highlights,
        }
        local h = sync:run(work.highlight_books)
        report.highlights = h
        if work.unlinked then
            h.not_linked = h.not_linked + work.unlinked.books
            h.pending = h.pending + work.unlinked.pending
        end
        if h.stopped then
            report.stopped = h.stopped
            report.error = h.error
            return report
        end
    end

    if #work.highlight_books == 0 and work.unlinked then
        report.highlights.not_linked = work.unlinked.books
        report.highlights.pending = work.unlinked.pending
    end

    -- 3. Reading progress and status.
    if #work.reading_entries > 0 then
        local reading_sync = ReadingSync:new{
            api = api,
            ledger = state.ledger,
            opts = opts,
            now = os.time,
            units = {
                get = function()
                    return state.settings:readSetting("percent_unit")
                end,
                set = function(value)
                    state.settings:saveSetting("percent_unit", value)
                    state.settings:flush()
                end,
            },
            progress = progress and progress.reading,
        }
        local r = reading_sync:run(work.reading_entries)
        report.reading = r
        report.stopped = r.stopped
        report.error = r.error or report.error
    end
    return report
end

local function notifyResult(report)
    local parts = {}
    if report.stopped == Sync.STOP_AUTH then
        table.insert(parts, _("sign in again in Settings → Account"))
    end
    if report.highlights.uploaded > 0 then
        table.insert(parts, T(_("%1 highlights uploaded"),
                              report.highlights.uploaded))
    end
    for __, title in ipairs(report.reading.finished) do
        table.insert(parts, T(_("%1 marked as finished"), title))
    end
    if #parts > 0 then
        Notification:notify(T(_("Literal Sync: %1."),
                              table.concat(parts, " · ")),
                            Notification.SOURCE_ALWAYS_SHOW)
    end
end

--[[--
Starts a background sync. Never shows dialogs and never turns Wi-Fi on,
except on book close with "Enable Wi-Fi automatically" (then KOReader's
own Wi-Fi settings decide how, and what happens afterwards).
@tparam string trigger "close" | "periodic" | "online" | "reset"
@tparam table|nil snapshot the open/closing book (LiteralSync:snapshotCurrent)
@treturn bool true when a sync was started or queued
]]
function LiteralSync.startBackground(trigger, snapshot)
    local state = shared
    if not state or not state.auth:isUsable() then
        return false
    end
    if state.sync_running then
        state.rerun = true
        return true
    end
    local scope = trigger == "online" and "all" or "book"
    local work = collectWork(state, snapshot, scope)
    if not hasWork(work) then
        return false
    end
    local turned_on = false
    local function start()
        if state.sync_running then
            state.rerun = true
            return
        end
        state.sync_running = true
        local api = Api:new{
            transport = transport,
            json = JSON,
            clock = monotonicSeconds,
            token = state.auth:getToken(),
            on_error = logApiError,
        }
        local report
        Background.start(function(sleep)
            api.sleep = sleep
            report = runWork(state, api, work, sleep)
        end, function(seconds, step)
            UIManager:scheduleIn(seconds, step)
        end, function(ok, err)
            state.sync_running = false
            if not ok then
                logger.warn("literal: background sync error:", err)
            else
                recordSync(state, report, true)
                notifyResult(report)
            end
            if turned_on then
                NetworkMgr:afterWifiAction()
            end
            if state.rerun then
                state.rerun = false
                UIManager:scheduleIn(2, function()
                    if NetworkMgr:isConnected() then
                        LiteralSync.startBackground("online", nil)
                    end
                end)
            end
        end)
    end
    if NetworkMgr:isConnected() then
        start()
        return true
    end
    if trigger == "close" and optionOf(state.settings, "auto_wifi") then
        turned_on = true
        NetworkMgr:beforeWifiAction(start)
        return true
    end
    -- Offline: everything stays pending until a connection is available.
    return false
end

--- KOReader broadcasts this event each time Wi-Fi connects.
function LiteralSync:onNetworkConnected()
    if not self:option("sync_when_online") then
        return
    end
    if self.online_task then
        UIManager:unschedule(self.online_task)
    end
    self.online_task = function()
        self.online_task = nil
        local last = self.settings:readSetting("last_online_sync")
        local now = os.time()
        if last and now >= last and now - last < ONLINE_MIN_INTERVAL_SECONDS then
            return
        end
        if not NetworkMgr:isConnected() then
            return
        end
        self.settings:saveSetting("last_online_sync", now)
        self.settings:flush()
        self:persistReading()
        LiteralSync.startBackground("online",
            self:isReader() and self:snapshotCurrent() or nil)
        if self.tracker and self.tracker.record.needs_choice then
            self:scheduleEditionChoice()
        end
    end
    UIManager:scheduleIn(ONLINE_DELAY_SECONDS, self.online_task)
end

-- ── Manual synchronisation ─────────────────────────────────────────────

--- Runs a sync in the foreground with progress and cancel (tap to cancel).
function LiteralSync:runSync(work)
    if self.shared.sync_running then
        Ui.info(_("A sync is already running. Please wait a moment."))
        return
    end
    self.shared.sync_running = true
    Trapper:wrap(function()
        local progress = {
            highlights = function(title, index, total)
                if index then
                    return Trapper:info(T(_("Uploading to Literal…\n\n%1\n%2 of %3\n\nTap to cancel."),
                                          title, index, total))
                end
                return Trapper:info(T(_("Checking Literal…\n\n%1\n\nTap to cancel."), title))
            end,
            reading = function(title)
                return Trapper:info(T(_("Updating reading progress…\n\n%1\n\nTap to cancel."), title))
            end,
        }
        local ok, report = pcall(runWork, self.shared, self.api, work,
                                 blockingSleep, progress)
        self.shared.sync_running = false
        Trapper:clear()
        if not ok then
            logger.warn("literal: sync error:", report)
            Ui.info(_("Unexpected error during the sync. Nothing was marked as synchronized without Literal's confirmation."))
            return
        end
        recordSync(self.shared, report, false)
        Ui.info(self:formatReport(report))
    end)
end

--- Highlights and reading of the open book; links it first if needed.
function LiteralSync:syncCurrentBook()
    local info, items = self:currentBook()
    if not info or not self:requireSession() then
        return
    end
    self:persistReading()
    NetworkMgr:runWhenOnline(function()
        local function run(link)
            local work = { highlight_books = {}, reading_entries = {},
                           to_link = {} }
            if #items > 0 then
                table.insert(work.highlight_books,
                             { info = info, items = items, link = link })
            end
            local record = self.ledger:getReading(info.key)
            if record and record.active
                    and Reading.needsSync(record, self:readingOptions()) then
                table.insert(work.reading_entries,
                             { key = info.key, record = record, link = link })
            end
            if not hasWork(work) then
                local message = _("This book is up to date on Literal.")
                if literalAhead(record) then
                    message = message .. "\n\n" .. AHEAD_HINT
                end
                Ui.info(message)
                return
            end
            self:runSync(work)
        end
        local link = self.ledger:getLink(info.key)
        if link then
            return run(link)
        end
        self:resolveBook(info, false, run)
    end)
end

--- Everything: highlights of all books in history, reading of every book.
function LiteralSync:syncNow()
    if not self:requireSession() then
        return
    end
    self:persistReading()
    local idle = Ui.busy(_("Reading highlights…"))
    local work = collectWork(self.shared,
        self:isReader() and self:snapshotCurrent() or nil, "all")
    local not_linked = work.unlinked.books
    idle()
    if not hasWork(work) then
        local message = _("Everything is up to date on Literal.")
        local ahead = 0
        for __, item in ipairs(self.ledger:readingRecords()) do
            if item.record.active and literalAhead(item.record) then
                ahead = ahead + 1
            end
        end
        if ahead > 0 then
            message = message .. "\n\n"
                .. T(_("Literal is further than this device for %1 book(s), so it was not lowered. To lower it, open the book and use Reset reading progress."),
                     ahead)
        end
        if not_linked > 0 then
            message = message .. "\n\n"
                .. T(_("Books not linked yet: %1. Open each one and use Link this book."),
                     not_linked)
        end
        Ui.info(message)
        return
    end
    NetworkMgr:runWhenOnline(function()
        self:runSync(work)
    end)
end

function LiteralSync:getLastSyncText()
    local last = self.settings:readSetting("last_sync")
    if not last then
        return _("Last sync: never")
    end
    local suffix = T(_("%1 uploaded"), last.uploaded or 0)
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

-- ── Lists ──────────────────────────────────────────────────────────────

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

Sends your KOReader highlights, reading progress and reading status to your Literal account.

· Highlights synced to Literal are public on your profile.
· Personal notes are only sent if you enable it.
· Deleting a highlight here never deletes it from Literal.
· Progress is the furthest point you have read. Going back to an earlier page never lowers it.
· Wi-Fi is only turned on by an action you start, or on book close if you enable it.

Sync now: everything pending, for all books.
A highlight is never published twice.

Tip: assign "Literal Sync: sync now" to a gesture in Settings → Taps and gestures.]]),
              VERSION))
end

-- ── Menu ───────────────────────────────────────────────────────────────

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

function LiteralSync:optionItem(key, text, help_text, extra)
    local item = {
        text = text,
        help_text = help_text,
        checked_func = function() return self:option(key) end,
        callback = function() self:toggleOption(key) end,
    }
    for k, v in pairs(extra or {}) do
        item[k] = v
    end
    return item
end

function LiteralSync:getSettingsMenu()
    local function statusOn() return self:option("status_sync") end
    return {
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
            separator = true,
        },
        self:optionItem("progress_sync", _("Automatic progress sync"),
            _("Sends how far you have read in linked books, as a percentage (or as pages of the linked edition when Literal already tracks that book in pages).")),
        self:optionItem("status_sync", _("Sync reading status"),
            _("Keeps Reading / Finished on Literal in step with your reading.")),
        self:optionItem("mark_reading", _("Mark started books as reading"),
            _("A book counts as started once you have read 1 % of it. Books that are only in your library are never touched."),
            { enabled_func = statusOn }),
        self:optionItem("mark_finished", _("Mark finished books automatically"),
            _("When you mark a book as finished in KOReader, or read up to its last page."),
            { enabled_func = statusOn }),
        self:optionItem("never_decrease", _("Never decrease progress"),
            _("Literal keeps the furthest point you have read. Going back to an earlier chapter or highlight does not lower it. Use Reset reading progress to start again."),
            { separator = true }),
        self:optionItem("sync_on_close", _("Sync on book close"),
            _("Syncs the book when you close it or go back to Home, if a connection is available.")),
        self:optionItem("sync_when_online", _("Sync when connection is available"),
            _("Each time Wi-Fi connects, everything pending is sent in the background. While reading, progress is also checked every 15 minutes when already connected.")),
        self:optionItem("auto_wifi", _("Enable Wi-Fi automatically"),
            _("Off by default. When on, closing a book with something to sync turns Wi-Fi on, following KOReader's Wi-Fi settings (it may ask first, and turns Wi-Fi off afterwards if KOReader is set to). Never used for periodic syncs.")),
    }
end

function LiteralSync:addToMainMenu(menu_items)
    local function inReader() return self:isReader() end
    local function tracking() return self.tracker ~= nil end
    menu_items[MENU_ID] = {
        text = _("Literal Sync"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Sync now"),
                callback = function()
                    self:syncNow()
                end,
            },
            {
                text = _("Sync this book"),
                enabled_func = inReader,
                callback = function()
                    self:syncCurrentBook()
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
                enabled_func = inReader,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self:linkCurrentBook(touchmenu_instance)
                end,
            },
            {
                text_func = function()
                    return self:getReadingText()
                end,
                enabled_func = tracking,
                keep_menu_open = true,
                callback = function()
                    self:showReadingDetails()
                end,
            },
            {
                text = _("Reset reading progress"),
                enabled_func = tracking,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self:resetReadingProgress(touchmenu_instance)
                end,
                separator = true,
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
                -- Tappable only when Literal answered with an error.
                enabled_func = function()
                    local last = self.settings:readSetting("last_sync")
                    return last ~= nil and last.error ~= nil
                end,
                keep_menu_open = true,
                callback = function()
                    local last = self.settings:readSetting("last_sync")
                    if last and last.error then
                        Ui.info(self:getLastSyncText() .. "\n\n"
                            .. T(_("Details: %1"), last.error))
                    end
                end,
                separator = true,
            },
            {
                text = _("Settings"),
                sub_item_table = self:getSettingsMenu(),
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
