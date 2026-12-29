package.path = "shelfsync.koplugin/?.lua;" .. package.path
local data = {url = "http://cwa.example:8083/opds/shelf/1", dir = "/mnt/us/Books", mirror_removed = true}
local shown
local settings = {
    readSetting = function(_, k) return data[k] end,
    saveSetting = function(_, k, v) data[k] = v end,
    flush = function() end,
}
local widget = {new = function(_, dialog) return dialog end}
for _, name in ipairs({"ui/widget/confirmbox", "ui/widget/infomessage", "ui/widget/inputdialog",
        "ui/widget/multiinputdialog", "ui/widget/notification", "ui/widget/textviewer"}) do
    package.loaded[name] = widget
end
package.loaded["ui/widget/container/widgetcontainer"] = {extend = function(_, plugin) return plugin end}
package.loaded["ui/uimanager"] = {show = function(_, dialog) shown = dialog end}
package.loaded.datastorage = {getSettingsDir = function() return "/mock-settings" end}
package.loaded.luasettings = {open = function() return settings end}
package.loaded.dispatcher = {}
package.loaded["ui/network/manager"] = {}
package.loaded["ffi/util"] = {template = function(text) return text end}
package.loaded.logger = {}
package.loaded.gettext = setmetatable({ngettext = function(s, p, n) return n == 1 and s or p end},
    {__call = function(_, text) return text end})

local plugin = dofile("shelfsync.koplugin/main.lua")
local items = {}
plugin:addToMainMenu(items)
local remove, permanent
for _, item in ipairs(items.shelfsync.sub_item_table) do
    if item.text == "Remove books deleted in CWA" then remove = item end
    if item.text == "Permanently delete instead of using trash" then permanent = item end
end
assert(remove.checked_func() and not permanent.checked_func())
permanent.callback()
assert(shown.ok_callback and not data.permanent_delete_for and not permanent.checked_func())
shown.ok_callback()
assert(permanent.checked_func() and data.permanent_delete_for == data.url .. "\n" .. data.dir)
permanent.callback()
assert(not data.permanent_delete_for and remove.checked_func())
permanent.callback(); shown.ok_callback()
local old = data.dir
for _, folder in ipairs({"/mnt/base-us/Books", "/mnt/us/Other"}) do
    data.dir = folder
    assert(not permanent.checked_func())
end
data.dir = old
remove.callback()
assert(not remove.checked_func() and not permanent.checked_func() and not data.permanent_delete_for)
permanent.callback()
assert(not shown.ok_callback and not data.permanent_delete_for)
remove.callback()
permanent.callback()
local stale_confirmation = shown.ok_callback
remove.callback()
stale_confirmation()
assert(not data.permanent_delete_for)
print("menu opt-in and confirmation tests passed")
