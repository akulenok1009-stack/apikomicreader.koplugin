-- Cover images, cached on disk.
--
-- Browsing a site means fetching dozens of small covers, and on a Kindle the
-- network is by far the slowest part of the interface: the same search page
-- was downloaded again on every visit. Keeping the bytes in a folder makes
-- going back to a page instant, and it costs a few megabytes.
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")

local Paths = require("apiko.paths")

local Thumbs = {}

local MAX_FILES = 400    -- roughly 12-15 MB of covers
local CHECK_EVERY = 40   -- writes between two folder checks

local writes = 0

local function dir()
    local path = Paths.root() .. "/thumbs"
    if lfs.attributes(path, "mode") ~= "directory" then lfs.mkdir(path) end
    return path
end

-- A stable, short file name for an address. Two different addresses sharing a
-- name would show the wrong cover, so this is a real hash, not a truncation.
function Thumbs.key(url)
    local hash = 5381
    for i = 1, #url do
        hash = (hash * 33 + url:byte(i)) % 4294967296
    end
    return string.format("%08x", hash)
end

function Thumbs.path(url)
    return dir() .. "/" .. Thumbs.key(url) .. ".img"
end

function Thumbs.get(url)
    if type(url) ~= "string" or url == "" then return nil end
    local path = Thumbs.path(url)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    if not data or data == "" then
        os.remove(path)
        return nil
    end
    -- Mark it as used now, so trimming drops what is really oldest.
    if lfs.touch then pcall(lfs.touch, path) end
    return data
end

function Thumbs.put(url, data)
    if type(url) ~= "string" or url == "" then return end
    if type(data) ~= "string" or data == "" then return end
    local f = io.open(Thumbs.path(url), "wb")
    if not f then return end
    f:write(data)
    f:close()
    writes = writes + 1
    if writes % CHECK_EVERY == 0 then Thumbs.prune() end
end

-- Keeps the folder under max files, dropping the least recently used.
function Thumbs.prune(max)
    max = max or MAX_FILES
    local path = dir()
    local ok, iter, state = pcall(lfs.dir, path)
    if not ok then return end
    local files = {}
    for name in iter, state do
        if name:match("%.img$") then
            local full = path .. "/" .. name
            table.insert(files, { path = full, mtime = lfs.attributes(full, "modification") or 0 })
        end
    end
    if #files <= max then return end
    table.sort(files, function(a, b) return a.mtime < b.mtime end)
    for i = 1, #files - max do os.remove(files[i].path) end
    logger.info("APIKOmic: cover cache trimmed to", max)
end

-- How many covers are cached, and how much space they take.
function Thumbs.stats()
    local path = dir()
    local ok, iter, state = pcall(lfs.dir, path)
    if not ok then return 0, 0 end
    local count, bytes = 0, 0
    for name in iter, state do
        if name:match("%.img$") then
            count = count + 1
            bytes = bytes + (lfs.attributes(path .. "/" .. name, "size") or 0)
        end
    end
    return count, bytes
end

-- The cache folder as "1.2 MB".
function Thumbs.sizeText()
    local __, bytes = Thumbs.stats()
    return util.getFriendlySize(bytes) or "0 B"
end

-- Removes every cached cover (used when the user clears the plugin's data).
function Thumbs.clear()
    local path = dir()
    local ok, iter, state = pcall(lfs.dir, path)
    if not ok then return end
    for name in iter, state do
        if name:match("%.img$") then os.remove(path .. "/" .. name) end
    end
end

return Thumbs
