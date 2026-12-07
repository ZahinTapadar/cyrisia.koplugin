--[[--
Cover-aware Menu widget for Cyrisia.
Supports Cover View (with non-blocking 1-cover-per-tick fetching,
proper state_w layout, and instant page turns) and List View.
--]]--

local CenterContainer = require("ui/widget/container/centercontainer")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local ImageWidget = require("ui/widget/imagewidget")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local Screen = require("device").screen
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")

local CoverMenu = Menu:extend{
    show_cover = false,
    cover_loader = nil,
    _tick_cb = nil,
    _failed_keys = nil,
    _is_closed = false,
}

function CoverMenu:init()
    self._is_closed = false
    self._failed_keys = {}
    if self.show_cover then
        self.items_per_page = self.items_per_page or 6
    else
        self.items_per_page = self.items_per_page or 12
    end
    Menu.init(self)
end

function CoverMenu:stopBackgroundFetch()
    if self._tick_cb then
        UIManager:unschedule(self._tick_cb)
        self._tick_cb = nil
    end
end

function CoverMenu:onCloseWidget()
    self._is_closed = true
    self:stopBackgroundFetch()
    if Menu.onCloseWidget then
        Menu.onCloseWidget(self)
    end
end

local function makePlaceholder(series_name, cw, ch)
    local border = Size.border.thin
    local in_w, in_h = math.max(10, cw - 2 * border), math.max(10, ch - 2 * border)
    local first = (series_name or "?"):match("[%w]") or "?"
    return FrameContainer:new{
        width = cw,
        height = ch,
        bordersize = border,
        margin = 0,
        padding = 0,
        CenterContainer:new{
            dimen = Geom:new{ w = in_w, h = in_h },
            TextBoxWidget:new{
                text = first:upper(),
                face = Font:getFace("cfont", math.floor(math.min(in_w * 0.55, in_h * 0.45))),
                bold = true,
                width = in_w,
                alignment = "center",
            },
        },
    }
end

function CoverMenu:updateItems(select_number, no_recalculate_dimen)
    if self.item_table then
        for _i, item in ipairs(self.item_table) do
            item.state = nil
        end
    end

    if self.show_cover and self.item_table and self.cover_loader then
        local row_h = (self.item_dimen and self.item_dimen.h) or Screen:scaleBySize(110)
        local ch = math.max(Screen:scaleBySize(64), row_h - 2 * Size.line.medium)
        local cw = math.floor(ch * 2 / 3)
        self.state_w = cw + 4 * Size.padding.small

        local perpage = self.perpage or self.items_per_page or 6
        local current_page = self.page or 1
        local offset = (current_page - 1) * perpage
        local next_missing = nil

        for idx = 1, perpage do
            local item = self.item_table[offset + idx]
            if item and item.series_name then
                local cached = self.cover_loader.getCachedCover(item.series_name)
                if cached then
                    item.state = CenterContainer:new{
                        dimen = Geom:new{ w = cw, h = ch },
                        ImageWidget:new{
                            file = cached,
                            width = cw,
                            height = ch,
                            scale_factor = 0,
                            file_do_cache = true,
                            alpha = false,
                            use_legacy_image_scaling = true,
                        },
                    }
                else
                    item.state = makePlaceholder(item.series_name, cw, ch)
                    if not next_missing and not self._failed_keys[item.series_name] then
                        next_missing = {
                            series_name = item.series_name,
                            first_file = item.first_file,
                        }
                    end
                end
            end
        end

        self:stopBackgroundFetch()
        if next_missing and NetworkMgr:isConnected() and not self._is_closed then
            local loader = self.cover_loader
            local function step()
                self._tick_cb = nil
                if self._is_closed or self.page ~= current_page then return end
                local ok, path = pcall(loader.fetchCover, next_missing.series_name, next_missing.first_file)
                if not ok or not path then
                    self._failed_keys[next_missing.series_name] = true
                end
                if not self._is_closed and self.page == current_page then
                    self:updateItems(select_number, true)
                    UIManager:setDirty(self, "ui")
                end
            end
            self._tick_cb = step
            UIManager:scheduleIn(0.05, step)
        end
    else
        self:stopBackgroundFetch()
        self.state_w = 0
    end

    return Menu.updateItems(self, select_number, no_recalculate_dimen)
end

return CoverMenu
