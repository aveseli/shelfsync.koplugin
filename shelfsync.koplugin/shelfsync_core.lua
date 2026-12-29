--[[--
Shelf sync core: reads an OPDS acquisition feed (e.g. a Calibre-Web shelf)
and downloads the books that haven't been downloaded before. Books whose
metadata changed on the server are downloaded again, replacing the old file.

Runs in a subprocess, so it is allowed to block. The optional CWA mirror
moves confirmed deletions to the device trash unless permanent mode is enabled.

@module shelfsync_core
--]]

local ShelfSync = {}
local Files = require("shelfsync_files")

local MAX_PAGES = 50
local MAX_EPUB_ENTRIES = 20000
local MAX_EPUB_METADATA_BYTES = 1024 * 1024

-- Formats whose embedded metadata can be compared by a deep check
local DEEP_CHECK_FORMATS = { epub = true, kepub = true }

local MIME_FORMAT = {
    ["application/epub+zip"] = "epub",
    ["application/kepub+zip"] = "kepub",
    ["application/pdf"] = "pdf",
    ["application/x-mobi8-ebook"] = "azw3",
    ["application/x-mobipocket-ebook"] = "mobi",
    ["application/vnd.amazon.ebook"] = "azw",
    ["application/x-cbz"] = "cbz",
    ["application/vnd.comicbook+zip"] = "cbz",
    ["application/x-cbr"] = "cbr",
    ["application/x-fictionbook+xml"] = "fb2",
    ["application/rtf"] = "rtf",
    ["text/plain"] = "txt",
}

-- On-disk extension, where it differs from the format name
local FILE_EXT = {
    kepub = "kepub.epub",
}

local ENTITIES = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }

-- 32-bit FNV-1a, to keep metadata fingerprints short
local function hash(str)
    local bit = require("bit")
    local h = 2166136261
    for i = 1, #str do
        h = bit.bxor(h, str:byte(i))
        h = bit.tobit(h * 16777619 % 4294967296)
    end
    return bit.tohex(h)
end

local function utf8char(cp)
    if not cp or cp < 1 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then
        return "\239\191\189"
    elseif cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000), 0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    end
    return string.char(0xF0 + math.floor(cp / 0x40000), 0x80 + math.floor(cp / 0x1000) % 0x40,
                       0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

local function decodeXml(s)
    if not s then return nil end
    s = s:gsub("<!%[CDATA%[(.-)%]%]>", "%1")
    s = s:gsub("&#[xX](%x+);", function(h) return utf8char(tonumber(h, 16)) end)
    s = s:gsub("&#(%d+);", function(d) return utf8char(tonumber(d)) end)
    s = s:gsub("&(%a+);", ENTITIES) -- unknown entities are left alone
    s = s:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
    return s
end

local function parseAttrs(str)
    local attrs = {}
    for key, _, value in str:gmatch("([%w:_%-]+)%s*=%s*([\"'])(.-)%2") do
        attrs[key] = decodeXml(value)
    end
    return attrs
end

-- Compare normalized HTTP origins. Reject userinfo and characters whose
-- interpretation can differ between URI parsers.
function ShelfSync.origin(url)
    if type(url) ~= "string" or url:find("[%c%s\\]") then return nil end
    local scheme, authority = url:match("^(%a+)://([^/?#]+)")
    if not scheme then return nil end
    scheme = scheme:lower()
    if scheme ~= "http" and scheme ~= "https" then return nil end
    local host, port = authority:match("^(%[[%x:.]+%]):(%d+)$")
    if not host then host, port = authority:match("^([%w_.%-]+):(%d+)$") end
    host = host or authority:match("^(%[[%x:.]+%])$") or authority:match("^([%w_.%-]+)$")
    if not host then return nil end
    port = port and tonumber(port) or (scheme == "https" and 443 or 80)
    if port < 1 or port > 65535 then return nil end
    return scheme .. "://" .. host:lower() .. ":" .. port
end

function ShelfSync.absoluteUrl(base, href)
    if href:match("^%a[%w+.%-]*:") then
        return href
    end
    local scheme, authority, path = base:match("^(%a[%w+.%-]*:)//([^/?#]*)([^?#]*)")
    if not scheme then
        return href
    end
    if href:sub(1, 2) == "//" then
        return scheme .. href
    elseif href:sub(1, 1) == "/" then
        return scheme .. "//" .. authority .. href
    elseif href:sub(1, 1) == "?" then
        return scheme .. "//" .. authority .. path .. href
    end
    local directory = path == "" and "/" or path:gsub("[^/]*$", "")
    return scheme .. "//" .. authority .. directory .. href
end

local function formatOf(href, mime)
    -- Calibre-Web: /opds/download/<book_id>/<format>/
    local fmt = href:match("/download/%d+/([%w_]+)/?$") or href:match("/download/%d+/([%w_]+)/?%?")
    if fmt then
        return fmt:lower()
    end
    if mime then
        return MIME_FORMAT[mime:lower():match("^[^;%s]+")]
    end
end

--- Parses one page of an OPDS feed.
-- @treturn table { entries = { {id, title, authors, links} }, next_url }
function ShelfSync.parseFeed(xml, base_url)
    local feed = { entries = {} }
    local outside = xml:gsub("<entry[%s>].-</entry>", "")
    for attrs in outside:gmatch("<link%s(.-)/?>") do
        local a = parseAttrs(attrs)
        if a.rel == "next" and a.href then
            feed.next_url = ShelfSync.absoluteUrl(base_url, a.href)
        end
    end
    for body in xml:gmatch("<entry[%s>](.-)</entry>") do
        local entry = {
            id = decodeXml(body:match("<id>(.-)</id>") or body:match("<id%s[^>]*>(.-)</id>")),
            title = decodeXml(body:match("<title[^>]*>(.-)</title>")) or "",
            authors = {},
            links = {},
            tags = {},
            languages = {},
            summary = decodeXml(body:match("<summary[^>]*>(.-)</summary>")),
            published = decodeXml(body:match("<published[^>]*>(.-)</published>")),
            publisher = decodeXml((body:match("<publisher[%s>].-</publisher>") or ""):match("<name[^>]*>(.-)</name>")),
        }
        for attrs in body:gmatch("<category%s(.-)/?>") do
            local a = parseAttrs(attrs)
            table.insert(entry.tags, a.label or a.term or "")
        end
        for lang in body:gmatch("<dcterms:language[^>]*>(.-)</dcterms:language>") do
            table.insert(entry.languages, decodeXml(lang))
        end
        for author in body:gmatch("<author[%s>].-</author>") do
            local name = decodeXml(author:match("<name[^>]*>(.-)</name>"))
            if name and name ~= "" then
                table.insert(entry.authors, name)
            end
        end
        for attrs in body:gmatch("<link%s(.-)/?>") do
            local a = parseAttrs(attrs)
            if a.href and a.rel and a.rel:find("http://opds-spec.org/acquisition", 1, true) then
                local href = ShelfSync.absoluteUrl(base_url, a.href)
                table.insert(entry.links, { href = href, format = formatOf(href, a.type), length = a.length })
            end
        end
        if entry.id == "" then
            entry.id = nil
        end
        table.insert(feed.entries, entry)
    end
    return feed
end

--- Splits "epub, azw3 pdf" into { "epub", "azw3", "pdf" }.
function ShelfSync.parseFormats(str)
    local formats = {}
    for fmt in (str or ""):lower():gmatch("[%w_]+") do
        table.insert(formats, fmt)
    end
    return formats
end

--- Returns the acquisition link in the most preferred format, or nil.
-- With no preferred formats, any link with a known format will do.
function ShelfSync.pickLink(entry, formats)
    for _, fmt in ipairs(formats) do
        for _, link in ipairs(entry.links) do
            if link.format == fmt then
                return link
            end
        end
    end
    if #formats == 0 then
        for _, link in ipairs(entry.links) do
            if link.format then
                return link
            end
        end
    end
end

--- Fingerprint of everything the feed tells us about a book. Calibre-Web's feed
-- has no "last modified" date, so a changed fingerprint is how edits are noticed.
function ShelfSync.metaFingerprint(entry, link)
    return hash(table.concat({
        entry.title or "",
        table.concat(entry.authors, "\31"),
        table.concat(entry.tags, "\31"),
        table.concat(entry.languages, "\31"),
        entry.summary or "",
        entry.publisher or "",
        entry.published or "",
        link.format or "",
        link.length or "",
    }, "\30"))
end

function ShelfSync.fileName(entry, link)
    local name = entry.title ~= "" and entry.title or "Untitled"
    if entry.authors[1] then
        name = entry.authors[1] .. " - " .. name
    end
    return name .. "." .. (FILE_EXT[link.format] or link.format)
end

local function chooseFilename(cfg, io_, owners, key, entry, link)
    local base = ShelfSync.fileName(entry, link)
    local uuid = Files.uuidOf(key)
    for attempt = 0, 16 do
        local candidate = base
        if attempt > 0 then
            -- Put the disambiguator first so filename truncation can't cut it off.
            local tag = hash(key) .. (attempt == 1 and "" or "-" .. attempt)
            candidate = "[" .. tag .. "] " .. candidate
        end
        local file = io_.sanitize(candidate, cfg.dir)
        if Files.format(file) == link.format then
            local owner = owners[file:lower()]
            if owner == nil or owner == key then
                local path = cfg.dir .. "/" .. file
                if not io_.exists(path) then return file, path, false end
                if DEEP_CHECK_FORMATS[link.format] and uuid and io_.readMetadata
                        and (not io_.isFile or io_.isFile(path))
                        and Files.matchesEpub(io_.readMetadata(path), uuid) then
                    return file, path, true -- Only adopt an existing file with confirmed identity.
                end
            end
        end
    end
end

--- Runs one sync.
-- With cfg.deep_check, books already downloaded are fetched again and replaced if
-- the metadata inside the file differs. That catches edits the feed doesn't show,
-- such as the series.
-- @tparam table cfg { url, dir, formats, update_metadata, deep_check }
-- @tparam table history book id -> { file, meta }, for books downloaded before
-- @tparam table io_ { fetch(url), download(url, path), exists(path), makePath(dir), sanitize(name, dir),
--                     readMetadata(path), replace(from, to), remove(path), progress(text) }
-- @treturn table { error, unreachable, total, downloaded = {titles}, updated = {{title, path}},
--                  failed = {msgs}, skipped = {titles}, checked, timings = {lines}, history }
function ShelfSync.run(cfg, history, io_)
    local result = { total = 0, checked = 0, downloaded = {}, updated = {}, failed = {}, skipped = {}, timings = {} }
    local now = io_.now or os.time
    local started = now()
    local function timing(what, since, bytes)
        local secs = now() - since
        local line = string.format("%.1fs %s", secs, what)
        if bytes and secs > 0 then
            line = line .. string.format(" (%.0f KB, %.0f KB/s)", bytes / 1024, bytes / 1024 / secs)
        end
        table.insert(result.timings, line)
    end

    local function progress(text)
        if io_.progress then io_.progress(text) end
    end
    progress("Checking shelf…")

    local origin = ShelfSync.origin(cfg.url)
    if not origin then
        result.error = "Invalid shelf address"
        return result
    end
    local entries, seen, present, pages = {}, {}, {}, 0
    local page_url = cfg.url
    while page_url and not seen[page_url] and pages < MAX_PAGES do
        if ShelfSync.origin(page_url) ~= origin then
            result.error = "OPDS pagination left the configured server"
            return result
        end
        seen[page_url] = true
        pages = pages + 1
        local fetch_start = now()
        local body, err, unreachable = io_.fetch(page_url)
        timing("feed page " .. pages, fetch_start, body and #body)
        if not body then
            result.error = err or "Could not read the OPDS feed"
            result.unreachable = unreachable
            return result
        end
        if not body:find("<feed[%s>]") or not body:match("</feed>%s*$") then
            result.error = "Not a complete OPDS feed"
            return result
        end
        local feed = ShelfSync.parseFeed(body, page_url)
        for _, entry in ipairs(feed.entries) do
            table.insert(entries, entry)
            if entry.id then present[entry.id] = true end
        end
        page_url = feed.next_url
    end
    if page_url then
        result.error = "OPDS pagination did not complete (loop or page limit)"
        return result
    end

    if not io_.makePath(cfg.dir) then
        result.error = "Could not create folder: " .. cfg.dir
        return result
    end

    -- Reserve historical paths, including books no longer on the shelf. Older
    -- versions could map two books to one pathname; don't update either copy.
    local owners = {}
    for key, item in pairs(history) do
        item = Files.historyItem(item)
        if item and Files.safeName(item.file) then
            local name = item.file:lower()
            if owners[name] == nil then owners[name] = key else owners[name] = false end
        end
    end

    local function updateFile(entry, link, prev, path, step)
        local meta = ShelfSync.metaFingerprint(entry, link)
        local changed = prev.meta and prev.meta ~= meta
        local deep = cfg.deep_check and DEEP_CHECK_FORMATS[link.format] and io_.readMetadata
        local signature = prev.signature
        if io_.isFile and io_.exists(path) and not io_.isFile(path) then
            table.insert(result.failed, entry.title .. ": destination is not a regular file; left unchanged")
            return prev
        end
        -- A book intentionally deleted on the device stays deleted.
        if cfg.update_metadata and (changed or deep) and io_.exists(path) then
            progress((changed and "Updating" or "Checking") .. step)
            local tmp = path .. ".new"
            local dl_start = now()
            local ok, err = io_.download(link.href, tmp)
            timing((changed and "update: " or "check: ") .. entry.title, dl_start,
                ok and io_.size and io_.size(tmp))
            if ok then
                local replace = changed
                if not replace then
                    result.checked = result.checked + 1
                    local old_meta, new_meta = io_.readMetadata(path), io_.readMetadata(tmp)
                    replace = old_meta ~= nil and new_meta ~= nil and old_meta ~= new_meta
                end
                if not replace then
                    io_.remove(tmp)
                elseif io_.replace(tmp, path) then
                    signature = not DEEP_CHECK_FORMATS[link.format] and io_.signature and io_.signature(path) or nil
                    table.insert(result.updated, { title = entry.title, path = path })
                else
                    io_.remove(tmp)
                    ok, err = false, "Could not replace file"
                end
            end
            if not ok then
                table.insert(result.failed, entry.title .. ": " .. tostring(err))
                if changed then meta = prev.meta end -- Retry next time.
            end
        end
        return { file = prev.file, meta = meta, signature = signature }
    end

    -- The mirror may keep tracking files no longer on the shelf. In ordinary
    -- sync, a book removed from the shelf is forgotten.
    local new_history, processed = {}, {}
    for i, entry in ipairs(entries) do
        local preferred = ShelfSync.pickLink(entry, cfg.formats)
        local key = entry.id or (preferred and preferred.href)
        local step = string.format(" %s (%d/%d)", entry.title, i, #entries)
        if not key then
            table.insert(result.skipped, entry.title)
        elseif not processed[key] then
            processed[key] = true
            local prev = Files.historyItem(history[key])
            if prev then
                new_history[key] = prev
                local format = Files.format(prev.file)
                if not format or owners[prev.file:lower()] ~= key then
                    table.insert(result.failed, entry.title .. ": unsafe or shared local filename; left unchanged")
                else
                    -- Changing the preferred or available format must never put
                    -- e.g. EPUB bytes in a .mobi file or detach reading progress.
                    local same_format = ShelfSync.pickLink(entry, { format })
                    if same_format then
                        result.total = result.total + 1
                        new_history[key] = updateFile(entry, same_format, prev, cfg.dir .. "/" .. prev.file, step)
                    else
                        table.insert(result.skipped, entry.title .. " (local " .. format .. " no longer offered; kept)")
                    end
                end
            elseif preferred then
                result.total = result.total + 1
                local filename, path, exists = chooseFilename(cfg, io_, owners, key, entry, preferred)
                if not filename then
                    table.insert(result.failed, entry.title .. ": could not reserve a unique filename")
                else
                    local ok, err = true, nil
                    local signature
                    if not exists then
                        progress("Downloading" .. step)
                        local dl_start = now()
                        ok, err = io_.download(preferred.href, path)
                        timing("download: " .. entry.title, dl_start, ok and io_.size and io_.size(path))
                        if ok then
                            signature = not DEEP_CHECK_FORMATS[preferred.format] and io_.signature and io_.signature(path) or nil
                            table.insert(result.downloaded, entry.title)
                        end
                    end
                    if ok then
                        owners[filename:lower()] = key
                        new_history[key] = { file = filename, meta = ShelfSync.metaFingerprint(entry, preferred), signature = signature }
                    else
                        table.insert(result.failed, entry.title .. ": " .. tostring(err))
                    end
                end
            else
                table.insert(result.skipped, entry.title)
            end
        end
    end
    if cfg.mirror_trash then
        require("shelfsync_mirror").reconcile(cfg, history, new_history, present, io_, result)
    end
    timing("total", started)
    result.history = new_history
    return result
end

--- File and network access for ShelfSync.run, using KOReader's libraries.
function ShelfSync.koreaderIO(username, password, progress_file, shelf_url)
    local http = require("socket.http")
    local lfs = require("libs/libkoreader-lfs")
    local socket = require("socket")
    local socketutil = require("socketutil")
    local util = require("util")
    local attributes = lfs.symlinkattributes or lfs.attributes
    local shelf_origin = ShelfSync.origin(shelf_url)

    if username == "" then username = nil end
    if password == "" then password = nil end

    -- Errors that mean the server can't be reached at all (e.g. away from home)
    local function isUnreachable(err)
        err = tostring(err)
        return err == "timeout" or err:find("refused", 1, true) or err:find("unreachable", 1, true)
            or err:find("host or service not provided", 1, true) or err:find("No route", 1, true)
    end

    -- Anchor authentication to the configured server, not to the URL that
    -- a feed or redirect supplied. Public external downloads stay anonymous.
    local function request(req_url, make_sink, block_timeout, total_timeout, stay_on_server, no_redirect)
        if not shelf_origin then return nil, "Invalid shelf address" end
        local https = shelf_origin:match("^https:") ~= nil
        local use_credentials = true
        for _ = 1, 5 do
            local origin = ShelfSync.origin(req_url)
            if not origin then return nil, "Invalid HTTP URL" end
            local same_origin = origin == shelf_origin
            if stay_on_server and not same_origin then return nil, "Request left the configured server" end
            if https and origin:match("^http:") then return nil, "Refused insecure HTTP request" end
            https = https or origin:match("^https:") ~= nil
            use_credentials = use_credentials and same_origin
            socketutil:set_timeout(block_timeout, total_timeout)
            local sink, sink_error = make_sink()
            if not sink then
                socketutil:reset_timeout()
                return nil, sink_error or "Could not open download file"
            end
            local code, headers, status = socket.skip(1, http.request{
                url = req_url,
                method = "GET",
                headers = {
                    ["Accept-Encoding"] = "identity",
                    ["User-Agent"] = socketutil.USER_AGENT,
                },
                sink = sink,
                user = use_credentials and username or nil,
                password = use_credentials and password or nil,
                redirect = false,
            })
            socketutil:reset_timeout()
            if type(code) ~= "number" then
                return nil, tostring(code or status or "network error"), isUnreachable(code)
            end
            local location = headers and headers.location
            if code >= 300 and code < 400 and location then
                if no_redirect then return nil, "Unexpected redirect" end
                req_url = ShelfSync.absoluteUrl(req_url, location)
            elseif code == 200 then
                return true
            elseif code == 401 or code == 403 then
                return nil, "Login rejected (HTTP " .. code .. ")"
            else
                return nil, status or ("HTTP " .. code)
            end
        end
        return nil, "Too many redirects"
    end

    local io_ = {}

    -- The UI process polls this file to show what the sync is doing
    function io_.progress(text)
        local f = progress_file and io.open(progress_file, "w")
        if f then
            f:write(text)
            f:close()
        end
    end

    function io_.fetch(feed_url, no_redirect)
        local chunks
        local ok, err, unreachable = request(feed_url, function()
            chunks = {}
            return socketutil.table_sink(chunks)
        end, 5, 60, true, no_redirect) -- short connect timeout: fail fast when away from home
        if not ok then
            return nil, err, unreachable
        end
        return table.concat(chunks)
    end

    function io_.lookup(url)
        return io_.fetch(url, true)
    end

    function io_.download(book_url, path)
        if attributes(path, "mode") then return nil, "Download destination already exists" end
        local part = path .. ".part"
        for i = 1, 16 do
            if not attributes(part, "mode") then break end
            part = path .. ".part-" .. i
        end
        if attributes(part, "mode") then return nil, "No free temporary download path" end
        local handle, owned_part
        local function closeHandle()
            if handle then pcall(handle.close, handle); handle = nil end
        end
        local ok, err = request(book_url, function()
            closeHandle()
            local open_error
            handle, open_error = io.open(part, "wb")
            owned_part = owned_part or handle ~= nil
            return socketutil.file_sink(handle, open_error)
        end, socketutil.FILE_BLOCK_TIMEOUT, 900)
        closeHandle()
        if ok and (lfs.attributes(part, "size") or 0) > 0 and not attributes(path, "mode")
                and os.rename(part, path) then
            return true
        end
        if owned_part then os.remove(part) end
        return nil, err or "Could not save file"
    end

    io_.now = socket.gettime

    function io_.size(path)
        return lfs.attributes(path, "size")
    end

    function io_.exists(path)
        return attributes(path, "mode") ~= nil
    end

    function io_.isFile(path)
        return attributes(path, "mode") == "file"
    end

    function io_.replace(from, to)
        if not io_.isFile(from) or not io_.isFile(to) then return false end
        return os.rename(from, to) and true or false
    end

    function io_.remove(path)
        os.remove(path)
    end

    function io_.signature(path)
        local size = lfs.attributes(path, "size")
        local ok, digest = pcall(util.partialMD5, path)
        if size and ok and digest then return tostring(size) .. ":" .. digest end
    end

    function io_.archive(path, trash, uuid, file)
        -- Never overwrite an earlier trash entry, and don't move directories or sidecars.
        local target_dir = trash .. "/" .. uuid
        local target = target_dir .. "/" .. file
        if attributes(path, "mode") ~= "file" or attributes(target, "mode") then return false end
        for _, dir in ipairs({ trash, target_dir }) do
            local mode = attributes(dir, "mode")
            if mode and mode ~= "directory" then return false end
        end
        if not io_.makePath(target_dir) then return false end
        return os.rename(path, target) and true or false
    end

    function io_.deleteBook(dir, file)
        local root = Files.kindleRoot(dir)
        if not root or not Files.safeName(file) then return false end
        local books = root .. "/Books"
        local path = books .. "/" .. file
        if attributes(books, "mode") ~= "directory" or not io_.isFile(path) then return false end
        return os.remove(path) and true or false
    end

    -- Use the package named by container.xml, not an arbitrary .opf entry.
    -- Reader:extractToMemory allocates the uncompressed entry size up front.
    function io_.readMetadata(path)
        if not io_.isFile(path) then return nil end
        local ok, Archiver = pcall(require, "ffi/archiver")
        if not ok then return nil end
        local arc = Archiver.Reader:new()
        if not arc:open(path) then return nil end
        local function readEntry(name)
            local count = 0
            for entry in arc:iterate() do
                count = count + 1
                if count > MAX_EPUB_ENTRIES then return nil end
                if entry.path == name then
                    if entry.mode ~= "file" or entry.size < 1 or entry.size > MAX_EPUB_METADATA_BYTES then
                        return nil
                    end
                    return arc:extractToMemory(name)
                end
            end
        end
        local container = readEntry("META-INF/container.xml")
        local opf
        for tag, attrs in (container or ""):gmatch("<([%w_:.-]+)%s(.-)/?>") do
            if tag:gsub("^.-:", "") == "rootfile" then
                local a = parseAttrs(attrs)
                if a["media-type"] == "application/oebps-package+xml" and a["full-path"] then
                    opf = readEntry(a["full-path"])
                    break
                end
            end
        end
        arc:close()
        return opf and opf:match("<[%w:]*metadata[%s>].-</[%w:]*metadata>")
    end

    function io_.makePath(dir)
        if lfs.attributes(dir, "mode") == "directory" then
            return true
        end
        util.makePath(dir)
        return lfs.attributes(dir, "mode") == "directory"
    end

    function io_.sanitize(name, dir)
        return util.getSafeFilename(name, dir)
    end

    return io_
end

return ShelfSync
