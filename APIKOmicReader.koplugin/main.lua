local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local TextViewer = require("ui/widget/textviewer")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("apiko.i18n").T
local T = require("ffi/util").template
local ffiUtil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local Event = require("ui/event")

-- Plugin-local modules must be required at load time, while the plugin
-- directory is on package.path.
local Browser = require("apiko.browser")
local Home = require("apiko.home")
local Comics = require("apiko.comics")
local Http = require("apiko.http")
local KoCollections = require("apiko.kocollections")
local Library = require("apiko.library")
local Names = require("apiko.names")
local Paths = require("apiko.paths")
local Settings = require("apiko.settings")
local Sites = require("apiko.sites")
local Sources = require("apiko.sources")
local Store = require("apiko.store")
local Thumbs = require("apiko.thumbs")
local UI = require("apiko.ui")
local ZipWriter = require("apiko.zipwriter")
local I18n = require("apiko.i18n")

local ApiKomic = WidgetContainer:extend{
    name = "apikomicreader",
    is_doc_only = false,
}

-- Shared by the file manager's and the reader's instances of the plugin.
local adult_unlocked = false -- PIN entered since the plugin was last left or the device slept
local return_nav = nil       -- screens to restore after closing a comic opened from the plugin
local return_ready = false   -- that comic was closed: restore return_nav in the file manager
local queue_running = false   -- the download queue is being processed
local opening_next = false    -- the next chapter is being opened at the end of one
local prefetching = false     -- the next chapters are being downloaded while reading
local prefetch_cancel = false -- stop that download (the comic was closed)
local prefetch_wanted = nil   -- file whose next chapter the reader is waiting for
local chapter_cache = {}      -- "<source>_<title>" -> chapters, for this session only

local VIEW_MODES = {
    { id = "grid", text = _("Grid with covers") },
    { id = "list_icons", text = _("List with covers") },
    { id = "list", text = _("Simple list") },
}

local PANELS_MODES = {
    { id = "manga", text = _("Manga (right to left)") },
    { id = "comic", text = _("Comic (left to right)") },
    { id = "off", text = _("Leave Panels+ as it is") },
}

local NEXT_CHAPTER_MODES = {
    { id = "auto", text = _("Open the next chapter right away") },
    { id = "ask", text = _("Ask first") },
    { id = "off", text = _("Never") },
}

local FILE_NAMES = {
    { id = "latin", text = _("Latin (transliterated)") },
    { id = "native", text = _("As in the source") },
}

local QUICK_OPEN_MODES = {
    { id = "read", text = _("Continue reading") },
    { id = "list", text = _("Show the chapter list") },
}

local PAGE_SPEED_MODES = {
    { id = "normal", text = _("Normal (KOReader's defaults)") },
    { id = "fast", text = _("Keep more pages ready") },
}

local PREFETCH_MODES = {
    { id = 0, text = _("Nothing") },
    { id = 1, text = _("1 chapter") },
    { id = 2, text = _("2 chapters") },
    { id = 3, text = _("3 chapters") },
}

local PLUGIN_LANGUAGES = {
    { id = "auto", text = _("Same as KOReader") },
    { id = "ru", text = _("Russian") },
    { id = "en", text = _("English") },
}

local function choiceText(choices, id)
    for __, c in ipairs(choices) do
        if c.id == id then return c.text end
    end
    return choices[1].text
end

-- Image type from the file's first bytes, or nil if it isn't an image.
local function imageExt(data)
    if data:sub(1, 3) == "\255\216\255" then return "jpg" end
    if data:sub(1, 8) == "\137PNG\r\n\26\n" then return "png" end
    if data:sub(1, 4) == "GIF8" then return "gif" end
    if data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then return "webp" end
    -- Formats KOReader can't display (see UNSUPPORTED below).
    if data:sub(5, 8) == "ftyp" then
        -- Major brand, then compatible brands (AVIF can also say "mif1").
        local header = data:sub(9, 40)
        if header:find("avi[fs]") then return "avif" end
        if header:find("hei[cx]") or header:find("mif1") then return "heic" end
    end
    if data:sub(1, 2) == "\255\10" or data:sub(1, 12) == "\0\0\0\12JXL \13\10\135\10" then return "jxl" end
end

-- Image formats KOReader can't display (for now). Pages in these formats are
-- only downloaded after a warning, and the CBZ can't be read on the device.
local UNSUPPORTED = { avif = true, heic = true, heif = true, jxl = true }

local function isSupported(ext)
    return ext ~= nil and not UNSUPPORTED[ext]
end

-- Formats of a page list that KOReader can't display, from each page's `ext`
-- or its first URL. Returns { "AVIF", ... } and how many pages use them.
local function unsupportedFormats(pages)
    local names, seen, count = {}, {}, 0
    for __, page in ipairs(pages) do
        local ext = page.ext
        if not ext and page.urls and page.urls[1] then
            ext = page.urls[1]:match("^[^?#]*%.(%w+)$")
        end
        ext = ext and ext:lower()
        if ext and UNSUPPORTED[ext] then
            count = count + 1
            if not seen[ext] then
                seen[ext] = true
                table.insert(names, ext:upper())
            end
        end
    end
    return names, count
end

-- Warning shown before downloading pages KOReader can't display.
local function formatWarning(source, chapter_title, names, count, total)
    local formats = table.concat(names, "/")
    local lines = {}
    if chapter_title then table.insert(lines, chapter_title) end
    if count >= total then
        table.insert(lines, T(_("This chapter is in %1."), formats))
    else
        table.insert(lines, T(_("%1 of this chapter's %2 pages are in %3."), count, total, formats))
    end
    table.insert(lines, "")
    if #names > 1 then
        table.insert(lines, _("KOReader doesn't support these formats (yet!): try finding another source, or continue and convert it to another type."))
    else
        table.insert(lines, _("KOReader doesn't support this format (yet!): try finding another source, or continue and convert it to another type."))
    end
    if source.unsupported_hint then table.insert(lines, source.unsupported_hint) end
    return table.concat(lines, "\n")
end



local function showMessage(msg)
    UIManager:show(InfoMessage:new{ text = msg })
end

-- Trims what the user typed into a text field. Whitespace is spelled out
-- rather than written as "%s": in a non-C locale "%s" can also match byte
-- 0xA0, which is an ordinary continuation byte inside UTF-8 (the second byte
-- of "Р"), and the last letter of a name would silently disappear.
local function trimInput(text)
    return (text:match("^[ \t\r\n]*(.-)[ \t\r\n]*$"))
end

-- Shows a message, repaints, and runs a blocking function. Returns its
-- results, or nil and the error text if it raised one.
local function busy(text, fn)
    local msg = InfoMessage:new{ text = text }
    UIManager:show(msg)
    UIManager:forceRePaint()
    local ok, a, b = pcall(fn)
    UIManager:close(msg)
    if not ok then
        logger.err("APIKOmic:", a)
        return nil, tostring(a)
    end
    return a, b
end

-- Keeping the device awake while downloads run ---------------------------------------
local awake_count = 0
local last_pulse = 0

local function awakeStart()
    awake_count = awake_count + 1
    if awake_count == 1 then pcall(UIManager.preventStandby, UIManager) end
end

local function awakeStop()
    awake_count = math.max(0, awake_count - 1)
    if awake_count == 0 then pcall(UIManager.allowStandby, UIManager) end
end

-- Call often while downloading: restarts the auto-suspend countdown (at most every 5 s).
local function awakePulse()
    local now = os.time()
    if now - last_pulse < 5 then return end
    last_pulse = now
    pcall(function() UIManager:broadcastEvent(Event:new("InputEvent")) end)
end

-- Runs fn with standby and auto-suspend held off; returns its results.
local function whileAwake(fn)
    awakeStart()
    local ok, a, b = pcall(fn)
    awakeStop()
    if not ok then error(a, 0) end
    return a, b
end

-- Hands the event loop a turn without putting anything on the screen. A
-- download started while reading must not cover the page with a progress
-- dialog, but it still has to let taps and page turns through: without this
-- the fetch loop would hold the whole interface until the chapter is done.
-- Needs a coroutine (Trapper:wrap); called outside one there is nothing to
-- yield to, and the caller keeps its old, blocking behaviour.
local function quietPause()
    local co = coroutine.running()
    if not co then return true end
    UIManager:scheduleIn(0.05, function()
        if coroutine.status(co) == "suspended" then pcall(coroutine.resume, co, true) end
    end)
    coroutine.yield()
    return true
end

local PARALLEL_CHOICES = {
    { id = 1, text = _("1 (one at a time)") },
    { id = 2, text = "2" },
    { id = 3, text = "3" },
    { id = 4, text = "4" },
    { id = 6, text = "6" },
}

local function hashPin(pin)
    local sha2 = require("ffi/sha2")
    return (sha2.sha256 or sha2.md5)("apikomicreader:" .. pin)
end

-- Parental controls ------------------------------------------------------------------
-- Adult sources (nhentai) and adult titles (e.g. MangaDex erotica) are hidden
-- unless allowed: with a PIN, after entering it; without one, by the toggle.

local function adultAllowed()
    local s = Settings.get()
    if s.pin_hash then return adult_unlocked end
    return s.show_adult == true
end

local function isVisible(thing)
    return not thing.adult or adultAllowed()
end

-- Entries of list that may be shown now.
local function visible(list)
    if adultAllowed() then return list end
    local out = {}
    for __, e in ipairs(list) do
        if not e.adult then table.insert(out, e) end
    end
    return out
end

local function visibleSources()
    return visible(Sources.list)
end

local function activeSource()
    local source = Sources.get(Settings.get().active_source)
    if source and isVisible(source) then return source end
    return visibleSources()[1]
end

local function isAdultFile(file)
    local source_id, __, adult = Comics.parseName(file:match("([^/]+)$") or "")
    if adult then return true end
    local source = source_id and Sources.get(source_id)
    return source ~= nil and source.adult == true
end

local function sourceOpts()
    local s = Settings.get()
    return { adult = adultAllowed(), language = s.language, data_saver = s.data_saver }
end

-- Init -------------------------------------------------------------------------------

function ApiKomic:init()
    self.nav = {}
    self.last_queries = {}
    self.last_sorts = {}
    -- Offer the app icon to launchers such as ZenOS (KOReader's user icons).
    pcall(Paths.installIcon)
    self.ui.menu:registerToMainMenu(self)
    -- Back in the file manager after reading one of our comics: return to
    -- the screen it was opened from.
    if not self.ui.document and return_ready and return_nav then
        local nav = return_nav
        return_nav, return_ready = nil, false
        UIManager:nextTick(function()
            self.nav = nav
            self:navShow()
        end)
    end
end

function ApiKomic:addToMainMenu(menu_items)
    menu_items.apikomicreader = {
        text = _("APIKOmicReader"),
        sorting_hint = "tools",
        callback = function() self:open() end,
    }
end

function ApiKomic:open()
    self.nav = {}
    self:navPush{ screen = "home" }
end

-- PIN ----------------------------------------------------------------------------------

function ApiKomic:askPin(title, callback)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = "",
        text_type = "password",
        input_type = "number",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("OK"), is_enter_default = true, callback = function()
                local pin = dialog:getInputText()
                UIManager:close(dialog)
                callback(pin)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ApiKomic:checkPin(title, fn)
    self:askPin(title, function(pin)
        if hashPin(pin) == Settings.get().pin_hash then fn() else showMessage(_("Wrong PIN.")) end
    end)
end

-- Shows or hides adult content.
function ApiKomic:toggleAdult()
    local s = Settings.get()
    if adultAllowed() then
        if s.pin_hash then
            adult_unlocked = false
        else
            s.show_adult = false
            Settings.save()
        end
        return self:navRefresh()
    end
    if s.pin_hash then
        self:checkPin(_("Enter PIN to show adult content"), function()
            adult_unlocked = true
            self:navRefresh()
        end)
    else
        s.show_adult = true
        Settings.save()
        self:navRefresh()
    end
end

function ApiKomic:pinSettings()
    local s = Settings.get()
    local function setNew()
        self:askPin(_("New PIN (at least 4 digits)"), function(pin1)
            if #pin1 < 4 then return showMessage(_("Use at least 4 digits.")) end
            self:askPin(_("Repeat the new PIN"), function(pin2)
                if pin1 ~= pin2 then return showMessage(_("The PINs don't match.")) end
                s.pin_hash = hashPin(pin1)
                s.show_adult = false
                Settings.save()
                adult_unlocked = false
                showMessage(_("PIN set. Adult content is now hidden until the PIN is entered."))
                self:navRefresh()
            end)
        end)
    end
    if not s.pin_hash then return setNew() end
    local dialog
    dialog = ButtonDialog:new{
        title = _("Parental controls PIN"),
        buttons = {
            {{ text = _("Change PIN"), callback = function()
                UIManager:close(dialog)
                self:checkPin(_("Current PIN"), setNew)
            end }},
            {{ text = _("Remove PIN"), callback = function()
                UIManager:close(dialog)
                self:checkPin(_("Current PIN"), function()
                    s.pin_hash = nil
                    s.show_adult = adult_unlocked
                    Settings.save()
                    showMessage(_("PIN removed."))
                    self:navRefresh()
                end)
            end }},
        },
    }
    UIManager:show(dialog)
end

-- Navigation ---------------------------------------------------------------------
-- self.nav is a stack of screen entries ({screen = "home"}, {screen = "results",
-- source = ..., state = ...}, ...). The top one is shown; back pops it. Entries
-- also keep the page their view was on, so going back returns to the same place.

-- refresh: also redraw the whole screen, needed when nothing of ours replaces
-- the view (leaving the plugin); otherwise e-ink keeps showing it.
function ApiKomic:closeView(refresh)
    if self.view then
        local view = self.view
        self.view = nil
        if refresh then
            UIManager:close(view, "flashui")
        else
            UIManager:close(view)
        end
    end
end

function ApiKomic:rememberPage()
    local entry = self.nav[#self.nav]
    if entry and self.view and self.view.page then entry.page = self.view.page end
end

function ApiKomic:navShow()
    self:closeView()
    local entry = self.nav[#self.nav]
    if not entry then return end
    -- A screen of a source that is now hidden (adult content locked): go home.
    if entry.source and not isVisible(entry.source) then
        self.nav = { { screen = "home" } }
        entry = self.nav[1]
    end
    self.screens[entry.screen](self, entry)
end

function ApiKomic:navPush(entry)
    self:rememberPage()
    table.insert(self.nav, entry)
    self:navShow()
end

function ApiKomic:navBack()
    table.remove(self.nav)
    if #self.nav == 0 then return self:exit() end
    self:navShow()
end

-- Rebuilds the current screen, e.g. after a change.
function ApiKomic:navRefresh()
    if #self.nav == 0 then return end
    self:rememberPage()
    self:navShow()
end

-- Drops an empty screen that was just opened and says why.
function ApiKomic:navEmpty(message)
    table.remove(self.nav)
    self:navShow()
    showMessage(message)
end

function ApiKomic:topScreen()
    local entry = self.nav[#self.nav]
    return entry and entry.screen
end

function ApiKomic:exit()
    self:closeView(true)
    self.nav = {}
    adult_unlocked = false
end

-- KOReader's Menu may call close_callback after an item is selected, which
-- would close the list under us. Item callbacks call this first so that one
-- close is ignored; the flag is dropped on the next tick in case the Menu
-- does not call close_callback at all.
function ApiKomic:keepViewOpen()
    self.keep_view_open = true
    UIManager:nextTick(function() self.keep_view_open = nil end)
end

function ApiKomic:wrapItems(item_table)
    for __, it in ipairs(item_table) do
        local cb = it.callback
        if cb and not it.wrapped then
            it.callback = function()
                self:keepViewOpen()
                cb()
            end
            it.wrapped = true
        end
    end
    return item_table
end

-- Simple list screen with back and close buttons. Items take text,
-- mandatory, callback and hold_callback.
function ApiKomic:showMenu(entry, title, item_table)
    local queue_item = self:queueMenuItem(entry)
    if queue_item then table.insert(item_table, 1, queue_item) end
    local view
    view = Menu:new{
        title = title,
        item_table = self:wrapItems(item_table),
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        -- Bigger rows on small screens: KOReader sizes list items from these.
        items_per_page = UI.itemsPerPage(),
        items_font_size = UI.menuFont(),
        items_mandatory_font_size = UI.f(14),
        title_bar_left_icon = #self.nav > 1 and "chevron.left" or nil,
        onLeftButtonTap = function() self:navBack() end,
        close_callback = function()
            if self.keep_view_open then
                self.keep_view_open = nil
                return
            end
            self:exit()
        end,
    }
    view.onMenuHold = function(menu_self, menu_item)
        if menu_item and menu_item.hold_callback then menu_item.hold_callback() end
        return true
    end
    self.view = view
    UIManager:show(view)
    if entry.page and entry.page > 1 then pcall(view.onGotoPage, view, entry.page) end
    return view
end

-- Shows comics as a grid, a list with covers or a simple list, per the
-- "view_mode" setting. opts:
--   title, items
--   has_more() -> bool, load_more() -> bool (appends to items)  [optional]
--   fetch_thumb(item) -> image data | nil                        [optional]
--   subtitle(item) -> string | nil                               [optional]
--   badges(item) -> { done, progress, count, stack } | nil       [optional]
--     drawn on the covers; in the simple list, done adds a ✓ and
--     stack (a collection) a "/" like KOReader's folders
--   on_tap(item), on_hold(item)                                  [on_hold optional]
function ApiKomic:showItems(entry, opts)
    local mode = Settings.get().view_mode
    local actions = opts.actions or {}
    if mode == "grid" or mode == "list_icons" then
        local view = Browser:new{
            title = opts.title,
            mode = mode,
            items = opts.items,
            start_page = entry.page,
            has_more = opts.has_more,
            load_more = opts.load_more,
            fetch_thumb = opts.fetch_thumb,
            subtitle = opts.subtitle,
            badges = opts.badges,
            on_tap = opts.on_tap,
            on_hold = opts.on_hold,
            on_back = #self.nav > 1 and function() self:navBack() end or nil,
            -- Downloads in progress matter more than a shortcut.
            banner = self:queueBanner(entry) or opts.banner,
            footer_buttons = actions,
            close_callback = function() self:exit() end,
        }
        self.view = view
        UIManager:show(view)
        return
    end

    local view
    local function buildTable()
        local menu_items = {}
        -- Actions (e.g. sorting) come first, as rows.
        for __, a in ipairs(actions) do
            table.insert(menu_items, { text = a.long_text or a.text, callback = a.callback })
        end
        for __, item in ipairs(opts.items) do
            local text = item.title
            local b = opts.badges and opts.badges(item)
            if b and b.done then text = "✓ " .. text end
            if b and b.stack then text = text .. "/" end
            table.insert(menu_items, {
                text = text,
                mandatory = opts.subtitle and opts.subtitle(item) or nil,
                callback = function() opts.on_tap(item) end,
                hold_callback = opts.on_hold and function() opts.on_hold(item) end or nil,
            })
        end
        if opts.has_more and opts.has_more() then
            table.insert(menu_items, {
                text = _("Load more…"),
                callback = function()
                    local queue_item = self:queueMenuItem(entry)
                    local first_new = #opts.items + 1 + #actions + (queue_item and 1 or 0)
                    if not opts.load_more() then return end
                    if self.view == view then
                        local rows = buildTable()
                        if queue_item then table.insert(rows, 1, queue_item) end
                        view:switchItemTable(nil, self:wrapItems(rows), first_new)
                    else
                        self:navRefresh()
                    end
                end,
            })
        end
        return menu_items
    end
    view = self:showMenu(entry, opts.title, buildTable())
end

-- Home -----------------------------------------------------------------------------

function ApiKomic:pickSource()
    local dialog
    local rows = {}
    local current = activeSource()
    for __, source in ipairs(visibleSources()) do
        table.insert(rows, {{
            text = (source == current and "✓ " or "") .. source.name .. (source.adult and "  (18+)" or ""),
            callback = function()
                UIManager:close(dialog)
                Settings.get().active_source = source.id
                Settings.save()
                self:navRefresh()
            end,
        }})
    end
    -- Adding a site belongs here too: this is the screen where you look for
    -- another source, and it used to be buried three taps deep in Settings.
    table.insert(rows, {{ text = _("Add a site…"), callback = function()
        UIManager:close(dialog)
        self:addSite()
    end }})
    table.insert(rows, {{ text = _("My sites"), callback = function()
        UIManager:close(dialog)
        self:navPush{ screen = "mysites" }
    end }})
    dialog = ButtonDialog:new{ title = _("Source"), buttons = rows }
    UIManager:show(dialog)
end

function ApiKomic:showHome(entry)
    -- No source when every installed one is adult content and that is hidden.
    local source = activeSource()
    local tiles = {}
    if source then
        local function count(list) return tostring(#list) end
        tiles = {
            { id = "saved", label = _("Saved searches"), icon = "saved", count = count(Store.savedSearches(source.id)) },
            { id = "searches", label = _("Recent"), icon = "recent", count = count(Store.searches(source.id)) },
            { id = "bookmarks", label = _("Bookmarks"), icon = "bookmark", count = count(visible(Store.bookmarks(source.id))) },
            { id = "library", label = _("Library"), icon = "library", count = count(visible(Comics.list(Paths.library(source.id)))) },
            { id = "history", label = _("History"), icon = "history", count = count(visible(Comics.list(Paths.history(source.id)))) },
        }
        -- One tap back into the comic that was open last.
        local last = Store.lastRead(source.id)
        if last and lfs.attributes(last.path, "mode") == "file" then
            table.insert(tiles, 1, { id = "continue", label = _("Continue reading"), icon = "recent" })
        end
    end
    table.insert(tiles, { id = "settings", label = _("Settings"), icon = "settings" })

    local view = Home:new{
        source_name = source and source.name,
        adult_shown = adultAllowed(),
        queue_count = self:queueCount(),
        on_queue = function() self:navPush{ screen = "queue" } end,
        tiles = tiles,
        on_search = function()
            if source then self:showSearch(source) end
        end,
        on_source = function() self:pickSource() end,
        on_tile = function(id)
            if id == "settings" then
                self:navPush{ screen = "settings" }
            elseif id == "continue" then
                local last = Store.lastRead(source.id)
                if last and lfs.attributes(last.path, "mode") == "file" then
                    self:openComic(last.path)
                else
                    showMessage(_("Nothing to continue."))
                end
            else
                self:navPush{ screen = id, source = source }
            end
        end,
        on_logo_hold = function() self:toggleAdult() end,
        close_callback = function() self:exit() end,
    }
    self.view = view
    -- Full refresh: the logo and icons would otherwise leave e-ink ghosting.
    UIManager:show(view, "flashui")
end

-- Search -------------------------------------------------------------------------

local function sortText(source, sort)
    for __, s in ipairs(source.sorts or {}) do
        if s.id == sort then return s.text end
    end
end

local function queryText(s)
    return s.query ~= "" and s.query or _("(everything)")
end

function ApiKomic:showSearch(source)
    local sorts = source.sorts or {}
    if not self.last_sorts[source.id] and sorts[1] then self.last_sorts[source.id] = sorts[1].id end

    local dialog
    local function currentQuery()
        return trimInput(dialog:getInputText())
    end

    local function go()
        local query = currentQuery()
        UIManager:close(dialog)
        self.last_queries[source.id] = query
        NetworkMgr:runWhenOnline(function() self:runSearch(source, query, self.last_sorts[source.id]) end)
    end

    local function pickSort()
        self.last_queries[source.id] = currentQuery()
        UIManager:close(dialog)
        local picker
        local rows = {}
        for __, s in ipairs(sorts) do
            table.insert(rows, {{
                text = (s.id == self.last_sorts[source.id] and "✓ " or "") .. s.text,
                callback = function()
                    self.last_sorts[source.id] = s.id
                    UIManager:close(picker)
                    self:showSearch(source)
                end,
            }})
        end
        picker = ButtonDialog:new{
            title = _("Sort by"),
            buttons = rows,
            -- Tapping outside brings the search box back.
            tap_close_callback = function() self:showSearch(source) end,
        }
        UIManager:show(picker)
    end

    local buttons = {
        { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
    }
    if #sorts > 0 then
        table.insert(buttons, {
            text = T(_("Sort: %1"), sortText(source, self.last_sorts[source.id]) or _("Default")),
            callback = pickSort,
        })
    end
    table.insert(buttons, { text = _("Search"), is_enter_default = true, callback = go })

    local save_row = {{
        text = _("Save this search"),
        callback = function()
            if Store.saveSearch(source.id, currentQuery(), self.last_sorts[source.id]) then
                showMessage(_("Search saved."))
            else
                showMessage(_("This search is already saved."))
            end
        end,
    }}

    dialog = InputDialog:new{
        title = T(_("Search %1"), source.name),
        input = self.last_queries[source.id] or "",
        input_hint = source.search_hint,
        buttons = { save_row, buttons },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ApiKomic:runSearch(source, query, sort)
    local items, more = busy(_("Searching…"), function()
        return source:search(query, 1, sort, sourceOpts())
    end)
    if not items then return showMessage(more) end
    Store.addSearch(source.id, query, sort)
    if #items == 0 then
        -- Keep the typed query: the search box comes back so it can be fixed
        -- instead of retyped. The message is shown last, so it stays on top.
        if self:topScreen() == "home" then self:showSearch(source) end
        return showMessage(_("No results."))
    end
    self:navPush{
        screen = "results",
        source = source,
        state = { source = source, query = query, sort = sort, page = 1, items = items, has_more = more },
    }
end

-- Fetches the next page of results into state.items. Returns true on success.
function ApiKomic:fetchMore(state)
    local items, more = busy(_("Loading…"), function()
        return state.source:search(state.query, state.page + 1, state.sort, sourceOpts())
    end)
    if not items then
        showMessage(more)
        return false
    end
    state.page = state.page + 1
    for __, item in ipairs(items) do table.insert(state.items, item) end
    state.has_more = more
    return true
end

function ApiKomic:fetchThumb(source, item)
    if not item.thumb then return nil end
    -- Covers change rarely and are small: read them from the folder first, so
    -- going back to a page of results doesn't touch the network again.
    local cached = Thumbs.get(item.thumb)
    if cached then return cached end
    local data = Http.get(item.thumb, { referer = source.base .. "/", user_agent = source.user_agent })
    if data and isSupported(imageExt(data)) then
        Thumbs.put(item.thumb, data)
        return data
    end
    return nil
end

local function subtitleOf(item)
    return item.subtitle
end

-- Chapters of this title that are already on the device (History or the
-- Library), grouped and in reading order. Lets a tap go back to where reading
-- stopped instead of stopping at the chapter list every time.
local function localTitle(source, item)
    local key = Library.key(source.id, item.title)
    local comics = {}
    -- Only this title's files go through Library.groups: it asks KOReader for
    -- the reading progress of every comic it is given, which is slow on a
    -- folder with hundreds of chapters.
    for __, dir in ipairs({ Paths.library(source.id), Paths.history(source.id) }) do
        for __, c in ipairs(visible(Comics.list(dir))) do
            if Library.keyOf(source.id, c) == key then table.insert(comics, c) end
        end
    end
    if #comics == 0 then return nil end
    for __, g in ipairs(Library.groups(source.id, comics)) do
        if g.key == key then return g end
    end
end

-- "Goblin Slayer - Chapter 5" -> "Chapter 5": the screen title says the rest.
local function shortName(title, comic)
    local prefix = Names.safe(title) .. " - "
    local name = comic.title
    if name:sub(1, #prefix) == prefix and #name > #prefix then return name:sub(#prefix + 1) end
    return name
end

-- The chapter list of a title, remembered for the next few screens of the
-- same session. The plugin's own list screen fills it; downloading the next
-- chapters then needs no second request just to learn what follows.
-- Only two titles are kept: on a Paperwhite a few hundred chapters per title
-- is a lot of memory for something that is only a shortcut.
local function rememberChapters(key, chapters)
    if not key or not chapters or #chapters == 0 then return end
    for i = #chapter_cache, 1, -1 do
        if chapter_cache[i].key == key then table.remove(chapter_cache, i) end
    end
    table.insert(chapter_cache, { key = key, chapters = chapters })
    while #chapter_cache > 2 do table.remove(chapter_cache, 1) end
end

local function cachedChapters(key)
    for i = #chapter_cache, 1, -1 do
        if chapter_cache[i].key == key then return chapter_cache[i].chapters end
    end
end

-- The highest chapter number among the downloaded chapters, or nil when the
-- title's files carry no numbers at all.
local function newestNumber(comics)
    local newest
    for __, c in ipairs(comics) do
        if c.number and (not newest or c.number > newest) then newest = c.number end
    end
    return newest
end

function ApiKomic:showResults(entry)
    local state = entry.state
    local source = state.source
    -- Results fetched while adult content was shown may need filtering now.
    local items = visible(state.items)
    local function load_more()
        local ok = self:fetchMore(state)
        if ok and items ~= state.items then
            for i = #items, 1, -1 do items[i] = nil end
            for __, item in ipairs(visible(state.items)) do table.insert(items, item) end
        end
        return ok
    end
    self:showItems(entry, {
        title = state.query ~= "" and T(_("%1: %2"), source.name, state.query) or source.name,
        items = items,
        has_more = function() return state.has_more end,
        load_more = load_more,
        fetch_thumb = function(item) return self:fetchThumb(source, item) end,
        subtitle = subtitleOf,
        -- A tap reads. Details (description, bookmark, queue) is a long-press:
        -- it used to cost a screen and a network round trip on every tap.
        on_tap = function(item) self:openItem(source, item) end,
        on_hold = function(item) self:resultActions(source, item) end,
    })
end

function ApiKomic:resultActions(source, item)
    local queued = Store.isQueued(source.id, item.id)
    local bookmarked = Store.isBookmarked(source.id, item.id)
    -- Declared before the callbacks so they close over it, not over a global.
    local dialog
    local rows = {}
    local resume
    if not source.single_chapter then
        local title = localTitle(source, item)
        resume = title and self:resumeItem(title.comics)
    end
    if resume then
        table.insert(rows, {{ text = T(_("Continue: %1"), shortName(item.title, resume)), callback = function()
            UIManager:close(dialog)
            self:openComic(resume.path)
        end }})
    end
    table.insert(rows, {{
        text = source.single_chapter and _("Read") or _("Chapters"),
        callback = function()
            UIManager:close(dialog)
            -- "Chapters" means the list, whatever the tap on the item does.
            if source.single_chapter then
                self:openItem(source, item)
            else
                self:navPush{ screen = "chapters", source = source, item = item }
            end
        end,
    }})
    table.insert(rows, {{ text = _("Details"), callback = function()
        UIManager:close(dialog)
        self:showDetails(source, item)
    end }})
    table.insert(rows, {{ text = bookmarked and _("Remove bookmark") or _("Bookmark"), callback = function()
        UIManager:close(dialog)
        if bookmarked then
            Store.removeBookmark(source.id, item.id)
            showMessage(_("Bookmark removed."))
        else
            Store.addBookmark(source.id, item, item.subtitle)
            showMessage(_("Bookmarked."))
        end
        if self:topScreen() == "bookmarks" then self:navRefresh() end
    end }})
    table.insert(rows, {{
        text = queued and _("In the download queue") or _("Add to download queue"),
        enabled = not queued,
        callback = function()
            UIManager:close(dialog)
            self:enqueue(source, item)
        end,
    }})
    dialog = ButtonDialog:new{
        title = item.title,
        buttons = rows,
    }
    UIManager:show(dialog)
end

-- Recent and saved searches: tap runs the search again.
function ApiKomic:searchItems(source, list, on_hold)
    local items = {}
    for __, s in ipairs(list) do
        table.insert(items, {
            text = queryText(s),
            mandatory = sortText(source, s.sort),
            callback = function()
                NetworkMgr:runWhenOnline(function() self:runSearch(source, s.query, s.sort) end)
            end,
            hold_callback = function() on_hold(s) end,
        })
    end
    return items
end

function ApiKomic:showSearches(entry)
    local source = entry.source
    local items = self:searchItems(source, Store.searches(source.id), function(s)
        local dialog
        local saved = Store.isSearchSaved(s.source, s.query, s.sort)
        dialog = ButtonDialog:new{
            title = queryText(s),
            buttons = {
                {{
                    text = saved and _("Already saved") or _("Save this search"),
                    enabled = not saved,
                    callback = function()
                        UIManager:close(dialog)
                        Store.saveSearch(s.source, s.query, s.sort)
                        showMessage(_("Search saved."))
                    end,
                }},
                {{
                    text = _("Remove from recent searches"),
                    callback = function()
                        UIManager:close(dialog)
                        Store.removeSearch(s)
                        self:navRefresh()
                    end,
                }},
            },
        }
        UIManager:show(dialog)
    end)
    if #items == 0 then return self:navEmpty(_("No recent searches.")) end
    table.insert(items, {
        text = _("Clear recent searches"),
        callback = function()
            UIManager:show(ConfirmBox:new{
                text = T(_("Clear all recent searches for %1?"), source.name),
                ok_text = _("Clear"),
                ok_callback = function()
                    Store.clearSearches(source.id)
                    self:navBack()
                end,
            })
        end,
    })
    self:showMenu(entry, T(_("Recent searches: %1"), source.name), items)
end

function ApiKomic:showSaved(entry)
    local source = entry.source
    local items = self:searchItems(source, Store.savedSearches(source.id), function(s)
        UIManager:show(ConfirmBox:new{
            text = T(_("Remove saved search \"%1\"?"), queryText(s)),
            ok_text = _("Remove"),
            ok_callback = function()
                Store.unsaveSearch(s)
                self:navRefresh()
            end,
        })
    end)
    if #items == 0 then
        return self:navEmpty(_("No saved searches yet. Use \"Save this search\" in the search box, or long-press a recent search."))
    end
    self:showMenu(entry, T(_("Saved searches: %1"), source.name), items)
end

-- Details and bookmarks -------------------------------------------------------------

function ApiKomic:showDetails(source, item)
    NetworkMgr:runWhenOnline(function()
        -- describe() may fetch the full title (tags, description), so show a busy message.
        local text, err = busy(_("Loading…"), function() return source:describe(item, sourceOpts()) end)
        local bookmarked = Store.isBookmarked(source.id, item.id)
        local viewer
        local function closeThen(fn)
            return function()
                UIManager:close(viewer)
                fn()
            end
        end
        local row1 = {{
            text = bookmarked and _("Remove bookmark") or _("Bookmark"),
            callback = closeThen(function()
                if bookmarked then
                    Store.removeBookmark(source.id, item.id)
                    showMessage(_("Bookmark removed."))
                else
                    Store.addBookmark(source.id, item, item.subtitle)
                    showMessage(_("Bookmarked."))
                end
                if self:topScreen() == "bookmarks" then self:navRefresh() end
            end),
        }}
        if source.single_chapter then
            table.insert(row1, {
                text = _("Save to library"),
                callback = closeThen(function() self:openItem(source, item, true) end),
            })
        end
        local queued = Store.isQueued(source.id, item.id)
        local row_queue = {{
            text = queued and _("In the download queue") or _("Add to download queue"),
            enabled = not queued,
            callback = closeThen(function() self:enqueue(source, item) end),
        }}
        local row2 = {
            { text = _("Close"), callback = function() UIManager:close(viewer) end },
            {
                text = source.single_chapter and _("Read") or _("Chapters"),
                callback = closeThen(function()
                    -- "Chapters" means the list: the quick open is for a tap.
                    if source.single_chapter then
                        self:openItem(source, item)
                    else
                        self:navPush{ screen = "chapters", source = source, item = item }
                    end
                end),
            },
        }
        viewer = TextViewer:new{
            title = item.title,
            text = text or err or item.title,
            buttons_table = { row1, row_queue, row2 },
        }
        UIManager:show(viewer)
    end)
end

function ApiKomic:showBookmarks(entry)
    local source = entry.source
    local items = {}
    for __, b in ipairs(visible(Store.bookmarks(source.id))) do
        table.insert(items, { id = b.id, title = b.title, subtitle = b.subtitle, thumb = b.thumb, adult = b.adult })
    end
    if #items == 0 then
        return self:navEmpty(_("No bookmarks yet. Open a title's details and tap Bookmark."))
    end
    self:showItems(entry, {
        title = T(_("Bookmarks: %1"), source.name),
        items = items,
        fetch_thumb = function(item) return self:fetchThumb(source, item) end,
        subtitle = subtitleOf,
        on_tap = function(item) self:openItem(source, item) end,
        on_hold = function(item) self:resultActions(source, item) end,
    })
end

-- Chapters --------------------------------------------------------------------------

-- One chapter per number, oldest first. Sites like MangaDex list the same
-- chapter once per translation group; the first one listed is kept.
local function readingOrder(chapters)
    local picked, seen = {}, {}
    for __, c in ipairs(chapters) do
        if c.number == nil or not seen[c.number] then
            if c.number ~= nil then seen[c.number] = true end
            table.insert(picked, c)
        end
    end
    local out = {}
    for i = #picked, 1, -1 do table.insert(out, picked[i]) end
    return out
end

-- Chapters whose number (or, when a site has no numbers, position from the
-- first chapter) is between from and to.
local function chapterRange(ordered, from, to)
    local use_numbers = false
    for __, c in ipairs(ordered) do
        if c.number then use_numbers = true break end
    end
    local selected = {}
    for i, c in ipairs(ordered) do
        local n = use_numbers and c.number or i
        if n and n >= from and n <= to then table.insert(selected, c) end
    end
    return selected, use_numbers
end

-- The bulk downloads are rare next to "open chapter 12", and three rows of
-- them hid the chapters on a 6" screen: they live behind one row now.
function ApiKomic:bulkActions(source, item, chapters)
    local dialog
    local queued = Store.isQueued(source.id, item.id)
    dialog = ButtonDialog:new{
        title = item.title,
        buttons = {
            {{ text = _("Download all chapters"), callback = function()
                UIManager:close(dialog)
                self:confirmBulk(source, item, readingOrder(chapters))
            end }},
            {{ text = _("Download a range…"), callback = function()
                UIManager:close(dialog)
                self:askRange(source, item, chapters)
            end }},
            {{
                text = queued and _("All chapters are in the download queue")
                    or _("Add all chapters to the download queue"),
                enabled = not queued,
                callback = function()
                    UIManager:close(dialog)
                    self:enqueue(source, item)
                end,
            }},
        },
    }
    UIManager:show(dialog)
end

function ApiKomic:showChapters(entry)
    local source, item = entry.source, entry.item
    if not entry.chapters then
        local chapters, err = busy(_("Loading chapters…"), function()
            return source:getChapters(item, sourceOpts())
        end)
        if not chapters then return self:navEmpty(err) end
        if #chapters == 0 then
            return self:navEmpty(T(_("No chapters available in your language (%1). You can change it in Settings."),
                Settings.get().language))
        end
        entry.chapters = chapters
    end
    -- Kept for the next chapters downloaded while reading: no second request.
    rememberChapters(Comics.key(source.id, item.id), entry.chapters)
    local downloaded, saved = {}, {}
    for __, c in ipairs(Comics.list(Paths.history(source.id))) do downloaded[c.id] = true end
    for __, c in ipairs(Comics.list(Paths.library(source.id))) do saved[c.id] = true end
    local items = {}
    -- Where reading stopped, as the first row: no scrolling through 200 chapters.
    local title = localTitle(source, item)
    local resume = title and self:resumeItem(title.comics)
    if resume then
        table.insert(items, {
            text = T(_("Continue: %1"), shortName(item.title, resume)),
            mandatory = _("where you stopped"),
            callback = function() self:openComic(resume.path) end,
        })
    end
    -- Chapters the site has after the newest one on the device: one tap puts
    -- them in the download queue.
    local newest = title and newestNumber(title.comics)
    local newer = newest and Library.newerThan(entry.chapters, newest)
    if newer and #newer > 0 then
        table.insert(items, {
            text = T(_("New chapters: %1"), #newer),
            mandatory = _("add to the download queue"),
            callback = function()
                local added = 0
                for __, c in ipairs(newer) do
                    if Store.addToQueue(source.id, item, c) then added = added + 1 end
                end
                if added == 0 then return showMessage(_("Already in the download queue.")) end
                showMessage(T(_("Added to the download queue (%1)."), added))
                self:queueChanged()
            end,
        })
    end
    -- The title itself, in one tap: bookmarks used to be two screens away.
    local bookmarked = Store.isBookmarked(source.id, item.id)
    table.insert(items, {
        text = bookmarked and _("Remove bookmark") or _("Bookmark"),
        mandatory = bookmarked and _("in bookmarks") or nil,
        callback = function()
            if bookmarked then
                Store.removeBookmark(source.id, item.id)
                showMessage(_("Bookmark removed."))
            else
                Store.addBookmark(source.id, item, item.subtitle)
                showMessage(_("Bookmarked."))
            end
            self:navRefresh()
        end,
    })
    table.insert(items, {
        text = _("Download chapters…"),
        mandatory = T(_("%1 chapters"), #readingOrder(entry.chapters)),
        callback = function() self:bulkActions(source, item, entry.chapters) end,
    })
    -- The same as what happens by itself while reading, but now and with a
    -- progress dialog: for a trip, or with the setting turned off.
    table.insert(items, {
        text = T(_("Download ahead: %1 chapters"),
            math.max(1, tonumber(Settings.get().prefetch) or 0)),
        mandatory = _("read on without Wi-Fi"),
        callback = function() self:downloadAhead(source, item, entry.chapters) end,
    })
    for __, chapter in ipairs(entry.chapters) do
        table.insert(items, {
            text = chapter.title,
            mandatory = (saved[chapter.id] and _("in library")) or (downloaded[chapter.id] and "✓") or chapter.group,
            callback = function() self:download(source, item, chapter) end,
            hold_callback = function()
                local dialog
                local queued_chapter = Store.isQueued(source.id, item.id, chapter.id)
                dialog = ButtonDialog:new{
                    title = chapter.title,
                    buttons = {
                        {{ text = _("Read"), callback = function()
                            UIManager:close(dialog)
                            self:download(source, item, chapter)
                        end }},
                        {{ text = _("Save to library"), enabled = not saved[chapter.id], callback = function()
                            UIManager:close(dialog)
                            self:download(source, item, chapter, true)
                        end }},
                        {{
                            text = queued_chapter and _("In the download queue") or _("Add to download queue"),
                            enabled = not queued_chapter,
                            callback = function()
                                UIManager:close(dialog)
                                self:enqueue(source, item, chapter)
                            end,
                        }},
                        {{ text = _("Mark as read"), callback = function()
                            UIManager:close(dialog)
                            self:markChapter(source, chapter, true)
                        end }},
                        {{ text = _("Mark as unread"), callback = function()
                            UIManager:close(dialog)
                            self:markChapter(source, chapter, false)
                        end }},
                    },
                }
                UIManager:show(dialog)
            end,
        })
    end
    self:showMenu(entry, item.title, items)
end

-- KOReader calls a chapter read at 97% or when it marks the file finished; this
-- is the manual override, for a chapter that was flipped through or one that
-- should be read again. Everything else reads the same sidecar, so progress,
-- "Continue reading" and "Delete read chapters" all follow.
function ApiKomic:markChapter(source, chapter, read)
    local key = Comics.key(source.id, chapter.id)
    local path = Comics.find(Paths.library(source.id), key) or Comics.find(Paths.history(source.id), key)
    if not path then return showMessage(_("Download this chapter first: there is nothing to mark yet.")) end
    local ok, err = Comics.markRead(path, read)
    if not ok then return showMessage(T(_("Could not save the reading state: %1"), err)) end
    showMessage(read and _("Marked as read.") or _("Marked as unread."))
    self:navRefresh()
end

-- History and library ------------------------------------------------------------

function ApiKomic:showComics(entry)
    local source = entry.source
    local library = entry.screen == "library"
    local items = visible(Comics.list(library and Paths.library(source.id) or Paths.history(source.id)))
    items = self:applyFilter(entry, items)
    if not items then return end
    if #items == 0 then
        return self:navEmpty(library
            and _("The library is empty. Use \"Save to library\", or long-press a comic in History.")
            or _("No downloaded comics yet."))
    end
    local title = T(library and _("Library: %1") or _("History: %1"), source.name)
    if entry.filter then title = title .. " · " .. entry.filter end
    self:showItems(entry, {
        title = title,
        items = items,
        actions = { self:filterAction() },
        -- The cover is the CBZ's first page: works offline.
        fetch_thumb = function(item) return ZipWriter.readFirstEntry(item.path) end,
        subtitle = function(item) return os.date("%Y-%m-%d %H:%M", item.mtime) end,
        on_tap = function(item) self:openComic(item.path) end,
        on_hold = function(item) self:comicActions(source, item, library) end,
    })
end

-- Library ------------------------------------------------------------------------
-- The library groups chapters of the same title. Top level: the user's
-- collections, then titles that are in no collection (a title with a single
-- saved chapter is shown as that comic). A title opens to its chapters; a
-- collection opens to its titles.

function ApiKomic:askName(title, initial, callback)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = initial or "",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("OK"), is_enter_default = true, callback = function()
                local name = trimInput(dialog:getInputText())
                UIManager:close(dialog)
                if name ~= "" then callback(name) end
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Tap a collection to add the title to it, or remove it (✓ = it is in it).
function ApiKomic:pickCollection(source, key, name)
    local dialog
    local rows = {}
    for __, c in ipairs(Store.collections(source.id)) do
        local has = Store.inCollection(c, key)
        table.insert(rows, {{
            text = (has and "✓ " or "") .. c.name,
            callback = function()
                UIManager:close(dialog)
                if has then Store.collectionRemove(c.id, key) else Store.collectionAdd(c.id, key) end
                showMessage(has and T(_("Removed from \"%1\"."), c.name) or T(_("Added to \"%1\"."), c.name))
                self:navRefresh()
            end,
        }})
    end
    table.insert(rows, {{
        text = _("New collection…"),
        callback = function()
            UIManager:close(dialog)
            self:askName(_("New collection"), "", function(new_name)
                local c = Store.addCollection(source.id, new_name)
                Store.collectionAdd(c.id, key)
                self:navRefresh()
            end)
        end,
    }})
    dialog = ButtonDialog:new{ title = T(_("Collections for \"%1\""), name), buttons = rows }
    UIManager:show(dialog)
end

-- Same, for KOReader's own collections (the ones in its file manager), with
-- the comic files at paths: tap a collection to add them to it, or take them
-- out (✓ = all of them are in it, – = some are).
-- new_name: suggested name for a new collection.
function ApiKomic:pickKoCollection(title, paths, new_name)
    if not KoCollections.available() then
        return showMessage(_("This version of KOReader has no collections. Update KOReader to use them."))
    end
    if #paths == 0 then return showMessage(_("There are no comics to add.")) end
    local dialog
    local rows = {}
    for __, c in ipairs(KoCollections.list()) do
        local n = KoCollections.count(c.name, paths)
        local all = n == #paths
        table.insert(rows, {{
            text = (all and "✓ " or n > 0 and "– " or "") .. c.text,
            callback = function()
                UIManager:close(dialog)
                if all then
                    KoCollections.remove(c.name, paths)
                    showMessage(T(_("Removed from \"%1\"."), c.text))
                else
                    KoCollections.add(c.name, paths)
                    showMessage(T(_("Added to \"%1\"."), c.text))
                end
            end,
        }})
    end
    table.insert(rows, {{
        text = _("New KOReader collection…"),
        callback = function()
            UIManager:close(dialog)
            self:askName(_("New KOReader collection"), new_name or "", function(name)
                KoCollections.add(name, paths)
                showMessage(T(_("Added to \"%1\"."), name))
            end)
        end,
    }})
    dialog = ButtonDialog:new{ title = T(_("KOReader collections for \"%1\""), title), buttons = rows }
    UIManager:show(dialog)
end

local function pathsOf(comics)
    local paths = {}
    for __, c in ipairs(comics) do table.insert(paths, c.path) end
    return paths
end

local function statusText(c)
    if c.status == "read" then return _("Read") end
    if c.status == "reading" then return string.format("%d%%", math.floor((c.percent or 0) * 100)) end
    return _("Unread")
end

-- How a library entry is marked on its cover: a ✓ badge when read, a
-- progress bar when started, a number for titles with several chapters and
-- a pile of covers for collections.
local function libraryBadges(item)
    if item.kind == "collection" then
        return { stack = true, count = item.count }
    elseif item.kind == "series" then
        local g = item.group
        if g.read == g.total then return { done = true, count = g.total } end
        local started = g.read > 0 or g.reading > 0
        return { count = g.total, progress = started and g.read / g.total or nil }
    end
    if item.status == "read" then return { done = true } end
    if item.status == "reading" then return { progress = item.percent or 0 } end
    return nil
end

-- A group as shown in the library: a lone chapter is that comic itself.
local function groupItem(g)
    if #g.comics == 1 then
        local c = g.comics[1]
        c.series_name = g.name
        return c
    end
    return {
        kind = "series",
        key = g.key,
        name = g.name,
        group = g,
        title = g.name,
        path = g.comics[1].path,  -- the cover is the first chapter's first page
        adult = g.adult,
        mtime = g.mtime,
    }
end

local function libraryGroups(source)
    return Library.groups(source.id, visible(Comics.list(Paths.library(source.id))))
end

-- The comics that were finished, from a list that may or may not already carry
-- a status (Library.groups sets it; Comics.list does not).
local function readChapters(comics)
    local read = {}
    for __, c in ipairs(comics) do
        local status = c.status or Comics.progress(c.path).status
        if status == "read" then table.insert(read, c) end
    end
    return read
end

-- Asks before deleting them, and says how much space that frees. `message` is
-- called with (how many, how much) so each screen can word it its own way.
function ApiKomic:deleteReadChapters(comics, message)
    if #comics == 0 then return showMessage(_("Nothing to delete.")) end
    local size = Comics.sizeText(comics)
    UIManager:show(ConfirmBox:new{
        text = message(#comics, size),
        ok_text = _("Delete"),
        ok_callback = function()
            for __, c in ipairs(comics) do Comics.delete(c.path) end
            showMessage(T(_("Deleted: %1 chapters, %2 freed."), #comics, size))
            self:navRefresh()
        end,
    })
end

-- What the downloads take, and the two ways to get space back without hunting
-- for individual chapters. The library is never trimmed on its own, so on a
-- 4 GB Kindle this is where the space is.
function ApiKomic:showStorage(entry)
    local source = entry.source
    local history = visible(Comics.list(Paths.history(source.id)))
    local library = visible(Comics.list(Paths.library(source.id)))
    local thumbs_count = Thumbs.stats()
    local items = {
        {
            text = T(_("History: %1 comics"), #history),
            mandatory = Comics.sizeText(history),
            callback = function()
                if #history == 0 then return showMessage(_("History is empty.")) end
                local size = Comics.sizeText(history)
                UIManager:show(ConfirmBox:new{
                    text = T(_("Delete all %1 comics from History? That frees about %2. Chapters saved in the library stay."),
                        #history, size),
                    ok_text = _("Delete"),
                    ok_callback = function()
                        for __, c in ipairs(history) do Comics.delete(c.path) end
                        showMessage(T(_("Deleted: %1 chapters, %2 freed."), #history, size))
                        self:navRefresh()
                    end,
                })
            end,
        },
        {
            text = T(_("Library: %1 comics"), #library),
            mandatory = Comics.sizeText(library),
            callback = function()
                if #library == 0 then return showMessage(_("The library is empty.")) end
                self:deleteReadChapters(readChapters(library), function(n, size)
                    return T(_("Delete the %1 read chapters from the library? That frees about %2."), n, size)
                end)
            end,
        },
        {
            text = T(_("Cover cache: %1 covers"), thumbs_count),
            mandatory = Thumbs.sizeText(),
            callback = function()
                Thumbs.clear()
                showMessage(_("Cover cache cleared."))
                self:navRefresh()
            end,
        },
    }
    self:showMenu(entry, _("On the device"), items)
end

-- Sort button (a footer button in the grid/cover views, the first row in the simple list).
function ApiKomic:sortAction(kind)
    local s = Settings.get()
    local chapters = kind == "chapters"
    local choices = chapters and Library.CHAPTER_SORTS or Library.GROUP_SORTS
    local current = chapters and s.chapter_sort or s.library_sort
    return {
        text = _("Sort"),
        long_text = T(_("Sort: %1"), choiceText(choices, current)),
        callback = function() self:pickSort(kind) end,
    }
end

-- Part of a name, compared the way file names are cleaned: case and the
-- characters a file system refuses don't have to match.
local function nameMatches(item, needle)
    return Names.safe(item.name or item.title or ""):lower():find(needle, 1, true) ~= nil
end

-- Finds a title by part of its name. With a few hundred titles in the library,
-- scrolling the grid to one of them is the slow way. The button itself stays
-- short (it sits in a footer next to Sort); the current filter is in the
-- screen title.
function ApiKomic:filterAction()
    local entry = self.nav[#self.nav]
    local current = entry and entry.filter
    return {
        text = _("Find…"),
        long_text = current and T(_("Find: %1"), current) or _("Find…"),
        callback = function()
            self:editText(_("Find by name"),
                _("Part of a title's name. Clear the field to show everything."),
                current or "", function(v)
                    local e = self.nav[#self.nav]
                    if not e then return end
                    e.filter = v ~= "" and Names.safe(v):lower() or nil
                    if self.view then self.view.page = 1 end
                    self:navRefresh()
                end)
        end,
    }
end

-- Narrows a list of items (titles, collections or comics) to the filter, and
-- drops the filter when it matches nothing so the screen is never a dead end.
function ApiKomic:applyFilter(entry, items)
    local filter = entry.filter
    if not filter then return items end
    local found = {}
    for __, it in ipairs(items) do
        if nameMatches(it, filter) then table.insert(found, it) end
    end
    if #found == 0 then
        entry.filter = nil
        showMessage(T(_("Nothing found for \"%1\"."), filter))
        UIManager:nextTick(function() self:navRefresh() end)
        return nil
    end
    return found
end

function ApiKomic:pickSort(kind)
    local s = Settings.get()
    local chapters = kind == "chapters"
    local key = chapters and "chapter_sort" or "library_sort"
    self:pickChoice(chapters and _("Sort chapters") or _("Sort library"),
        chapters and Library.CHAPTER_SORTS or Library.GROUP_SORTS, s[key], function(id)
            s[key] = id
            Settings.save()
            if self.view then self.view.page = 1 end  -- start from the top of the new order
            self:navRefresh()
        end)
end

function ApiKomic:showLibrary(entry)
    local source = entry.source
    local sort = Settings.get().library_sort
    local groups = libraryGroups(source)
    Library.sortGroups(groups, sort)
    local collection
    if entry.collection_id then
        collection = Store.collection(source.id, entry.collection_id)
        if not collection then return self:navEmpty(_("That collection no longer exists.")) end
    end

    local items = {}
    if collection then
        local members = {}
        for __, k in ipairs(collection.members) do members[k] = true end
        for __, g in ipairs(groups) do
            if members[g.key] then table.insert(items, groupItem(g)) end
        end
        if #items == 0 then
            return self:navEmpty(_("This collection is empty. Long-press a title in the library to add it."))
        end
    else
        local in_collection = {}
        local cols = {}
        for __, c in ipairs(Store.collections(source.id)) do
            local members = {}
            for __, k in ipairs(c.members) do
                members[k] = true
                in_collection[k] = true
            end
            local col = {
                kind = "collection", collection = c, key = c.id, name = c.name,
                title = c.name, count = 0,
                total = 0, unread = 0, reading = 0, read = 0, last_read = 0, mtime = 0,
            }
            for __, g in ipairs(groups) do
                if members[g.key] then
                    col.count = col.count + 1
                    col.path = col.path or g.comics[1].path
                    col.total = col.total + g.total
                    col.unread = col.unread + g.unread
                    col.reading = col.reading + g.reading
                    col.read = col.read + g.read
                    col.last_read = math.max(col.last_read, g.last_read)
                    col.mtime = math.max(col.mtime, g.mtime)
                end
            end
            -- A collection holding only hidden (adult) titles stays out of sight.
            if col.count > 0 or #c.members == 0 then table.insert(cols, col) end
        end
        Library.sortGroups(cols, sort)
        for __, col in ipairs(cols) do table.insert(items, col) end
        for __, g in ipairs(groups) do
            if not in_collection[g.key] then table.insert(items, groupItem(g)) end
        end
        if #items == 0 then
            return self:navEmpty(_("The library is empty. Use \"Save to library\", or long-press a comic in History."))
        end
    end

    items = self:applyFilter(entry, items)
    if not items then return end

    local title = collection and T(_("Collection: %1"), collection.name)
        or T(_("Library: %1"), source.name)
    -- The footer button cannot show it, and a filtered library must not look
    -- like a library that lost half its titles.
    if entry.filter then title = title .. " · " .. entry.filter end
    self:showItems(entry, {
        title = title,
        items = items,
        actions = { self:sortAction("library"), self:filterAction() },
        fetch_thumb = function(item) return item.path and ZipWriter.readFirstEntry(item.path) or nil end,
        badges = libraryBadges,
        subtitle = function(item)
            if item.kind == "collection" then return T(_("%1 titles"), item.count) end
            if item.kind == "series" then
                local g = item.group
                local text = T(_("%1 chapters"), g.total)
                if g.read == g.total then
                    text = text .. " · " .. _("read")
                elseif g.unread < g.total then
                    text = text .. " · " .. T(_("%1 unread"), g.unread)
                    if g.reading > 0 then text = text .. " · " .. _("reading") end
                end
                return text
            end
            return statusText(item) .. " · " .. os.date("%Y-%m-%d %H:%M", item.mtime)
        end,
        on_tap = function(item)
            if item.kind == "collection" then
                self:navPush{ screen = "collection", source = source, collection_id = item.collection.id }
            elseif item.kind == "series" then
                self:navPush{ screen = "series", source = source, group_key = item.key,
                              collection_id = entry.collection_id }
            else
                self:openComic(item.path)
            end
        end,
        on_hold = function(item)
            if item.kind == "collection" then
                self:collectionActions(source, item.collection)
            elseif item.kind == "series" then
                self:seriesActions(source, item.key, item.name, item.group.comics, entry.collection_id)
            else
                self:comicActions(source, item, true, entry.collection_id)
            end
        end,
    })
end

-- The chapters of one title.
-- The chapter to go on with: the first one not finished yet. `comics` must be
-- in reading order.
function ApiKomic:resumeItem(comics)
    for __, c in ipairs(comics) do
        if c.status ~= "read" then return c end
    end
end

function ApiKomic:showSeries(entry)
    local source = entry.source
    local group
    for __, g in ipairs(libraryGroups(source)) do
        if g.key == entry.group_key then group = g break end
    end
    if not group then return self:navEmpty(_("No chapters left in this title.")) end
    -- Picked before the sort below, which may put the newest chapter first.
    local resume = self:resumeItem(group.comics)
    Library.sortChapters(group.comics, Settings.get().chapter_sort)
    -- Chapter names without the repeated title: "Title - Ch. 5" -> "Ch. 5".
    local prefix = Names.safe(group.name) .. " - "
    local function shortTitle(c)
        if c.title:sub(1, #prefix) == prefix and #c.title > #prefix then
            return c.title:sub(#prefix + 1)
        end
        return c.title
    end
    local items = {}
    for __, c in ipairs(group.comics) do
        local copy = {}
        for k, v in pairs(c) do copy[k] = v end
        copy.title = shortTitle(c)
        table.insert(items, copy)
    end
    self:showItems(entry, {
        title = group.name,
        items = items,
        actions = { self:sortAction("chapters") },
        fetch_thumb = function(item) return ZipWriter.readFirstEntry(item.path) end,
        badges = libraryBadges,
        subtitle = function(item) return statusText(item) .. " · " .. os.date("%Y-%m-%d %H:%M", item.mtime) end,
        on_tap = function(item) self:openComic(item.path) end,
        on_hold = function(item) self:comicActions(source, item, true) end,
        -- One tap to where reading stopped, however long the list is.
        banner = resume and {
            text = T(_("Continue: %1"), shortTitle(resume)),
            callback = function() self:openComic(resume.path) end,
        } or nil,
    })
end

function ApiKomic:seriesActions(source, key, name, comics, collection_id)
    local dialog
    local rows = {}
    local fav = self:favoriteRow(pathsOf(comics), function() UIManager:close(dialog) end)
    if fav then table.insert(rows, fav) end
    table.insert(rows, {{ text = _("Collections…"), callback = function()
        UIManager:close(dialog)
        self:pickCollection(source, key, name)
    end }})
    table.insert(rows, {{ text = _("KOReader collections…"), callback = function()
        UIManager:close(dialog)
        self:pickKoCollection(name, pathsOf(comics), name)
    end }})
    if collection_id then
        table.insert(rows, {{ text = _("Remove from this collection"), callback = function()
            UIManager:close(dialog)
            Store.collectionRemove(collection_id, key)
            self:navRefresh()
        end }})
    end
    local read = readChapters(comics)
    if #read > 0 then
        table.insert(rows, {{ text = T(_("Delete read chapters (%1)"), #read), callback = function()
            UIManager:close(dialog)
            self:deleteReadChapters(read, function(n, size)
                return T(_("Delete the %1 read chapters of \"%2\"? That frees about %3."), n, name, size)
            end)
        end }})
    end
    table.insert(rows, {{ text = _("Delete all chapters"), callback = function()
        UIManager:close(dialog)
        UIManager:show(ConfirmBox:new{
            text = T(_("Delete all %1 chapters of \"%2\" from the library?"), #comics, name),
            ok_text = _("Delete"),
            ok_callback = function()
                for __, c in ipairs(comics) do Comics.delete(c.path) end
                self:navRefresh()
            end,
        })
    end }})
    dialog = ButtonDialog:new{ title = name, buttons = rows }
    UIManager:show(dialog)
end

function ApiKomic:collectionActions(source, collection)
    local dialog
    dialog = ButtonDialog:new{
        title = collection.name,
        buttons = {
            {{ text = _("Rename"), callback = function()
                UIManager:close(dialog)
                self:askName(_("Rename collection"), collection.name, function(name)
                    Store.renameCollection(collection.id, name)
                    self:navRefresh()
                end)
            end }},
            -- Every chapter of every title in the collection.
            {{ text = _("KOReader collections…"), callback = function()
                UIManager:close(dialog)
                local members = {}
                for __, k in ipairs(collection.members) do members[k] = true end
                local paths = {}
                for __, g in ipairs(libraryGroups(source)) do
                    if members[g.key] then
                        for __, p in ipairs(pathsOf(g.comics)) do table.insert(paths, p) end
                    end
                end
                self:pickKoCollection(collection.name, paths, collection.name)
            end }},
            {{ text = _("Delete collection"), callback = function()
                UIManager:close(dialog)
                UIManager:show(ConfirmBox:new{
                    text = T(_("Delete the collection \"%1\"? Its comics stay in the library."), collection.name),
                    ok_text = _("Delete"),
                    ok_callback = function()
                        Store.deleteCollection(collection.id)
                        self:navRefresh()
                    end,
                })
            end }},
        },
    }
    UIManager:show(dialog)
end

-- collection_id: set when shown inside that collection.
-- One tap into (or out of) KOReader's own "Favorites", without the collection
-- picker: that is what people mean by "add to favourites".
function ApiKomic:toggleFavorite(paths, title)
    if not KoCollections.available() then
        return showMessage(_("This version of KOReader has no collections. Update KOReader to use them."))
    end
    if #paths == 0 then return showMessage(_("There are no comics to add.")) end
    if KoCollections.isIn(KoCollections.FAVORITES, paths) then
        KoCollections.remove(KoCollections.FAVORITES, paths)
        showMessage(T(_("Removed from \"%1\"."), _("Favorites")))
    else
        KoCollections.add(KoCollections.FAVORITES, paths)
        showMessage(T(_("Added to \"%1\"."), _("Favorites")))
    end
end

-- The row for that, or nil on a KOReader without collections. `close` is how
-- the caller closes its dialog (the dialog does not exist yet when the rows
-- are built, so it has to be a closure).
function ApiKomic:favoriteRow(paths, close)
    if not KoCollections.available() then return nil end
    local inside = KoCollections.isIn(KoCollections.FAVORITES, paths)
    return {{
        text = inside and _("Remove from favorites") or _("Add to favorites"),
        callback = function()
            if close then close() end
            self:toggleFavorite(paths)
        end,
    }}
end

function ApiKomic:comicActions(source, item, in_library, collection_id)
    local dialog
    local rows = {}
    if not in_library then
        table.insert(rows, {{
            text = _("Save to library"),
            callback = function()
                UIManager:close(dialog)
                local ok, err = Comics.move(item.path, Paths.library(source.id))
                showMessage(ok and _("Saved to library.") or T(_("Could not move it: %1"), err))
                self:navRefresh()
            end,
        }})
    else
        local key = item.group_key or Library.keyOf(source.id, item)
        local name = item.series_name or Library.nameOf(source.id, item)
        local fav = self:favoriteRow({ item.path }, function() UIManager:close(dialog) end)
        if fav then table.insert(rows, fav) end
        table.insert(rows, {{
            text = _("Collections…"),
            callback = function()
                UIManager:close(dialog)
                self:pickCollection(source, key, name)
            end,
        }})
        table.insert(rows, {{
            text = _("KOReader collections…"),
            callback = function()
                UIManager:close(dialog)
                self:pickKoCollection(item.title, { item.path }, name)
            end,
        }})
        if collection_id then
            table.insert(rows, {{
                text = _("Remove from this collection"),
                callback = function()
                    UIManager:close(dialog)
                    Store.collectionRemove(collection_id, key)
                    self:navRefresh()
                end,
            }})
        end
    end
    table.insert(rows, {{
        text = _("Mark as read"),
        callback = function()
            UIManager:close(dialog)
            local ok, err = Comics.markRead(item.path, true)
            if not ok then return showMessage(T(_("Could not save the reading state: %1"), err)) end
            showMessage(_("Marked as read."))
            self:navRefresh()
        end,
    }})
    table.insert(rows, {{
        text = _("Mark as unread"),
        callback = function()
            UIManager:close(dialog)
            local ok, err = Comics.markRead(item.path, false)
            if not ok then return showMessage(T(_("Could not save the reading state: %1"), err)) end
            showMessage(_("Marked as unread."))
            self:navRefresh()
        end,
    }})
    table.insert(rows, {{
        text = _("Delete"),
        callback = function()
            UIManager:close(dialog)
            UIManager:show(ConfirmBox:new{
                text = T(_("Delete \"%1\"?"), item.title),
                ok_text = _("Delete"),
                ok_callback = function()
                    Comics.delete(item.path)
                    self:navRefresh()
                end,
            })
        end,
    }})
    dialog = ButtonDialog:new{ title = item.title, buttons = rows }
    UIManager:show(dialog)
end

-- Download & open ------------------------------------------------------------------

-- Single-chapter sources download right away; others open the chapter list.
-- to_library: save into the library (and don't open it) instead of reading now.
function ApiKomic:openItem(source, item, to_library)
    -- Tap = read. When chapters of this title are already here, open the one
    -- reading stopped at: no chapter list, and no network needed for it.
    if not source.single_chapter and not to_library and Settings.get().quick_open ~= false then
        local title = localTitle(source, item)
        local resume = title and self:resumeItem(title.comics)
        if resume then return self:openComic(resume.path) end
    end
    NetworkMgr:runWhenOnline(function()
        if not source.single_chapter then
            return self:navPush{ screen = "chapters", source = source, item = item }
        end
        local chapters, err = busy(_("Loading…"), function() return source:getChapters(item, sourceOpts()) end)
        if not chapters then return showMessage(err) end
        if #chapters == 0 then return showMessage(_("No chapters found.")) end
        self:download(source, item, chapters[1], to_library)
    end)
end

function ApiKomic:fetchImage(source, page)
    local urls = page.urls
    local start = (self.mirror_source == source.id and self.mirror_index) or 1
    local last_err
    for n = 0, #urls - 1 do
        local idx = (start - 1 + n) % #urls + 1
        local data, err = Http.get(urls[idx], { referer = source.base .. "/", user_agent = source.user_agent })
        local ext = data and imageExt(data)
        if ext and (isSupported(ext) or page.allow_unsupported) then
            self.mirror_source, self.mirror_index = source.id, idx
            return data
        end
        if ext then
            -- Not announced by the page list, so the user wasn't asked.
            return nil, T(_("KOReader can't display %1 images."), ext:upper())
        end
        last_err = err or _("The server did not return an image.")
        logger.info("APIKOmic: image failed", urls[idx], last_err)
    end
    return nil, last_err
end

function ApiKomic:download(source, item, chapter, to_library)
    local key = Comics.key(source.id, chapter.id)
    local library_dir, history_dir = Paths.library(source.id), Paths.history(source.id)
    local in_library = Comics.find(library_dir, key)
    local in_history = Comics.find(history_dir, key)
    if to_library then
        if in_library then return showMessage(_("Already in the library.")) end
        if in_history then
            local ok, err = Comics.move(in_history, library_dir)
            showMessage(ok and _("Saved to library.") or T(_("Could not move it: %1"), err))
            if self:topScreen() == "chapters" then self:navRefresh() end
            return
        end
    else
        local existing = in_library or in_history
        if existing then return self:openComic(existing) end
    end

    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            local dir = library_dir
            if not to_library then
                Comics.prune(source.id, math.max(1, tonumber(Settings.get().cache_keep) or 20))
                dir = history_dir
            end
            local run = {}
            local path, err = self:fetchChapter(source, item, chapter, dir, "", run)
            Trapper:clear()
            if not path then
                if err then showMessage(err) end
                return
            end
            if run.saved_unsupported then
                -- KOReader can't open it; say where it is so it can be converted.
                showMessage(T(_("Downloaded, but KOReader can't display %1 images, so it won't open here.\n\nFile:\n%2"),
                    run.saved_unsupported, path))
                if self:topScreen() == "chapters" then self:navRefresh() end
            elseif to_library then
                showMessage(_("Saved to library."))
                if self:topScreen() == "chapters" then self:navRefresh() end
            else
                self:openComic(path)
            end
        end)
    end)
end

-- Downloads all pages into zip, in order. Several pages are fetched at once,
-- each by its own subprocess (a blocking socket call would freeze the screen
-- otherwise). Returns true, or nil and an error (no error when cancelled).
-- With `run.quiet` there is no dialog: the download waits in the event loop
-- instead, for the chapters fetched while a comic is open.
function ApiKomic:fetchPages(source, pages, zip, status, run)
    local total = #pages
    local quiet = run and run.quiet
    local parallel = math.min(8, math.max(1, tonumber(Settings.get().parallel_downloads) or 3))

    local function progress(n)
        if quiet then return quietPause() end
        return Trapper:info(status .. T(_("Downloading page %1 of %2…\n\nTap to cancel."), math.min(n, total), total))
    end

    -- One page at a time, in this process.
    local function sequential(from)
        for i = from, total do
            if not progress(i) then return nil end
            awakePulse()
            local data, err = self:fetchImage(source, pages[i])
            if not data then return nil, T(_("Page %1 failed: %2"), i, err) end
            zip:add(string.format("%04d.%s", i, imageExt(data) or "jpg"), data)
        end
        return true
    end
    if parallel <= 1 or total <= 1 then return sequential(1) end

    local dir = Paths.tmp()
    local function cleanTmp()
        for name in lfs.dir(dir) do
            if name ~= "." and name ~= ".." then os.remove(dir .. "/" .. name) end
        end
    end
    cleanTmp()

    local workers, count = {}, 0   -- pid -> { i, tmp, tries }
    local ready = {}               -- page number -> true once its file is complete
    local next_start, next_write = 1, 1
    local window = parallel * 3    -- how far ahead of the page being written to fetch
    local last_info = os.time()

    local function tmpName(i) return string.format("%s/%d.img", dir, i) end

    local function startWorker(i, tries)
        local tmp = tmpName(i)
        os.remove(tmp)
        os.remove(tmp .. ".err")
        local ok, pid = pcall(ffiUtil.runInSubProcess, function()
            local data, err = self:fetchImage(source, pages[i])
            if data then
                local f = io.open(tmp .. ".part", "wb")
                if f then
                    f:write(data)
                    f:close()
                    os.rename(tmp .. ".part", tmp)
                    return
                end
                err = "cannot write a temporary file"
            end
            local f = io.open(tmp .. ".err", "wb")
            if f then
                f:write(tostring(err or "?"))
                f:close()
            end
        end)
        if not ok or not pid then return false end
        workers[pid] = { i = i, tmp = tmp, tries = tries }
        count = count + 1
        return true
    end

    local function stopAll()
        if next(workers) then
            for pid in pairs(workers) do pcall(ffiUtil.terminateSubProcess, pid) end
            ffiUtil.usleep(50000)
            for pid in pairs(workers) do pcall(ffiUtil.isSubProcessDone, pid) end
        end
        workers, count = {}, 0
        cleanTmp()
    end

    local function failed(i, err)
        stopAll()
        return nil, T(_("Page %1 failed: %2"), i, err or "?")
    end

    if not progress(1) then return nil end
    while next_write <= total do
        -- Collect finished workers; a page that failed is tried once more.
        local retry = {}
        for pid, w in pairs(workers) do
            if ffiUtil.isSubProcessDone(pid) then
                workers[pid] = nil
                count = count - 1
                if lfs.attributes(w.tmp, "mode") == "file" then
                    ready[w.i] = true
                else
                    local err
                    local f = io.open(w.tmp .. ".err", "rb")
                    if f then
                        err = f:read("*a")
                        f:close()
                    end
                    os.remove(w.tmp .. ".err")
                    if w.tries >= 2 then return failed(w.i, err) end
                    table.insert(retry, w)
                end
            end
        end
        for __, w in ipairs(retry) do
            if not startWorker(w.i, w.tries + 1) then return failed(w.i, _("could not start a download")) end
        end

        -- Write the pages that are ready, in order.
        local wrote = false
        while ready[next_write] do
            local tmp = tmpName(next_write)
            local f = io.open(tmp, "rb")
            local data = f and f:read("*a")
            if f then f:close() end
            os.remove(tmp)
            ready[next_write] = nil
            if not data or #data == 0 then return failed(next_write, _("empty file")) end
            zip:add(string.format("%04d.%s", next_write, imageExt(data) or "jpg"), data)
            next_write = next_write + 1
            wrote = true
        end
        if next_write > total then break end

        -- Keep the workers busy.
        while count < parallel and next_start <= total and next_start < next_write + window do
            if not startWorker(next_start, 1) then
                if count == 0 then
                    -- Cannot start subprocesses here: carry on one page at a time.
                    stopAll()
                    return sequential(next_write)
                end
                break
            end
            next_start = next_start + 1
        end

        if wrote then
            if not progress(next_write) then
                stopAll()
                return nil
            end
            last_info = os.time()
        else
            -- A quiet download waits in the event loop instead of sleeping,
            -- so the pages under the reader stay responsive.
            if quiet then quietPause() else ffiUtil.usleep(40000) end
            -- Now and then let a tap through, to cancel.
            if os.time() - last_info >= 2 then
                last_info = os.time()
                if not progress(next_write) then
                    stopAll()
                    return nil
                end
            end
        end
        awakePulse()
    end
    stopAll()
    return true
end

-- Downloads one chapter into dir as a CBZ; must run inside Trapper:wrap.
-- `status` is shown above the progress. Returns the file's path, or nil and
-- an error message (no message when the user cancelled). Keeps the device awake.
-- `run` (optional) is shared by the chapters of one download:
--   run.bulk              several chapters: ask about unsupported formats once
--   run.unsupported       the answer so far (nil = not asked yet)
--   run.saved_unsupported set to the format names when such a chapter was saved
--   run.quiet             no dialog at all: for the chapters downloaded while
--                         a comic is open (see prefetch), where nothing may
--                         cover the page and nothing can be answered
function ApiKomic:fetchChapter(source, item, chapter, dir, status, run)
    return whileAwake(function() return self:fetchChapterNow(source, item, chapter, dir, status, run) end)
end

function ApiKomic:fetchChapterNow(source, item, chapter, dir, status, run)
    run = run or {}
    if run.quiet then
        quietPause()
    elseif not Trapper:info(status .. _("Fetching page list…")) then
        return nil
    end
    local ok, pages, err = pcall(source.getPages, source, chapter, sourceOpts())
    if not ok then pages, err = nil, tostring(pages) end
    if not pages or #pages == 0 then return nil, err or _("No pages found.") end

    -- Pages KOReader can't display: download them only if the user agrees.
    local names, count = unsupportedFormats(pages)
    local formats
    if #names > 0 then
        formats = table.concat(names, "/")
        local allow = chapter.allow_unsupported or run.unsupported
        if allow == nil then
            if run.quiet then
                -- Nobody is there to answer a question during reading: skip
                -- this chapter rather than put a dialog over the page.
                allow = false
            else
                local text = formatWarning(source, chapter.title, names, count, #pages)
                if run.bulk then text = text .. "\n\n" .. _("Your answer applies to the rest of this download.") end
                allow = Trapper:confirm(text, run.bulk and _("Skip") or _("Cancel"), _("Download anyway"))
                if run.bulk then run.unsupported = allow end
            end
        end
        if not allow then
            -- In a bulk download a skipped chapter is reported, not a cancel.
            if run.bulk then return nil, T(_("skipped (%1 images)"), formats) end
            return nil
        end
        for __, page in ipairs(pages) do page.allow_unsupported = true end
    end

    local settings = Settings.get()
    local latin_names = (settings.file_names or "latin") == "latin"
    local title = Names.title(chapter.file_title or chapter.title or item.title,
        latin_names, latin_names and 80 or 180)
    local final = dir .. "/" .. Comics.fileName(source.id, chapter.id, item.adult or source.adult, title)
    local part = final .. ".part"
    local zip, zerr = ZipWriter.open(part)
    if not zip then
        -- Some file systems refuse Cyrillic (or other non-ASCII) names with
        -- "Invalid argument"; try the same name in Latin letters once.
        local latin = Names.title(chapter.file_title or chapter.title or item.title, true, 80)
        if latin ~= title then
            final = dir .. "/" .. Comics.fileName(source.id, chapter.id, item.adult or source.adult, latin)
            part = final .. ".part"
            zip, zerr = ZipWriter.open(part)
        end
    end
    if not zip then
        logger.warn("APIKOmic: cannot write", part, zerr)
        return nil, T(_("Cannot write file: %1"), zerr)
    end

    local complete, derr = self:fetchPages(source, pages, zip, status, run)
    if not complete then
        zip:abort()
        os.remove(part)
        return nil, derr
    end
    zip:close()
    local renamed, rerr = os.rename(part, final)
    if not renamed then
        -- The file is complete but cannot take its final name (the file system
        -- refused it, or something else holds it). Say so instead of handing
        -- back a path that doesn't exist.
        logger.warn("APIKOmic: cannot rename", part, final, rerr)
        os.remove(part)
        return nil, T(_("Cannot write file: %1"), tostring(rerr))
    end
    -- Remember which title this chapter belongs to (the library groups by it).
    pcall(Store.setChapterMeta, Comics.key(source.id, chapter.id), item.title, chapter.number, item)
    -- Only now, when the chapter really is on disk, is the format worth
    -- reporting in the summary.
    if formats then run.saved_unsupported = formats end
    return final
end

-- Saves one chapter to the library: "skipped" (already there), "saved", or
-- nil and an error (no error when the user cancelled). Moves it out of
-- History if it is there. Must run inside Trapper:wrap.
function ApiKomic:saveChapter(source, item, chapter, status, run)
    local key = Comics.key(source.id, chapter.id)
    local library_dir, history_dir = Paths.library(source.id), Paths.history(source.id)
    run = run or {}
    -- A whole-title download asks about every chapter. Scanning the two
    -- folders once and keeping the answer up to date costs two passes for the
    -- whole title instead of two per chapter.
    run.library_index = run.library_index or Comics.index(library_dir)
    run.history_index = run.history_index or Comics.index(history_dir)
    if run.library_index[key] then return "skipped" end
    local in_history = run.history_index[key]
    if in_history then
        local moved = Comics.move(in_history, library_dir)
        if moved then
            run.history_index[key] = nil
            run.library_index[key] = moved
            return "saved"
        end
    end
    local path, err = self:fetchChapter(source, item, chapter, library_dir, status, run)
    if path then
        run.library_index[key] = path
        return "saved"
    end
    return nil, err
end

-- Bulk downloads ---------------------------------------------------------------------

function ApiKomic:askRange(source, item, chapters)
    local ordered = readingOrder(chapters)
    local low, high
    for __, c in ipairs(ordered) do
        if c.number then
            low = math.min(low or c.number, c.number)
            high = math.max(high or c.number, c.number)
        end
    end
    local description = low
        and T(_("Chapter numbers to save to the library, e.g. %1-%2."), low, high)
        or T(_("Chapters to save to the library, counted from the first (1-%1)."), #ordered)
    local dialog
    dialog = InputDialog:new{
        title = _("Download a range"),
        description = description,
        input = "",
        input_hint = low and (low .. "-" .. high) or ("1-" .. #ordered),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Download"), is_enter_default = true, callback = function()
                local text = dialog:getInputText()
                local from, to = text:match("^%s*([%d%.]+)%s*%-%s*([%d%.]+)%s*$")
                if not from then
                    from = text:match("^%s*([%d%.]+)%s*$")
                    to = from
                end
                from, to = tonumber(from), tonumber(to)
                if not from or not to then return showMessage(_("Type a range like 1-20.")) end
                if from > to then from, to = to, from end
                UIManager:close(dialog)
                local selected = chapterRange(ordered, from, to)
                if #selected == 0 then return showMessage(_("No chapters in that range.")) end
                self:confirmBulk(source, item, selected)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ApiKomic:confirmBulk(source, item, chapters)
    local have = Comics.index(Paths.library(source.id))
    local todo = 0
    for __, c in ipairs(chapters) do
        if not have[Comics.key(source.id, c.id)] then todo = todo + 1 end
    end
    if todo == 0 then return showMessage(_("Those chapters are already in the library.")) end
    UIManager:show(ConfirmBox:new{
        text = T(_("Save %1 chapters of %2 to the library?\n\nThis can take a while and use a lot of space. Keep the device awake and on Wi-Fi; you can cancel at any time."),
            todo, item.title),
        ok_text = _("Download"),
        ok_callback = function() self:downloadChapters(source, item, chapters) end,
    })
end

-- Saves chapters to the library one after another, skipping those already
-- there and moving those already in History.
function ApiKomic:downloadChapters(source, item, chapters)
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            local saved, skipped, failed, cancelled = 0, 0, {}, false
            local run = { bulk = true }
            awakeStart()
            local run_ok, run_err = pcall(function()
                for n, chapter in ipairs(chapters) do
                    local status = T(_("Chapter %1 of %2: %3\n"), n, #chapters, chapter.title)
                    local result, err = self:saveChapter(source, item, chapter, status, run)
                    if result == "saved" then
                        saved = saved + 1
                    elseif result == "skipped" then
                        skipped = skipped + 1
                    elseif err then
                        logger.warn("APIKOmic: chapter failed", chapter.id, err)
                        table.insert(failed, chapter.title .. ": " .. err)
                    else
                        cancelled = true
                        break
                    end
                end
            end)
            awakeStop()
            if not run_ok then
                logger.err("APIKOmic:", run_err)
                table.insert(failed, tostring(run_err))
            end
            Trapper:clear()
            local lines = { cancelled and _("Download cancelled.") or _("Download finished.") }
            table.insert(lines, T(_("Saved to library: %1"), saved))
            if skipped > 0 then table.insert(lines, T(_("Already there: %1"), skipped)) end
            if run.saved_unsupported then
                table.insert(lines, T(_("Some saved chapters have %1 images, which KOReader can't display."), run.saved_unsupported))
            end
            if #failed > 0 then
                table.insert(lines, T(_("Failed: %1"), #failed))
                for i = 1, math.min(3, #failed) do table.insert(lines, "• " .. failed[i]) end
            end
            showMessage(table.concat(lines, "\n"))
            if self:topScreen() == "chapters" then self:navRefresh() end
        end)
    end)
end

-- The manual version of the prefetch: the chapters after the newest one on the
-- device, downloaded into the folder that chapter is in, with the usual
-- progress dialog. For a trip, or when the automatic download is turned off.
function ApiKomic:downloadAhead(source, item, chapters)
    local title = localTitle(source, item)
    local newest = title and newestNumber(title.comics)
    if not newest then return showMessage(_("Download a chapter first: there is nothing to go on from.")) end
    local have = Comics.index(Paths.history(source.id))
    for key, path in pairs(Comics.index(Paths.library(source.id))) do have[key] = path end
    local count = math.max(1, tonumber(Settings.get().prefetch) or 0)
    local ahead = Library.ahead(source.id, chapters, newest, have, count)
    if #ahead == 0 then return showMessage(_("The next chapters are already on the device.")) end
    -- Where the newest chapter lives: that is the folder being read from, and
    -- the next chapter has to land next to it.
    local dir = (title.comics[#title.comics].path:match("^(.*)/[^/]+$")) or Paths.history(source.id)
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            local got, failed = 0, 0
            -- One run table for the whole download: the question about
            -- unsupported images is asked once, not for every chapter.
            local run = { bulk = true }
            awakeStart()
            local ok, err = pcall(function()
                for n, chapter in ipairs(ahead) do
                    local status = T(_("Chapter %1 of %2: %3\n"), n, #ahead, chapter.title)
                    if self:fetchChapter(source, item, chapter, dir, status, run) then
                        got = got + 1
                    else
                        failed = failed + 1
                    end
                end
            end)
            awakeStop()
            Trapper:clear()
            if not ok then
                logger.err("APIKOmic: download ahead failed:", err)
                return showMessage(tostring(err))
            end
            if self:topScreen() == "chapters" then self:navRefresh() end
            if failed == 0 then
                showMessage(T(_("%1 chapters ready: the end of this one needs no network."), got))
            else
                showMessage(T(_("Downloaded: %1. Failed: %2."), got, failed))
            end
        end)
    end)
end

-- Download queue --------------------------------------------------------------------
-- Titles (every chapter) or single chapters waiting to be saved to the library.
-- They are kept across restarts and downloaded one after another on request.

function ApiKomic:queueCount()
    return #visible(Store.queue())
end

-- Button for the top of a grid/cover view, or nil when there is no queue.
function ApiKomic:queueBanner(entry)
    if entry.screen == "queue" then return nil end
    local n = self:queueCount()
    if n == 0 then return nil end
    return {
        text = T(_("Download queue: %1 — tap to open"), n),
        callback = function() self:navPush{ screen = "queue" } end,
    }
end

-- First row for a list view, or nil when there is no queue.
function ApiKomic:queueMenuItem(entry)
    if entry.screen == "queue" then return nil end
    local n = self:queueCount()
    if n == 0 then return nil end
    return {
        text = T(_("Download queue (%1)"), n),
        mandatory = _("open"),
        callback = function() self:navPush{ screen = "queue" } end,
    }
end

-- The queue changed: update what is on screen.
function ApiKomic:queueChanged()
    local top = self:topScreen()
    if not top then return end
    local view = self.view
    if top ~= "queue" and view and view.setBanner then
        view:setBanner(self:queueBanner({ screen = top }))
    else
        self:navRefresh()
    end
end

-- chapter: nil for the whole title, or a chapter.
-- A single chapter's page list is checked first, to warn about image formats
-- KOReader can't display (a whole title is checked when the queue runs).
function ApiKomic:enqueue(source, item, chapter)
    if Store.isQueued(source.id, item.id, chapter and chapter.id) then
        return showMessage(_("Already in the download queue."))
    end
    local function add(allow_unsupported)
        local entry = Store.addToQueue(source.id, item, chapter and {
            id = chapter.id,
            title = chapter.title,
            allow_unsupported = allow_unsupported,
        })
        if not entry then return showMessage(_("Already in the download queue.")) end
        UIManager:show(InfoMessage:new{
            text = T(_("Added to the download queue (%1)."), self:queueCount()),
            timeout = 2,
        })
        self:queueChanged()
    end
    if not chapter or not NetworkMgr:isOnline() then return add() end
    local pages = busy(_("Checking pages…"), function() return source:getPages(chapter, sourceOpts()) end)
    if type(pages) ~= "table" or #pages == 0 then return add() end -- checked again when it runs
    local names, count = unsupportedFormats(pages)
    if #names == 0 then return add() end
    UIManager:show(ConfirmBox:new{
        text = formatWarning(source, chapter.title, names, count, #pages),
        ok_text = _("Add anyway"),
        ok_callback = function() add(true) end,
    })
end

function ApiKomic:showQueue(entry)
    local entries = visible(Store.queue())
    if #entries == 0 then return self:navEmpty(_("The download queue is empty.")) end
    local items = {
        {
            text = _("Start downloading"),
            mandatory = tostring(#entries),
            callback = function() self:runQueue() end,
        },
        {
            text = _("Clear the queue"),
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = _("Remove everything from the download queue?"),
                    ok_text = _("Clear"),
                    ok_callback = function()
                        for __, e in ipairs(entries) do Store.removeFromQueue(e.id) end
                        self:navRefresh()
                    end,
                })
            end,
        },
    }
    for __, e in ipairs(entries) do
        local source = Sources.get(e.source)
        local name = e.chapter_title and (e.item.title .. " – " .. e.chapter_title) or e.item.title
        local function actions() self:queueEntryActions(e, name) end
        table.insert(items, {
            text = name,
            mandatory = e.error and _("failed") or (source and source.name or e.source),
            callback = actions,
            hold_callback = actions,
        })
    end
    self:showMenu(entry, T(_("Download queue (%1)"), #entries), items)
end

function ApiKomic:queueEntryActions(e, name)
    local dialog
    local buttons = {}
    -- A chapter that failed keeps its place in the queue; this clears the note
    -- and starts the queue again from the top.
    if e.error then
        table.insert(buttons, {{ text = _("Retry"), callback = function()
            UIManager:close(dialog)
            Store.setQueueError(e.id, nil)
            self:navRefresh()
            self:runQueue()
        end }})
    end
    table.insert(buttons, {{ text = _("Move to the top"), callback = function()
        UIManager:close(dialog)
        Store.queueToTop(e.id)
        self:navRefresh()
    end }})
    table.insert(buttons, {{ text = _("Remove from the queue"), callback = function()
        UIManager:close(dialog)
        Store.removeFromQueue(e.id)
        self:navRefresh()
    end }})
    dialog = ButtonDialog:new{
        title = e.error and (name .. "\n" .. e.error) or name,
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function ApiKomic:runQueue()
    if queue_running then return showMessage(_("The queue is already downloading.")) end
    if self:queueCount() == 0 then return end
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            queue_running = true
            local ok, result = pcall(whileAwake, function() return self:processQueue() end)
            queue_running = false
            Trapper:clear()
            if not ok then
                logger.err("APIKOmic: queue failed:", result)
                result = tostring(result)
            end
            showMessage(result)
            self:queueChanged()
        end)
    end)
end

-- Downloads the queued titles one after another into the library. A title
-- that finishes leaves the queue; one with failures stays, marked "failed",
-- and is tried again next time. Returns a summary. Inside Trapper:wrap.
function ApiKomic:processQueue()
    local entries = visible(Store.queue())
    local saved, skipped, failed, cancelled = 0, 0, {}, false
    local run = { bulk = true }
    for n, entry in ipairs(entries) do
        local source = Sources.get(entry.source)
        local item = entry.item
        local status = T(_("Queue %1 of %2: %3\n"), n, #entries, item.title)
        Store.setQueueError(entry.id, nil)
        local problem
        if not source then
            problem = _("This source is not installed any more.")
        elseif not Trapper:info(status .. _("Loading chapters…")) then
            cancelled = true
            break
        else
            local ok, chapters, err = pcall(source.getChapters, source, item, sourceOpts())
            if not ok then chapters, err = nil, tostring(chapters) end
            if not chapters then
                problem = err or _("No chapters found.")
            else
                local list = {}
                if entry.chapter_id then
                    for __, c in ipairs(chapters) do
                        if c.id == entry.chapter_id then
                            -- Already warned about its format when it was queued.
                            c.allow_unsupported = entry.allow_unsupported or nil
                            list = { c }
                            break
                        end
                    end
                else
                    list = readingOrder(chapters)
                end
                if #list == 0 then problem = _("No chapters found.") end
                for i, chapter in ipairs(list) do
                    local label = status .. T(_("Chapter %1 of %2: %3\n"), i, #list, chapter.title)
                    local result, cerr = self:saveChapter(source, item, chapter, label, run)
                    if result == "saved" then
                        saved = saved + 1
                    elseif result == "skipped" then
                        skipped = skipped + 1
                    elseif cerr then
                        logger.warn("APIKOmic: queued chapter failed", chapter.id, cerr)
                        problem = problem or (chapter.title .. ": " .. cerr)
                    else
                        cancelled = true
                        break
                    end
                end
            end
        end
        if cancelled then break end
        if problem then
            Store.setQueueError(entry.id, problem)
            table.insert(failed, item.title .. ": " .. problem)
        else
            Store.removeFromQueue(entry.id)
        end
    end
    local lines = { cancelled and _("Queue stopped.") or _("Queue finished.") }
    table.insert(lines, T(_("Saved to library: %1"), saved))
    if skipped > 0 then table.insert(lines, T(_("Already there: %1"), skipped)) end
    if run.saved_unsupported then
        table.insert(lines, T(_("Some saved chapters have %1 images, which KOReader can't display."), run.saved_unsupported))
    end
    if #failed > 0 then
        table.insert(lines, T(_("Failed: %1"), #failed))
        for i = 1, math.min(3, #failed) do table.insert(lines, "• " .. failed[i]) end
    end
    return table.concat(lines, "\n")
end

function ApiKomic:openComic(path)
    -- Remembered for the "Continue reading" tile on the home screen.
    local source_id = Comics.parseName(path:match("([^/]+)$") or "")
    if source_id then pcall(Store.setLastRead, source_id, path) end
    -- Come back to this screen when the comic is closed.
    self:rememberPage()
    return_nav, return_ready = self.nav, false
    self:closeView()
    self.nav = {}
    local ReaderUI = require("apps/reader/readerui")
    ReaderUI:showReader(path)
end

-- Reader hooks ---------------------------------------------------------------------

-- An adult comic of ours opened while adult content is hidden (e.g. through the
-- file browser with hidden files shown): close it, and reopen it after the PIN.
function ApiKomic:guardDocument(file)
    if adultAllowed() or not isAdultFile(file) then return false end
    UIManager:nextTick(function()
        self.ui:onClose()
        if Settings.get().pin_hash then
            self:checkPin(_("Enter PIN to open adult content"), function()
                adult_unlocked = true
                require("apps/reader/readerui"):showReader(file)
            end)
        else
            showMessage(_("This comic is hidden by APIKOmicReader's parental controls."))
        end
    end)
    return true
end

function ApiKomic:onReaderReady()
    local file = self.ui.document and self.ui.document.file
    if not Paths.isOurs(file) then
        -- Reading something else now: don't jump back into the plugin later.
        return_nav, return_ready = nil, false
        return
    end
    if self:guardDocument(file) then return end
    UIManager:nextTick(function() Comics.forget(file) end)
    self:setupPanelsPlus()
    self:hookEndOfChapter()
    opening_next = false
    -- Whatever was being fetched belonged to the previous chapter.
    prefetch_cancel = true
    prefetch_wanted = nil
    -- Downloading the next chapters starts a few seconds in, so that opening
    -- the comic is never held up by it.
    if (tonumber(Settings.get().prefetch) or 0) > 0 then self:schedulePrefetch(file) end
end

function ApiKomic:onCloseDocument()
    local file = self.ui.document and self.ui.document.file
    if Paths.isOurs(file) then
        -- Stop downloading chapters for a comic that is no longer open.
        prefetch_cancel = true
        prefetch_wanted = nil
        Comics.forget(file)
        if return_nav then return_ready = true end
    end
end

-- The next chapter of the same title, as a path, or nil when it isn't on the
-- device. Only the folder the file is in is searched: History and the Library
-- each keep their own chapters, and that is where the next one lives.
function ApiKomic:nextChapter(file)
    local dir = file:match("^(.*)/[^/]+$")
    local source_id = Comics.parseName(file:match("([^/]+)$") or "")
    if not dir or not source_id then return nil end
    for __, group in ipairs(Library.groups(source_id, Comics.list(dir))) do
        for i, comic in ipairs(group.comics) do
            if comic.path == file then
                local following = group.comics[i + 1]
                return following and following.path or nil
            end
        end
    end
end

-- Opens the next chapter, or offers it, depending on the setting.
function ApiKomic:openNextChapter(path, mode)
    local function open()
        opening_next = false
        require("apps/reader/readerui"):showReader(path)
    end
    if mode == "auto" then
        -- A second "next page" while the switch is happening would open it twice.
        if opening_next then return end
        opening_next = true
        UIManager:nextTick(open)
    else
        local _, _, _, title = Comics.parseName(path:match("([^/]+)$") or "")
        UIManager:show(ConfirmBox:new{
            text = T(_("Next chapter: %1"), title or path),
            ok_text = _("Open"),
            ok_callback = open,
        })
    end
end

-- The next chapter is usually not on the device yet: reading a title means
-- downloading its chapters one by one. Asks the source for the chapter after
-- this one and downloads it into History, then opens it.
-- Returns true when it took over (the answer arrives later), false to let
-- KOReader show its own end-of-document dialog.
function ApiKomic:fetchNextChapter(file, mode)
    if not NetworkMgr:isOnline() then return false end
    local source_id, id = Comics.parseName(file:match("([^/]+)$") or "")
    if not source_id then return false end
    local source = Sources.get(source_id)
    local meta = Store.chapterMeta(Comics.key(source_id, id))
    if not source or not meta or not meta.item_id or not meta.number then return false end

    local item = { id = meta.item_id, title = meta.series or "",
        adult = meta.adult or source.adult or false }
    -- The next chapter belongs where the current one is: History stays a cache
    -- that is trimmed automatically, the Library is never cleaned up.
    local dir = file:match("^(.*)/[^/]+$") or Paths.history(source.id)
    local plugin = self
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            local ok, path, err = pcall(whileAwake, function()
                if not Trapper:info(_("Looking for the next chapter…")) then return nil end
                local chapters, cerr = source:getChapters(item, sourceOpts())
                if not chapters then return nil, cerr or _("No chapters found.") end
                local following
                for __, c in ipairs(chapters) do
                    if c.number and c.number > meta.number then
                        if not following or c.number < following.number then following = c end
                    end
                end
                if not following then return nil end  -- this was the last chapter
                if mode == "ask" then
                    local answer = Trapper:confirm(
                        T(_("Next chapter: %1"), following.title), _("Cancel"), _("Download"))
                    if not answer then return nil end
                end
                if dir == Paths.history(source.id) then
                    Comics.prune(source.id, math.max(1, tonumber(Settings.get().cache_keep) or 10))
                end
                local status = T(_("Downloading %1…\n"), following.title)
                return plugin:fetchChapter(source, item, following, dir, status, {})
            end)
            Trapper:clear()
            if not ok then
                logger.err("APIKOmic: next chapter failed:", path)
                showMessage(tostring(path))
            elseif path then
                plugin:openNextChapter(path, "auto")
            elseif err then
                showMessage(err)
            end
        end)
    end)
    return true
end

-- Starts the download of the next chapters once the comic has settled: right
-- after it opens the reader is still busy with the first pages.
function ApiKomic:schedulePrefetch(file, delay, attempt)
    local plugin = self
    UIManager:scheduleIn(delay or 6, function()
        -- Still the same comic on the screen?
        if plugin.ui and plugin.ui.document and plugin.ui.document.file == file then
            plugin:prefetch(file, attempt)
        end
    end)
end

-- Downloads the next chapters while the current one is being read, so that
-- the end of a chapter finds them already on the device: no Wi-Fi, no waiting.
-- It runs without a dialog (quietPause keeps the interface alive under it) and
-- stops as soon as the comic is closed or suspended, or when the reader wants
-- the next chapter right now.
function ApiKomic:prefetch(file, attempt)
    local count = tonumber(Settings.get().prefetch) or 0
    if count <= 0 or queue_running then return end
    if prefetching then
        -- The chapters of the previous one are still coming in (that happens
        -- when the reader moves on quickly). Try again in a while instead of
        -- dropping this chapter altogether.
        if (attempt or 0) < 3 then self:schedulePrefetch(file, 10, (attempt or 0) + 1) end
        return
    end
    if not NetworkMgr:isOnline() then return end
    local source_id, id = Comics.parseName(file:match("([^/]+)$") or "")
    if not source_id then return end
    local source = Sources.get(source_id)
    local meta = Store.chapterMeta(Comics.key(source_id, id))
    if not source or not meta or not meta.item_id or not meta.number then return end
    local dir = file:match("^(.*)/[^/]+$")
    if not dir then return end

    local item = { id = meta.item_id, title = meta.series or "",
        adult = meta.adult or source.adult or false }
    local key = Comics.key(source.id, item.id)
    local plugin = self
    prefetching, prefetch_cancel = true, false
    Trapper:wrap(function()
        -- The download yields at every page, so this hold lasts until the
        -- whole thing is done: no standby in the middle of a chapter.
        awakeStart()
        local ok, done = pcall(function()
            local chapters = cachedChapters(key)
            if not chapters then
                chapters = source:getChapters(item, sourceOpts())
                if chapters then rememberChapters(key, chapters) end
            end
            if not chapters or prefetch_cancel then return 0 end
            -- The folder the open file is in: History stays History, the
            -- library stays the library.
            local ahead = Library.ahead(source.id, chapters, meta.number, Comics.index(dir), count)
            local got = 0
            for __, chapter in ipairs(ahead) do
                if prefetch_cancel then break end
                -- The status text is unused in quiet mode; nothing is shown.
                if plugin:fetchChapter(source, item, chapter, dir, "", { quiet = true }) then
                    got = got + 1
                end
            end
            return got
        end)
        awakeStop()
        prefetching = false
        if not ok then
            logger.warn("APIKOmic: prefetch failed:", done)
            done = 0
        end
        if done > 0 and not prefetch_cancel then
            -- A notification, not a dialog: it goes away by itself and does
            -- not need a tap in the middle of a page.
            pcall(function()
                local Notification = require("ui/widget/notification")
                UIManager:show(Notification:new{
                    text = T(_("%1 chapters ready to read next."), done),
                })
            end)
        end
        -- The reader reached the end of the chapter while this was running and
        -- is waiting for exactly the file that was being downloaded.
        local wanted = prefetch_wanted
        prefetch_wanted = nil
        if wanted and wanted.file == file then
            local next_path = plugin:nextChapter(file)
            if next_path then
                plugin:openNextChapter(next_path, wanted.mode or "auto")
            elseif not plugin:fetchNextChapter(file, wanted.mode or "auto") then
                showMessage(_("End of the chapter. There is no next chapter on the device."))
            end
        end
    end)
end

-- End of a chapter: go on to the next one instead of showing KOReader's own
-- end-of-document dialog, which picks files by name and would land on a
-- random chapter of the folder. Returns false to let KOReader do its thing.
function ApiKomic:atEndOfChapter()
    local file = self.ui.document and self.ui.document.file
    if not file or not Paths.isOurs(file) then return false end
    local mode = Settings.get().next_chapter or "auto"
    if mode == "off" then return false end
    local path = self:nextChapter(file)
    if path then
        self:openNextChapter(path, mode)
        return true
    end
    if prefetching then
        -- That very chapter is being downloaded right now: wait for it rather
        -- than start a second download of the same file, which would write
        -- over its own temporary file.
        prefetch_wanted = { file = file, mode = mode }
        showMessage(_("Getting the next chapter ready…"))
        return true
    end
    if self:fetchNextChapter(file, mode) then return true end
    -- Nothing more on the device and nothing to download (no Wi-Fi, or this
    -- was the last chapter): say so, instead of KOReader's end-of-document
    -- dialog, which offers to open some other file from the folder.
    showMessage(_("End of the chapter. There is no next chapter on the device."))
    return true
end

-- KOReader's ReaderStatus:onEndOfBook() shows "You've reached the end of the
-- document" and is registered before plugins, so it runs first and would put
-- its dialog on top of the next chapter. Replacing that one method for this
-- reader instance is the only place to step in before it.
function ApiKomic:hookEndOfChapter()
    local status = self.ui.status
    if not status or status.apikomic_hooked then return end
    if type(status.onEndOfBook) ~= "function" then return end
    status.apikomic_hooked = true
    local original = status.onEndOfBook
    local plugin = self
    status.onEndOfBook = function(status_self, ...)
        if plugin:atEndOfChapter() then return true end
        return original(status_self, ...)
    end
end

-- New chapters -------------------------------------------------------------------

-- Asks the source, for every title in the library, whether chapters appeared
-- after the newest one on the device. Returns a list of
-- { name, item, chapters } or nil and a message. Must run inside Trapper:wrap
-- when called from a screen; it wraps itself here so callers stay simple.
function ApiKomic:checkNewChapters(source)
    local groups = Library.groups(source.id, visible(Comics.list(Paths.library(source.id))))
    if #groups == 0 then return nil, _("The library is empty. Use \"Save to library\", or long-press a comic in History.") end

    -- Only titles whose newest chapter remembers its address on the site can
    -- be looked up again.
    local plan = {}
    for __, g in ipairs(groups) do
        local newest = g.comics[#g.comics]
        local meta = newest and Store.chapterMeta(Comics.key(source.id, newest.id))
        if meta and meta.item_id and meta.number then
            table.insert(plan, { group = g, meta = meta })
        end
    end
    if #plan == 0 then
        return nil, _("Chapters downloaded before this version don't remember their title on the site, so there is nothing to check. Download a chapter again to make it work.")
    end

    local results = {}
    Trapper:wrap(function()
        for i, p in ipairs(plan) do
            local status = T(_("Checking %1 of %2: %3"), i, #plan, p.group.name)
            if not Trapper:info(status) then break end
            local item = { id = p.meta.item_id, title = p.group.name, adult = p.meta.adult or false }
            local ok, chapters = pcall(source.getChapters, source, item, sourceOpts())
            if ok and chapters then
                local newer = Library.newerThan(chapters, p.meta.number)
                if #newer > 0 then
                    table.insert(results, { name = p.group.name, item = item, chapters = newer })
                end
            end
        end
        Trapper:clear()
    end)
    return results
end

function ApiKomic:showNewChapters(entry)
    local source = entry.source
    if not entry.results then
        local results, err = self:checkNewChapters(source)
        if not results then return self:navEmpty(err) end
        if #results == 0 then return self:navEmpty(_("No new chapters.")) end
        entry.results = results
    end

    local items = {}
    for __, r in ipairs(entry.results) do
        table.insert(items, {
            text = r.name .. "\n" .. T(_("%1 new chapters"), #r.chapters),
            callback = function()
                local added = 0
                for __, c in ipairs(r.chapters) do
                    if Store.addToQueue(source.id, r.item, c) then added = added + 1 end
                end
                if added == 0 then return showMessage(_("Already in the download queue.")) end
                showMessage(T(_("Added to the download queue (%1)."), added))
                self:queueChanged()
            end,
        })
    end
    self:showMenu(entry, _("New chapters"), items)
end

function ApiKomic:onSuspend()
    -- The reader is going to sleep: stop fetching chapters in the background.
    prefetch_cancel = true
    if Settings.get().pin_hash and adult_unlocked then
        adult_unlocked = false
        -- Don't leave adult content on screen.
        self:closeView()
        self.nav = {}
        return_nav, return_ready = nil, false
    end
end

-- Panels+ (github.com/KristanLaimon/PanelsPlus): switch it on in the
-- configured mode when one of our comics opens.
function ApiKomic:setupPanelsPlus()
    local mode = Settings.get().panels_mode
    if mode ~= "manga" and mode ~= "comic" then return end
    -- Panels+ loads its per-document settings in its own onReaderReady; act
    -- after that so they don't override ours.
    UIManager:nextTick(function()
        local panels = self.ui.panelsplus
        if not panels then
            logger.info("APIKOmic: Panels+ not installed")
            return
        end
        if panels.isEnabled and panels.setEnabled and not panels:isEnabled() then
            panels:setEnabled(true)
        end
        if panels.setMode then panels:setMode(mode) end
        logger.info("APIKOmic: Panels+ set to", mode)
    end)
end

-- Sites the user adds ----------------------------------------------------------------

function ApiKomic:addSite()
    self:editText(_("Add a site"),
        _("Paste the site's address (for example https://example.org). The plugin checks whether the site runs on Madara — the theme most online manga sites use — and saves it if it does."),
        "", function(value)
            if value == "" then return end
            local cfg, err = busy(_("Checking the site…"), function()
                return Sites.add(value)
            end)
            if not cfg then
                -- Sites that hide their theme, or answer the check with an
                -- error, can still be added by hand: the user may know better.
                UIManager:show(ConfirmBox:new{
                    text = T(_("%1\n\nSave the address anyway? The plugin will try to read it as a Madara site; if it isn't one, nothing will load."),
                        err or _("The site could not be checked.")),
                    ok_text = _("Save anyway"),
                    ok_callback = function()
                        local raw, werr = Sites.addRaw(value)
                        if not raw then return showMessage(werr) end
                        self:siteAdded(raw)
                    end,
                })
                return
            end
            self:siteAdded(cfg)
        end)
end

-- Common tail of both ways of adding a site.
function ApiKomic:siteAdded(cfg)
    local source = Sites.source(cfg)
    if not source then
        showMessage(_("The site was saved, but the plugin cannot read it yet."))
        return
    end
    if not Sources.add(source) then
        showMessage(_("A site with this address is already in the list."))
        return
    end
    Settings.get().active_source = source.id
    Settings.save()
    self.nav = { { screen = "home" } }
    self:navShow()
    showMessage(T(_("Site added: %1"), source.name))
end

function ApiKomic:showMySites(entry)
    local items = {}
    for __, cfg in ipairs(Sites.list()) do
        local installed = Sources.get(cfg.id)
        table.insert(items, {
            text = cfg.name .. (installed and "" or "  (" .. _("needs a restart") .. ")"),
            mandatory = cfg.base,
            callback = function()
                if not installed then
                    showMessage(_("Restart KOReader to use this site."))
                    return
                end
                Settings.get().active_source = cfg.id
                Settings.save()
                self.nav = { { screen = "home" } }
                self:navShow()
            end,
            hold_callback = function()
                UIManager:show(ConfirmBox:new{
                    text = T(_("Delete the site \"%1\"? Downloaded comics stay on the device."), cfg.name),
                    ok_text = _("Delete"),
                    ok_callback = function()
                        Sites.remove(cfg.id)
                        Sources.remove(cfg.id)
                        self:navRefresh()
                    end,
                })
            end,
        })
    end
    table.insert(items, {
        text = _("Add a site…"),
        callback = function() self:addSite() end,
    })
    self:showMenu(entry, _("My sites"), items)
end

-- Settings -----------------------------------------------------------------------

function ApiKomic:pickChoice(title, choices, current, on_pick)
    local dialog
    local rows = {}
    for __, c in ipairs(choices) do
        table.insert(rows, {{
            text = (c.id == current and "✓ " or "") .. c.text,
            callback = function()
                UIManager:close(dialog)
                on_pick(c.id)
            end,
        }})
    end
    dialog = ButtonDialog:new{ title = title, buttons = rows }
    UIManager:show(dialog)
end

function ApiKomic:editText(title, description, value, on_save)
    local dialog
    dialog = InputDialog:new{
        title = title,
        description = description,
        input = value or "",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local v = trimInput(dialog:getInputText())
                UIManager:close(dialog)
                on_save(v)
                Settings.save()
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ApiKomic:testConnection(source)
    NetworkMgr:runWhenOnline(function()
        local items, err = busy(T(_("Contacting %1…"), source.domain), function()
            return source:search("", 1, nil, sourceOpts())
        end)
        if items then
            showMessage(T(_("%1: OK, received %2 results."), source.name, #items))
        else
            showMessage(err)
        end
    end)
end

-- Page turns are KOReader's work, not ours: it renders each page with MuPDF and
-- keeps rendered pages in a cache whose size comes from free memory. Two of
-- KOReader's own constants (defaults.lua) decide how many pages are kept and
-- how far ahead it pre-renders; they are read once at start-up, hence the
-- restart. Written through KOReader's own settings object, which backs the file
-- up, so other customised defaults survive.
function ApiKomic:applyPageSpeed(mode)
    if not G_defaults or not G_defaults.saveSetting then
        return nil, _("KOReader's settings are not available.")
    end
    local ok, err = pcall(function()
        if mode == "fast" then
            G_defaults:saveSetting("DHINTCOUNT", 2)
            G_defaults:saveSetting("DGLOBAL_CACHE_SIZE_MINIMUM", 32 * 1024 * 1024)
        else
            -- KOReader's own values: 1 page ahead, 16 MB of cache.
            G_defaults:saveSetting("DHINTCOUNT", 1)
            G_defaults:saveSetting("DGLOBAL_CACHE_SIZE_MINIMUM", 16 * 1024 * 1024)
        end
        G_defaults:flush()
    end)
    if not ok then
        return nil, T(_("Could not change KOReader's settings: %1"), tostring(err))
    end
    return true
end

-- A full screen refresh on almost every page is the other thing that makes
-- turns look slow, and it is a KOReader setting. Say where it lives.
function ApiKomic:pageSpeedHint()
    local ok, day = pcall(function() return (UIManager:getRefreshRate()) end)
    if ok and type(day) == "number" and day <= 2 then
        return _("KOReader redraws the whole screen almost every page: Reader menu → Screen → Full refresh rate.")
    end
end

function ApiKomic:showSettings(entry)
    local s = Settings.get()
    local source = activeSource()
    local items = {
        {
            text = T(_("Interface size: %1"), choiceText(UI.choices(), UI.current())),
            callback = function()
                self:pickChoice(_("Interface size"), UI.choices(), UI.current(), function(id)
                    s.ui_scale = id
                    Settings.save()
                    self:navRefresh()
                end)
            end,
        },
        {
            text = T(_("Plugin language: %1"), choiceText(PLUGIN_LANGUAGES, s.plugin_language or "auto")),
            callback = function()
                self:pickChoice(_("Plugin language"), PLUGIN_LANGUAGES, s.plugin_language or "auto", function(id)
                    s.plugin_language = id
                    Settings.save()
                    I18n.reset()
                    self:navRefresh()
                    showMessage(_("Restart KOReader to translate every screen."))
                end)
            end,
        },
        {
            text = T(_("File names: %1"), choiceText(FILE_NAMES, s.file_names or "latin")),
            callback = function()
                self:pickChoice(_("File names"), FILE_NAMES, s.file_names or "latin", function(id)
                    s.file_names = id
                    Settings.save()
                    self:navRefresh()
                end)
            end,
        },
        {
            text = _("Add a site…"),
            callback = function() self:addSite() end,
        },
        {
            text = _("My sites"),
            callback = function() self:navPush{ screen = "mysites" } end,
        },
        {
            text = T(_("View: %1"), choiceText(VIEW_MODES, s.view_mode)),
            callback = function()
                self:pickChoice(_("View"), VIEW_MODES, s.view_mode, function(id)
                    s.view_mode = id
                    Settings.save()
                    self:navRefresh()
                end)
            end,
        },
        {
            text = T(_("Chapter language: %1"), s.language),
            callback = function()
                self:editText(_("Chapter language"),
                    _("Language code for chapters and search results on sources with translations (MangaDex), e.g. en, es, fr, pt-br, ja."),
                    s.language, function(v)
                        if v ~= "" then s.language = v:lower() end
                        self:navRefresh()
                    end)
            end,
        },
        {
            text = s.data_saver and _("Page images: data saver (smaller)") or _("Page images: original quality"),
            callback = function()
                s.data_saver = not s.data_saver
                Settings.save()
                self:navRefresh()
            end,
        },
        {
            text = T(_("Parallel page downloads: %1"), tostring(s.parallel_downloads)),
            callback = function()
                self:pickChoice(_("Pages downloaded at the same time"), PARALLEL_CHOICES,
                    s.parallel_downloads, function(id)
                        s.parallel_downloads = id
                        Settings.save()
                        self:navRefresh()
                    end)
            end,
        },
        {
            text = T(_("Panels+: %1"), choiceText(PANELS_MODES, s.panels_mode)),
            callback = function()
                self:pickChoice(_("When a comic opens, set Panels+ to"), PANELS_MODES, s.panels_mode, function(id)
                    s.panels_mode = id
                    Settings.save()
                    self:navRefresh()
                end)
            end,
        },
        {
            text = T(_("Next chapter: %1"), choiceText(NEXT_CHAPTER_MODES, s.next_chapter)),
            callback = function()
                self:pickChoice(_("At the end of a chapter"), NEXT_CHAPTER_MODES, s.next_chapter, function(id)
                    s.next_chapter = id
                    Settings.save()
                    self:navRefresh()
                end)
            end,
        },
        {
            text = T(_("Download ahead while reading: %1"),
                choiceText(PREFETCH_MODES, tonumber(s.prefetch) or 0)),
            mandatory = _("ready at the end of a chapter, no Wi-Fi needed"),
            callback = function()
                self:pickChoice(_("How many chapters to download while reading"),
                    PREFETCH_MODES, tonumber(s.prefetch) or 0, function(id)
                        s.prefetch = id
                        Settings.save()
                        self:navRefresh()
                    end)
            end,
        },
        {
            text = T(_("Tapping a title: %1"),
                choiceText(QUICK_OPEN_MODES, s.quick_open ~= false and "read" or "list")),
            callback = function()
                local current = s.quick_open ~= false and "read" or "list"
                self:pickChoice(_("When a title already has chapters on the device"),
                    QUICK_OPEN_MODES, current, function(id)
                        s.quick_open = id == "read"
                        Settings.save()
                        self:navRefresh()
                    end)
            end,
        },
        {
            text = T(_("Page turns: %1"), choiceText(PAGE_SPEED_MODES, s.page_speed or "normal")),
            mandatory = self:pageSpeedHint(),
            callback = function()
                self:pickChoice(_("How many pages KOReader keeps ready"),
                    PAGE_SPEED_MODES, s.page_speed or "normal", function(id)
                        local ok, err = self:applyPageSpeed(id)
                        if not ok then return showMessage(err) end
                        s.page_speed = id
                        Settings.save()
                        self:navRefresh()
                        showMessage(_("Restart KOReader for this to take effect."))
                    end)
            end,
        },
        {
            text = T(_("Comics kept in history: %1"), s.cache_keep),
            callback = function()
                self:editText(_("Comics kept in history"),
                    _("For each source, older comics in History are deleted automatically. The library is never cleaned up."),
                    tostring(s.cache_keep), function(v)
                        s.cache_keep = math.max(1, tonumber(v) or 20)
                        self:navRefresh()
                    end)
            end,
        },
        {
            text = s.pin_hash and _("Parental controls PIN: on") or _("Parental controls PIN: off"),
            callback = function() self:pinSettings() end,
        },
        {
            text = _("Check for new chapters"),
            callback = function()
                if not source then return showMessage(_("No sources available")) end
                self:navPush{ screen = "newchapters", source = source }
            end,
        },
        {
            text = _("Space on the device"),
            callback = function()
                if not source then return showMessage(_("No sources available")) end
                self:navPush{ screen = "storage", source = source }
            end,
        },
        {
            text = _("Delete read chapters"),
            callback = function()
                if not source then return showMessage(_("No sources available")) end
                local all = Comics.list(Paths.library(source.id))
                for __, c in ipairs(Comics.list(Paths.history(source.id))) do table.insert(all, c) end
                self:deleteReadChapters(readChapters(all), function(n, size)
                    return T(_("Delete the %1 read chapters from the library and History? That frees about %2."), n, size)
                end)
            end,
        },
    }
    if source then
        table.insert(items, {
            text = T(_("Test connection to %1"), source.name),
            callback = function() self:testConnection(source) end,
        })
        table.insert(items, {
            text = T(_("Clear history of %1"), source.name),
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = T(_("Delete all comics in %1's History? The library is not affected."), source.name),
                    ok_text = _("Delete"),
                    ok_callback = function()
                        for __, c in ipairs(Comics.list(Paths.history(source.id))) do Comics.delete(c.path) end
                        showMessage(_("History cleared."))
                    end,
                })
            end,
        })
    end
    -- Every row needs a callback: Menu closes itself on a tap, and only
    -- callbacks wrapped by wrapItems keep the plugin open.
    table.insert(items, {
        text = _("Profile for a 6\" Kindle"),
        callback = function()
            UIManager:show(ConfirmBox:new{
                text = _("Set up the plugin for a Paperwhite 3 and similar 6\" Kindles?\n\nLarge interface, 2 parallel downloads, smaller images, History of 10 comics."),
                ok_text = _("Apply"),
                ok_callback = function()
                    Settings.applyPaperwhite()
                    self:navRefresh()
                    showMessage(_("Done."))
                end,
            })
        end,
    })
    table.insert(items, {
        text = T(_("Version: %1"), Paths.version() or _("unknown")),
        callback = function()
            UIManager:show(TextViewer:new{
                title = _("Changelog"),
                text = Paths.changelog() or _("No changelog found in the plugin folder."),
            })
        end,
    })
    self:showMenu(entry, _("Settings"), items)
end

ApiKomic.screens = {
    home = ApiKomic.showHome,
    results = ApiKomic.showResults,
    searches = ApiKomic.showSearches,
    saved = ApiKomic.showSaved,
    bookmarks = ApiKomic.showBookmarks,
    chapters = ApiKomic.showChapters,
    library = ApiKomic.showLibrary,
    collection = ApiKomic.showLibrary,
    series = ApiKomic.showSeries,
    queue = ApiKomic.showQueue,
    history = ApiKomic.showComics,
    settings = ApiKomic.showSettings,
    mysites = ApiKomic.showMySites,
    newchapters = ApiKomic.showNewChapters,
    storage = ApiKomic.showStorage,
}

return ApiKomic
