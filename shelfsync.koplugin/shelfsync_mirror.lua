-- Optional handling of books deleted from Calibre-Web Automated.
-- A missing shelf entry is only a candidate; CWA must also confirm its UUID
-- no longer exists anywhere in the library.
local Mirror = {}
local Files = require("shelfsync_files")

local function responseUuid(body)
    if not body or not body:match("^%s*{") then return nil end
    local id = body:match('"uuid"%s*:%s*"([%x%-]+)"')
    return id and Files.uuidOf("urn:uuid:" .. id)
end

local function matchesFile(candidate, io_)
    local format = Files.format(candidate.item.file)
    if (format == "epub" or format == "kepub") and io_.readMetadata then
        return Files.matchesEpub(io_.readMetadata(candidate.path), candidate.uuid)
    elseif candidate.item.signature and io_.signature then
        return io_.signature(candidate.path) == candidate.item.signature
    end
    return false
end

-- Called only after all pages of the shelf have been loaded successfully.
function Mirror.reconcile(cfg, history, new_history, present, io_, result)
    if not cfg.mirror_trash then return end
    local permanent = cfg.permanent_delete == true
    if (permanent and not io_.deleteBook) or (not permanent and not io_.archive) then return end
    local origin = cfg.url:match("^(https?://[^/?#]+)/opds/shelf/%d+/?$")
    local occupied, candidates, present_uuids = {}, {}, {}
    for key in pairs(present) do
        local uuid = Files.uuidOf(key)
        if uuid then present_uuids[uuid] = true end
    end
    for key, item in pairs(new_history) do
        local old = Files.historyItem(item)
        if present[key] and old and Files.safeName(old.file) then occupied[old.file:lower()] = true end
    end
    local names = {}
    for key, item in pairs(history) do
        item = Files.historyItem(item)
        if item and Files.safeName(item.file) then
            local name = item.file:lower()
            names[name] = (names[name] or 0) + 1
            local path = cfg.dir .. "/" .. item.file
            if not present[key] and io_.exists(path) then
                new_history[key] = item -- Keep tracking through errors or removal from the shelf only.
                local uuid = Files.uuidOf(key)
                local open_name = cfg.open_file and cfg.open_file:match("([^/]+)$")
                if uuid and not present_uuids[uuid] and not occupied[name]
                        and (not open_name or open_name:lower() ~= name) then
                    candidates[#candidates + 1] = { key = key, uuid = uuid, path = path, item = item }
                end
            end
        end
    end
    if not origin or #candidates == 0 or not io_.lookup then return end

    -- Require an authenticated, live CWA endpoint and a positive control.
    -- An HTML login page, failed request, or empty library does not prove deletion.
    local stats = io_.lookup(origin .. "/opds/stats")
    if not stats or not stats:match("^%s*{") or (tonumber(stats:match('"books"%s*:%s*(%d+)')) or 0) < 1 then
        return
    end
    local control = next(present_uuids)
    if not control then return end
    local control_url = origin .. "/ajax/book/" .. control
    if responseUuid(io_.lookup(control_url)) ~= control then return end

    table.sort(candidates, function(a, b) return a.key < b.key end)
    local verified = {}
    for _, candidate in ipairs(candidates) do
        if names[candidate.item.file:lower()] == 1 and matchesFile(candidate, io_) then
            local response = io_.lookup(origin .. "/ajax/book/" .. candidate.uuid)
            if response == "" then -- CWA uses an empty response for an unknown UUID.
                verified[#verified + 1] = candidate
            elseif responseUuid(response) ~= candidate.uuid then
                return -- Fail closed before moving any books if one lookup is unexpected.
            end
        end
    end
    -- Recheck the server and local file identities after the lookup batch.
    if #verified == 0 or responseUuid(io_.lookup(control_url)) ~= control then return end
    result.archived, result.deleted = {}, {}
    for _, candidate in ipairs(verified) do
        -- For a permanent operation, check this UUID again directly before
        -- validating and unlinking the local file. On failure, keep tracking it.
        local still_missing = not permanent or io_.lookup(origin .. "/ajax/book/" .. candidate.uuid) == ""
        if still_missing and matchesFile(candidate, io_) then
            local file = candidate.item.file
            local ok
            if permanent then
                ok = io_.deleteBook(cfg.dir, file)
            else
                ok = io_.archive(candidate.path, cfg.mirror_trash, candidate.uuid, file)
            end
            if ok then
                new_history[candidate.key] = nil
                local removed = permanent and result.deleted or result.archived
                removed[#removed + 1] = file
            else
                local action = permanent and "Could not permanently delete: " or "Could not move to Shelf sync trash: "
                result.failed[#result.failed + 1] = action .. file
            end
        end
    end
end

return Mirror
