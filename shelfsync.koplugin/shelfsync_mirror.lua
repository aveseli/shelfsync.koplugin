-- Optional, reversible handling of books deleted from Calibre-Web Automated.
-- A missing shelf entry is only a candidate; CWA must also confirm its UUID
-- no longer exists anywhere in the library.
local Mirror = {}

local UUID = "^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"

local function uuidOf(key)
    local uuid = type(key) == "string" and key:lower():match("^urn:uuid:(.+)$")
    return uuid and uuid:match(UUID)
end

local function bookFile(file)
    return type(file) == "string" and not file:match("^%.")
        and not file:find("[/\\:%z\1-\31]") and file:match("%.[%w]+$")
end

local function historyItem(item)
    return type(item) == "string" and { file = item } or item
end

local function matchesEpub(metadata, uuid)
    for identifier in (metadata or ""):lower():gmatch("<[%w_:.-]*identifier[^>]*>(.-)</[%w_:.-]*identifier>") do
        local value = identifier:match("^%s*(.-)%s*$"):gsub("^urn:uuid:", "")
        if value == uuid then return true end
    end
    return false
end

function Mirror.reconcile(cfg, history, new_history, present, complete, io_, result)
    if not cfg.mirror_trash then return end
    local origin = cfg.url:match("^(https?://[^/?#]+)/opds/shelf/%d+/?$")
    local occupied, candidates = {}, {}
    for key, item in pairs(new_history) do
        local old = historyItem(item)
        if present[key] and old and bookFile(old.file) then occupied[old.file:lower()] = true end
    end
    local names = {}
    for key, item in pairs(history) do
        item = historyItem(item)
        if item and bookFile(item.file) then
            local name = item.file:lower()
            names[name] = (names[name] or 0) + 1
            local path = cfg.dir .. "/" .. item.file
            if not present[key] and io_.exists(path) then
                new_history[key] = item -- Keep tracking through errors or removal from the shelf only.
                local uuid = uuidOf(key)
                local open_name = cfg.open_file and cfg.open_file:match("([^/]+)$")
                if uuid and not occupied[name] and (not open_name or open_name:lower() ~= name) then
                    candidates[#candidates + 1] = { key = key, uuid = uuid, path = path, item = item }
                end
            end
        end
    end
    if not complete or not origin or #candidates == 0 or not io_.lookup then return end

    -- Require an authenticated, live CWA endpoint and a positive control.
    -- An HTML login page, failed request, or empty library does not prove deletion.
    local stats = io_.lookup(origin .. "/opds/stats")
    if not stats or not stats:match("^%s*{") or (tonumber(stats:match('"books"%s*:%s*(%d+)')) or 0) < 1 then
        return
    end
    local control
    for key in pairs(present) do
        control = uuidOf(key)
        if control then break end
    end
    if not control then return end
    local check = io_.lookup(origin .. "/ajax/book/" .. control)
    if not check or not check:match("^%s*{") or check:match('"uuid"%s*:%s*"([%x%-]+)"') ~= control then
        return
    end

    table.sort(candidates, function(a, b) return a.key < b.key end)
    local verified = {}
    for _, candidate in ipairs(candidates) do
        local file = candidate.item.file
        if names[file:lower()] == 1 then
            local metadata, signature
            if file:lower():match("%.epub$") and io_.readMetadata then
                metadata = io_.readMetadata(candidate.path)
            elseif candidate.item.signature and io_.signature then
                signature = io_.signature(candidate.path)
            end
            if matchesEpub(metadata, candidate.uuid) or (signature and signature == candidate.item.signature) then
                local response = io_.lookup(origin .. "/ajax/book/" .. candidate.uuid)
                if response == "" then -- CWA's documented-by-implementation missing-book response.
                    verified[#verified + 1] = candidate
                elseif not response or not response:match("^%s*{")
                        or response:match('"uuid"%s*:%s*"([%x%-]+)"') ~= candidate.uuid then
                    return -- Fail closed before moving any books if one lookup is unexpected.
                end
            end
        end
    end
    result.archived = {}
    for _, candidate in ipairs(verified) do
        local ok = io_.archive(candidate.path, cfg.mirror_trash, candidate.uuid, candidate.item.file)
        if ok then
            new_history[candidate.key] = nil
            result.archived[#result.archived + 1] = candidate.item.file
        else
            result.failed[#result.failed + 1] = "Could not move to Shelf sync trash: " .. candidate.item.file
        end
    end
end

return Mirror
