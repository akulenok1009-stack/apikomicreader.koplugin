-- File names for downloaded comics.
--
-- Two things matter here. First, FAT (the file system on a Kindle's internal
-- storage) refuses names with "/ \ : * ? " < > |", control bytes, or a
-- trailing dot/space, and answers with "Invalid argument". Second, Lua's "%c"
-- class depends on the C locale: with a non-C locale it can match bytes inside
-- a UTF-8 sequence and cut a Cyrillic letter in half, which also ends in
-- "Invalid argument" — so bytes are filtered one by one here instead.
local Names = {}

local FORBIDDEN = {
    ["/"] = true, ["\\"] = true, [":"] = true, ["*"] = true,
    ["?"] = true, ['"'] = true, ["<"] = true, [">"] = true, ["|"] = true,
}

-- FAT allows 255 bytes per name; 180 leaves room for the prefix and ".cbz".
local MAX_BYTES = 180

-- Only spaces: every other whitespace byte was turned into one already, and
-- "%s" would depend on the C locale again.
local function trim(s)
    return (s:match("^ *(.-) *$"))
end

-- Drops a trailing UTF-8 character only when it is incomplete. A complete
-- two-byte letter also ends with a continuation byte, so counting is the only
-- way to tell the two cases apart.
local function cutUtf8(s)
    local i = #s
    local continuations = 0
    while i > 0 and s:byte(i) >= 0x80 and s:byte(i) < 0xC0 do
        continuations = continuations + 1
        i = i - 1
    end
    if i == 0 then return s end
    local lead = s:byte(i)
    local needed
    if lead >= 0xF0 then needed = 3
    elseif lead >= 0xE0 then needed = 2
    elseif lead >= 0xC0 then needed = 1
    else return s end               -- plain ASCII: nothing to fix
    if continuations < needed then return s:sub(1, i - 1) end
    return s
end

function Names.safe(text)
    local s = tostring(text or "")
    local out = {}
    for i = 1, #s do
        local byte = s:byte(i)
        local char = string.char(byte)
        if byte < 32 or byte == 127 or FORBIDDEN[char] then
            out[#out + 1] = " "
        else
            out[#out + 1] = char
        end
    end
    s = trim(table.concat(out):gsub(" +", " "))
    if #s > MAX_BYTES then s = trim(cutUtf8(s:sub(1, MAX_BYTES))) end
    return s
end

-- Cyrillic -> Latin, for file systems that can't take non-ASCII names.
local LOWER = "абвгдеёжзийклмнопрстуфхцчшщъыьэюя"
local UPPER = "АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ"
local LATIN = {
    "a", "b", "v", "g", "d", "e", "e", "zh", "z", "i", "y", "k", "l", "m",
    "n", "o", "p", "r", "s", "t", "u", "f", "h", "c", "ch", "sh", "sch", "",
    "y", "", "e", "yu", "ya",
}

local TRANSLIT = {}
do
    local index = 1
    for i = 1, #LOWER, 2 do
        local lower = LOWER:sub(i, i + 1)
        local upper = UPPER:sub(i, i + 1)
        local latin = LATIN[index]
        TRANSLIT[lower] = latin
        TRANSLIT[upper] = latin:sub(1, 1):upper() .. latin:sub(2)
        index = index + 1
    end
end

-- Walks a string one UTF-8 character at a time.
local function utf8chars(s)
    local i = 1
    return function()
        if i > #s then return nil end
        local byte = s:byte(i)
        local length = 1
        if byte >= 0xF0 then length = 4
        elseif byte >= 0xE0 then length = 3
        elseif byte >= 0xC0 then length = 2 end
        local char = s:sub(i, i + length - 1)
        i = i + length
        return char
    end
end

-- The same name in Latin letters, for the rare file system that refuses
-- Cyrillic. Other non-ASCII characters are dropped.
function Names.ascii(text)
    local out = {}
    for char in utf8chars(tostring(text or "")) do
        if TRANSLIT[char] then
            out[#out + 1] = TRANSLIT[char]
        elseif #char == 1 then
            out[#out + 1] = char
        end
    end
    local result = Names.safe(table.concat(out))
    if result == "" then result = "comic" end
    return result
end

-- The title part of a downloaded file's name.
-- `latin` transliterates it, `max` shortens it while keeping the chapter part
-- at the end ("Series - Chapter 12"), so files stay distinguishable.
function Names.title(file_title, latin, max)
    local text = Names.safe(file_title)
    if latin then text = Names.ascii(text) end
    if max and #text > max then
        local head, tail = text:match("^(.-) %- (.-)$")
        if head and tail and #tail + 12 < max then
            local room = max - #tail - 3
            local cut = trim(cutUtf8(head:sub(1, room)))
            -- Prefer a word boundary, so names don't end mid-word.
            local whole = cut:match("^(.*) .*$")
            if whole and #whole >= 12 then cut = whole end
            text = cut .. " - " .. tail
        else
            text = trim(cutUtf8(text:sub(1, max)))
        end
    end
    if text == "" then text = "comic" end
    return text
end

return Names
