package.path = "shelfsync.koplugin/?.lua;" .. package.path
local S = require("shelfsync_core")
local root, dir = "https://cwa.example", "/books"
local function uuid(i) return string.format("00000000-0000-4000-8000-%012d", i) end
local function key(i) return "urn:uuid:" .. uuid(i) end
local function entry(i, title, formats)
    local links = {}
    for _, format in ipairs(formats) do
        links[#links + 1] = '<link rel="http://opds-spec.org/acquisition" href="/opds/download/' .. i .. '/' .. format .. '/"/>'
    end
    return "<entry><id>" .. key(i) .. "</id><title>" .. title .. "</title>" .. table.concat(links) .. "</entry>"
end
local function run(xml, files, history)
    local downloads = {}
    local r = S.run({ url = root .. "/opds/shelf/1", dir = dir, formats = { "epub", "mobi" }, update_metadata = true },
        history or {}, {
            fetch = function() return xml end,
            exists = function(path) return files[path:lower()] ~= nil end,
            makePath = function() return true end,
            sanitize = function(name) return name end,
            download = function(url, path)
                local name = path:lower()
                assert(not files[name], "download would overwrite an existing path")
                downloads[#downloads + 1] = { url, path }
                files[name] = uuid(99)
                return true
            end,
            replace = function(from, to)
                files[to:lower()] = files[from:lower()]
                files[from:lower()] = nil
                return true
            end,
            readMetadata = function(path)
                local id = files[path:lower()]
                return id and "<metadata><dc:identifier>" .. id .. "</dc:identifier></metadata>"
            end,
        })
    return r, downloads
end
local function feed(...)
    return "<feed>" .. table.concat({...}) .. "</feed>"
end

local r, downloads = run(feed(entry(1, "Book", {"epub"}), entry(2, "BOOK", {"epub"})), {})
assert(#downloads == 2 and r.history[key(1)].file == "Book.epub")
assert(r.history[key(2)].file:lower() ~= "book.epub")

local local_files = { [dir .. "/book.epub"] = uuid(3) }
r, downloads = run(feed(entry(3, "Book", {"epub"})), local_files)
assert(#downloads == 0 and r.history[key(3)].file == "Book.epub")
r, downloads = run(feed(entry(4, "Book", {"epub"})), local_files)
assert(#downloads == 1 and local_files[dir .. "/book.epub"] == uuid(3))

local mobi_history = { [key(5)] = { file = "Old.mobi", meta = "old" } }
local_files = { [dir .. "/old.mobi"] = "original" }
r, downloads = run(feed(entry(5, "Old", {"epub"})), local_files, mobi_history)
assert(#downloads == 0 and #r.skipped == 1 and local_files[dir .. "/old.mobi"] == "original")
assert(r.history[key(5)].meta == "old")
r, downloads = run(feed(entry(5, "Old", {"epub", "mobi"})), local_files, mobi_history)
assert(#downloads == 1 and downloads[1][1] == root .. "/opds/download/5/mobi/")
assert(r.history[key(5)].file == "Old.mobi")

local collision = { [key(6)] = { file = "Book.epub", meta = "old" }, [key(7)] = "book.epub" }
r, downloads = run(feed(entry(6, "Book", {"epub"}), entry(7, "book", {"epub"})), local_files, collision)
assert(#downloads == 0 and #r.failed == 2 and r.history[key(6)].meta == "old")
r, downloads = run(feed(entry(8, "Unsafe", {"epub"})), {}, { [key(8)] = "../Outside.epub" })
assert(#downloads == 0 and #r.failed == 1)

r, downloads = run('<feed><link rel="next" href="https://other.example/other"/>' .. entry(1, "Book", {"epub"}) .. '</feed>', {})
assert(r.error and not r.history and #downloads == 0)
r, downloads = run('<feed>' .. entry(1, "Book", {"epub"}), {})
assert(r.error and not r.history and #downloads == 0)
assert(S.absoluteUrl("https://cwa.example", "file.epub") == "https://cwa.example/file.epub")
print("file and pagination safety tests passed")
