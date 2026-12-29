-- Shared validation for paths read from Shelf Sync's download history.
local Files = {}

function Files.kindleRoot(directory)
    if type(directory) ~= "string" then return nil end
    local root = directory:match("^(/mnt/[%a-]+)/Books/*$")
    if root == "/mnt/us" or root == "/mnt/base-us" then return root end
end

function Files.safeName(name)
    return type(name) == "string" and not name:match("^%.")
        and not name:find('[<>:"/\\|?*%c]') and name:match("%.[%w_]+$") ~= nil
end

function Files.format(name)
    if not Files.safeName(name) then return nil end
    local lower = name:lower()
    if lower:match("%.kepub%.epub$") then return "kepub" end
    return lower:match("%.([%w_]+)$")
end

function Files.historyItem(item)
    if type(item) == "string" then return { file = item } end
    if type(item) == "table" then return item end
end

function Files.uuidOf(id)
    if type(id) ~= "string" then return nil end
    local uuid = id:lower():match("^urn:uuid:(.+)$")
    return uuid and uuid:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$")
end

function Files.matchesEpub(metadata, uuid)
    if type(metadata) ~= "string" or not uuid then return false end
    for tag, value in metadata:lower():gmatch("<([%w_:.-]+)[^>]*>([^<]*)</%1%s*>") do
        if tag:gsub("^.-:", "") == "identifier"
                and value:match("^%s*(.-)%s*$"):gsub("^urn:uuid:", "") == uuid then
            return true
        end
    end
    return false
end

return Files
