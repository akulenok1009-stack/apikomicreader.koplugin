-- Reader for sites running the WordPress "Madara" manga theme — the engine
-- behind most self-hosted manga sites, including many Russian ones. The theme
-- keeps the same markup across sites, so one parser covers all of them; only
-- the address changes.
--
-- Used by the "add a site" wizard in Settings: the wizard checks the address,
-- and if it looks like Madara it writes a small config file and this module
-- builds a source from it.
local Http = require("apiko.http")
local Html = require("apiko.html")
local _ = require("apiko.i18n").T

local Madara = {}

-- Whitespace is spelled out rather than written as "%s": in a non-C locale
-- "%s" can match byte 0xA0, which is a continuation byte inside UTF-8 (the
-- second byte of "Р", for example), and it would cut a letter in half. These
-- strings end up in file names.
local SPACE = "[ \t\r\n\f\v]"

local function trim(s)
    return (s:gsub("^" .. SPACE .. "*(.-)" .. SPACE .. "*$", "%1"))
end

local function origin(url)
    return url:match("^(%a[%w+.-]*://[^/]+)")
end

local function absolute(base, url)
    if not url then return nil end
    url = trim(url)
    if url == "" then return nil end
    if url:match("^%a[%w+.-]*://") then return url end
    if url:sub(1, 2) == "//" then return (base:match("^(%a+):") or "https:") .. url end
    if url:sub(1, 1) == "/" then return (origin(base) or base) .. url end
    return base .. "/" .. url
end

-- "Глава 12.5", "Chapter 12", "Том 3 Глава 7" or just "12" -> 12.5
local function chapterNumber(text, url)
    local number
    if text then
        number = text:match("[Гг]лава" .. SPACE .. "*([%d]+[%.,]?[%d]*)")
            or text:match("[Cc]hapter" .. SPACE .. "*([%d]+[%.,]?[%d]*)")
            or text:match("^" .. SPACE .. "*([%d]+[%.,]?[%d]*)" .. SPACE .. "*$")
    end
    if not number and url then
        number = url:match("chapter[-_/]?([%d]+[%.,]?[%d]*)")
            or url:match("/([%d]+[%.,]?[%d]*)/?$")
    end
    if not number then return nil end
    return tonumber((number:gsub(",", ".")))
end

local function isChapterLink(href)
    local h = href:lower()
    return h:find("/chapter", 1, true) ~= nil or h:find("/glava", 1, true) ~= nil
end

-- A link to a comic's own page: /manga/<slug>/, without a query string.
local function isComicLink(href)
    if isChapterLink(href) then return false end
    return href:match("^https?://[^/]+/manga/[^/%?#]+/?$") ~= nil
        or href:match("^/manga/[^/%?#]+/?$") ~= nil
end

local function firstAnchor(block, chapter)
    for href, inner in Html.anchors(block) do
        if chapter then
            if isChapterLink(href) then return href, inner end
        else
            local h = href:lower()
            if h:find("/manga/", 1, true) and not isChapterLink(href) then return href, inner end
        end
    end
end

function Madara.new(cfg)
    local base = (cfg.base or ""):gsub("/+$", "")
    local Source = {
        id = cfg.id,
        name = cfg.name,
        base = base,
        domain = cfg.domain or (origin(base) or base):gsub("^%a+://", ""),
        adult = cfg.adult or false,
        order = cfg.order or 40,
        search_hint = _("Title"),
        sorts = {
            { id = "relevance", text = _("Relevance") },
        },
    }

    function Source:search(query, page, sort, opts)
        local url = self.base .. "/?s=" .. Http.urlEncode(query or "") .. "&post_type=wp-manga"
        if (page or 1) > 1 then url = url .. "&paged=" .. tostring(page) end
        local body, err = Http.get(url, { referer = self.base .. "/" })
        if not body then return nil, err end

        -- Sites wrap results in slightly different blocks, so instead of
        -- trusting a container class this walks the links to comic pages and
        -- picks the title and cover that belong to each one.
        local order, byHref = {}, {}
        local links = 0
        local pos = 1
        while true do
            local s, e, attrs, inner = body:find("<a%s+([^>]*)>(.-)</a>", pos)
            if not s then break end
            pos = e + 1
            local href = Html.attr(attrs, "href")
            if href then
                if isComicLink(href) then
                    links = links + 1
                    local full = absolute(self.base, href)
                    if full then
                        local entry = byHref[full]
                        if not entry then
                            entry = { id = full }
                            byHref[full] = entry
                            table.insert(order, entry)
                        end
                        local title = Html.text(inner)
                        if title == "" then
                            -- The cover link has no text: the title follows it.
                            local ahead = body:sub(e, math.min(#body, e + 900))
                            local heading = ahead:match("<h3[^>]*>%s*<a[^>]*>(.-)</a>")
                                or ahead:match("<h4[^>]*>%s*<a[^>]*>(.-)</a>")
                            if heading then title = Html.text(heading) end
                            if title == "" then
                                local img = inner:match("<img%s+([^>]*)>")
                                local alt = img and Html.attr(img, "alt")
                                if alt then title = trim(alt) end
                            end
                        end
                        if title ~= "" and (not entry.title or #title > #entry.title) then
                            entry.title = title
                        end
                        if not entry.thumb then
                            local img = inner:match("<img%s+([^>]*)>")
                            local thumb = img and Html.imageUrl(img)
                            if not thumb then
                                -- Title link: the cover sits just before it.
                                local before = body:sub(math.max(1, s - 1200), s)
                                local last
                                for a in Html.images(before) do last = a end
                                thumb = last and Html.imageUrl(last)
                            end
                            if thumb then entry.thumb = absolute(self.base, thumb) end
                        end
                    end
                end
            end
        end

        if links == 0 then
            local lower = body:lower()
            if lower:find("madara", 1, true) or lower:find("wp-manga", 1, true) then
                return {}, false
            end
            return nil, _("This page doesn't look like a Madara site, or the site changed its layout.")
        end

        local items = {}
        for __, entry in ipairs(order) do
            table.insert(items, {
                id = entry.id,
                title = entry.title or (entry.id:match("/([^/]+)/?$") or entry.id),
                thumb = entry.thumb,
                adult = self.adult or false,
            })
        end
        return items, #items > 0
    end

    function Source:getChapters(item, opts)
        local body, err = Http.get(item.id, { referer = self.base .. "/" })
        if not body then return nil, err end

        local chapters, seen = {}, {}
        local function add(href, inner)
            local url = absolute(self.base, href)
            if not url or seen[url] then return end
            seen[url] = true
            local title = Html.text(inner)
            local number = chapterNumber(title, url)
            if title == "" then
                title = number and (_("Chapter") .. " " .. number) or _("Chapter")
            end
            table.insert(chapters, {
                id = url,
                number = number,
                title = title,
                file_title = item.title .. " - " .. title,
                item = item,
            })
        end

        local parts = Html.split(body, 'class="wp-manga-chapter')
        if #parts >= 2 then
            for i = 2, #parts do
                local href, inner = firstAnchor(parts[i], true)
                if href then add(href, inner) end
            end
        end
        if #chapters == 0 then
            for href, inner in Html.anchors(body) do
                if isChapterLink(href) then add(href, inner) end
            end
        end
        if #chapters == 0 then
            return nil, _("No chapters found.")
        end
        return chapters
    end

    function Source:getPages(chapter, opts)
        local body, err = Http.get(chapter.id, { referer = self.base .. "/" })
        if not body then return nil, err end

        local pages, seen = {}, {}
        local function add(url)
            url = absolute(self.base, url)
            if not url or seen[url] then return end
            if url:lower():match("%.svg$") then return end
            seen[url] = true
            local ext = url:match("^[^?#]*%.(%w+)$")
            table.insert(pages, { urls = { url }, ext = ext and ext:lower() or nil })
        end

        for attrs in Html.images(body) do
            local class = Html.attr(attrs, "class") or ""
            if class:find("wp-manga-chapter-img", 1, true) then
                add(Html.imageUrl(attrs))
            end
        end
        if #pages == 0 then
            -- Older or modified themes keep the pages in a reading block
            -- without the usual class.
            local start = body:find('class="reading%-content"')
            if start then
                local block = body:sub(start, math.min(#body, start + 400000))
                for attrs in Html.images(block) do
                    add(Html.imageUrl(attrs))
                end
            end
        end
        if #pages == 0 then
            return nil, _("This chapter has no pages.")
        end
        return pages
    end

    function Source:describe(item, opts)
        return item.title
    end

    return Source
end

return Madara
