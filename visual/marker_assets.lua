-- 坏线进度标记 · 像素资产（纯数据 + 两个绘制辅助函数）
-- 单位：设备像素。x 以图标盒左边缘为 0，y 以上边缘为 0。
-- 1-bit：只有黑像素，无灰度、无抗锯齿。
--
-- 锚点：
--   center  图案中线与坏线重合，y = line_y - size // 2   （心形 / 星芒 等）
--   stand   根部最后一行压在坏线上沿、向上生长，y = line_y - size （小树 / 小蘑菇）

local M = {}

M.icons = {
    tree = {  -- 小树  11x11, 57 个黑像素, anchor = stand
        size = 11,
        anchor = "stand",
        rows = {
            { {4, 3} },
            { {3, 5} },
            { {2, 7} },
            { {1, 9} },
            { {0, 11} },
            { {3, 5} },
            { {4, 3} },
            { {4, 3} },
            { {4, 3} },
            { {4, 3} },
            { {3, 5} },
        },
    },
    mushroom = {  -- 小蘑菇  11x11, 71 个黑像素, anchor = stand
        size = 11,
        anchor = "stand",
        rows = {
            { {2, 7} },
            { {1, 9} },
            { {0, 11} },
            { {0, 3}, {5, 1}, {8, 3} },
            { {0, 11} },
            { {2, 7} },
            { {3, 5} },
            { {4, 3} },
            { {4, 3} },
            { {4, 3} },
            { {3, 5} },
        },
    },
    tree9 = {  -- 小树 · 紧凑  9x9, 41 个黑像素, anchor = stand
        size = 9,
        anchor = "stand",
        rows = {
            { {4, 1} },
            { {3, 3} },
            { {2, 5} },
            { {1, 7} },
            { {0, 9} },
            { {2, 5} },
            { {3, 3} },
            { {3, 3} },
            { {2, 5} },
        },
    },
    mushroom9 = {  -- 小蘑菇 · 紧凑  9x9, 51 个黑像素, anchor = stand
        size = 9,
        anchor = "stand",
        rows = {
            { {2, 5} },
            { {1, 7} },
            { {0, 9} },
            { {0, 2}, {3, 3}, {7, 2} },
            { {0, 9} },
            { {3, 3} },
            { {3, 3} },
            { {3, 3} },
            { {2, 5} },
        },
    },
    heart = {  -- 心形  11x11, 81 个黑像素, anchor = center
        size = 11,
        anchor = "center",
        rows = {
            { {2, 2}, {7, 2} },
            { {1, 4}, {6, 4} },
            { {0, 11} },
            { {0, 11} },
            { {0, 11} },
            { {0, 11} },
            { {1, 9} },
            { {2, 7} },
            { {3, 5} },
            { {4, 3} },
            { {5, 1} },
        },
    },
    sparkle = {  -- 四角星芒  11x11, 49 个黑像素, anchor = center
        size = 11,
        anchor = "center",
        rows = {
            { {5, 1} },
            { {4, 3} },
            { {4, 3} },
            { {3, 5} },
            { {2, 7} },
            { {0, 11} },
            { {2, 7} },
            { {3, 5} },
            { {4, 3} },
            { {4, 3} },
            { {5, 1} },
        },
    },
    paw = {  -- 猫爪  11x11, 58 个黑像素, anchor = center
        size = 11,
        anchor = "center",
        rows = {
            {},
            { {0, 2}, {3, 2}, {6, 2}, {9, 2} },
            { {0, 2}, {3, 2}, {6, 2}, {9, 2} },
            {},
            { {3, 5} },
            { {2, 7} },
            { {1, 9} },
            { {1, 9} },
            { {2, 7} },
            { {3, 5} },
            {},
        },
    },
    star = {  -- 五角星  11x11, 51 个黑像素, anchor = center
        size = 11,
        anchor = "center",
        rows = {
            { {5, 1} },
            { {4, 3} },
            { {4, 3} },
            { {0, 11} },
            { {1, 9} },
            { {2, 7} },
            { {2, 7} },
            { {1, 3}, {7, 3} },
            { {0, 2}, {9, 2} },
            {},
            {},
        },
    },
    tulip = {  -- 小花（郁金香）  11x11, 54 个黑像素, anchor = center
        size = 11,
        anchor = "center",
        rows = {
            { {2, 1}, {8, 1} },
            { {2, 2}, {7, 2} },
            { {1, 9} },
            { {1, 9} },
            { {1, 9} },
            { {2, 7} },
            { {3, 5} },
            { {4, 3} },
            { {4, 3} },
            { {4, 3} },
            {},
        },
    },
    cat = {  -- 小猫脸  11x11, 59 个黑像素, anchor = center
        size = 11,
        anchor = "center",
        rows = {
            { {2, 1}, {8, 1} },
            { {2, 2}, {7, 2} },
            { {1, 9} },
            { {1, 9} },
            { {1, 2}, {4, 3}, {8, 2} },
            { {1, 9} },
            { {1, 3}, {5, 1}, {7, 3} },
            { {2, 7} },
            { {3, 5} },
            {},
            {},
        },
    },
    leaf = {  -- 小叶子  11x11, 41 个黑像素, anchor = center
        size = 11,
        anchor = "center",
        rows = {
            { {8, 2} },
            { {6, 4} },
            { {5, 5} },
            { {4, 5} },
            { {3, 5} },
            { {2, 5} },
            { {1, 5} },
            { {1, 5} },
            { {2, 3} },
            { {2, 1} },
            { {1, 1} },
        },
    },
    heart9 = {  -- 心形 · 紧凑  9x9, 46 个黑像素, anchor = center
        size = 9,
        anchor = "center",
        rows = {
            { {1, 2}, {6, 2} },
            { {0, 4}, {5, 4} },
            { {0, 9} },
            { {0, 9} },
            { {1, 7} },
            { {2, 5} },
            { {3, 3} },
            { {4, 1} },
            {},
        },
    },
    sparkle9 = {  -- 星芒 · 紧凑  9x9, 27 个黑像素, anchor = center
        size = 9,
        anchor = "center",
        rows = {
            { {4, 1} },
            { {3, 3} },
            { {2, 5} },
            { {0, 9} },
            { {2, 5} },
            { {3, 3} },
            { {4, 1} },
            {},
            {},
        },
    },
}

-- 由图案名 + 进度点 + 坏线位置算出左上角
-- progress_x : 进度对应的屏幕 x（图案中心列会对准它）
-- line_y     : 坏线上沿的屏幕 y
function M.anchor_xy(name, progress_x, line_y)
    local icon = M.icons[name]
    if not icon then return nil end
    local x = progress_x - math.floor(icon.size / 2)
    local y
    if icon.anchor == "stand" then
        y = line_y - icon.size       -- 根盘底边 = 坏线上沿
    else
        y = line_y - math.floor(icon.size / 2)
    end
    return x, y
end

-- 把图案画到目标 blitbuffer 上（逐行 paintRect，不缩放、不插值）
-- color：沿用信息带现有的前景色常量
function M.paint(bb, name, x, y, color)
    local icon = M.icons[name]
    if not icon then return end
    for row = 0, icon.size - 1 do
        local segs = icon.rows[row + 1]
        for i = 1, #segs do
            local seg = segs[i]
            bb:paintRect(x + seg[1], y + row, seg[2], 1, color)
        end
    end
end

return M
