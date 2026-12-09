-- Persistent plugin settings, stored inside KOReader's settings.reader.lua.
local Settings = {}

local KEY = "apikomicreader"

-- Defaults are tuned for a 6" Kindle (Paperwhite 3 and similar): Russian
-- chapters, a bigger interface, fewer parallel downloads and a shorter
-- History, so the plugin stays comfortable on 512 MB of RAM.
local DEFAULTS = {
    -- Id of the source in use; only one is active at a time.
    active_source = "mangadex",
    -- Whether adult sources and titles are shown, when no PIN is set. With a
    -- PIN, they are shown only after entering it (until the plugin is left).
    show_adult = false,
    -- Language for chapters (sources that have translations), e.g. "ru", "en".
    language = "ru",
    -- Smaller page images where the source offers them.
    data_saver = true,
    -- How many comics each source's History keeps before deleting the oldest.
    cache_keep = 10,
    -- "grid", "list_icons" or "list".
    view_mode = "grid",
    -- Order of the library (see Library.GROUP_SORTS) and of the chapters of a title.
    library_sort = "recent",
    chapter_sort = "order",
    -- Pages fetched at the same time while downloading a chapter (1 = one by one).
    parallel_downloads = 2,
    -- What to set Panels+ to when one of our comics opens: "manga", "comic" or "off".
    panels_mode = "manga",
    -- What to do at the end of a downloaded chapter: "auto" opens the next
    -- chapter of the same title, "ask" offers it, "off" leaves it to KOReader.
    next_chapter = "auto",
    -- How many chapters after the current one to keep downloaded (0-3). They go
    -- into the folder the user reads from, so the end of a chapter needs no
    -- network; the chapter list also has a one-tap "download ahead" row.
    prefetch = 2,
    -- Tapping a title goes straight into reading when some of its chapters are
    -- already on the device, instead of stopping at the chapter list. Off: the
    -- tap always opens the chapter list (long-press still has "Details").
    quick_open = true,
    -- "normal" or "fast": how much of the next pages KOReader keeps rendered
    -- (see main.lua, applyPageSpeed). Fast writes two of KOReader's own
    -- defaults and needs a restart.
    page_speed = "normal",
    -- Interface size: "normal", "large" or "xlarge" (see apiko/ui.lua).
    ui_scale = "large",
    -- Plugin language: "auto" (follow KOReader), "ru" or "en".
    plugin_language = "auto",
    -- Names of downloaded files: "latin" (transliterated and shortened, works
    -- on any file system) or "native" (as written in the source).
    file_names = "latin",
    -- pin_hash: set when a parental-controls PIN is configured.
}

local data

function Settings.get()
    if not data then
        data = G_reader_settings:readSetting(KEY) or {}
        for k, v in pairs(DEFAULTS) do
            if data[k] == nil then data[k] = v end
        end
    end
    return data
end

function Settings.save()
    G_reader_settings:saveSetting(KEY, Settings.get())
    G_reader_settings:flush()
end

-- One tap for "make this comfortable on a Paperwhite 3": the settings that
-- matter most for speed, memory and screen space.
function Settings.applyPaperwhite()
    local s = Settings.get()
    s.ui_scale = "large"
    s.view_mode = "grid"
    s.parallel_downloads = 2
    s.data_saver = true
    s.cache_keep = 10
    s.next_chapter = "auto"
    s.quick_open = true
    s.language = s.language or "ru"
    Settings.save()
    return s
end

return Settings
