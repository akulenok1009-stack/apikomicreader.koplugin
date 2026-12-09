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

local function trim(s)
    return (s:gsub("^%s*(.-)%s*$", "%1"))
end

-- Drops a trailing partial UTF-8 character (a lead byte, or a lead byte with
-- some of its continuation bytes).
local function cutUtf8(s)
    while #s > 0 do
        local last = s:byte(-1)
        if last >= 0x80 and last < 0xC0 then
            s = s:sub(1, -2)          -- continuation byte: keep cutting
        elseif last >= 0xC0 then
            return s:sub(1, -2)       -- lead byte without its tail: drop it
        else
            return s
        end
    end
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
    s = trim(table.concat(out):gsub("%s+", " "))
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

return Names
