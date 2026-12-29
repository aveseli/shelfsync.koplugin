package.path = "shelfsync.koplugin/?.lua;" .. package.path
local S = require("shelfsync_core")
local root, dir = "http://cwa.local:8083", "/mnt/us/Books"
local u, key = {}, {}
for i = 1, 9 do
    u[i] = string.format("00000000-0000-4000-8000-%012d", i)
    key[i] = "urn:uuid:" .. u[i]
end
local function feed(ids, next_path)
    local out = { "<feed>" }
    if next_path then out[#out + 1] = '<link rel="next" href="' .. next_path .. '"/>' end
    for _, i in ipairs(ids) do
        out[#out + 1] = '<entry><id>' .. key[i] .. '</id><title>Book ' .. i .. '</title>' ..
            '<link rel="http://opds-spec.org/acquisition" href="/opds/download/' .. i .. '/epub/"/></entry>'
    end
    out[#out + 1] = "</feed>"
    return table.concat(out)
end
local function case(opt)
    opt = opt or {}
    local c = { url = root .. "/opds/shelf/3", dir = dir, formats = { "epub" },
        mirror_trash = opt.off and nil or "/mnt/us/.shelfsync-trash", open_file = opt.open }
    if opt.off then c.mirror_trash = nil end
    c.permanent_delete = opt.permanent
    local changes, deleted = {}, {}
    local lookups, metadata_reads, control_reads, removed_reads = 0, 0, 0, 0
    local history = {
        [key[1]] = { file = "Active.epub" },
        [key[2]] = { file = "Deleted.epub" },
        [key[3]] = { file = "Off shelf.epub" },
        [key[4]] = { file = "Unverified.epub" },
        [key[5]] = { file = "New.mobi", signature = "verified" },
        [key[6]] = { file = "Old.mobi" },
        [key[7]] = { file = "../Unsafe.epub" },
        [key[8]] = { file = "Shared.epub" },
        [key[9]] = { file = "shared.epub" },
    }
    local fake = {
        fetch = function(url)
            if opt.offline then return nil, "unreachable", true end
            if opt.empty then return feed({}) end
            if url:find("offset=1", 1, true) then return feed({1}, opt.loop and "/opds/shelf/3?offset=1" or nil) end
            return feed({9}, "/opds/shelf/3?offset=1")
        end,
        makePath = function() return true end,
        exists = function() return true end,
        readMetadata = function(path)
            if path:match("/Deleted%.epub$") then
                metadata_reads = metadata_reads + 1
                local uuid = opt.replaced and metadata_reads > 1 and u[4] or u[2]
                return "<dc:identifier id='uuid'>urn:uuid:" .. uuid .. "</dc:identifier>"
            end
            if path:match("/Off shelf%.epub$") then return "<dc:identifier>" .. u[3] .. "</dc:identifier>" end
            if path:match("/Shared%.epub$") then return "<dc:identifier>" .. u[8] .. "</dc:identifier>" end
            return "<dc:title>Not the tracked book</dc:title>"
        end,
        signature = function(path) return path:match("/New%.mobi$") and "verified" or nil end,
        lookup = function(url)
            lookups = lookups + 1
            if url == root .. "/opds/stats" then return opt.bad_stats and "<html/>" or '{"books":72}' end
            local id = url:match("/ajax/book/(.*)$")
            if id == u[1] or id == u[9] then
                control_reads = control_reads + 1
                if opt.bad_control or (opt.lost_control and control_reads > 1) then return "" end
                return '{"uuid":"' .. id .. '"}'
            end
            if id == u[3] then return '{"uuid":"' .. id .. '"}' end
            if id == u[2] then
                removed_reads = removed_reads + 1
                if opt.restored and removed_reads > 1 then return '{"uuid":"' .. id .. '"}' end
            end
            if id == u[5] and opt.bad_lookup then return nil end
            return ""
        end,
        archive = function(path, trash, uuid, file)
            assert(path == dir .. "/" .. file and trash == "/mnt/us/.shelfsync-trash")
            changes[uuid] = file
            return not opt.move_failed
        end,
        deleteBook = function(folder, file)
            assert(folder == dir)
            deleted[file] = true
            return not opt.delete_failed
        end,
    }
    return S.run(c, history, fake), changes, lookups, deleted
end
local function count(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end
local r, moved, n = case()
assert(count(moved) == 2 and moved[u[2]] and moved[u[5]])
assert(not r.history[key[2]] and not r.history[key[5]])
assert(r.history[key[1]] and r.history[key[3]] and r.history[key[4]] and r.history[key[6]])
assert(r.history[key[8]] and r.history[key[9]])
for _, opt in ipairs({ {off=true}, {offline=true}, {empty=true}, {loop=true}, {bad_stats=true},
        {bad_control=true}, {bad_lookup=true}, {lost_control=true} }) do
    r, moved, n = case(opt)
    assert(count(moved) == 0)
    if opt.loop then assert(n == 0 and r.error and not r.history) end
end
r, moved = case({open="/mnt/base-us/Books/Deleted.epub"})
assert(not moved[u[2]] and moved[u[5]] and r.history[key[2]])
r, moved = case({replaced=true})
assert(not moved[u[2]] and moved[u[5]] and r.history[key[2]])
r, moved = case({move_failed=true})
local archive_errors = 0
for _, failure in ipairs(r.failed) do
    if failure:find("Could not move", 1, true) then archive_errors = archive_errors + 1 end
end
assert(r.history[key[2]] and r.history[key[5]] and archive_errors == 2 and #r.archived == 0)
local deleted
r, moved, n, deleted = case({permanent=true})
assert(count(moved) == 0 and count(deleted) == 2 and deleted['Deleted.epub'] and deleted['New.mobi'])
assert(#r.deleted == 2 and #r.archived == 0 and not r.history[key[2]])
assert(not deleted['Off shelf.epub'] and r.history[key[3]])
r, moved, n, deleted = case({permanent=true, restored=true})
assert(count(moved) == 0 and not deleted['Deleted.epub'] and r.history[key[2]] and #r.deleted == 1)
r, moved, n, deleted = case({permanent=true, delete_failed=true})
assert(count(moved) == 0 and count(deleted) == 2 and #r.deleted == 0 and r.history[key[2]] and r.history[key[5]])
for _, option in ipairs({"off", "bad_lookup", "lost_control", "empty", "offline", "loop"}) do
    r, moved, n, deleted = case({permanent=true, [option]=true})
    assert(count(moved) == 0 and count(deleted) == 0)
end
print("mirror and permanent-deletion safety tests passed")
