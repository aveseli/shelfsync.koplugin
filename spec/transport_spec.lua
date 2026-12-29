package.path = "shelfsync.koplugin/?.lua;" .. package.path
local S = require("shelfsync_core")
local home, cdn = "https://cwa.example", "https://cdn.example"
local requests, routes = {}, {}
package.loaded["socket.http"] = {
    request = function(req)
        requests[#requests + 1] = req
        local r = assert(routes[req.url], "unexpected request: " .. req.url)
        if r.body then assert(req.sink(r.body)) end
        assert(req.sink(nil))
        return 1, r.status or 200, { location = r.location }
    end,
}
package.loaded.socket = { gettime = os.time, skip = function(n, ...) return select(n + 1, ...) end }
package.loaded.socketutil = {
    set_timeout = function() end,
    reset_timeout = function() end,
    table_sink = function(chunks)
        return function(chunk)
            if chunk then chunks[#chunks + 1] = chunk end
            return 1
        end
    end,
    file_sink = function(f, err)
        if not f then return nil, err end
        return function(chunk)
            if chunk then return f:write(chunk) end
            f:close()
            return 1
        end
    end,
}
package.loaded["libs/libkoreader-lfs"] = { attributes = function(path, field)
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    f:close()
    if field == "mode" then return "file" end
    if field == "size" then return size end
end }
package.loaded.util = {}
local io_ = S.koreaderIO("reader", "test-password", nil, home .. "/opds/shelf/1")
local function path()
    local f = os.tmpname()
    assert(os.remove(f))
    return f
end
local function read(f)
    local h = assert(io.open(f, "rb")); local data = h:read("*a"); h:close(); return data
end

routes["https://CWA.example:443/opds/shelf/1"] = {body = "feed"}
assert(io_.fetch("https://CWA.example:443/opds/shelf/1") == "feed")
assert(requests[#requests].user == "reader")
assert(requests[#requests].password == "test-password")

routes[home .. "/opds/download/1/epub/"] = {status = 302, location = cdn .. "/book.epub"}
routes[cdn .. "/book.epub"] = {body = "book"}
local target = path()
assert(io_.download(home .. "/opds/download/1/epub/", target))
assert(requests[#requests - 1].user == "reader" and not requests[#requests].user and not requests[#requests].password)
assert(read(target) == "book")
os.remove(target)
assert(io_.download(cdn .. "/book.epub", target))
assert(not requests[#requests].user and not requests[#requests].password)
assert(read(target) == "book")
local n = #requests
assert(not io_.download(cdn .. "/book.epub", target) and #requests == n and read(target) == "book")
os.remove(target)
local partial = assert(io.open(target .. ".part", "wb"))
partial:write("untouched"); partial:close()
assert(io_.download(cdn .. "/book.epub", target))
assert(read(target .. ".part") == "untouched")
os.remove(target); os.remove(target .. ".part")

routes[home .. "/opds/redirect"] = {status = 302, location = cdn .. "/book.epub"}
n = #requests
assert(not io_.fetch(home .. "/opds/redirect") and #requests == n + 1)
routes[home .. "/ajax/book/example"] = {status = 302, location = home .. "/other"}
n = #requests
assert(not io_.lookup(home .. "/ajax/book/example") and #requests == n + 1)
routes[home .. "/ajax/book/missing"] = {}
assert(io_.lookup(home .. "/ajax/book/missing") == "")
n = #requests
assert(not io_.download("http://cdn.example/book.epub", target))
assert(not io_.download("file:///book.epub", target))
assert(not io_.fetch("https://reader@cwa.example/opds"))
assert(#requests == n)

local entries = {
    {path = "secondary.opf", mode = "file", size = 50},
    {path = "META-INF/container.xml", mode = "file", size = 100},
    {path = "OPS/primary.opf", mode = "file", size = 60},
}
local reads = {}
package.loaded["ffi/archiver"] = { Reader = { new = function()
    return {
        open = function() return true end,
        close = function() end,
        iterate = function()
            local i = 0
            return function() i = i + 1; return entries[i] end
        end,
        extractToMemory = function(_, name)
            reads[#reads + 1] = name
            if name == "META-INF/container.xml" then
                return '<container><rootfile full-path="OPS/primary.opf" media-type="application/oebps-package+xml"/></container>'
            end
            if name == "OPS/primary.opf" then return "<metadata><title>Primary</title></metadata>" end
            error("read the wrong OPF")
        end,
    }
end } }
local f = assert(io.open(target, "wb")); f:write("mock EPUB"); f:close()
assert(io_.readMetadata(target) == "<metadata><title>Primary</title></metadata>")
entries[3].size = 2 * 1024 * 1024
reads = {}
assert(not io_.readMetadata(target) and #reads == 1 and reads[1] == "META-INF/container.xml")
os.remove(target)

-- Stub the mounted Kindle and unlink operation: no real files are touched.
local mode = { ["/mnt/us/Books"] = "directory", ["/mnt/us/Books/Book.epub"] = "file",
    ["/mnt/us/Books/Alias.epub"] = "link", ["/mnt/us/Books/Book.sdr"] = "directory" }
package.loaded["libs/libkoreader-lfs"].symlinkattributes = function(p, field)
    if field == "mode" then return mode[p] end
end
local fs_io = S.koreaderIO(nil, nil, nil, home .. "/opds/shelf/1")
local removed, remove = {}, os.remove
os.remove = function(p) removed[#removed + 1] = p; return true end
assert(not fs_io.deleteBook("/mnt/us/Other", "Book.epub"))
assert(not fs_io.deleteBook("/mnt/us/.shelfsync-trash", "Book.epub"))
assert(not fs_io.deleteBook("/mnt/us/Books", "../Book.epub"))
assert(not fs_io.deleteBook("/mnt/us/Books", "Alias.epub"))
assert(not fs_io.deleteBook("/mnt/us/Books", "Book.sdr"))
assert(#removed == 0)
assert(fs_io.deleteBook("/mnt/us/Books/", "Book.epub") and #removed == 1 and removed[1] == "/mnt/us/Books/Book.epub")
os.remove = remove
print("transport and EPUB metadata safety tests passed")
