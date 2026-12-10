--[[--
Dialogs and lists built from native KOReader widgets.

Rule: closing or dismissing any dialog (X, tap outside, Cancel) always means
"do nothing / skip". Linking only happens on an explicit button.

@module literal.ui
]]

local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local T = require("ffi/util").template
local _ = require("gettext")

local Books = require("literal/books")

local Ui = {}

-- Returns a function that runs `fn` only the first time it is called.
local function once(fn)
    local done = false
    return function(...)
        if done then return end
        done = true
        return fn(...)
    end
end

local function fullscreenMenu(o)
    o.covers_fullscreen = true
    o.is_borderless = true
    o.is_popout = false
    o.title_bar_fm_style = true
    return Menu:new(o)
end

function Ui.info(text)
    UIManager:show(InfoMessage:new{ text = text })
end

--- Shows a non-blocking "working" message; returns a function closing it.
function Ui.busy(text)
    local message = InfoMessage:new{ text = text }
    UIManager:show(message)
    UIManager:forceRePaint()
    return once(function() UIManager:close(message) end)
end

--- Asks to confirm an edition found by ISBN.
function Ui.confirmIsbn(book, on_link, on_search, on_skip)
    local settle = once(function(fn) fn() end)
    local box
    box = ConfirmBox:new{
        text = T(_("Found by ISBN:\n\n%1\n\nLink this book to this Literal edition?"),
                 Books.describe(book)),
        ok_text = _("Link"),
        ok_callback = function() settle(on_link) end,
        cancel_text = _("Cancel"),
        cancel_callback = function() settle(on_skip) end,
        other_buttons = { {
            {
                text = _("Search instead"),
                callback = function()
                    UIManager:close(box)
                    settle(on_search)
                end,
            },
        } },
    }
    UIManager:show(box)
end

--- Lets the user pick one edition, search again or skip.
function Ui.chooseCandidate(candidates, query, on_pick, on_search)
    local settle = once(function(fn, ...) fn(...) end)
    local menu
    local items = {}
    for __, book in ipairs(candidates) do
        table.insert(items, {
            text = Books.describe(book),
            book = book,
        })
    end
    table.insert(items, {
        text = _("Search again…"),
        action = "search",
        separator = true,
    })
    table.insert(items, { text = _("Skip this book"), action = "skip" })

    local function askQuery()
        local dialog
        dialog = InputDialog:new{
            title = _("Search Literal"),
            input = query,
            buttons = { {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                        settle(on_pick, nil)
                    end,
                },
                {
                    text = _("Search"),
                    is_enter_default = true,
                    callback = function()
                        local text = dialog:getInputText()
                        UIManager:close(dialog)
                        if text:match("%S") then
                            settle(on_search, text)
                        else
                            settle(on_pick, nil)
                        end
                    end,
                },
            } },
        }
        UIManager:show(dialog)
        dialog:onShowKeyboard()
    end

    menu = fullscreenMenu{
        title = #candidates > 0 and _("Choose the Literal edition")
            or _("No matching editions"),
        subtitle = query,
        item_table = items,
        onMenuSelect = function(menu_self, item)
            -- Close without close_callback: that one means "skip".
            menu_self.close_callback = nil
            UIManager:close(menu_self)
            if item.book then
                settle(on_pick, item.book)
            elseif item.action == "search" then
                askQuery()
            else
                settle(on_pick, nil)
            end
            return true
        end,
    }
    menu.close_callback = function() settle(on_pick, nil) end
    UIManager:show(menu)
end

local function shorten(s, max)
    s = s:gsub("%s+", " ")
    if #s <= max then
        return s
    end
    -- Cut on a UTF-8 boundary.
    local cut = max
    while cut > 1 and s:byte(cut + 1) and s:byte(cut + 1) >= 0x80
            and s:byte(cut + 1) < 0xC0 do
        cut = cut - 1
    end
    return s:sub(1, cut) .. "…"
end

local function pageLabel(item)
    return item.page and T(_("p. %1"), item.page) or _("no page")
end

--[[--
Lists books with pending highlights; tapping one lists its highlights.

@tparam table books `{ { info, pending = {items}, link = link|nil } }`
]]
function Ui.showPending(books)
    local book_items = {}
    for __, book in ipairs(books) do
        local highlight_items = {}
        for __, item in ipairs(book.pending) do
            table.insert(highlight_items, {
                text = pageLabel(item) .. " · " .. shorten(item.quote, 120),
                callback = function()
                    Ui.info(T(_("%1\n\n%2%3"), item.quote, pageLabel(item),
                        item.note and _("\n\nHas a personal note.") or ""))
                end,
            })
        end
        table.insert(book_items, {
            text = book.link and book.info.title
                or T(_("%1 (not linked)"), book.info.title),
            mandatory = tostring(#book.pending),
            sub_item_table = highlight_items,
        })
    end
    if #book_items == 0 then
        Ui.info(_("No pending highlights."))
        return
    end
    UIManager:show(fullscreenMenu{
        title = _("Pending highlights"),
        item_table = book_items,
    })
end

--- Lists linked books. Tap: details. Hold: unlink (after confirmation).
function Ui.showLinks(links, on_unlink)
    if #links == 0 then
        Ui.info(_("No linked books yet."))
        return
    end
    local items = {}
    for __, entry in ipairs(links) do
        table.insert(items, {
            text = entry.link.local_title or entry.link.title,
            mandatory = entry.link.source == "isbn" and _("ISBN") or _("search"),
            entry = entry,
        })
    end
    local menu
    menu = fullscreenMenu{
        title = _("Linked books"),
        subtitle = _("Hold a book to unlink it"),
        item_table = items,
        onMenuSelect = function(menu_self, item) -- luacheck: ignore menu_self
            Ui.info(T(_("Linked to the Literal edition:\n\n%1"),
                      item.entry.link.description or item.entry.link.title))
            return true
        end,
        onMenuHold = function(menu_self, item) -- luacheck: ignore menu_self
            UIManager:show(ConfirmBox:new{
                text = T(_("Unlink “%1”?\n\nHighlights already on Literal stay there."),
                         item.text),
                ok_text = _("Unlink"),
                ok_callback = function()
                    on_unlink(item.entry.key)
                    UIManager:close(menu)
                end,
            })
            return true
        end,
    }
    UIManager:show(menu)
end

return Ui
