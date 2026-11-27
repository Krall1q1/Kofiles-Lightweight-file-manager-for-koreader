--[[
Kofiles - KOReader hızlı dosya yöneticisi eklentisi
Sade, Android tarzı liste arayüzü. Saf Lua; Kindle (Paperwhite 1-12) dahil
KOReader'ın çalıştığı tüm cihazlarda çalışacak şekilde yazıldı.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local ffiutil = require("ffi/util")
local _ = require("gettext")
local Screen = Device.screen

local IMAGE_EXT = {
    jpg = true, jpeg = true, png = true, gif = true, bmp = true,
    webp = true, tif = true, tiff = true, svg = true,
}

---------------------------------------------------------------- yardımcılar
local function getExt(name)
    return (name:match("%.([^%.]+)$") or ""):lower()
end

local function joinPath(dir, name)
    if dir == "/" then return "/" .. name end
    return dir .. "/" .. name
end

local function parentOf(path)
    if path == "/" then return "/" end
    local p = path:match("^(.*)/[^/]+$")
    if p == nil or p == "" then return "/" end
    return p
end

local function baseName(path)
    return path:match("([^/]+)$") or path
end

local function fmtSize(n)
    if not n then return "" end
    if n < 1024 then return n .. " B" end
    if n < 1048576 then return string.format("%.1f KB", n / 1024) end
    if n < 1073741824 then return string.format("%.1f MB", n / 1048576) end
    return string.format("%.2f GB", n / 1073741824)
end

local function exists(path)
    return lfs.attributes(path) ~= nil
end

-- Çakışmayan hedef adı üret: dosya.txt -> dosya (kopya).txt
local function uniquePath(dir, name)
    local target = joinPath(dir, name)
    if not exists(target) then return target end
    local stem, ext = name:match("^(.*)(%.[^%.]+)$")
    if not stem or stem == "" then stem, ext = name, "" end
    local i = 1
    while true do
        local cand = joinPath(dir, string.format("%s (kopya%s)%s", stem, i > 1 and (" " .. i) or "", ext))
        if not exists(cand) then return cand end
        i = i + 1
    end
end

local function copyFileRaw(src, dst)
    local fin = io.open(src, "rb")
    if not fin then return false end
    local fout = io.open(dst, "wb")
    if not fout then fin:close() return false end
    local ok = true
    while true do
        local chunk = fin:read(65536)
        if not chunk then break end
        if not fout:write(chunk) then ok = false break end
    end
    fin:close()
    fout:close()
    return ok
end

local function copyRecursive(src, dst)
    local attr = lfs.attributes(src)
    if not attr then return false end
    if attr.mode == "directory" then
        if not exists(dst) and not lfs.mkdir(dst) then return false end
        for entry in lfs.dir(src) do
            if entry ~= "." and entry ~= ".." then
                if not copyRecursive(joinPath(src, entry), joinPath(dst, entry)) then
                    return false
                end
            end
        end
        return true
    end
    return copyFileRaw(src, dst)
end

local function deleteRecursive(path)
    local attr = lfs.attributes(path)
    if not attr then return true end
    if attr.mode == "directory" then
        if ffiutil.purgeDir then
            ffiutil.purgeDir(path)
            return not exists(path)
        end
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                deleteRecursive(joinPath(path, entry))
            end
        end
        return lfs.rmdir(path) and true or false
    end
    return os.remove(path) and true or false
end

---------------------------------------------------------------- menü widget
local KoMenu = Menu:extend{
    is_borderless = true,
    is_popout = false,
    covers_fullscreen = true,
}

function KoMenu:onMenuSelect(item)
    if item and item.kofiles_select then item.kofiles_select() end
    return true
end

function KoMenu:onMenuHold(item)
    if item and item.kofiles_hold then item.kofiles_hold() end
    return true
end

---------------------------------------------------------------- eklenti
local Kofiles = WidgetContainer:extend{
    name = "kofiles",
    is_doc_only = false,
}

function Kofiles:init()
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/kofiles.lua")
    self.clipboard = nil -- { path=, mode="copy"|"move" }
    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu and self.ui.menu.registerToMainMenu then
        self.ui.menu:registerToMainMenu(self)
    end
end

function Kofiles:onDispatcherRegisterActions()
    Dispatcher:registerAction("kofiles_open", {
        category = "none", event = "ShowKofiles", title = _("Kofiles"), general = true,
    })
end

function Kofiles:onShowKofiles()
    self:show()
    return true
end

function Kofiles:addToMainMenu(menu_items)
    menu_items.kofiles = {
        text = _("Kofiles"),
        sorting_hint = "tools",
        callback = function() self:show() end,
    }
end

function Kofiles:homeDir()
    local home = G_reader_settings and G_reader_settings:readSetting("home_dir")
    if home and exists(home) then return home end
    if Device.home_dir and exists(Device.home_dir) then return Device.home_dir end
    if exists("/mnt/us") then return "/mnt/us" end
    return "/"
end

function Kofiles:setting(key, default)
    local v = self.settings:readSetting(key)
    if v == nil then return default end
    return v
end

function Kofiles:save(key, value)
    self.settings:saveSetting(key, value)
    self.settings:flush()
end

---------------------------------------------------------------- listeleme
function Kofiles:scan(path)
    local dirs, files = {}, {}
    local show_hidden = self:setting("show_hidden", false)
    local ok = pcall(function()
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." and (show_hidden or name:sub(1, 1) ~= ".") then
                local full = joinPath(path, name)
                local a = lfs.attributes(full)
                if a then
                    local e = { name = name, path = full, size = a.size, mtime = a.modification }
                    if a.mode == "directory" then
                        dirs[#dirs + 1] = e
                    else
                        files[#files + 1] = e
                    end
                end
            end
        end
    end)
    if not ok then return nil end

    local sort = self:setting("sort", "name")
    local cmp
    if sort == "date" then
        cmp = function(a, b) return (a.mtime or 0) > (b.mtime or 0) end
    elseif sort == "size" then
        cmp = function(a, b) return (a.size or 0) > (b.size or 0) end
    else
        for _i, t in ipairs({ dirs, files }) do
            for _j, e in ipairs(t) do e.key = e.name:lower() end
        end
        cmp = function(a, b) return a.key < b.key end
    end
    table.sort(dirs, function(a, b)
        if sort == "name" then return a.key < b.key end
        return cmp(a, b)
    end)
    table.sort(files, cmp)
    return dirs, files
end

function Kofiles:buildItems(path, select_name)
    local dirs, files = self:scan(path)
    if not dirs then return nil end
    local items = {}
    local select_idx

    items[#items + 1] = {
        text = "☰  İşlemler" .. (self.clipboard and ("   [pano: " .. baseName(self.clipboard.path) .. "]") or ""),
        bold = true,
        kofiles_select = function() self:showToolsDialog() end,
        kofiles_hold = function() self:showToolsDialog() end,
    }
    if path ~= "/" then
        items[#items + 1] = {
            text = "⬆  ..",
            kofiles_select = function() self:navigate(parentOf(path), baseName(path)) end,
            kofiles_hold = function() self:showToolsDialog() end,
        }
    end

    for _i, e in ipairs(dirs) do
        items[#items + 1] = {
            text = "📁 " .. e.name,
            bold = true,
            kofiles_select = function() self:navigate(e.path) end,
            kofiles_hold = function() self:showItemDialog(e.path, true) end,
        }
        if select_name and e.name == select_name then select_idx = #items end
    end
    for _i, e in ipairs(files) do
        items[#items + 1] = {
            text = e.name,
            mandatory = fmtSize(e.size),
            kofiles_select = function() self:openFile(e.path) end,
            kofiles_hold = function() self:showItemDialog(e.path, false) end,
        }
    end
    if #dirs == 0 and #files == 0 then
        items[#items + 1] = { text = "(boş klasör)", dim = true }
    end
    return items, select_idx
end

function Kofiles:navigate(path, select_name)
    local items, idx = self:buildItems(path, select_name)
    if not items then
        UIManager:show(InfoMessage:new{ text = "Klasör açılamadı:\n" .. path })
        return
    end
    self.cwd = path
    self:save("last_path", path)
    if self.menu then
        self.menu:switchItemTable(path, items, idx or 1)
    end
end

function Kofiles:refresh()
    if self.menu and self.cwd then self:navigate(self.cwd) end
end

function Kofiles:show()
    if self.menu then UIManager:close(self.menu) self.menu = nil end
    local start = self:setting("last_path", nil)
    if not start or lfs.attributes(start, "mode") ~= "directory" then
        start = self:homeDir()
    end
    self.menu = KoMenu:new{
        title = start,
        item_table = {},
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        close_callback = function() self.menu = nil end,
    }
    UIManager:show(self.menu)
    self:navigate(start)
end

function Kofiles:closeMenu()
    if self.menu then
        UIManager:close(self.menu)
        self.menu = nil
    end
end

---------------------------------------------------------------- dosya açma
function Kofiles:openImage(path)
    local ok = pcall(function()
        local RenderImage = require("ui/renderimage")
        local ImageViewer = require("ui/widget/imageviewer")
        local bb = RenderImage:renderImageFile(path, false)
        if not bb then error("render") end
        UIManager:show(ImageViewer:new{
            image = bb,
            image_disposable = true,
            fullscreen = true,
            with_title_bar = false,
        })
    end)
    if not ok then
        UIManager:show(InfoMessage:new{ text = "Görsel açılamadı:\n" .. baseName(path) })
    end
end

function Kofiles:openFile(path)
    if IMAGE_EXT[getExt(path)] then
        return self:openImage(path)
    end
    local ok_reg, provider = pcall(function()
        local DocumentRegistry = require("document/documentregistry")
        return DocumentRegistry:hasProvider(path)
    end)
    if not (ok_reg and provider) then
        UIManager:show(InfoMessage:new{ text = "Bu dosya türü KOReader'da açılamıyor:\n" .. baseName(path) })
        return
    end
    self:closeMenu()
    UIManager:nextTick(function()
        if self.ui and self.ui.document and self.ui.switchDocument then
            self.ui:switchDocument(path)
        else
            local ReaderUI = require("apps/reader/readerui")
            ReaderUI:showReader(path)
        end
    end)
end

---------------------------------------------------------------- diyaloglar
function Kofiles:showToolsDialog()
    local dlg
    local function wrap(fn)
        return function()
            UIManager:close(dlg)
            fn()
        end
    end
    local sort = self:setting("sort", "name")
    local sort_label = ({ name = "ada göre", date = "tarihe göre", size = "boyuta göre" })[sort]
    local buttons = {
        {
            { text = "Yeni klasör", callback = wrap(function() self:newFolder() end) },
            { text = self.clipboard and "Buraya yapıştır" or "Pano boş",
              enabled = self.clipboard ~= nil,
              callback = wrap(function() self:paste() end) },
        },
        {
            { text = "Sırala: " .. sort_label, callback = wrap(function()
                local nxt = ({ name = "date", date = "size", size = "name" })[sort]
                self:save("sort", nxt)
                self:refresh()
            end) },
            { text = (self:setting("show_hidden", false) and "Gizlileri gizle" or "Gizlileri göster"),
              callback = wrap(function()
                self:save("show_hidden", not self:setting("show_hidden", false))
                self:refresh()
            end) },
        },
        {
            { text = "Ana klasör", callback = wrap(function() self:navigate(self:homeDir()) end) },
            { text = "Kök (/)", callback = wrap(function() self:navigate("/") end) },
        },
        {
            { text = "Yenile", callback = wrap(function() self:refresh() end) },
            { text = "Kapat", callback = wrap(function() self:closeMenu() end) },
        },
    }
    dlg = ButtonDialog:new{ title = self.cwd or "", buttons = buttons }
    UIManager:show(dlg)
end

function Kofiles:showItemDialog(path, is_dir)
    local dlg
    local function wrap(fn)
        return function()
            UIManager:close(dlg)
            fn()
        end
    end
    local buttons = {}
    if not is_dir then
        buttons[#buttons + 1] = {
            { text = "Aç", callback = wrap(function() self:openFile(path) end) },
        }
    end
    buttons[#buttons + 1] = {
        { text = "Kopyala", callback = wrap(function()
            self.clipboard = { path = path, mode = "copy" }
            self:refresh()
        end) },
        { text = "Taşı", callback = wrap(function()
            self.clipboard = { path = path, mode = "move" }
            self:refresh()
        end) },
    }
    buttons[#buttons + 1] = {
        { text = "Yeniden adlandır", callback = wrap(function() self:rename(path) end) },
        { text = "Sil", callback = wrap(function() self:delete(path, is_dir) end) },
    }
    buttons[#buttons + 1] = {
        { text = "Bilgi", callback = wrap(function() self:info(path) end) },
    }
    dlg = ButtonDialog:new{ title = baseName(path), buttons = buttons }
    UIManager:show(dlg)
end

function Kofiles:askName(title, initial, on_ok)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = initial or "",
        buttons = {{
            { text = "İptal", callback = function() UIManager:close(dialog) end },
            { text = "Tamam", is_enter_default = true, callback = function()
                local text = dialog:getInputText()
                UIManager:close(dialog)
                if text and text ~= "" then on_ok(text) end
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Kofiles:newFolder()
    self:askName("Yeni klasör adı", "", function(name)
        if name:find("/", 1, true) then
            UIManager:show(InfoMessage:new{ text = "Ad '/' içeremez." })
            return
        end
        local target = joinPath(self.cwd, name)
        if exists(target) then
            UIManager:show(InfoMessage:new{ text = "Bu ad zaten var." })
        elseif lfs.mkdir(target) then
            self:refresh()
        else
            UIManager:show(InfoMessage:new{ text = "Klasör oluşturulamadı." })
        end
    end)
end

function Kofiles:rename(path)
    self:askName("Yeni ad", baseName(path), function(name)
        if name:find("/", 1, true) then
            UIManager:show(InfoMessage:new{ text = "Ad '/' içeremez." })
            return
        end
        local target = joinPath(parentOf(path), name)
        if exists(target) then
            UIManager:show(InfoMessage:new{ text = "Bu ad zaten var." })
        elseif os.rename(path, target) then
            self:refresh()
        else
            UIManager:show(InfoMessage:new{ text = "Yeniden adlandırılamadı." })
        end
    end)
end

function Kofiles:delete(path, is_dir)
    UIManager:show(ConfirmBox:new{
        text = (is_dir and "Klasör ve içindekiler silinsin mi?\n" or "Dosya silinsin mi?\n") .. baseName(path),
        ok_text = "Sil",
        cancel_text = "İptal",
        ok_callback = function()
            if deleteRecursive(path) then
                self:refresh()
            else
                UIManager:show(InfoMessage:new{ text = "Silinemedi." })
            end
        end,
    })
end

function Kofiles:paste()
    local clip = self.clipboard
    if not clip then return end
    if not exists(clip.path) then
        self.clipboard = nil
        UIManager:show(InfoMessage:new{ text = "Kaynak artık yok." })
        return
    end
    -- klasörü kendi içine kopyalama/taşıma engeli
    if (self.cwd .. "/"):sub(1, #clip.path + 1) == clip.path .. "/" then
        UIManager:show(InfoMessage:new{ text = "Klasör kendi içine yapıştırılamaz." })
        return
    end
    local name = baseName(clip.path)
    local target = uniquePath(self.cwd, name)
    local ok
    if clip.mode == "move" then
        ok = os.rename(clip.path, target)
        if not ok then
            ok = copyRecursive(clip.path, target) and deleteRecursive(clip.path)
        end
        if ok then self.clipboard = nil end
    else
        ok = copyRecursive(clip.path, target)
    end
    if not ok then
        UIManager:show(InfoMessage:new{ text = "İşlem başarısız oldu." })
    end
    self:refresh()
end

function Kofiles:info(path)
    local a = lfs.attributes(path)
    if not a then return end
    local lines = {
        baseName(path),
        "Konum: " .. parentOf(path),
        "Tür: " .. (a.mode == "directory" and "Klasör" or (getExt(path) ~= "" and getExt(path):upper() or "Dosya")),
    }
    if a.mode ~= "directory" then lines[#lines + 1] = "Boyut: " .. fmtSize(a.size) end
    if a.modification then
        lines[#lines + 1] = "Değiştirilme: " .. os.date("%Y-%m-%d %H:%M", a.modification)
    end
    UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
end

return Kofiles
