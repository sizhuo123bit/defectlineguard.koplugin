--[[--
Defect Line Guard v7 —— 让屏幕上的物理坏线永远落在两行文字之间。

════════ 这一版为什么不会再「不停重新加载」 ════════

v2~v6 的做法都是：书已经排好、已经显示出来了，插件再改页边距
（doc:setPageMargins + UpdatePos）。这等于让 KOReader 在「已经渲染完成」
的状态下重排，于是每改一次就触发一次全屏重渲染 / 重排 / 重载，
一旦有任何回环就变成死循环。

v7 换了时机：**在文档渲染之前改边距。**

  ReaderUI:init  →  ReadSettings（读排版设置、设边距）
                 →  loadDocument()（建 DOM）
                 →  【PreRenderDocument】← 插件在这里改边距
                 →  render()（正文只排这一次版）

改边距只是改 crengine 的几个整数属性（crengine.page.margin.*），
此时正文还没排版，所以：

  * 没有「先排好再改」这一步 → 没有重排
  * 渲染哈希从头到尾只计算一次 → 不会 DOM 过期
  * 不会弹“Styles have changed… reload?”→ 不会重载
  * 打开书之后，插件不再做任何动作（不挂钩子、不注入 CSS、不调 setStyleSheet）

════════ 对齐怎么算 ════════

行栅格是周期性的：所有行间空隙都落在 base 这条「相位」上，
每隔一个行高（pitch）重复一次。所以插件只需要一个数：

    phase = (上边距 px + 需要下移的 px) mod pitch

标定时测量当前页（只读，不改任何东西），算出 phase 存起来；
之后每次开书直接把这个 phase 套回去 —— 正文整体平移几个像素，
坏线就落在两行之间。改字号 / 行距 / 字体后签名变化，标定自动作废。

════════ 功能 ════════

  ⓪ 总开关          关掉后连边距一起还原成 KOReader 原生值
  ① 坏线位置        line_y（屏幕 y 像素）
  ② 空隙内偏移      让坏线在空隙里偏上 / 偏下几像素
  ③ 标定            测量当前页，保存相位（只读，不重排）
  ④ 立即生效        显式重排一次（只在你点它时才发生）
  ⑤ 兜底            正文全部排在坏线以上（每页少几行，绝对不压字）

只支持可重排文档（EPUB / MOBI / AZW3 / FB2 / TXT…），PDF / DJVU / CBZ 无效。
--]]

local ConfirmBox = require("ui/widget/confirmbox")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template
local Screen = require("device").screen

local SETTING_KEY = "defectlineguard"
local CONFIG_VERSION = 7

-- 打开书之后等这么久再测量（让首屏画完）
local MEASURE_DELAY = 1.5
-- 调试日志上限（每次运行）
local MAX_LOGS = 120

-- 本次运行 / 本次打开的状态。全部是非关键状态，
-- 重载或换书后重建也无所谓 —— 关键数据都在 settings 里。
local S = {
    base_top = nil,      -- 本次打开时 KOReader 原生上边距（px，未经插件改动）
    applied_top = nil,   -- 本次打开最终施加的上边距（px）
    applied_shift = nil, -- 本次打开施加的偏移（px），nil = 没动
    auto_tried = false,  -- 本次运行是否已尝试过自动标定
    compat_noted = false,-- 是否已提示过「兼容模式」
    last_report = nil,   -- 最近一次测量的明细（给状态页看）
    log_count = 0,
    log_full = false,
}

local DefectLineGuard = WidgetContainer:extend{
    name = "defectlineguard",
    is_doc_only = true,
}

-- ============================================================
-- 设置
-- ============================================================

local function getSettings()
    return G_reader_settings:readSetting(SETTING_KEY) or {}
end

local function saveSettings(st)
    G_reader_settings:saveSetting(SETTING_KEY, st)
end

local function dbg(fmt, ...)
    if getSettings().debug_log ~= true then return end
    if S.log_count >= MAX_LOGS then
        if not S.log_full then
            S.log_full = true
            logger.warn("[DLG] debug log limit reached")
        end
        return
    end
    S.log_count = S.log_count + 1
    local msg = select("#", ...) > 0 and string.format(fmt, ...) or fmt
    logger.info("[DLG] " .. msg)
end

local function round(x)
    if x >= 0 then return math.floor(x + 0.5) end
    return -math.floor(-x + 0.5)
end

-- 归一化到 (-pitch/2, pitch/2]：加减整数个行高不改变栅格相位
local function normPhase(d, pitch)
    if not pitch or pitch <= 0 then return d end
    return d - pitch * math.floor(d / pitch + 0.5)
end

-- ============================================================
-- 一、排版签名：字号 / 行距 / 字体 / 屏幕，任何一项变了相位就得重算
-- ============================================================

local function layoutSignature(doc)
    local c = doc and doc.configurable
    if not c then return nil end
    local size = Screen:getSize()
    local face = ""
    if doc.getFontFace then
        local ok, f = pcall(doc.getFontFace, doc)
        if ok and f then face = tostring(f) end
    end
    return table.concat({
        tostring(size.w), tostring(size.h),
        tostring(c.font_size), tostring(c.line_spacing),
        face,
    }, "|")
end

local function recordsOf(st)
    if type(st.records) ~= "table" then st.records = {} end
    return st.records
end

-- ============================================================
-- 二、边距计算（严格照抄 ReaderTypeset:onSetPageMargins 的算法，
--     只在 top 上多加一个像素级偏移）
-- ============================================================

local function baseTopPx(ui)
    local typeset = ui and ui.typeset
    if not typeset or not typeset.unscaled_margins then return nil end
    return Screen:scaleBySize(typeset.unscaled_margins[2])
end

-- 返回 left, top, right, bottom, 实际施加的 shift
-- opts: { pitch=, keep_above=, line_y=, safe_px=, top_px=(强制指定上边距) }
local function computeMargins(ui, shift, opts)
    opts = opts or {}
    local typeset = ui and ui.typeset
    local m = typeset and typeset.unscaled_margins
    if not m then return nil end

    local left = Screen:scaleBySize(m[1])
    local right = Screen:scaleBySize(m[3])
    local bottom = Screen:scaleBySize(m[4])
    local footer = typeset.view and typeset.view.footer
    if footer and not footer.reclaim_height then
        bottom = bottom + footer:getHeight()
    end

    if opts.keep_above and opts.line_y then
        local need = Screen:getSize().h - opts.line_y + (opts.safe_px or 2)
        if bottom < need then bottom = need end
    end

    local top = opts.top_px or Screen:scaleBySize(m[2])
    local eff = shift or 0
    if eff ~= 0 and not opts.top_px then
        local want = top + eff
        -- 上边距不能为负；加整数个行高，相位不变
        if want < 0 and opts.pitch and opts.pitch > 0 then
            local k = math.ceil(-want / opts.pitch)
            want = want + k * opts.pitch
            eff = eff + k * opts.pitch
        end
        if want < 0 then
            eff = eff - want
            want = 0
        end
        top = want
    end

    return round(left), round(top), round(right), round(bottom), eff
end

local function pushMargins(ui, shift, opts)
    local doc = ui and ui.document
    if not doc or not doc.setPageMargins then return nil end
    local l, t, r, b, eff = computeMargins(ui, shift, opts)
    if not l then return nil end
    local ok, err = pcall(doc.setPageMargins, doc, l, t, r, b)
    if not ok then
        logger.warn("DefectLineGuard: setPageMargins failed:", err)
        return nil
    end
    S.applied_top = t
    if S.base_top then
        S.applied_shift = t - S.base_top
    end
    return eff, t, l, r, b
end

-- ============================================================
-- 三、测量当前页（只读：只读文字框坐标，绝不改版面）
-- ============================================================

local function median(t)
    local n = #t
    if n == 0 then return nil end
    local c = {}
    for i = 1, n do c[i] = t[i] end
    table.sort(c)
    if n % 2 == 1 then return c[(n + 1) / 2] end
    return (c[n / 2] + c[n / 2 + 1]) / 2
end

-- 抓当前页所有文字框，合并成「行」，算出行高 pitch 和文字框高 box_h。
-- 注意：getTextFromPositions 返回的是**逐词框**，同一行不同词 y/h 有差别。
local function measureGrid(ui)
    local doc = ui and ui.document
    if not doc or not doc.getTextFromPositions then return nil end

    local size = Screen:getSize()
    local ok, tr = pcall(function()
        return doc:getTextFromPositions({ x = 0, y = 0 }, { x = size.w, y = size.h }, true)
    end)
    if not ok or not tr or not tr.sboxes or #tr.sboxes < 3 then return nil end

    local raw = {}
    for _, b in ipairs(tr.sboxes) do
        if b.y and b.h and b.h > 0 then
            raw[#raw + 1] = { y = b.y, bot = b.y + b.h }
        end
    end
    if #raw < 3 then return nil end
    table.sort(raw, function(a, b) return a.y < b.y end)

    local groups = {}
    for _, b in ipairs(raw) do
        local g = groups[#groups]
        if g and b.y < g.bot - 3 then
            g.tops[#g.tops + 1] = b.y
            g.bots[#g.bots + 1] = b.bot
            if b.bot > g.bot then g.bot = b.bot end
        else
            groups[#groups + 1] = { tops = { b.y }, bots = { b.bot }, bot = b.bot }
        end
    end
    if #groups < 3 then return nil end

    local lines = {}
    for _, g in ipairs(groups) do
        local y = median(g.tops)
        local bot = median(g.bots)
        if y and bot and bot > y then
            lines[#lines + 1] = { y = y, h = bot - y }
        end
    end
    if #lines < 3 then return nil end
    table.sort(lines, function(a, b) return a.y < b.y end)

    -- 行高 = 「出现频率够高的最小相邻行距」。
    -- 不能取众数：跨段落的相邻行距是 2×、3× 行高，会在多个值之间跳。
    local hist, total = {}, 0
    for i = 2, #lines do
        local d = round(lines[i].y - lines[i - 1].y)
        hist[d] = (hist[d] or 0) + 1
        total = total + 1
    end
    local need = math.max(2, math.floor(total * 0.15))
    local pitch
    for d, n in pairs(hist) do
        if d >= 4 and n >= need then
            if not pitch or d < pitch then pitch = d end
        end
    end
    if not pitch then return nil end

    -- 行距是否均匀：出现明显大于行高的相邻间距，说明段间距 / 段间空行
    -- 在起作用（KOReader 的「段落间距」注入的是 1em，不是 1 行）。
    -- 这种情况下栅格只在段内成立，跨段会漂移 —— 如实告诉用户。
    local regular = true
    for d in pairs(hist) do
        if d > pitch * 1.2 and d < pitch * 6 then regular = false end
    end

    local hhist = {}
    for _, L in ipairs(lines) do
        local hh = round(L.h)
        hhist[hh] = (hhist[hh] or 0) + 1
    end
    local box_h, best = pitch, -1
    for hh, n in pairs(hhist) do
        if n > best or (n == best and hh < box_h) then box_h, best = hh, n end
    end

    return { pitch = pitch, box_h = box_h, lines = lines, nboxes = #raw, regular = regular }
end

-- ============================================================
-- 四、标定：算出相位并存起来
-- ============================================================

-- 找离目标点最近的那条行间空隙（文字框常常 h == pitch、首尾相接，
-- 这种「没有空隙」的交界仍然是栅格上的正确位置，照样用）
local function nearestGap(m, target)
    local best, bestd
    for i = 1, #m.lines - 1 do
        local gap_top = m.lines[i].y + m.lines[i].h
        local gap_bot = m.lines[i + 1].y
        if gap_bot >= gap_top then
            local c = (gap_top + gap_bot) / 2
            local d = math.abs(target - c)
            if not bestd or d < bestd then
                bestd, best = d, { center = c, top = gap_top, bot = gap_bot,
                                   touching = gap_bot == gap_top }
            end
        end
    end
    return best
end

-- 返回 record 或 nil
local function computeCalibration(ui, m)
    local st = getSettings()
    local line_y = tonumber(st.line_y)
    if not line_y then return nil end
    local sig = layoutSignature(ui.document)
    if not sig then return nil end

    local cur_top = S.applied_top or S.base_top
    if not cur_top then return nil end

    local offset = tonumber(st.gap_offset_px) or 0
    local target = line_y + offset
    local gap = nearestGap(m, target)
    if not gap then return nil end

    local pitch = m.pitch
    local delta = normPhase(target - gap.center, pitch)
    local phase = math.floor(((cur_top + delta) % pitch) + 0.5) % pitch

    return {
        sig = sig,
        pitch = pitch,
        box_h = m.box_h,
        phase = phase,
        shift = delta,
        regular = m.regular ~= false,
        gap = gap.bot - gap.top,
        touching = gap.touching,
        gap_top = gap.top,
        gap_bot = gap.bot,
        gap_center = gap.center,
        base = cur_top,
        line_y = line_y,
        at = os.time(),
    }
end

local function storeCalibration(rec)
    local st = getSettings()
    local r = recordsOf(st)
    r[rec.sig] = {
        pitch = rec.pitch,
        box_h = rec.box_h,
        phase = rec.phase,
        shift = rec.shift,
        regular = rec.regular,
        at = rec.at,
    }
    saveSettings(st)
end

-- 行距不均匀时的提示（KOReader 的段间距注入 1em，不是 1 行 → 跨段漂移）
local function irregularWarning(rec)
    if not rec or rec.regular ~= false then return "" end
    return _([[
注意：本页行间距不均匀（多半是开了 KOReader 的「段落间距」）。
段间距用的是 1em 而不是 1 行，跨段落会漂移，对齐只在段内成立。
建议在 样式 → 段落间距 里关掉它；或者改用「⑤ 兜底」。]])
end

-- 测量 → 保存（只读，不重排）
function DefectLineGuard:calibrate(silent)
    local st = getSettings()
    if st.enabled == false then return nil end
    if not tonumber(st.line_y) then
        Notification:notify(_("坏线避让：请先在菜单里填好「① 坏线位置 line_y」。"), 4)
        return nil
    end
    if st.keep_above then
        Notification:notify(_("坏线避让：「⑤ 兜底」模式下不做标定，正文已经全部排在坏线以上。"), 4)
        return nil
    end

    local ui = self.ui
    local m = measureGrid(ui)
    if not m then
        if not silent then
            Notification:notify(_("坏线避让：这一页量不到行距（可能只有图片或文字太少）。翻到纯文字页再试。"), 5)
        end
        return nil
    end

    local rec = computeCalibration(ui, m)
    if not rec then
        if not silent then
            Notification:notify(_("坏线避让：标定失败，找不到可用的行间空隙。"), 4)
        end
        return nil
    end

    storeCalibration(rec)
    S.last_report = rec
    dbg("calibrated: pitch=%d box_h=%d phase=%d shift=%.1f sig=%s",
        rec.pitch, rec.box_h, rec.phase, rec.shift, rec.sig)
    return rec
end

-- ============================================================
-- 五、生命周期
-- ============================================================

function DefectLineGuard:init()
    -- 从老版本设置迁移：老版本可能把 enabled 关掉了，这里一次性打开
    local st = getSettings()
    if st.version ~= CONFIG_VERSION then
        st.version = CONFIG_VERSION
        st.enabled = true
        st.auto_align = nil      -- v5 的旧键
        st.keep_above = nil      -- 让用户重新决定
        st.mode = nil            -- 校准模式已删除
        st.top_nudge_px = nil    -- 由标定结果取代
        st._persist = nil        -- v6 的跨重载状态
        st.notified = nil
        st.fixed_notified = nil
        st.records = nil         -- v6 没有相位概念，全部作废
        st.debug_log = false
        saveSettings(st)
    end
    self.ui.menu:registerToMainMenu(self)
end

-- 关键：文档已经 loadDocument 但还没 render()。
-- 此刻改边距只是改 crengine 属性，正文随后只排一次版。
function DefectLineGuard:onPreRenderDocument()
    S.base_top = nil
    S.applied_top = nil
    S.applied_shift = nil
    S.auto_tried = false
    S.last_report = nil

    local st = getSettings()
    if st.enabled == false then return end
    local line_y = tonumber(st.line_y)
    if not line_y then return end

    local ui = self.ui
    local doc = ui and ui.document
    if not doc or not doc.setPageMargins then return end
    if not ui.typeset or not ui.typeset.unscaled_margins then return end

    S.base_top = baseTopPx(ui)
    if not S.base_top then return end

    -- 兜底模式：不下移，只加大下边距
    if st.keep_above then
        local eff, top = pushMargins(ui, 0, {
            keep_above = true, line_y = line_y, safe_px = st.safe_px,
            top_px = S.base_top,
        })
        if eff then
            S.applied_top = top
            dbg("keep_above applied: bottom pushed (pre-render)")
        end
        return
    end

    local rec = recordsOf(st)[layoutSignature(doc) or ""]
    if not rec then
        dbg("no calibration for this layout (%s); will measure after render",
            tostring(layoutSignature(doc)))
        return
    end

    local d = normPhase(rec.phase - S.base_top, rec.pitch)
    if math.abs(d) < 0.5 then
        dbg("already in phase (d=%.2f), nothing to do", d)
        return
    end

    local eff, top = pushMargins(ui, d, { pitch = rec.pitch, top_px = nil })
    if eff then
        dbg("pre-render shift %.1fpx (top %s -> %s, phase=%d pitch=%d)",
            eff, tostring(S.base_top), tostring(top), rec.phase, rec.pitch)
        S.applied_shift = eff
    end
end

function DefectLineGuard:onReaderReady()
    local st = getSettings()
    local ui = self.ui
    local doc = ui and ui.document

    -- 固定版式文档（PDF / DJVU / CBZ）：没有行栅格，插件无能为力
    if not doc or not doc.setPageMargins then
        if st.enabled ~= false and not st.fixed_notified then
            st.fixed_notified = true
            saveSettings(st)
            Notification:notify(
                _("坏线避让：当前文档是固定版式（PDF / DJVU / CBZ），没有行栅格可对齐，本插件对它无效。"), 6)
        end
        return
    end

    if st.enabled == false then return end
    if not tonumber(st.line_y) then
        if not st.line_y_notified then
            st.line_y_notified = true
            saveSettings(st)
            Notification:notify(
                _("坏线避让：还没设置坏线位置。请到 工具 → 坏线避让 → ① 坏线位置 里填写。"), 6)
        end
        return
    end
    if st.keep_above then
        if S.base_top == nil then self:applyNow() end
        return
    end

    -- 正常情况下，边距在正文渲染之前就改好了（S.base_top 非 nil）。
    -- 若没改到，说明这个 KOReader 版本不触发 PreRenderDocument ——
    -- 退回兼容模式：打开后补一次（每次开书一次重排，不会循环）。
    if S.base_top == nil then
        if not S.compat_noted then
            S.compat_noted = true
            Notification:notify(
                _("坏线避让：这个 KOReader 版本不触发 PreRenderDocument，已切换到兼容模式（每次开书会多一次重排）。"), 5)
        end
        self:applyNow()
    end

    local sig = layoutSignature(doc)
    if not sig then return end
    if recordsOf(st)[sig] then return end -- 已标定，开书时已经套用，什么都不做
    if S.auto_tried then return end
    S.auto_tried = true

    -- 这本书 / 这套排版还没有标定过：延迟测量一次（只读）
    UIManager:scheduleIn(MEASURE_DELAY, function()
        if not self.ui or not self.ui.document then return end
        local rec = self:calibrate(true)
        if not rec then
            -- 首屏可能是封面 / 标题页：只提醒一次，不要每次开书都弹
            if st.hint_file ~= doc.file then
                st.hint_file = doc.file
                saveSettings(st)
                Notification:notify(
                    _("坏线避让：这一页量不到行距。翻到纯文字页后，点 工具 → 坏线避让 → ③ 标定当前页。"), 5)
            end
            return
        end
        local msg = T(_([[
已标定：行高 %1 px，文字框高 %2 px，需要整体下移 %3 px。

现在重排一次让它马上生效吗？
（只重排这一次，不会循环；选「稍后」则下次打开本书自动生效。）]]),
            tostring(rec.pitch), tostring(rec.box_h),
            string.format("%.1f", rec.shift))
        local warn = irregularWarning(rec)
        if warn ~= "" then msg = msg .. "\n\n" .. warn end
        UIManager:show(ConfirmBox:new{
            text = msg,
            ok_text = _("现在生效"),
            ok_callback = function() self:applyNow() end,
            cancel_text = _("稍后"),
        })
    end)
end

function DefectLineGuard:onCloseWidget()
    S.base_top = nil
    S.applied_top = nil
    S.applied_shift = nil
end

-- ============================================================
-- 六、显式重排一次（只由菜单 / 标定确认框触发）
-- ============================================================

function DefectLineGuard:applyNow()
    local st = getSettings()
    if st.enabled == false then return end
    local line_y = tonumber(st.line_y)
    if not line_y then return end

    local ui = self.ui
    local doc = ui and ui.document
    if not doc or not doc.setPageMargins then return end
    if not S.base_top then
        S.base_top = baseTopPx(ui)
    end
    if not S.base_top then return end

    if st.keep_above then
        S.applied_top = nil
        pushMargins(ui, 0, { keep_above = true, line_y = line_y,
                             safe_px = st.safe_px, top_px = S.base_top })
        ui:handleEvent(Event:new("UpdatePos"))
        Notification:notify(_("坏线避让：已重排（正文全部排在坏线以上）。"), 3)
        return
    end

    local rec = recordsOf(st)[layoutSignature(doc) or ""]
    if not rec then
        Notification:notify(_("坏线避让：这本还没标定。请先点「③ 标定当前页」。"), 4)
        return
    end

    local d = normPhase(rec.phase - S.base_top, rec.pitch)
    if math.abs(d) < 0.5 then
        Notification:notify(_("坏线避让：已经对齐了，不需要重排。"), 3)
        return
    end
    -- 当前已经处在同样的边距上（比如刚重排过又点了一次）：不再重复推
    if S.applied_top and math.abs(S.applied_top - (S.base_top + d)) < 1 then
        Notification:notify(_("坏线避让：已经对齐了，不需要重排。"), 3)
        return
    end

    local eff, top = pushMargins(ui, d, { pitch = rec.pitch })
    if not eff then
        Notification:notify(_("坏线避让：重排失败，请看 crash.log。"), 4)
        return
    end
    ui:handleEvent(Event:new("UpdatePos"))
    dbg("applied once: shift %.1fpx, top=%s", eff, tostring(top))
    Notification:notify(T(_("坏线避让：已重排，整体下移 %1 px。"), string.format("%.1f", eff)), 3)
end

-- ============================================================
-- 七、界面
-- ============================================================

function DefectLineGuard:askNumber(title, current, allow_negative, onSave)
    self.input_dialog = InputDialog:new{
        title = title,
        input = current and tostring(current) or "",
        input_type = allow_negative and nil or "number",
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(self.input_dialog) end,
            },
            {
                text = _("Save"),
                is_enter_default = true,
                callback = function()
                    local v = tonumber(self.input_dialog:getInputText())
                    UIManager:close(self.input_dialog)
                    if v then onSave(v) end
                end,
            },
        }},
    }
    UIManager:show(self.input_dialog)
end

function DefectLineGuard:showInfo()
    local st = getSettings()
    local size = Screen:getSize()
    local line_y = tonumber(st.line_y)
    local sig = self.ui and self.ui.document and layoutSignature(self.ui.document) or nil
    local rec = sig and recordsOf(st)[sig] or nil

    local lines = {}
    lines[#lines + 1] = T(_("屏幕 %1 × %2 px"), tostring(size.w), tostring(size.h))
    lines[#lines + 1] = T(_("坏线位置 line_y = %1 px"), tostring(line_y or _("（未设置）")))
    lines[#lines + 1] = T(_("空隙内偏移 = %1 px"), tostring(tonumber(st.gap_offset_px) or 0))

    if st.enabled == false then
        lines[#lines + 1] = _("\n插件状态：已关闭（总开关关着，边距为 KOReader 原生值）")
    elseif st.keep_above then
        lines[#lines + 1] = _("\n插件状态：兜底模式（正文全部排在坏线以上，不做标定）")
    elseif rec then
        lines[#lines + 1] = T(_([[
当前排版：已标定
  行高 %1 px，文字框高 %2 px
  栅格相位 %3 px（行高 %1 循环）
  需要的整体偏移 %4 px
  标定时间 %5]]),
            tostring(rec.pitch), tostring(rec.box_h), tostring(rec.phase),
            string.format("%.1f", rec.shift or 0),
            os.date("%m-%d %H:%M", rec.at or os.time()))
        if S.applied_shift then
            lines[#lines + 1] = T(_("本次打开实际施加偏移：%1 px（上边距 %2 px）"),
                string.format("%.1f", S.applied_shift), tostring(S.applied_top))
        else
            lines[#lines + 1] = _("本次打开没有改动边距（不需要偏移，或这本还没套用标定）")
        end
    else
        lines[#lines + 1] = _([[
当前排版：尚未标定
  打开本书时会自动测量一次并询问是否立即生效；
  也可以点「③ 标定当前页」手动标定。]])
    end

    if S.last_report and S.last_report.touching then
        lines[#lines + 1] = _([[
注意：文字框高度等于行高，API 量不到字形墨迹之间的空白。
插件已按相邻行框的交界对齐；若视觉上仍贴字，用「② 空隙内偏移」微调。]])
    end
    local warn = irregularWarning(rec)
    if warn ~= "" then
        lines[#lines + 1] = "\n" .. warn
    end

    lines[#lines + 1] = _([[
工作方式：打开书时（正文渲染之前）改一次页边距，之后彻底不动。
不挂钩子、不注入 CSS、不在翻页时做任何事 —— 所以不会再反复重载。]])

    UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
end

function DefectLineGuard:addToMainMenu(menu_items)
    local plugin = self

    menu_items.defectlineguard = {
        text = _("坏线避让"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("⓪ 插件总开关"),
                checked_func = function() return getSettings().enabled ~= false end,
                callback = function()
                    local st = getSettings()
                    local turning_on = st.enabled == false
                    if turning_on then
                        st.enabled = true
                    else
                        st.enabled = false
                    end
                    saveSettings(st)
                    if turning_on then
                        if recordsOf(st)[layoutSignature(plugin.ui.document) or ""] then
                            Notification:notify(_("坏线避让：已打开。点「④ 立即生效」套用标定。"), 3)
                        else
                            plugin:applyNow()
                        end
                    else
                        -- 还原 KOReader 原生边距（一次，不循环）
                        if S.base_top then
                            pushMargins(plugin.ui, 0, { top_px = S.base_top })
                            plugin.ui:handleEvent(Event:new("UpdatePos"))
                        end
                        Notification:notify(_("坏线避让：已关闭，边距已还原。"), 3)
                    end
                end,
                help_text = _([[
关掉后插件完全不改动任何东西，页边距就是 KOReader 自己算的值。

这一项也是排查的对照组：关掉它之后如果屏幕还在反复重载，
那问题就不在本插件。]]),
            },
            {
                text = _("① 坏线位置 line_y"),
                callback = function()
                    plugin:askNumber(_("坏线所在的屏幕 y 坐标（像素，从屏幕顶边算起）"),
                        getSettings().line_y, false, function(v)
                            local st = getSettings()
                            st.line_y = v
                            st.line_y_notified = true
                            saveSettings(st)
                            Notification:notify(_("坏线避让：已保存。翻到纯文字页后点「③ 标定当前页」。"), 4)
                        end)
                end,
                help_text = _([[
填坏线在屏幕上的纵向位置（像素）。

量法：截屏后用图片工具看那条线在第几行像素；
或者用行距 130% 之类把空隙撑开，一像素一像素试。]]),
            },
            {
                text = _("② 空隙内偏移"),
                callback = function()
                    plugin:askNumber(_("坏线在空隙里再往下(+) / 往上(-) 挪几像素"),
                        getSettings().gap_offset_px or 0, true, function(v)
                            local st = getSettings()
                            st.gap_offset_px = v
                            st.records = nil -- 偏移变了，旧标定作废
                            saveSettings(st)
                            Notification:notify(_("坏线避让：已保存，请重新标定。"), 4)
                        end)
                end,
                help_text = _([[
标定会把坏线放在两行空隙的正中间。
若视觉上仍觉得贴字，用这里把目标点在空隙里挪几像素。

正数往下，负数往上。改完需要重新标定。]]),
            },
            {
                text = _("③ 标定当前页"),
                callback = function()
                    local rec = plugin:calibrate(false)
                    if not rec then return end
                    local msg = T(_([[
行高 %1 px，文字框高 %2 px，行间空隙 %3 px。
需要整体下移 %4 px，让坏线落在 y=%5 ~ %6 的空隙里。

现在重排一次让它马上生效吗？
（只重排这一次；选「稍后」则下次打开本书自动生效。）]]),
                        tostring(rec.pitch), tostring(rec.box_h),
                        tostring(round(rec.gap)),
                        string.format("%.1f", rec.shift),
                        tostring(round(rec.gap_top)), tostring(round(rec.gap_bot)))
                    local warn = irregularWarning(rec)
                    if warn ~= "" then msg = msg .. "\n\n" .. warn end
                    UIManager:show(ConfirmBox:new{
                        text = msg,
                        ok_text = _("现在生效"),
                        ok_callback = function() plugin:applyNow() end,
                        cancel_text = _("稍后"),
                    })
                end,
                help_text = _([[
测量当前页的行栅格，算出正文需要整体偏移多少像素，然后存起来。

这一步只读取文字框坐标，不改动任何排版，所以不会引起重排。
下次打开书时，插件会在正文渲染之前就把这个偏移套上。]]),
            },
            {
                text = _("④ 立即生效（重排一次）"),
                callback = function()
                    plugin:applyNow()
                end,
                help_text = _([[
把已保存的标定结果马上套到当前页：改一次页边距、重排一次。

这是插件唯一会主动重排的地方，而且只在你点它的时候发生。
平时开书不需要点 —— 开书时已经自动套好了。]]),
            },
            {
                text = _("⑤ 兜底：正文全部排在坏线以上"),
                checked_func = function() return getSettings().keep_above == true end,
                callback = function()
                    local st = getSettings()
                    st.keep_above = not st.keep_above
                    saveSettings(st)
                    plugin:applyNow()
                end,
                help_text = _([[
加大下边距，让所有正文都排在坏线以上。

绝对稳妥，坏线永远不会压字，代价是每页少几行。
适合插图页、行距太小藏不住的情况。]]),
            },
            {
                text = _("⑥ 调试日志"),
                checked_func = function() return getSettings().debug_log == true end,
                callback = function()
                    local st = getSettings()
                    st.debug_log = not st.debug_log
                    saveSettings(st)
                    S.log_count = 0
                    S.log_full = false
                end,
                help_text = _([[
把插件动作写进 crash.log（以 [DLG] 开头），每次运行最多 120 条。

排查问题时打开，平时保持关闭。]]),
            },
            {
                text = _("查看当前状态"),
                callback = function() plugin:showInfo() end,
            },
        },
    }
end

return DefectLineGuard
