-- Tiny helpers for reading web pages with Lua patterns. KOReader has no HTML
-- parser, so the plugin only relies on the few shapes it needs: links, images
-- and blocks of markup.
local Html = {}

local ENTITIES = {
    amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " ",
    mdash = "—", ndash = "–", laquo = "«", raquo = "»", hellip = "…",
    rsquo = "’", lsquo = "‘", ldquo = "“", rdquo = "”", copy = "©",
    reg = "®", deg = "°", times = "×", middot = "·",
}

-- A UTF-8 string for a code point (Lua 5.1 has no utf8 library).
local function utf8char(code)
    if not code or code < 0 then return "" end
    if code < 0x80 then return string.char(code) end
    if code < 0x800 then
        return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
    end
    if code < 0x10000 then
        return string.char(0xE0 + math.floor(code / 0x1000),
            0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
    end
    return string.char(0xF0 + math.floor(code / 0x40000),
        0x80 + math.floor(code / 0x1000) % 0x40,
        0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
end

function Html.decode(s)
    if type(s) ~= "string" then return s end
    s = s:gsub("&#[xX](%x+);", function(h) return utf8char(tonumber(h, 16)) end)
    s = s:gsub("&#(%d+);", function(d) return utf8char(tonumber(d)) end)
    s = s:gsub("&(%a+);", function(name) return ENTITIES[name] or ("&" .. name .. ";") end)
    return s
end

-- Visible text of a piece of markup: tags dropped, entities decoded, runs of
-- whitespace collapsed.
--
-- Whitespace is spelled out instead of using "%s": in a non-C locale Lua's
-- "%s" can match byte 0xA0, which is a perfectly ordinary continuation byte
-- inside UTF-8 (it is the second byte of "Р", for one), and the text would
-- come out with a broken letter in it. This text becomes a file name.
local SPACE = "[ \t\r\n\f\v]"

function Html.text(inner)
    if type(inner) ~= "string" then return "" end
    inner = inner:gsub("<br" .. SPACE .. "*/?>", " ")
    inner = inner:gsub("<[^>]->", " ")
    inner = Html.decode(inner)
    inner = inner:gsub(SPACE .. "+", " ")
    return (inner:gsub("^" .. SPACE .. "*(.-)" .. SPACE .. "*$", "%1"))
end

-- Value of an attribute inside a tag's attribute string.
local function escapePattern(text)
    return (text:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

function Html.attr(attrs, name)
    if type(attrs) ~= "string" then return nil end
    local key = escapePattern(name)
    local value = attrs:match(key .. '%s*=%s*"([^"]*)"')
        or attrs:match(key .. "%s*=%s*'([^']*)'")
    return value and Html.decode(value) or nil
end

-- Iterator over <a href="...">text</a>: returns href, inner markup, attrs.
function Html.anchors(html)
    local pos = 1
    return function()
        while true do
            local s, e, attrs, inner = html:find("<a%s+([^>]*)>(.-)</a>", pos)
            if not s then return nil end
            pos = e + 1
            local href = Html.attr(attrs, "href")
            if href and href ~= "" and href ~= "#" then return href, inner, attrs end
        end
    end
end

-- Iterator over <img ...>: returns the attribute string of each image.
function Html.images(html)
    local pos = 1
    return function()
        local s, e, attrs = html:find("<img%s+([^>]*)>", pos)
        if not s then return nil end
        pos = e + 1
        return attrs
    end
end

-- Splits markup at every occurrence of a plain-text marker (a class name, for
-- example). Returns the pieces between the markers, so piece 1 is everything
-- before the first marker.
function Html.split(html, marker)
    local parts, pos = {}, 1
    while true do
        local s, e = html:find(marker, pos, true)
        if not s then break end
        if s > pos then table.insert(parts, html:sub(pos, s - 1)) end
        pos = e + 1
    end
    table.insert(parts, html:sub(pos))
    return parts
end

-- First image address of a block, preferring lazy-loading attributes.
function Html.imageUrl(attrs)
    if type(attrs) ~= "string" then return nil end
    local url = Html.attr(attrs, "data-src") or Html.attr(attrs, "data-lazy-src")
        or Html.attr(attrs, "src")
    if not url or url == "" then return nil end
    if url:sub(1, 5) == "data:" then return nil end
    return url
end

return Html
