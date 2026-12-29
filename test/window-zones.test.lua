-- lua test/window-zones.test.lua : checks the pure geometry without Hyprland.
local M = dofile((arg[0]:match("^(.*)/test/[^/]+$") or ".") .. "/hypr/window-zones.lua")

local function eq(a, b, what)
  assert(M.json(a) == M.json(b), what .. ": " .. M.json(a) .. " ~= " .. M.json(b))
end

local mon = { x = 0, y = 0, width = 3440, height = 1440, scale = 1, transform = 0,
              reserved = { top = 26, left = 0, right = 0, bottom = 0 } }

local a = M.area(mon)
eq(a, { x = 0, y = 26, w = 3440, h = 1414 }, "area minus bar")
eq(M.area(mon, { edge = "bottom", size = 64 }), { x = 0, y = 26, w = 3440, h = 1350 }, "area minus dock")

local hidpi = { x = 3440, y = 744, width = 2880, height = 1800, scale = 2, transform = 0, reserved = { top = 26 } }
eq(M.area(hidpi), { x = 3440, y = 770, w = 1440, h = 874 }, "scaled monitor")

-- Halves leave gaps_out at the screen edges and 2 x gaps_in between them.
local left = M.cell(a, { 0, 0, 1/2, 1 }, 10, 5)
local right = M.cell(a, { 1/2, 0, 1, 1 }, 10, 5)
eq(left, { x = 10, y = 36, w = 1705, h = 1394 }, "left half")
eq(right, { x = 1725, y = 36, w = 1705, h = 1394 }, "right half")
assert(right.x - (left.x + left.w) == 10, "gap between halves")

local function hit(x, y, mx, my, mw, mh) return M.edge_hit(mx or 0, my or 0, mw or 3440, mh or 1440, x, y) end
eq(hit(2, 700), { cell = 1, layout = 1 }, "left edge")
eq(hit(3437, 700), { cell = 2, layout = 1 }, "right edge")
assert(hit(1700, 700) == nil, "middle is no edge")
assert(hit(1720, 2) == nil, "top centre is the panel's, not an edge")
local Q = M.QUARTERS
eq(hit(0, 0), { cell = 1, layout = Q }, "top-left corner")
eq(hit(3439, 0), { cell = 2, layout = Q }, "top-right corner")
eq(hit(0, 1439), { cell = 3, layout = Q }, "bottom-left corner")
eq(hit(3439, 1439), { cell = 4, layout = Q }, "bottom-right corner")
eq(hit(0, 47), { cell = 1, layout = Q }, "47 px from the corner is still the corner")
eq(hit(0, 48), { cell = 1, layout = 1 }, "48 px from the corner is the side again")
eq(hit(47, 0), { cell = 1, layout = Q }, "along the top edge near the corner")
assert(hit(48, 0) == nil, "along the top edge away from the corner")
eq(hit(3440 + 1, 744 + 1, 3440, 744, 1440, 900), { cell = 1, layout = Q }, "corner of an offset monitor")
eq(hit(3440 + 1439, 744 + 899, 3440, 744, 1440, 900), { cell = 4, layout = Q }, "far corner of an offset monitor")

-- A half at a side, given how far it reaches: the caller gives a side that
-- borders another monitor a reach of its own (0 there means no half at all).
eq(M.side_half(0, 3440, 2, 6, "left"), { layout = 1, cell = 1 }, "left half within reach")
eq(M.side_half(0, 3440, 3438, 6, "right"), { layout = 1, cell = 2 }, "right half within reach")
assert(M.side_half(0, 3440, 2, 0, "left") == nil, "a reach of 0 snaps to no half")
assert(M.side_half(0, 3440, 40, 6, "left") == nil, "a point past the reach is no half")
eq(M.side_half(0, 3440, 40, 48, "left"), { layout = 1, cell = 1 }, "a wider reach reaches further")
eq(M.side_half(3440, 1440, 3442, 6, "left"), { layout = 1, cell = 1 }, "a side of an offset monitor")

assert(M.in_hotspot(a, 0, 0, 3440, 1720, 5), "top centre")
assert(not M.in_hotspot(a, 0, 0, 3440, 200, 5), "top left corner is not the hotspot")
assert(not M.in_hotspot(a, 0, 0, 3440, 1720, 400), "below the bar is not the hotspot")
assert(M.in_hotspot({ x = 0, y = 0, w = 3440, h = 1440 }, 0, 0, 3440, 1720, 2), "hotspot without a bar")

local p = M.panel(a, 0, 3440)
assert(p.y > a.y and math.abs(p.x + p.w / 2 - 1720) <= 1, "panel centred under the bar")
local c = p.tiles[1].cells[2]
eq(M.panel_hit(p, c.x + 1, c.y + 1), { cell = 2, layout = 1 }, "hit right half tile")
local s = p.tiles[#p.tiles].cells[1]
eq(M.panel_hit(p, s.x + 1, s.y + 1), { cell = 1, layout = #M.LAYOUTS }, "hit scratchpad")
assert(M.panel_hit(p, p.x + 1, p.y + 1) == nil, "panel padding hits nothing")

-- Three windows in the left half: each a titlebar lower and 24 px further right,
-- the front one ending exactly at the zone's corner.
local fan = { M.fan(left, 3, 0, 30), M.fan(left, 3, 1, 30), M.fan(left, 3, 2, 30) }
eq(fan[1], { x = 10, y = 36, w = 1657, h = 1334 }, "fan back")
eq(fan[3], { x = 58, y = 96, w = 1657, h = 1334 }, "fan front")
assert(fan[3].x + fan[3].w == left.x + left.w and fan[3].y + fan[3].h == left.y + left.h, "fan fills the zone")
eq(M.fan(left, 1, 0, 30), left, "one window fills the zone")
assert(M.fan_slot(left, fan[2], 30) == 1, "slot of the middle window")
assert(M.fan_slot(left, { x = 300, y = 300, w = 400, h = 300 }, 30) == nil, "a loose window is no member")
assert(M.fan_slot(left, { x = 10, y = 36, w = 3000, h = 300 }, 30) == nil, "a window wider than the zone is no member")
eq(M.fan(left, 7, 5, 30), M.fan(left, 5, 0, 30), "the sixth window starts again at the back")

-- Centre layout: a half in the middle, a quarter either side, the usual gaps.
local centre
for i, l in ipairs(M.LAYOUTS) do if l.name == "Centre" then centre = l end end
assert(centre, "centre layout exists")
local mid = M.cell(a, centre.cells[2], 10, 5)
eq(mid, { x = 865, y = 36, w = 1710, h = 1394 }, "centre cell")
assert(M.LAYOUTS[#M.LAYOUTS].scratchpad, "scratchpad stays last")
for _, w in ipairs({ 720, 1440, 3440 }) do
  local pw = M.panel(M.area({ x = 0, y = 0, width = w, height = 900, scale = 1, transform = 0, reserved = { top = 26 } }), 0, w)
  assert(pw.x >= 0 and pw.x + pw.w <= w, "panel fits " .. w .. " px")
end

local nw, nh = M.new_size(150)
assert(nw == "min(min(1100,monitor_w*0.64)*1.50,monitor_w*0.9)", "new window width rule: " .. nw)
assert(nh == "min(min(760,monitor_h*0.68)*1.50,monitor_h*0.9)", "new window height rule: " .. nh)

assert(M.json({ a = { 1, 2 }, b = "x", c = true }) == '{"a":[1,2],"b":"x","c":true}', "json")
assert(M.json({ x = 1.6 }) == '{"x":2}', "json rounds numbers")
assert(M.json("a\"b\\c") == '"a\\u0022b\\u005cc"', "json escapes")

-- Custom layouts: columns of any widths, normalised, each optionally split 50 / 50.
-- Fractions need an exact comparison; eq goes through json, which rounds.
local function same(x, y, what)
  local function walk(u, v)
    if type(u) == "number" and type(v) == "number" then return math.abs(u - v) < 1e-9 end
    if type(u) ~= "table" or type(v) ~= "table" or #u ~= #v then return false end
    for i = 1, #u do if not walk(u[i], v[i]) then return false end end
    return true
  end
  assert(walk(x, y), what)
end
same(M.custom_cells({ cols = { 60, 40 }, split = { false, true } }),
   { { 0, 0, 0.6, 1 }, { 0.6, 0, 1, 1 / 2 }, { 0.6, 1 / 2, 1, 1 } }, "60 / 40, right split")
same(M.custom_cells({ cols = { 20, 40, 20 } }), { { 0, 0, 0.25, 1 }, { 0.25, 0, 0.75, 1 }, { 0.75, 0, 1, 1 } }, "widths normalise")
same(M.custom_cells({ cols = { 100 }, split = { true } }), { { 0, 0, 1, 1 / 2 }, { 0, 1 / 2, 1, 1 } }, "one column split: top and bottom")
same(M.custom_cells({ cols = { 99, 1 } }), { { 0, 0, 0.95, 1 }, { 0.95, 0, 1, 1 } }, "no column under 5 %")
assert(M.custom_cells({ cols = {} }) == nil, "no columns is no layout")
assert(M.custom_cells({ cols = { 20, 20, 20, 20, 20 } }) == nil, "more than four columns is no layout")
assert(M.custom_cells({ cols = { 50, "x" } }) == nil, "a column that is no number is no layout")
assert(M.custom_cells({ cols = { 50, 0 / 0 } }) == nil, "NaN is no layout")
assert(M.custom_cells("x") == nil, "a string is no layout")

local builtin = #M.LAYOUTS
local L = M.layouts({ { cols = { 60, 40 } }, { cols = {} }, { cols = { 30, 70 } }, { cols = { 50, 50 } }, { cols = { 25, 75 } } })
assert(#L == builtin + 3, "up to three valid custom layouts, got " .. (#L - builtin))
assert(L[builtin].name == "Custom 1" and L[builtin + 1].name == "Custom 2" and L[builtin + 2].name == "Custom 3", "named in order, invalid ones skipped")
same(L[builtin + 1].cells[1], { 0, 0, 0.3, 1 }, "the second valid one is the second custom")
assert(L[#L].scratchpad, "scratchpad stays last with custom layouts")
assert(L[M.QUARTERS].name == "Quarters" and L[1].name == "Halves", "built-in positions stay, edges and corners rely on them")
assert(#M.layouts(nil) == builtin and #M.layouts("x") == builtin, "no custom layouts: just the built-ins")

M.LAYOUTS = L
for _, w in ipairs({ 720, 1440, 1800, 3440 }) do
  local pw = M.panel(M.area({ x = 0, y = 0, width = w, height = 900, scale = 1, transform = 0, reserved = { top = 26 } }), 0, w)
  assert(pw.x >= 0 and pw.x + pw.w <= w, "panel with custom layouts fits " .. w .. " px")
  assert(#pw.tiles == #L, "a tile per layout")
end
M.LAYOUTS = M.layouts({})

local narrow = M.panel(M.area({ x = 0, y = 0, width = 720, height = 1280, scale = 1, transform = 0, reserved = { top = 26 } }), 0, 720)
assert(narrow.x >= 0 and narrow.x + narrow.w <= 720, "panel fits a narrow screen")

print("ok")
