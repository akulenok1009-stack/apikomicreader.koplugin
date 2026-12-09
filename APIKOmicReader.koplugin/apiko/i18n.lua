-- Translations for the plugin's own strings.
--
-- KOReader translates its own interface; plugins normally stay English unless
-- they ship compiled .mo files. To keep this fork self-contained (and to keep
-- working on older KOReader builds) the Russian text lives here as a plain
-- table: every _("...") call in the plugin goes through I18n.T.
local I18n = {}

local RU = require("apiko.i18n_ru")

local current

local function settings()
    if not G_reader_settings then return {} end
    local ok, value = pcall(function() return G_reader_settings:readSetting("apikomicreader") end)
    return ok and type(value) == "table" and value or {}
end

local function detect()
    local mode = settings().plugin_language or "auto"
    if mode == "ru" or mode == "en" then return mode end
    -- "auto": follow KOReader's own interface language.
    if G_reader_settings then
        local ok, language = pcall(function() return G_reader_settings:readSetting("language") end)
        if ok and type(language) == "string" and language:sub(1, 2):lower() == "ru" then
            return "ru"
        end
    end
    return "en"
end

function I18n.lang()
    if current then return current end
    -- Settings may not be readable this early; don't cache that answer.
    if not G_reader_settings then return "en" end
    current = detect()
    return current
end

-- Called after the language setting changes so the new language is used
-- without restarting KOReader.
function I18n.reset()
    current = nil
end

function I18n.T(text)
    if type(text) ~= "string" then return text end
    if I18n.lang() ~= "ru" then return text end
    return RU[text] or text
end

return I18n
