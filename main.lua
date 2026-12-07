--[[--
Cyrisia reader plugin for KOReader (v2.0.0).
Features:
- Cover View & List View toggle with cached WebP book covers
- Search All Titles, Trending This Month, Favorites, and Previously Downloaded
- Save series to Favorites & KOReader Collections (ReadCollection)
- Download Entire Series as a single EPUB with embedded cover image & TOC
- Download Next 20 chapters or individual chapters/EPUBs
- Resume Last Series & Continue Reading
--]]--

local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local ReadCollection = require("readcollection")
local ReaderUI = require("apps/reader/readerui")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local https = require("ssl.https")
local lfs = require("libs/libkoreader-lfs")
local ltn12 = require("ltn12")
local rapidjson = require("rapidjson")
local socketutil = require("socketutil")
local util = require("util")
local _ = require("gettext")

local CoverMenu = require("cover_menu")
local EpubBuilder = require("epub_builder")

local BASE_URL = "https://cyrisia.com"

local Cyrisia = WidgetContainer:extend{
    name = "cyrisia",
    is_doc_only = false,
}

local function urlEncode(str)
    return (tostring(str or ""):gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function ensureDir(path)
    if lfs.attributes(path, "mode") == "directory" then
        return true
    end
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= "" and lfs.attributes(parent, "mode") ~= "directory" then
        ensureDir(parent)
    end
    return lfs.mkdir(path)
end

local function sanitizeFilename(str)
    return (str or ""):gsub("[/\\:%*?\"<>|]", "_"):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
end

local function extractCookies(headers, existing_cookie)
    local jar = {}
    if existing_cookie and existing_cookie ~= "" then
        for k, v in existing_cookie:gmatch("([^;= ]+)=([^;]+)") do
            jar[k] = v
        end
    end
    if type(headers) == "table" then
        for k, v in pairs(headers) do
            if type(k) == "string" and k:lower() == "set-cookie" then
                local list = type(v) == "table" and v or { v }
                for _i, item in ipairs(list) do
                    local ck, cv = tostring(item):match("^([^=]+)=([^;]+)")
                    if ck and cv then
                        jar[ck] = cv
                    end
                end
            end
        end
    end
    local parts = {}
    for k, v in pairs(jar) do
        parts[#parts + 1] = k .. "=" .. v
    end
    return table.concat(parts, "; ")
end

local function httpRequest(opts)
    local response_body = {}
    socketutil:set_timeout(opts.block_timeout or 15, opts.total_timeout or 60)
    local req = {
        url = opts.url,
        method = opts.method or "GET",
        headers = opts.headers or {},
        sink = opts.sink or ltn12.sink.table(response_body),
    }
    if not req.headers["User-Agent"] then
        req.headers["User-Agent"] = "Mozilla/5.0 (compatible; KOReader-Cyrisia/2.0)"
    end
    if opts.body then
        req.source = ltn12.source.string(opts.body)
        req.headers["Content-Length"] = tostring(#opts.body)
    end
    local ok, code, resp_headers = https.request(req)
    socketutil:reset_timeout()

    local body_str = opts.sink and "" or table.concat(response_body)
    if not ok then
        return nil, tostring(code), resp_headers, body_str
    end
    return tonumber(code), nil, resp_headers, body_str
end

local function httpGetJson(url, cookie)
    local headers = { ["Accept"] = "application/json" }
    if cookie and cookie ~= "" then
        headers["Cookie"] = cookie
    end
    local code, err, resp_headers, body = httpRequest{ url = url, headers = headers }
    if not code or code ~= 200 then
        return nil, string.format("HTTP %s", tostring(code or err)), resp_headers
    end
    local ok, data = pcall(rapidjson.decode, body)
    if not ok or type(data) ~= "table" then
        return nil, "Failed to parse JSON", resp_headers
    end
    return data, nil, resp_headers
end

local function parseSeriesItems(body)
    local items = {}
    local ch_json = body:match('<script[^>]*id="ch%-data"[^>]*>(.-)</script>')
    if ch_json then
        local ok, parsed = pcall(rapidjson.decode, ch_json)
        if ok and type(parsed) == "table" and type(parsed.rows) == "table" then
            for _i, row in ipairs(parsed.rows) do
                if type(row) == "table" and row[1] then
                    items[#items + 1] = {
                        file = row[1],
                        title = row[2] or row[1],
                        date = row[3],
                        kind = row[1]:match("%.epub$") and "epub" or "txt",
                    }
                end
            end
        end
    end

    if #items == 0 then
        local seen = {}
        for file in body:gmatch('data%-file="([^"]+)"') do
            if not seen[file] then
                seen[file] = true
                local clean = file:gsub("%.epub$", ""):gsub("%s*%[.-%]%s*", " "):gsub("^%s+", ""):gsub("%s+$", "")
                items[#items + 1] = {
                    file = file,
                    title = clean ~= "" and clean or file,
                    kind = file:match("%.epub$") and "epub" or "txt",
                }
            end
        end
    end
    return items
end

local function buildChapterHtml(series_name, title, article_html)
    return table.concat({
        "<!DOCTYPE html>\n",
        "<html lang=\"en\">\n",
        "<head>\n",
        "  <meta charset=\"utf-8\" />\n",
        "  <title>", util.htmlEscape(series_name .. " - " .. title), "</title>\n",
        "  <style>\n",
        "    body { font-family: serif; line-height: 1.5; margin: 1em; }\n",
        "    h1 { font-size: 1.3em; margin-bottom: 0.2em; }\n",
        "    .series { font-size: 0.9em; color: #555; margin-bottom: 1.2em; }\n",
        "    p { margin: 0.6em 0; text-indent: 0; }\n",
        "  </style>\n",
        "</head>\n",
        "<body>\n",
        "  <div class=\"series\">", util.htmlEscape(series_name), "</div>\n",
        "  <h1>", util.htmlEscape(title), "</h1>\n",
        "  <hr />\n",
        article_html, "\n",
        "</body>\n",
        "</html>\n",
    })
end

local function getDefaultDownloadRoot(subdir)
    local base = G_reader_settings and G_reader_settings:readSetting("home_dir")
    if not base or base == "" then
        base = Device:isAndroid() and "/storage/emulated/0/Books" or "/mnt/us/documents"
    end
    return base:gsub("/+$", "") .. "/" .. subdir
end

function Cyrisia:init()
    self.settings_path = DataStorage:getSettingsDir() .. "/cyrisia.lua"
    self.settings = LuaSettings:open(self.settings_path)
    self.download_root = self.settings:readSetting("download_root") or getDefaultDownloadRoot("Cyrisia")
    self.titles_cache_path = DataStorage:getSettingsDir() .. "/cyrisia_titles_cache.json"
    self.cover_cache_dir = DataStorage:getSettingsDir() .. "/cyrisia_covers"
    ensureDir(self.download_root)
    ensureDir(self.cover_cache_dir)

    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

function Cyrisia:onDispatcherRegisterActions()
    Dispatcher:registerAction("cyrisia_open", {
        category = "none",
        event = "CyrisiaOpen",
        title = _("Cyrisia"),
        general = true,
    })
end

function Cyrisia:onCyrisiaOpen()
    self:openHomeMenu()
    return true
end

function Cyrisia:addToMainMenu(menu_items)
    menu_items.cyrisia = {
        text = _("Cyrisia"),
        sorting_hint = "search",
        callback = function()
            self:openHomeMenu()
        end,
    }
end

function Cyrisia:getCookie()
    return self.settings:readSetting("cookie") or ""
end

function Cyrisia:getViewMode()
    return self.settings:readSetting("view_mode") or "cover"
end

function Cyrisia:toggleViewMode()
    local next_mode = (self:getViewMode() == "cover") and "list" or "cover"
    self.settings:saveSetting("view_mode", next_mode)
    self.settings:flush()
    return next_mode
end

function Cyrisia:getCoverCachePath(series_name)
    return self.cover_cache_dir .. "/" .. sanitizeFilename(series_name) .. ".webp"
end

function Cyrisia:getCachedCover(series_name)
    local path = self:getCoverCachePath(series_name)
    local attr = lfs.attributes(path)
    if attr and attr.mode == "file" and (attr.size or 0) > 0 then
        return path
    end
    return nil
end

function Cyrisia:getCoverLoader()
    local plugin = self
    return {
        getCachedCover = function(series_name)
            return plugin:getCachedCover(series_name)
        end,
        fetchCover = function(series_name, first_file)
            return plugin:fetchCover(series_name, first_file)
        end,
    }
end

function Cyrisia:fetchCover(series_name, first_file)
    local existing = self:getCachedCover(series_name)
    if existing then return existing end

    if not first_file then
        local meta = self.settings:readSetting("series_meta") or {}
        first_file = meta[series_name] and meta[series_name].first_file
    end

    if not first_file then
        local url = BASE_URL .. "/series/" .. urlEncode(series_name)
        local code, _err, _hdrs, body = httpRequest{ url = url, block_timeout = 4, total_timeout = 8 }
        if code == 200 and body then
            local items = parseSeriesItems(body)
            if items[1] and items[1].file then
                first_file = items[1].file
            end
        end
    end

    if not first_file then
        return nil
    end

    local cover_url = string.format("%s/api/cover?series=%s&v=%s", BASE_URL, urlEncode(series_name), urlEncode(first_file))
    local code, _err, _hdrs, img_data = httpRequest{ url = cover_url, block_timeout = 4, total_timeout = 8 }
    if code == 200 and img_data and #img_data > 100 then
        local path = self:getCoverCachePath(series_name)
        local tmp = path .. ".part"
        local f = io.open(tmp, "wb")
        if f then
            f:write(img_data)
            f:close()
            os.rename(tmp, path)
            return path
        end
    end
    return nil
end

function Cyrisia:isFavorite(series_name)
    local favs = self.settings:readSetting("favorites") or {}
    for _i, name in ipairs(favs) do
        if name == series_name then return true end
    end
    return false
end

function Cyrisia:toggleFavorite(series_name)
    local favs = self.settings:readSetting("favorites") or {}
    local new_favs = {}
    local removed = false
    for _i, name in ipairs(favs) do
        if name == series_name then
            removed = true
        else
            new_favs[#new_favs + 1] = name
        end
    end
    if not removed then
        table.insert(new_favs, 1, series_name)
    end
    self.settings:saveSetting("favorites", new_favs)
    self.settings:flush()
    return not removed
end

function Cyrisia:recordDownloadedSeries(series_name, extra)
    local dl = self.settings:readSetting("downloaded_series") or {}
    local rec = dl[series_name] or {}
    rec.updated = os.time()
    if extra then
        for k, v in pairs(extra) do
            rec[k] = v
        end
    end
    dl[series_name] = rec
    self.settings:saveSetting("downloaded_series", dl)
    self.settings:flush()
end

function Cyrisia:addRecentSeries(series_name)
    local recent = self.settings:readSetting("recent_series") or {}
    local updated = { series_name }
    for _i, name in ipairs(recent) do
        if name ~= series_name and #updated < 25 then
            updated[#updated + 1] = name
        end
    end
    self.settings:saveSetting("recent_series", updated)
    self.settings:saveSetting("last_series", series_name)
    self.settings:flush()
end

function Cyrisia:getCompiledEpubPath(series_name)
    ensureDir(self.download_root)
    return self.download_root .. "/" .. sanitizeFilename(series_name) .. ".epub"
end

function Cyrisia:hasCompiledEpub(series_name)
    local path = self:getCompiledEpubPath(series_name)
    local attr = lfs.attributes(path)
    return attr ~= nil and attr.mode == "file" and (attr.size or 0) > 0, path
end

function Cyrisia:getItemPath(series_name, item)
    local dir = self.download_root .. "/" .. sanitizeFilename(series_name)
    ensureDir(dir)
    if item.kind == "epub" then
        return dir .. "/" .. sanitizeFilename(item.file)
    else
        local base = item.file:gsub("%.txt$", "")
        return dir .. "/" .. sanitizeFilename(base) .. ".html"
    end
end

function Cyrisia:isItemDownloaded(series_name, item)
    local path = self:getItemPath(series_name, item)
    local attr = lfs.attributes(path)
    return attr ~= nil and attr.mode == "file" and (attr.size or 0) > 0, path
end

function Cyrisia:fetchChapterArticle(series_name, item)
    local url = string.format("%s/read/%s/%s", BASE_URL, urlEncode(series_name), urlEncode(item.file))
    local code, err, _hdrs, body = httpRequest{ url = url }
    if not code or code ~= 200 then
        return nil, string.format("HTTP %s", tostring(code or err))
    end
    local article = body:match('<article[^>]*id="ch%-text"[^>]*>(.-)</article>')
        or body:match('<article[^>]*class="ch%-text"[^>]*>(.-)</article>')
    if not article or article == "" then
        return nil, _("Could not extract chapter text from page.")
    end
    return article, nil
end

function Cyrisia:downloadItem(series_name, item)
    local is_dl, filepath = self:isItemDownloaded(series_name, item)
    if is_dl then
        return filepath, nil
    end

    if item.kind == "epub" then
        local cookie = self:getCookie()
        if cookie == "" then
            return nil, "AUTH_REQUIRED"
        end
        local url = string.format("%s/bibi-bookshelf/%s/%s", BASE_URL, urlEncode(series_name), urlEncode(item.file))
        local tmp_path = filepath .. ".part"
        local f, ferr = io.open(tmp_path, "wb")
        if not f then
            return nil, "Cannot write file: " .. tostring(ferr)
        end
        local code, err = httpRequest{
            url = url,
            headers = {
                ["Cookie"] = cookie,
                ["Referer"] = BASE_URL .. "/",
            },
            sink = ltn12.sink.file(f),
        }
        if code == 401 or code == 403 then
            os.remove(tmp_path)
            return nil, "AUTH_REQUIRED"
        end
        if not code or code ~= 200 then
            os.remove(tmp_path)
            return nil, string.format("Download failed (HTTP %s)", tostring(code or err))
        end
        os.rename(tmp_path, filepath)
        self:recordDownloadedSeries(series_name)
        return filepath, nil
    else
        local article, err = self:fetchChapterArticle(series_name, item)
        if not article then
            return nil, err
        end
        local html = buildChapterHtml(series_name, item.title or item.file, article)
        local f, ferr = io.open(filepath, "wb")
        if not f then
            return nil, "Cannot write file: " .. tostring(ferr)
        end
        f:write(html)
        f:close()
        self:recordDownloadedSeries(series_name)
        return filepath, nil
    end
end

function Cyrisia:openFileInReader(series_name, filepath, item_file)
    if item_file then
        local last_map = self.settings:readSetting("last_item") or {}
        last_map[series_name] = item_file
        self.settings:saveSetting("last_item", last_map)
    end
    self.settings:saveSetting("last_series", series_name)
    self.settings:flush()

    for _i, m_name in ipairs({ "chapter_menu", "list_menu", "home_menu" }) do
        if self[m_name] then
            UIManager:close(self[m_name])
            self[m_name] = nil
        end
    end
    ReaderUI:showReader(filepath)
end

function Cyrisia:openItem(series_name, item)
    local is_dl, existing_path = self:isItemDownloaded(series_name, item)
    if is_dl then
        self:openFileInReader(series_name, existing_path, item.file)
        return
    end

    NetworkMgr:runWhenOnline(function()
        local msg = InfoMessage:new{ text = _("Downloading…") }
        UIManager:show(msg)
        UIManager:forceRePaint()

        local filepath, err = self:downloadItem(series_name, item)
        UIManager:close(msg)

        if not filepath then
            if err == "AUTH_REQUIRED" then
                UIManager:show(InfoMessage:new{
                    text = _("EPUB downloads require a Cyrisia login.\nUse 'Account / Login' in the Cyrisia menu first."),
                    timeout = 5,
                })
            else
                UIManager:show(InfoMessage:new{
                    text = _("Failed to load:\n") .. tostring(err),
                    timeout = 4,
                })
            end
            return
        end
        self:openFileInReader(series_name, filepath, item.file)
    end)
end

function Cyrisia:addSeriesToCollection(series_name, items)
    if not ReadCollection.coll[series_name] then
        ReadCollection:addCollection(series_name)
    end
    local added = 0
    local has_epub, epub_path = self:hasCompiledEpub(series_name)
    if has_epub then
        if not ReadCollection:isFileInCollection(epub_path, series_name) then
            ReadCollection:addItem(epub_path, series_name)
            added = added + 1
        end
    end
    if items then
        for _i, it in ipairs(items) do
            local is_dl, path = self:isItemDownloaded(series_name, it)
            if is_dl and not ReadCollection:isFileInCollection(path, series_name) then
                ReadCollection:addItem(path, series_name)
                added = added + 1
            end
        end
    end
    if added > 0 and ReadCollection.write then
        ReadCollection:write()
    end
    return added
end

function Cyrisia:downloadEntireSeriesAsEpub(series_name, items)
    NetworkMgr:runWhenOnline(function()
        local txt_items = {}
        for _i, it in ipairs(items) do
            if it.kind == "txt" then
                txt_items[#txt_items + 1] = it
            end
        end

        if #txt_items == 0 then
            -- EPUB volume series: download all missing volumes
            local ok_count = 0
            local progress = InfoMessage:new{
                text = string.format(_("Downloading %d volumes…"), #items),
            }
            UIManager:show(progress)
            UIManager:forceRePaint()
            for _i, it in ipairs(items) do
                local fp, err = self:downloadItem(series_name, it)
                if fp then
                    ok_count = ok_count + 1
                elseif err == "AUTH_REQUIRED" then
                    UIManager:close(progress)
                    UIManager:show(InfoMessage:new{
                        text = _("EPUB downloads require a Cyrisia login.\nUse 'Account / Login' in the Cyrisia menu first."),
                        timeout = 5,
                    })
                    return
                end
            end
            UIManager:close(progress)
            self:addSeriesToCollection(series_name, items)
            UIManager:show(InfoMessage:new{
                text = string.format(_("Downloaded %d / %d volumes and added to Collection \"%s\"."), ok_count, #items, series_name),
                timeout = 4,
            })
            self:showSeriesItemsMenu(series_name, items)
            return
        end

        local total = #txt_items
        local progress = InfoMessage:new{
            text = string.format(_("Downloading %d chapters for EPUB…\n(This may take a moment)"), total),
        }
        UIManager:show(progress)
        UIManager:forceRePaint()

        local chapters = {}
        for idx, it in ipairs(txt_items) do
            local is_dl, path = self:isItemDownloaded(series_name, it)
            local article
            if is_dl then
                local f = io.open(path, "rb")
                if f then
                    local raw = f:read("*a")
                    f:close()
                    article = raw:match("<hr%s*/>%s*(.-)%s*</body>") or raw
                end
            end
            if not article or article == "" then
                article = self:fetchChapterArticle(series_name, it)
                if article then
                    local html = buildChapterHtml(series_name, it.title or it.file, article)
                    local wf = io.open(path, "wb")
                    if wf then
                        wf:write(html)
                        wf:close()
                    end
                end
            end
            if article and article ~= "" then
                chapters[#chapters + 1] = {
                    title = it.title or it.file,
                    html = article,
                }
            end
            if idx % 25 == 0 then
                UIManager:close(progress)
                progress = InfoMessage:new{
                    text = string.format(_("Downloaded %d / %d chapters…"), idx, total),
                }
                UIManager:show(progress)
                UIManager:forceRePaint()
            end
        end

        local cover_path = self:fetchCover(series_name, txt_items[1].file)
        local cover_data
        if cover_path then
            local cf = io.open(cover_path, "rb")
            if cf then
                cover_data = cf:read("*a")
                cf:close()
            end
        end

        local meta_data = httpGetJson(BASE_URL .. "/api/metadata?series=" .. urlEncode(series_name), self:getCookie())
        local epub_desc = meta_data and meta_data.synopsis or nil
        local epub_genres = (meta_data and type(meta_data.genres) == "table") and meta_data.genres or nil
        local epub_author = (meta_data and meta_data.author and meta_data.author ~= "") and meta_data.author or "Cyrisia"

        local epub_path = self:getCompiledEpubPath(series_name)
        local ok, berr = EpubBuilder.buildEpub(epub_path, {
            title = series_name,
            author = epub_author,
            description = epub_desc,
            subjects = epub_genres,
            series = series_name,
            cover_data = cover_data,
            cover_ext = "webp",
            cover_mime = "image/webp",
            chapters = chapters,
        })
        UIManager:close(progress)

        if not ok then
            UIManager:show(InfoMessage:new{
                text = _("Failed to build EPUB:\n") .. tostring(berr),
                timeout = 5,
            })
            return
        end

        self:recordDownloadedSeries(series_name, {
            epub_path = epub_path,
            chapter_count = #chapters,
        })
        self:addSeriesToCollection(series_name, items)

        UIManager:show(ConfirmBox:new{
            text = string.format(_("Built %s.epub (%d chapters) with cover and added to Collection \"%s\".\n\nOpen it now?"),
                sanitizeFilename(series_name), #chapters, series_name),
            ok_text = _("Read EPUB"),
            cancel_text = _("Stay Here"),
            ok_callback = function()
                self:openFileInReader(series_name, epub_path, nil)
            end,
            cancel_callback = function()
                self:showSeriesItemsMenu(series_name, items)
            end,
        })
    end)
end

function Cyrisia:downloadBatch(series_name, items, max_count)
    NetworkMgr:runWhenOnline(function()
        local missing = {}
        for _i, item in ipairs(items) do
            if item.kind == "txt" then
                local is_dl = self:isItemDownloaded(series_name, item)
                if not is_dl then
                    missing[#missing + 1] = item
                    if #missing >= max_count then
                        break
                    end
                end
            end
        end
        if #missing == 0 then
            UIManager:show(InfoMessage:new{
                text = _("All chapters are already downloaded."),
                timeout = 3,
            })
            return
        end

        local ok_count = 0
        local progress = InfoMessage:new{
            text = string.format(_("Downloading %d chapters…"), #missing),
        }
        UIManager:show(progress)
        UIManager:forceRePaint()

        for _i, item in ipairs(missing) do
            local fp = self:downloadItem(series_name, item)
            if fp then
                ok_count = ok_count + 1
            end
        end

        UIManager:close(progress)
        UIManager:show(InfoMessage:new{
            text = string.format(_("Downloaded %d / %d chapters."), ok_count, #missing),
            timeout = 4,
        })
        self:showSeriesItemsMenu(series_name, items)
    end)
end

function Cyrisia:showSeriesItemsMenu(series_name, items)
    local item_table = {}
    local last_map = self.settings:readSetting("last_item") or {}
    local last_file = last_map[series_name]
    local resume_item = items[1]
    if last_file then
        for _i, it in ipairs(items) do
            if it.file == last_file then
                resume_item = it
                break
            end
        end
    end

    local has_epub, epub_path = self:hasCompiledEpub(series_name)
    if has_epub then
        item_table[#item_table + 1] = {
            text = _("Read Compiled Series EPUB"),
            bold = true,
            callback = function()
                self:openFileInReader(series_name, epub_path, nil)
            end,
        }
    end

    if resume_item then
        local prefix = last_file and _("Continue Reading: ") or _("Start Reading: ")
        item_table[#item_table + 1] = {
            text = prefix .. (resume_item.title or resume_item.file),
            bold = not has_epub,
            callback = function()
                self:openItem(series_name, resume_item)
            end,
        }
    end

    local is_fav = self:isFavorite(series_name)
    item_table[#item_table + 1] = {
        text = is_fav and _("★ Saved in Favorites (tap to remove)") or _("☆ Save Series to Favorites"),
        callback = function()
            local now_fav = self:toggleFavorite(series_name)
            UIManager:show(InfoMessage:new{
                text = now_fav and _("Added to Favorites.") or _("Removed from Favorites."),
                timeout = 2,
            })
            self:showSeriesItemsMenu(series_name, items)
        end,
    }

    item_table[#item_table + 1] = {
        text = string.format(_("Download Entire Series as EPUB (%d items)"), #items),
        callback = function()
            self:downloadEntireSeriesAsEpub(series_name, items)
        end,
    }

    if items[1] and items[1].kind == "txt" then
        item_table[#item_table + 1] = {
            text = _("Download Next 20 Missing Chapters (Offline)"),
            callback = function()
                self:downloadBatch(series_name, items, 20)
            end,
        }
    end

    item_table[#item_table + 1] = {
        text = _("Save Downloaded Files to KOReader Collection"),
        callback = function()
            local count = self:addSeriesToCollection(series_name, items)
            UIManager:show(InfoMessage:new{
                text = count > 0
                    and string.format(_("Added %d item(s) to Collection \"%s\"."), count, series_name)
                    or _("All downloaded items are already in this Collection (or nothing downloaded yet)."),
                timeout = 3,
            })
        end,
    }

    for _i, it in ipairs(items) do
        local is_dl = self:isItemDownloaded(series_name, it)
        local prefix = is_dl and "✓ " or ""
        local tag = (it.kind == "epub") and " [EPUB]" or ""
        item_table[#item_table + 1] = {
            text = prefix .. (it.title or it.file) .. tag,
            callback = function()
                self:openItem(series_name, it)
            end,
        }
    end

    if self.chapter_menu then
        UIManager:close(self.chapter_menu)
    end
    self.chapter_menu = Menu:new{
        title = series_name,
        item_table = item_table,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
    }
    UIManager:show(self.chapter_menu)
end

function Cyrisia:openSeries(series_name)
    NetworkMgr:runWhenOnline(function()
        local msg = InfoMessage:new{ text = _("Loading series…") }
        UIManager:show(msg)
        UIManager:forceRePaint()

        local url = BASE_URL .. "/series/" .. urlEncode(series_name)
        local code, err, _hdrs, body = httpRequest{ url = url }
        UIManager:close(msg)

        if not code or code ~= 200 then
            UIManager:show(InfoMessage:new{
                text = string.format(_("Failed to load series (HTTP %s)"), tostring(code or err)),
                timeout = 4,
            })
            return
        end

        local items = parseSeriesItems(body)
        if #items == 0 then
            UIManager:show(InfoMessage:new{
                text = _("No chapters or volumes found for this series."),
                timeout = 3,
            })
            return
        end

        if items[1] and items[1].file then
            local meta = self.settings:readSetting("series_meta") or {}
            meta[series_name] = meta[series_name] or {}
            meta[series_name].first_file = items[1].file
            self.settings:saveSetting("series_meta", meta)
        end

        self:addRecentSeries(series_name)
        self:showSeriesItemsMenu(series_name, items)
    end)
end

function Cyrisia:openSeriesListMenu(title, series_entries)
    local item_table = {}
    for _i, entry in ipairs(series_entries) do
        local s_name = type(entry) == "table" and entry.series_name or entry
        local label = type(entry) == "table" and (entry.label or s_name) or s_name
        local first_file = type(entry) == "table" and entry.first_file or nil
        item_table[#item_table + 1] = {
            text = label,
            series_name = s_name,
            first_file = first_file,
            callback = function()
                self:openSeries(s_name)
            end,
        }
    end

    if self.list_menu then
        UIManager:close(self.list_menu)
    end
    self.list_menu = CoverMenu:new{
        title = title,
        item_table = item_table,
        show_cover = (self:getViewMode() == "cover"),
        cover_loader = self:getCoverLoader(),
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
    }
    UIManager:show(self.list_menu)
end

function Cyrisia:getTitles(force_refresh)
    if not force_refresh and self.titles_cache then
        return self.titles_cache, nil
    end
    if not force_refresh then
        local attr = lfs.attributes(self.titles_cache_path)
        if attr and (os.time() - (attr.modification or 0)) < 86400 then
            local f = io.open(self.titles_cache_path, "rb")
            if f then
                local content = f:read("*a")
                f:close()
                local ok, data = pcall(rapidjson.decode, content)
                if ok and type(data) == "table" and #data > 0 then
                    self.titles_cache = data
                    return data, nil
                end
            end
        end
    end

    local code, err, _hdrs, body = httpRequest{ url = BASE_URL .. "/api/titles" }
    if not code or code ~= 200 then
        return nil, string.format("HTTP %s", tostring(code or err))
    end
    local ok, data = pcall(rapidjson.decode, body)
    if not ok or type(data) ~= "table" then
        return nil, "Failed to parse titles JSON"
    end
    local f = io.open(self.titles_cache_path, "wb")
    if f then
        f:write(body)
        f:close()
    end
    self.titles_cache = data
    return data, nil
end

function Cyrisia:promptSearch()
    local dialog
    dialog = InputDialog:new{
        title = _("Search Cyrisia"),
        input = "",
        input_hint = _("Enter title keywords…"),
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Search"),
                    is_enter_default = true,
                    callback = function()
                        local query = (dialog:getInputText() or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        if query == "" then return end

                        NetworkMgr:runWhenOnline(function()
                            local msg = InfoMessage:new{ text = _("Searching Cyrisia catalog…") }
                            UIManager:show(msg)
                            UIManager:forceRePaint()

                            local titles, err = self:getTitles(false)
                            UIManager:close(msg)

                            if not titles then
                                UIManager:show(InfoMessage:new{
                                    text = _("Search failed:\n") .. tostring(err),
                                    timeout = 4,
                                })
                                return
                            end

                            local matches = {}
                            for _i, entry in ipairs(titles) do
                                local name = type(entry) == "table" and entry[1] or entry
                                if type(name) == "string" and name:lower():find(query, 1, true) then
                                    matches[#matches + 1] = { series_name = name }
                                    if #matches >= 100 then break end
                                end
                            end

                            if #matches == 0 then
                                UIManager:show(InfoMessage:new{
                                    text = _("No matching titles found."),
                                    timeout = 3,
                                })
                                return
                            end

                            self:openSeriesListMenu(string.format(_("Results for \"%s\" (%d)"), query, #matches), matches)
                        end)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Cyrisia:openTrending()
    NetworkMgr:runWhenOnline(function()
        local msg = InfoMessage:new{ text = _("Loading trending series…") }
        UIManager:show(msg)
        UIManager:forceRePaint()

        local data, err = httpGetJson(BASE_URL .. "/api/trending-month", self:getCookie())
        UIManager:close(msg)

        if not data or type(data.trending) ~= "table" then
            UIManager:show(InfoMessage:new{
                text = _("Failed to load trending:\n") .. tostring(err),
                timeout = 4,
            })
            return
        end

        local entries = {}
        for _i, row in ipairs(data.trending) do
            if row.series_name then
                entries[#entries + 1] = { series_name = row.series_name }
            end
        end
        self:openSeriesListMenu(_("Trending This Month"), entries)
    end)
end

function Cyrisia:openFavorites()
    local favs = self.settings:readSetting("favorites") or {}
    if #favs == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No favorites yet.\nOpen any series and tap 'Save Series to Favorites'."),
            timeout = 4,
        })
        return
    end
    local entries = {}
    for _i, name in ipairs(favs) do
        entries[#entries + 1] = { series_name = name }
    end
    self:openSeriesListMenu(_("Favorites"), entries)
end

function Cyrisia:openPreviouslyDownloaded()
    local dl = self.settings:readSetting("downloaded_series") or {}
    local entries = {}
    for name, info in pairs(dl) do
        local has_epub = self:hasCompiledEpub(name)
        local suffix = has_epub and " [EPUB Ready]" or ""
        entries[#entries + 1] = {
            series_name = name,
            label = name .. suffix,
            updated = info.updated or 0,
        }
    end
    table.sort(entries, function(a, b)
        return (a.updated or 0) > (b.updated or 0)
    end)

    if #entries == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No downloaded series yet."),
            timeout = 3,
        })
        return
    end
    self:openSeriesListMenu(_("Previously Downloaded"), entries)
end

function Cyrisia:promptLogin()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Cyrisia Login (for EPUBs)"),
        fields = {
            {
                text = self.settings:readSetting("email") or "",
                hint = _("Email"),
            },
            {
                text = "",
                hint = _("Password"),
                text_type = "password",
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Login"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dialog:getFields()
                        local email = (fields[1] or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        local password = fields[2] or ""
                        UIManager:close(dialog)
                        if email == "" or password == "" then return end

                        NetworkMgr:runWhenOnline(function()
                            local msg = InfoMessage:new{ text = _("Signing in to Cyrisia…") }
                            UIManager:show(msg)
                            UIManager:forceRePaint()

                            local csrf_data, csrf_err, csrf_headers = httpGetJson(BASE_URL .. "/api/account/csrf")
                            if not csrf_data or not csrf_data.csrf then
                                UIManager:close(msg)
                                UIManager:show(InfoMessage:new{
                                    text = _("Failed to get CSRF token:\n") .. tostring(csrf_err),
                                    timeout = 4,
                                })
                                return
                            end

                            local cookie = extractCookies(csrf_headers, "")
                            local payload = rapidjson.encode({ email = email, password = password })
                            local code, lerr, login_headers, body = httpRequest{
                                url = BASE_URL .. "/api/account/login",
                                method = "POST",
                                headers = {
                                    ["Content-Type"] = "application/json",
                                    ["x-csrf-token"] = csrf_data.csrf,
                                    ["Cookie"] = cookie,
                                    ["Referer"] = BASE_URL .. "/",
                                },
                                body = payload,
                            }
                            UIManager:close(msg)

                            if code == 200 then
                                local final_cookie = extractCookies(login_headers, cookie)
                                self.settings:saveSetting("email", email)
                                self.settings:saveSetting("cookie", final_cookie)
                                self.settings:flush()
                                UIManager:show(InfoMessage:new{
                                    text = _("Signed in to Cyrisia! EPUB downloads are now enabled."),
                                    timeout = 3,
                                })
                            else
                                UIManager:show(InfoMessage:new{
                                    text = string.format(_("Login failed (HTTP %s):\n%s"), tostring(code or lerr), tostring(body)),
                                    timeout = 5,
                                })
                            end
                        end)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Cyrisia:openHomeMenu()
    local item_table = {}

    local last_series = self.settings:readSetting("last_series")
    if last_series and last_series ~= "" then
        item_table[#item_table + 1] = {
            text = _("Resume Last Series: ") .. last_series,
            series_name = last_series,
            bold = true,
            callback = function()
                self:openSeries(last_series)
            end,
        }
    end

    item_table[#item_table + 1] = {
        text = _("Search All Titles"),
        bold = true,
        callback = function()
            self:promptSearch()
        end,
    }
    item_table[#item_table + 1] = {
        text = _("Trending This Month"),
        callback = function()
            self:openTrending()
        end,
    }
    item_table[#item_table + 1] = {
        text = _("Favorites"),
        callback = function()
            self:openFavorites()
        end,
    }
    item_table[#item_table + 1] = {
        text = _("Previously Downloaded"),
        callback = function()
            self:openPreviouslyDownloaded()
        end,
    }
    item_table[#item_table + 1] = {
        text = (self:getViewMode() == "cover")
            and _("View Mode: Cover View (tap for List)")
            or _("View Mode: List View (tap for Cover)"),
        callback = function()
            self:toggleViewMode()
            self:openHomeMenu()
        end,
    }
    item_table[#item_table + 1] = {
        text = (self:getCookie() ~= "") and _("Account / Re-login (Signed in)") or _("Account / Login (for EPUBs)"),
        callback = function()
            self:promptLogin()
        end,
    }

    local recent = self.settings:readSetting("recent_series") or {}
    for _i, name in ipairs(recent) do
        item_table[#item_table + 1] = {
            text = _("Recent: ") .. name,
            series_name = name,
            callback = function()
                self:openSeries(name)
            end,
        }
    end

    if self.home_menu then
        UIManager:close(self.home_menu)
    end
    self.home_menu = CoverMenu:new{
        title = _("Cyrisia"),
        item_table = item_table,
        show_cover = (self:getViewMode() == "cover"),
        cover_loader = self:getCoverLoader(),
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
    }
    UIManager:show(self.home_menu)
end

return Cyrisia
