-- Downloaded comics on disk, in a source's History (auto-pruned) or Library
-- (kept). File names are "<source>_<id> - <title>.cbz", with a "+" after the
-- id for adult content ("<source>_<id>+ - <title>.cbz"). KOReader keeps each
-- one's reading progress in a "<name>.sdr" folder next to it.
local ffiUtil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")

local KoCollections = require("apiko.kocollections")
local Paths = require("apiko.paths")

local Comics = {}

local function sidecar(path)
    return (path:gsub("%.cbz$", ".sdr"))
end

-- Ids become part of a file name, so anything that isn't safe there (a "/" in
-- a chapter address, for example) is replaced by a short, stable hash.
local function shortId(id)
    id = tostring(id)
    if #id <= 40 and id:match("^[%w%-_%.]+$") then return id end
    local hash = 5381
    for i = 1, #id do
        hash = (hash * 33 + id:byte(i)) % 4294967296
    end
    return string.format("h%08x", hash)
end

-- "<source>_<id>": the key used for file names and chapter metadata.
function Comics.key(source_id, id)
    return source_id .. "_" .. shortId(id)
end

function Comics.fileName(source_id, id, adult, title)
    return string.format("%s%s - %s.cbz", Comics.key(source_id, id), adult and "+" or "", title)
end

-- source_id, id, adult, title; or nil if the name isn't one of ours.
function Comics.parseName(name)
    local source_id, id, plus, title = name:match("^([%w%-]+)_([^%s%+]+)(%+?) %- (.+)%.cbz$")
    if not source_id then return nil end
    return source_id, id, plus == "+", title
end

-- Newest first.
function Comics.list(dir)
    local items = {}
    for name in lfs.dir(dir) do
        local source_id, id, adult, title = Comics.parseName(name)
        if source_id then
            local path = dir .. "/" .. name
            table.insert(items, {
                source_id = source_id,
                id = id,
                adult = adult,
                title = title,
                path = path,
                mtime = lfs.attributes(path, "modification") or 0,
            })
        end
    end
    table.sort(items, function(a, b) return a.mtime > b.mtime end)
    return items
end

-- Path of the comic with this "<source>_<id>" key in dir, if any.
function Comics.find(dir, key)
    local plain, adult = key .. " - ", key .. "+ - "
    for name in lfs.dir(dir) do
        if name:match("%.cbz$") and (name:sub(1, #plain) == plain or name:sub(1, #adult) == adult) then
            return dir .. "/" .. name
        end
    end
end

-- Every comic in dir as one "<source>_<id>" -> path table, from a single pass
-- over the folder. Comics.find() walks the folder itself, so asking it about
-- a whole chapter list one chapter at a time is quadratic: 300 chapters in a
-- 300-file library is 90 000 folder entries on a slow eMMC.
function Comics.index(dir)
    local map = {}
    for name in lfs.dir(dir) do
        if name:match("%.cbz$") then
            local source_id, id = Comics.parseName(name)
            if source_id then map[source_id .. "_" .. id] = dir .. "/" .. name end
        end
    end
    return map
end

local READ_AT = 0.97  -- this far through counts as read
local progress_cache = {}  -- path -> { mtime = progress file time, result = {...} }
local progress_cached = 0
-- A library of a few hundred titles is normal; the cache only exists to stop
-- the same file being read twice while one screen is drawn.
local PROGRESS_CACHE_MAX = 400

-- Reading state of a comic, from the progress KOReader keeps next to it:
-- { status = "unread" | "reading" | "read", percent = 0..1, last_read = time }.
-- Comics never opened have no progress file, so this is cheap for them.
function Comics.progress(path)
    local DocSettings = require("docsettings")
    local sidecar
    pcall(function()
        if DocSettings.getSidecarFile then
            sidecar = DocSettings:getSidecarFile(path)
        elseif DocSettings.hasSidecarFile then
            sidecar = DocSettings:hasSidecarFile(path)
        end
    end)
    if not sidecar then return { status = "unread", percent = 0, last_read = 0 } end
    local mtime = type(sidecar) == "string" and lfs.attributes(sidecar, "modification") or nil
    local cached = progress_cache[path]
    if mtime and cached and cached.mtime == mtime then return cached.result end
    local result = { status = "unread", percent = 0, last_read = mtime or 0 }
    local ok, settings = pcall(DocSettings.open, DocSettings, path)
    if ok and settings then
        local percent = tonumber(settings:readSetting("percent_finished")) or 0
        local summary = settings:readSetting("summary")
        local complete = type(summary) == "table" and summary.status == "complete"
        result.percent = percent
        if complete or percent >= READ_AT then
            result.status = "read"
        elseif percent > 0 then
            result.status = "reading"
        end
    end
    if mtime then
        if not progress_cache[path] then
            -- Cheap and good enough: the next screen reads what it needs again.
            if progress_cached >= PROGRESS_CACHE_MAX then
                progress_cache, progress_cached = {}, 0
            end
            progress_cached = progress_cached + 1
        end
        progress_cache[path] = { mtime = mtime, result = result }
    end
    return result
end

-- How much space these comics take, in bytes.
function Comics.sizeBytes(comics)
    local bytes = 0
    for __, c in ipairs(comics) do
        bytes = bytes + (lfs.attributes(c.path, "size") or 0)
    end
    return bytes
end

-- The same, as "380.4 MB". KOReader's own formatter, so the units are
-- translated like the rest of the interface.
function Comics.sizeText(comics)
    return util.getFriendlySize(Comics.sizeBytes(comics)) or "0 B"
end

-- Marks a comic finished, or back to unread, through KOReader's own sidecar.
-- Everything else here (progress, "Continue reading", "Delete read chapters")
-- reads that file, so one write keeps them all in agreement. A chapter that was
-- never opened has no sidecar yet; flush() creates one.
function Comics.markRead(path, read)
    local ok, err = pcall(function()
        local DocSettings = require("docsettings")
        local ds = DocSettings:open(path)
        if read then
            ds:saveSetting("percent_finished", 1)
            ds:saveSetting("summary", { status = "complete" })
        else
            ds:saveSetting("percent_finished", 0)
            ds:saveSetting("summary", { status = "abandoned" })
        end
        ds:flush()
        if ds.close then ds:close() end
    end)
    progress_cache[path] = nil
    if not ok then return nil, tostring(err) end
    return true
end

-- Removes our comics from KOReader's own reading history and "last file", so
-- their titles don't show up outside the plugin.
function Comics.forget(path)
    local real = ffiUtil.realpath(path) or path
    pcall(function()
        local ReadHistory = require("readhistory")
        ReadHistory:removeItemByPath(real)
        if real ~= path then ReadHistory:removeItemByPath(path) end
    end)
    local last = G_reader_settings:readSetting("lastfile")
    if Paths.isOurs(last) then G_reader_settings:delSetting("lastfile") end
end

function Comics.delete(path)
    os.remove(path)
    KoCollections.forget(path)
    local source_id, id = Comics.parseName(path:match("([^/]+)$") or "")
    if source_id then
        pcall(function() require("apiko.store").removeChapterMeta(source_id .. "_" .. id) end)
    end
    local sdr = sidecar(path)
    if lfs.attributes(sdr, "mode") == "directory" then
        pcall(ffiUtil.purgeDir, sdr)
    end
    Comics.forget(path)
end

-- Moves a comic (and its reading progress) into dir. Returns the new path.
function Comics.move(path, dir)
    local dest = dir .. "/" .. path:match("([^/]+)$")
    local ok, err = os.rename(path, dest)
    if not ok then
        logger.warn("APIKOmic: move failed", path, dest, err)
        return nil, err
    end
    local sdr = sidecar(path)
    if lfs.attributes(sdr, "mode") == "directory" then os.rename(sdr, sidecar(dest)) end
    KoCollections.moved(path, dest)
    Comics.forget(path)
    return dest
end

-- Makes room in a source's History for one more comic, keeping the newest
-- (keep - 1); also removes leftovers of interrupted downloads.
function Comics.prune(source_id, keep)
    local dir = Paths.history(source_id)
    for name in lfs.dir(dir) do
        if name:match("%.part$") then os.remove(dir .. "/" .. name) end
    end
    local items = Comics.list(dir)
    for i = math.max(1, keep), #items do
        Comics.delete(items[i].path)
    end
end

return Comics
