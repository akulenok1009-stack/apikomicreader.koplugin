-- Com-X (com-x.life): a Russian comic and manga site.
--
-- The site is behind a JavaScript anti-bot check that only lets through
-- requests that look like its own Android app: a plain browser request gets a
-- challenge page instead of content. So this source identifies itself the way
-- the site's app does. Everything it needs is public data: search results are
-- the page's schema.org ItemList, and the chapter list and page images are the
-- window.__DATA__ object of the comic and reader pages.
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

local function absolute(url)
    if url:sub(1, 1) == "/" then return Source.base .. url end
    return url
end

-- Ids arrive as JSON numbers ("130.0" when printed on some Lua versions).
local function intText(value)
    local number = tonumber(value)
    if not number then return tostring(value) end
    if number == math.floor(number) then return string.format("%d", number) end
    return tostring(number)
end

-- Comics listed in the page's schema.org ItemList (search results, catalog).
local function listedComics(body)
    local items, seen = {}, {}
    for block in body:gmatch("<script[^>]*application/ld%+json[^>]*>(.-)</script>") do
        local ok, data = pcall(json.decode, block)
        if ok and type(data) == "table" then
            local nodes = data["@graph"] or { data }
            for __, node in ipairs(nodes) do
                if node["@type"] == "ItemList" and type(node.itemListElement) == "table" then
                    for __, entry in ipairs(node.itemListElement) do
                        local url = entry.url
                        if type(url) == "string" then
                            url = absolute(url)
                            if url:match("^https?://[^/]+/%d+%-[^/]+%.html$") and not seen[url] then
                                seen[url] = true
                                local title = entry.name and Html.decode(entry.name) or url
                                table.insert(items, { id = url, title = title })
                            end
                        end
                    end
                end
            end
        end
    end
    return items
end

-- The site returns one page of results at a time and ignores paging
-- parameters, so "load more" is not offered.
function Source:search(query, page, sort, opts)
    if (page or 1) > 1 then return {}, false end
    local url
    if query and query ~= "" then
        url = self.base .. "/search/" .. Http.urlEncode(query)
    else
        url = self.base .. "/ComicList/"
    end
    local body, err = get(self, url)
    if not body then return nil, err end
    local items = listedComics(body)
    if #items == 0 and query and query ~= "" then
        -- Older address of the same search, in case the short one changes.
        local fallback = get(self, self.base .. "/index.php?do=search&subaction=search&story=" .. Http.urlEncode(query))
        if fallback then items = listedComics(fallback) end
    end
    return items, false
end

-- Chapters come newest first, with the site's own numbering.
function Source:getChapters(item, opts)
    local body, err = get(self, item.id)
    if not body then return nil, err end
    local data = pageData(body)
    if not data or type(data.chapters) ~= "table" or #data.chapters == 0 then
        return nil, _("No chapters found.")
    end
    local news_id = intText(data.news_id or item.id:match("/(%d+)%-"))
    local chapters = {}
    for __, chapter in ipairs(data.chapters) do
        local number = tonumber(chapter.number)
        local title = number and (_("Chapter") .. " " .. intText(number)) or chapter.title
        table.insert(chapters, {
            id = news_id .. "/" .. intText(chapter.id),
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
    local body, err = get(self, self.base .. "/reader/" .. chapter.id)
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
