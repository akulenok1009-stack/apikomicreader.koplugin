-- Interface scale for small e-ink screens (6" Kindles). Everything the plugin
-- draws goes through these helpers so one setting can make the whole plugin
-- bigger without touching the layout code.
local Settings = require("apiko.settings")
local _ = require("apiko.i18n").T

local UI = {}

local SCALES = {
    normal = 1.00,
    large = 1.16,
    xlarge = 1.32,
}

-- Rows per screen: fewer rows means bigger text (KOReader sizes list items
-- from this number).
local PER_PAGE = {
    normal = 14,
    large = 10,
    xlarge = 8,
}

local GRID = {
    normal = { portrait = 3, landscape = 4 },
    large = { portrait = 2, landscape = 3 },
    xlarge = { portrait = 2, landscape = 2 },
}

local function level()
    local value = Settings.get().ui_scale
    if not SCALES[value] then return "large" end
    return value
end

function UI.scale()
    return SCALES[level()]
end

-- A font size, scaled. Kept as an integer: KOReader's font cache is per size.
function UI.f(size)
    local scaled = math.floor(size * UI.scale() + 0.5)
    return scaled < 9 and 9 or scaled
end

-- A pixel measurement, scaled.
function UI.px(value)
    return math.floor(value * UI.scale() + 0.5)
end

function UI.menuFont()
    local per_page = PER_PAGE[level()]
    -- Same formula KOReader's Menu uses, then scaled up.
    return UI.f(math.floor(24 - ((per_page - 6) * (1 / 18)) * 10))
end

function UI.itemsPerPage()
    return PER_PAGE[level()]
end

function UI.gridCols(landscape)
    local cols = GRID[level()]
    return landscape and cols.landscape or cols.portrait
end

-- Rows shown at once in the cover grid.
function UI.gridRows(landscape)
    local l = level()
    if landscape then return l == "xlarge" and 2 or 2 end
    return l == "xlarge" and 3 or 3
end

function UI.choices()
    return {
        { id = "normal", text = _("Normal") },
        { id = "large", text = _("Large") },
        { id = "xlarge", text = _("Extra large") },
    }
end

function UI.current()
    return level()
end

return UI
