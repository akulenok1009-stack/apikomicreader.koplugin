-- Com-X (com-x.life): a Russian comic and manga site.
--
-- The site is behind a JavaScript anti-bot check that only lets through
-- requests that look like its own Android app: a plain browser request gets a
-- challenge page instead of content. So this source identifies itself the way
-- the site's app does. Everything it needs is public data: search results and
-- the catalog are "readed" cards in the page, and the chapter list and page
-- images are the window.__DATA__ object of the comic and reader pages.
local Http = require("apiko.http")
local Html = require("apiko.html")
local json = require("json")
local _ = require("apiko.i18n").T

local Source = {
    id = "comx",
    name = "Com-X",
    base = "https://com-x.life",
    domain = "com-x.life",
    order = 20,
    adult = false,
    search_hint = _("Title"),
    -- What the site's own Android app sends; without it the site answers with
    -- its anti-bot page.
    user_agent = "com.x.app/1.0 (Android)",
    sorts = {
        { id = "relevance", text = _("Relevance") },
    },
}

local function get(self, url)
    return Http.get(url, { referer = self.base .. "/", user_agent = self.user_agent })
end

-- The object that starts at `open`, with braces matched. The page puts more
-- than one assignment in the same <script>, so cutting at </script> is not
-- enough.
local function objectAt(body, open)
    local depth, i, quoted, escaped = 0, open, false, false
    while i <= #body do
        local c = body:sub(i, i)
        if quoted then
            if escaped then escaped = false
            elseif c == "\\" then escaped = true
            elseif c == '"' then quoted = false end
        elseif c == '"' then quoted = true
        elseif c == "{" then depth = depth + 1
        elseif c == "}" then
            depth = depth - 1
            if depth == 0 then return body:sub(open, i) end
        end
        i = i + 1
    end
end

-- The JSON object a page keeps in window.__DATA__.
local function pageData(body)
    local marker = body:find("window.__DATA__%s*=%s*{")
    if not marker then return nil end
    local open = body:find("{", marker)
    if not open then return nil end
    local raw = objectAt(body, open)
    if not raw then return nil end
    local ok, data = pcall(json.decode, raw)
    if ok and type(data) == "table" then return data end
end

-- Ids arrive as JSON numbers ("130.0" when printed on some Lua versions).
local function intText(value)
    local number = tonumber(value)
    if not number then return tostring(value) end
    if number == math.floor(number) then return string.format("%d", number) end
    return tostring(number)
end

-- One card of a result list: <a class="readed__img">, <h3 class="readed__title">.
local RESULT_BLOCK = 'class="readed d-flex short"'

local function comicUrl(href)
    if type(href) ~= "string" then return nil end
    if href:match("^https?://[^/]+/%d+%-[^/]+%.html$") then return href end
    if href:match("^/%d+%-[^/]+%.html$") then return Source.base .. href end
end

local function parseResults(body)
    local items, seen = {}, {}
    local parts = Html.split(body, RESULT_BLOCK)
    for i = 2, #parts do
        local block = parts[i]
        local url, title
        for href, inner in Html.anchors(block) do
            local link = comicUrl(href)
            if link and not url then url = link end
            local text = Html.text(inner)
            if text ~= "" and not title then title = text end
            if url and title then break end
        end
        if url and not seen[url] then
            seen[url] = true
            local thumb
            for attrs in Html.images(block) do
                thumb = Html.imageUrl(attrs)
                if thumb then break end
            end
            table.insert(items, { id = url, title = title or url, thumb = thumb })
        end
    end
    return items
end

function Source:search(query, page, sort, opts)
    page = tonumber(page) or 1
    local url
    if query and query ~= "" then
        url = self.base .. "/search/" .. Http.urlEncode(query)
        if page > 1 then url = url .. "/page/" .. page .. "/" end
    else
        url = self.base .. "/comix-read/"
        if page > 1 then url = url .. "page/" .. page .. "/" end
    end
    local body, err = get(self, url)
    if not body then return nil, err end
    local items = parseResults(body)
    -- The site links to the next page when there is one.
    local has_more = body:find("/page/" .. (page + 1) .. "/", 1, true) ~= nil
    return items, has_more
end

-- Chapters come newest first, with the site's own numbering.
function Source:getChapters(item, opts)
    local body, err = get(self, item.id)
    if not body then return nil, err end
    local data = pageData(body)
    if not data or type(data.chapters) ~= "table" or #data.chapters == 0 then
        return nil, _("No chapters found.")
    end
    local news_id = data.news_id or item.id:match("/(%d+)%-")
    if not news_id then return nil, _("No chapters found.") end
    news_id = intText(news_id)
    local chapters = {}
    for __, chapter in ipairs(data.chapters) do
        local number = tonumber(chapter.number)
        local title = number and (_("Chapter") .. " " .. intText(number)) or chapter.title
        table.insert(chapters, {
            -- Kept free of "/" so it can be part of a file name; the comic's
            -- id is stored next to it for the reader address.
            id = intText(chapter.id),
            news_id = news_id,
            number = number,
            title = title,
            file_title = item.title .. " - " .. title,
            item = item,
        })
    end
    return chapters
end

-- Page images are listed in the reader page's window.__DATA__.
function Source:getPages(chapter, opts)
    local news_id = chapter.news_id
    if not news_id and chapter.item and chapter.item.id then
        news_id = chapter.item.id:match("/(%d+)%-")
    end
    if not news_id then return nil, _("This chapter has no pages.") end
    local body, err = get(self, self.base .. "/reader/" .. news_id .. "/" .. chapter.id)
    if not body then return nil, err end
    local data = pageData(body)
    if not data or type(data.images) ~= "table" or #data.images == 0 then
        return nil, _("This chapter has no pages.")
    end
    local host = type(data.host) == "string" and data.host or "img.com-x.life"
    local pages = {}
    for __, path in ipairs(data.images) do
        if type(path) == "string" and path ~= "" then
            local ext = path:match("%.(%w+)$")
            table.insert(pages, {
                urls = { "https://" .. host .. "/comix/" .. path },
                ext = ext and ext:lower() or nil,
            })
        end
    end
    if #pages == 0 then return nil, _("This chapter has no pages.") end
    return pages
end

return Source
