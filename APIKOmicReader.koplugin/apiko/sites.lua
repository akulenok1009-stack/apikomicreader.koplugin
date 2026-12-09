-- Sites the user adds from the plugin's Settings screen. Each one is a tiny
-- Lua file in .apikomic/sites/ next to the downloads, so they survive plugin
-- updates and can also be edited on a computer.
local Http = require("apiko.http")
local Madara = require("apiko.madara")
local Paths = require("apiko.paths")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("apiko.i18n").T

local Sites = {}

-- Markers that only Madara sites have.
local MADARA_MARKERS = {
    "wp-content/themes/madara",
    "wp-manga",
    "c-tabs-item__content",
    "manga__item",
}

function Sites.dir()
    local dir = Paths.root() .. "/sites"
    if lfs.attributes(dir, "mode") ~= "directory" then lfs.mkdir(dir) end
    return dir
end

function Sites.configPath(id)
    return Sites.dir() .. "/" .. id .. ".lua"
end

local function hostOf(url)
    return (url:gsub("^%a+://", ""):gsub("^www%.", ""):gsub("/.*$", ""))
end

-- "https://mangaclub.ru" -> "mangaclub-ru" (letters, digits and dashes only,
-- which is what the source registry accepts).
function Sites.idFromUrl(url)
    local id = hostOf(url):lower():gsub("[^%w]+", "-"):gsub("^-+", ""):gsub("-+$", "")
    if id == "" then id = "site" end
    return id
end

function Sites.nameFromUrl(url)
    local host = hostOf(url)
    return host ~= "" and host or url
end

function Sites.write(cfg)
    local path = Sites.configPath(cfg.id)
    local file, err = io.open(path, "wb")
    if not file then
        logger.warn("APIKOmic: cannot write site file", path, err)
        return nil, _("Could not write the site file.")
    end
    file:write("-- Site added from the plugin's Settings screen.\n")
    file:write("-- Edit the address here if the site moves.\n")
    file:write("return {\n")
    file:write(string.format("    id = %q,\n", cfg.id))
    file:write(string.format("    name = %q,\n", cfg.name))
    file:write(string.format("    base = %q,\n", cfg.base))
    file:write(string.format("    kind = %q,\n", cfg.kind or "madara"))
    if cfg.adult then file:write("    adult = true,\n") end
    file:write("}\n")
    file:close()
    return path
end

function Sites.list()
    local out = {}
    local ok, iter, state = pcall(lfs.dir, Sites.dir())
    if not ok then return out end
    for name in iter, state do
        if name:match("%.lua$") then
            local ok_file, cfg = pcall(dofile, Sites.dir() .. "/" .. name)
            if ok_file and type(cfg) == "table" and type(cfg.id) == "string"
                and type(cfg.base) == "string" then
                cfg.kind = cfg.kind or "madara"
                table.insert(out, cfg)
            else
                logger.warn("APIKOmic: skipping site file", name, tostring(cfg))
            end
        end
    end
    table.sort(out, function(a, b)
        return (a.name or a.id):lower() < (b.name or b.id):lower()
    end)
    return out
end

function Sites.remove(id)
    os.remove(Sites.configPath(id))
end

function Sites.source(cfg)
    if (cfg.kind or "madara") == "madara" then return Madara.new(cfg) end
    return nil
end

local function looksMadara(body)
    if not body then return false end
    local lower = body:lower()
    for __, marker in ipairs(MADARA_MARKERS) do
        if lower:find(marker, 1, true) then return true end
    end
    return false
end

-- Does this address look like a Madara site? Returns "madara", or nil and a
-- message. The home page is checked first; some sites only show the theme on
-- a search page, so that is checked too.
function Sites.detect(url)
    local base = url:gsub("/+$", "")
    local body, err = Http.get(base .. "/", {})
    if looksMadara(body) then return "madara" end
    local search, search_err = Http.get(base .. "/?s=test&post_type=wp-manga", { referer = base .. "/" })
    if looksMadara(search) then return "madara" end
    if not body and not search then
        return nil, err or search_err
    end
    return nil
end

-- "example.org/" -> "https://example.org", or nil and a message.
local function normalize(url)
    local base = (url or ""):gsub("^%s+", ""):gsub("%s+$", ""):gsub("/+$", "")
    if base == "" then return nil, _("Enter the site's address.") end
    if not base:match("^%a[%w+.-]*://") then base = "https://" .. base end
    if not base:match("^https?://") then
        return nil, _("Only http:// and https:// addresses are supported.")
    end
    return base
end

-- Checks an address and, if it is a Madara site, saves it.
-- Returns the config, or nil and a message for the user.
function Sites.add(url)
    local base, err = normalize(url)
    if not base then return nil, err end

    local kind, derr = Sites.detect(base)
    if not kind then
        if derr then return nil, derr end
        return nil, _("This address doesn't look like a Madara site. The plugin can only read sites built on the Madara theme (most online manga sites are).")
    end

    local cfg = {
        id = Sites.idFromUrl(base),
        name = Sites.nameFromUrl(base),
        base = base,
        kind = kind,
    }
    local path, err2 = Sites.write(cfg)
    if not path then return nil, err2 end
    return cfg
end

-- Saves the address without asking the site what it runs on: for sites that
-- hide their theme from the check, or that answer the check with an error.
-- The plugin still reads it as a Madara site; if it isn't one, it won't work.
function Sites.addRaw(url)
    local base, err = normalize(url)
    if not base then return nil, err end
    local cfg = {
        id = Sites.idFromUrl(base),
        name = Sites.nameFromUrl(base),
        base = base,
        kind = "madara",
    }
    local path, werr = Sites.write(cfg)
    if not path then return nil, werr end
    return cfg
end

-- Adds every saved site to the given source registry.
function Sites.register(registry)
    for __, cfg in ipairs(Sites.list()) do
        local source = Sites.source(cfg)
        if source then registry.add(source) end
    end
end

return Sites
