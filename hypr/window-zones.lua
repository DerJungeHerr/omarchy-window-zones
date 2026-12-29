-- Window Zones: Windows-style window snapping for Omarchy floating workspaces.
--
-- Service.qml loads this file into Hyprland with `hyprctl eval` when the shell
-- starts and after every config reload (a reload starts a fresh Lua state):
--   window_zones_gen = 1731100000000  window_zones_dock = { edge = "bottom", size = 51 }  dofile(".../window-zones.lua")
-- window_zones_gen identifies the loading service; the overlay ignores other generations.
--
-- Hyprland has no drag events and Omarchy's titlebar plugin swallows titlebar
-- clicks, so a drag is recognised by watching: the active window moving by the
-- same amount as the cursor. A release with the cursor standing still is found
-- by nudging the cursor one pixel: a held window follows it, a dropped one does not.
--
-- Runs inside the compositor: never call hyprctl from here.

local M = {}

local IDLE_MS, DRAG_MS = 50, 16
local TOL = 2          -- px: how closely the window has to follow the cursor
local STILL_MS = 120   -- stillness before the release probe
local EDGE = 6         -- px: width of the snap strips along the screen edges
local CORNER = 48      -- px: how far from a corner along an edge still means that corner
local HOT_HALF = 0.15  -- half-width of the top-centre hotspot, as part of the monitor width
-- Defaults for what the bar widget's settings can change (see the runtime part).
local FAN_X = 24       -- px: each window in a shared zone sits this far right of the one behind
local FAN_MAX = 5      -- windows fanned out per zone; more start again at the back
local PEEK_MS = 250    -- hover over a covered window in a fan this long to peek at it
local PEEK_OPACITY = 0.85

-- Edges and corners refer to these by position (Halves first, Quarters), so
-- custom layouts go after them, and the scratchpad stays last.
local BUILTIN = {
  { name = "Halves", cells = { { 0, 0, 1/2, 1 }, { 1/2, 0, 1, 1 } } },
  { name = "Thirds", cells = { { 0, 0, 1/3, 1 }, { 1/3, 0, 2/3, 1 }, { 2/3, 0, 1, 1 } } },
  { name = "Wide left", cells = { { 0, 0, 2/3, 1 }, { 2/3, 0, 1, 1 } } },
  { name = "Wide right", cells = { { 0, 0, 1/3, 1 }, { 1/3, 0, 1, 1 } } },
  { name = "Quarters", cells = { { 0, 0, 1/2, 1/2 }, { 1/2, 0, 1, 1/2 }, { 0, 1/2, 1/2, 1 }, { 1/2, 1/2, 1, 1 } } },
  { name = "Full", cells = { { 0, 0, 1, 1 } } },
  { name = "Centre", cells = { { 0, 0, 1/4, 1 }, { 1/4, 0, 3/4, 1 }, { 3/4, 0, 1, 1 } } },
}
local SCRATCHPAD = { name = "Scratchpad", scratchpad = true, cells = { { 0, 0, 1, 1 } } }
local MAX_CUSTOM, MAX_COLS = 3, 4

for i, layout in ipairs(BUILTIN) do
  if layout.name == "Quarters" then M.QUARTERS = i end
end

-- A layout from the settings: { cols = { widths }, split = { bools } }. Widths
-- are relative (percent in the popup), each kept within 5..95 so no cell gets
-- too thin; a split column holds a top and a bottom half. nil when malformed:
-- this comes from shell.json, which can be edited by hand.
function M.custom_cells(spec)
  if type(spec) ~= "table" or type(spec.cols) ~= "table" then return end
  local cols, split = spec.cols, type(spec.split) == "table" and spec.split or {}
  if #cols < 1 or #cols > MAX_COLS then return end
  local widths, sum = {}, 0
  for i = 1, #cols do
    local v = cols[i]
    if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then return end
    widths[i] = math.min(95, math.max(5, v))
    sum = sum + widths[i]
  end
  local cells, x0 = {}, 0
  for i, v in ipairs(widths) do
    local x1 = i == #widths and 1 or x0 + v / sum
    if split[i] == true then
      cells[#cells + 1] = { x0, 0, x1, 1/2 }
      cells[#cells + 1] = { x0, 1/2, x1, 1 }
    else
      cells[#cells + 1] = { x0, 0, x1, 1 }
    end
    x0 = x1
  end
  return cells
end

-- The panel's layouts: the built-ins, then up to three valid custom ones, then the scratchpad.
function M.layouts(custom)
  local list = {}
  for _, l in ipairs(BUILTIN) do list[#list + 1] = l end
  local n = 0
  for _, spec in ipairs(type(custom) == "table" and custom or {}) do
    local cells = n < MAX_CUSTOM and M.custom_cells(spec)
    if cells then
      n = n + 1
      list[#list + 1] = { name = "Custom " .. n, cells = cells }
    end
  end
  list[#list + 1] = SCRATCHPAD
  return list
end

M.LAYOUTS = M.layouts()

-- Usable box of a monitor in global logical coordinates: minus the bar and
-- other reserved edges, and minus the dock, which reserves nothing itself.
function M.area(mon, dock)
  local w, h = mon.width / mon.scale, mon.height / mon.scale
  if mon.transform % 2 == 1 then w, h = h, w end
  local r = mon.reserved or {}
  local a = { x = mon.x + (r.left or 0), y = mon.y + (r.top or 0) }
  a.w = w - (r.left or 0) - (r.right or 0)
  a.h = h - (r.top or 0) - (r.bottom or 0)
  if dock and dock.size and dock.size > 0 then
    if dock.edge == "bottom" then a.h = a.h - dock.size
    elseif dock.edge == "top" then a.y, a.h = a.y + dock.size, a.h - dock.size
    elseif dock.edge == "left" then a.x, a.w = a.x + dock.size, a.w - dock.size
    elseif dock.edge == "right" then a.w = a.w - dock.size end
  end
  return a
end

-- The outer box (titlebar included) for a cell given as fractions of the area.
-- Screen edges get gaps_out, inner edges gaps_in, like tiled windows.
function M.cell(a, c, out, inn)
  local x0 = a.x + c[1] * a.w + (c[1] == 0 and out or inn)
  local y0 = a.y + c[2] * a.h + (c[2] == 0 and out or inn)
  local x1 = a.x + c[3] * a.w - (c[3] == 1 and out or inn)
  local y1 = a.y + c[4] * a.h - (c[4] == 1 and out or inn)
  return { x = math.floor(x0 + 0.5), y = math.floor(y0 + 0.5),
           w = math.floor(x1 - x0 + 0.5), h = math.floor(y1 - y0 + 0.5) }
end

-- The dropdown: one small screen per layout, centred under the bar. Rects are
-- global; every tile carries its cells as hit boxes.
function M.panel(a, mon_x, mon_w)
  local pad, gap = 14, 12
  local n = #M.LAYOUTS
  -- Narrow screens get smaller tiles so the whole panel stays on screen.
  local tw = math.min(120, math.floor((mon_w - 32 - (n - 1) * gap - 2 * pad) / n))
  local th = math.floor(tw * a.h / a.w + 0.5)
  local p = { w = n * tw + (n - 1) * gap + 2 * pad, h = th + 2 * pad, tiles = {} }
  p.x = math.floor(mon_x + (mon_w - p.w) / 2 + 0.5)
  p.y = a.y + 8
  for i, layout in ipairs(M.LAYOUTS) do
    local t = { x = p.x + pad + (i - 1) * (tw + gap), y = p.y + pad, w = tw, h = th, cells = {} }
    for j, c in ipairs(layout.cells) do
      t.cells[j] = M.cell(t, c, 3, 2)
    end
    p.tiles[i] = t
  end
  return p
end

local function inside(r, x, y, margin)
  margin = margin or 0
  return x >= r.x - margin and x < r.x + r.w + margin and y >= r.y - margin and y < r.y + r.h + margin
end

-- What a drop at (x, y) would do: { layout = i, cell = j } or nil.
function M.panel_hit(p, x, y)
  for i, t in ipairs(p.tiles) do
    for j, c in ipairs(t.cells) do
      if inside(c, x, y) then return { layout = i, cell = j } end
    end
  end
end

-- Window k (0 = back) of n sharing a zone: each a titlebar lower and FAN_X
-- further right than the one behind, all shrunk so the fan fills the zone.
function M.fan(zone, n, k, bar)
  n = math.min(n, FAN_MAX)
  k = k % FAN_MAX
  return { x = zone.x + k * FAN_X, y = zone.y + k * bar,
           w = zone.w - (n - 1) * FAN_X, h = zone.h - (n - 1) * bar }
end

-- The fan slot an outer box sits in within a zone, or nil.
function M.fan_slot(zone, r, bar)
  if r.x + r.w > zone.x + zone.w + TOL or r.y + r.h > zone.y + zone.h + TOL then return end
  for k = 0, FAN_MAX - 1 do
    if math.abs(r.x - (zone.x + k * FAN_X)) <= TOL and math.abs(r.y - (zone.y + k * bar)) <= TOL then return k end
  end
end

-- At a screen edge: a quarter near a corner, else a half at the left or right.
function M.edge_hit(mx, my, mw, mh, x, y)
  local left, right = x < mx + EDGE, x >= mx + mw - EDGE
  local top, bottom = y < my + EDGE, y >= my + mh - EDGE
  local near_left, near_right = x < mx + CORNER, x >= mx + mw - CORNER
  local near_top, near_bottom = y < my + CORNER, y >= my + mh - CORNER
  if (left or right or top or bottom) and (near_left or near_right) and (near_top or near_bottom) then
    return { layout = M.QUARTERS, cell = (near_left and 1 or 2) + (near_top and 0 or 2) }
  end
  if left then return { layout = 1, cell = 1 } end
  if right then return { layout = 1, cell = 2 } end
end

-- A half at the left or right side of a monitor, or nil: within `reach` px of
-- that side. The caller works the reach out per side, so a side that borders
-- another monitor can be given a reach of its own (0 to snap not at all there).
function M.side_half(mx, mw, x, reach, side)
  if side == "left" and x < mx + reach then return { layout = 1, cell = 1 } end
  if side == "right" and x >= mx + mw - reach then return { layout = 1, cell = 2 } end
end

-- The bar's strip above the usable area, or a thin strip when nothing is reserved on top.
function M.in_hotspot(a, mon_x, mon_y, mon_w, x, y)
  return y < math.max(a.y, mon_y + EDGE) and math.abs(x - (mon_x + mon_w / 2)) <= mon_w * HOT_HALF
end

-- Window rule expressions for Omarchy's open size scaled to pct %, never more
-- than 90 % of the monitor.
function M.new_size(pct)
  local f = string.format("%.2f", pct / 100)
  return "min(min(1100,monitor_w*0.64)*" .. f .. ",monitor_w*0.9)",
         "min(min(760,monitor_h*0.68)*" .. f .. ",monitor_h*0.9)"
end

-- Minimal JSON for the overlay: numbers, strings without quotes, arrays, objects.
function M.json(v)
  local t = type(v)
  if t == "table" then
    if v[1] ~= nil or next(v) == nil then
      local out = {}
      for i, x in ipairs(v) do out[i] = M.json(x) end
      return "[" .. table.concat(out, ",") .. "]"
    end
    local out, keys = {}, {}
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do out[#out + 1] = '"' .. k .. '":' .. M.json(v[k]) end
    return "{" .. table.concat(out, ",") .. "}"
  elseif t == "string" then
    return '"' .. v:gsub('[%c"\\]', function(ch) return string.format("\\u%04x", ch:byte()) end) .. '"'
  elseif t == "boolean" then
    return tostring(v)
  end
  return tostring(math.floor(v + 0.5))
end

if not hl then return M end

-- Runtime -----------------------------------------------------------------

-- A settings change loads this file again into the same Lua state; the new load
-- takes over what the previous one knew about placed windows.
local previous = window_zones
if previous and previous.stop then previous.stop() end
window_zones = M

local gen = math.floor(tonumber(window_zones_gen) or 0)
M.gen = gen

-- Settings from the bar widget; anything missing keeps its default.
local cfg = type(window_zones_settings) == "table" and window_zones_settings or {}
local function setting(key, default)
  local v = cfg[key]
  if type(v) ~= type(default) then return default end
  if type(v) == "number" and (v ~= v or v == math.huge or v == -math.huge) then return default end
  return v
end
-- Numbers stay within the popup's ranges even when shell.json is edited by hand:
-- a huge fan would mean long loops inside the compositor.
local function within(key, default, lo, hi) return math.min(hi, math.max(lo, math.floor(setting(key, default)))) end
local ENABLED, EDGES, PANEL, FAN, PEEK =
  setting("enabled", true), setting("edges", true), setting("panel", true), setting("fan", true), setting("peek", true)
FAN_MAX = within("fanMax", FAN_MAX, 1, 8)
FAN_X = within("fanOffset", FAN_X, 0, 60)
PEEK_MS = within("peekDelay", PEEK_MS, 0, 2000)
PEEK_OPACITY = within("peekOpacity", PEEK_OPACITY * 100, 10, 100) / 100
local NEW_SIZE = within("newWindowSize", 100, 50, 150)
-- A side that borders another monitor is where the cursor crosses over, so a
-- half snaps to none of it by default, as on Windows. `sharedEdges` keeps the
-- half, over `sharedEdgeWidth` px of that side, so it is easy to catch.
local SHARED_EDGES = setting("sharedEdges", false)
local SHARED_EDGE_WIDTH = within("sharedEdgeWidth", 24, EDGE, 200)
M.LAYOUTS = M.layouts(setting("layouts", {}))
-- The dock reserves no space of its own, so Window Zones keeps windows clear of
-- it. A dock that hides on workspaces with windows takes none, so this setting
-- lets that be turned off.
local dock = setting("reserveDock", true) and window_zones_dock or nil

local function xy(t) return t.x or t[1], t.y or t[2] end

local function opt(key, fallback)
  local ok, v = pcall(hl.get_config, key)
  if not ok or v == nil then return fallback end
  if type(v) == "table" then return v.top or v[1] or fallback end
  return v
end

local function on_floating_workspace(w)
  for _, tag in pairs(w.tags or {}) do
    if tag == "omarchy-floating-workspace" then return true end
  end
  return false
end

local function eligible(w)
  if not (w and w.mapped and w.floating and not w.pinned and w.fullscreen == 0 and not w.group) then return false end
  if not w.workspace or w.workspace.special then return false end
  return on_floating_workspace(w)
end

local function window(addr)
  for _, w in ipairs(hl.get_windows()) do
    if w.address == addr then return w end
  end
end

local function monitor_box(m)
  local w, h = m.width / m.scale, m.height / m.scale
  if m.transform % 2 == 1 then w, h = h, w end
  return m.x, m.y, w, h
end

local function shell_quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

-- Spawned calls may arrive out of order: seq lets the overlay keep the newest.
local seq = 0
local function overlay(state)
  seq = seq + 1
  local json = state and M.json(state) or "{}"
  hl.exec_cmd("omarchy-shell -q window-zones show " .. gen .. " " .. seq .. " " .. shell_quote(json))
end

local function dispatch(d) pcall(hl.dispatch, d) end

-- Windows Window Zones placed: their size before, the box they got, and their zone.
-- Kept in a file too, since a config reload starts a fresh Lua state; the runtime
-- dir is emptied at logout, as window addresses are.
local STATE = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/window-zones-snapped.lua"

local function finite(v) return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge end

-- The file is data: read without access to any globals, and only well-formed
-- entries of windows that still exist are kept.
local function restore()
  local chunk = loadfile(STATE, "t", {})
  local ok, t = pcall(chunk or error)
  if not ok or type(t) ~= "table" then return {} end
  local alive = {}
  for _, w in ipairs(hl.get_windows()) do alive[w.address] = true end
  local function numbers(r, keys)
    if type(r) ~= "table" then return false end
    for _, k in ipairs(keys) do if not finite(r[k]) then return false end end
    return true
  end
  local kept = {}
  for addr, s in pairs(t) do
    if type(addr) == "string" and addr:match("^0x%x+$") and alive[addr] and numbers(s, { "w", "h" })
        and (s.box == nil or numbers(s.box, { "x", "y", "w", "h" }))
        and (s.zone == nil or numbers(s.zone, { "x", "y", "w", "h", "ws", "bar" })) then
      kept[addr] = s
    end
  end
  return kept
end

local snapped = previous and previous.snapped or restore()
M.snapped = snapped

local function save()
  local function lua(v)
    if type(v) ~= "table" then return finite(v) and string.format("%q", v) or "nil" end
    local parts = {}
    for k, x in pairs(v) do parts[#parts + 1] = "[" .. string.format("%q", k) .. "]=" .. lua(x) end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  local f = io.open(STATE .. ".tmp", "w")
  if not f then return end
  f:write("return ", lua(snapped), "\n")
  f:close()
  os.rename(STATE .. ".tmp", STATE)
end

local function forget(addr)
  snapped[addr] = nil
  save()
end

local function place(addr, box, zone)
  local w = window(addr)
  if not w then return end
  local ww, wh = xy(w.size)
  if not snapped[addr] then snapped[addr] = { w = ww, h = wh } end
  local target = { x = box.x, y = box.y + zone.bar, w = box.w, h = box.h - zone.bar }
  if target.w < 50 or target.h < 50 then return end
  snapped[addr].box, snapped[addr].zone = target, zone
  save()
  local win = "address:" .. addr
  -- A window dragged near another monitor may have been handed to it on the
  -- way: put it on the zone's workspace before placing it there.
  if w.workspace and w.workspace.id ~= zone.ws then
    dispatch(hl.dsp.window.move({ window = win, workspace = tostring(zone.ws), follow = false }))
    dispatch(hl.dsp.focus({ window = win }))
  end
  dispatch(hl.dsp.window.resize({ window = win, x = target.w, y = target.h, relative = false }))
  dispatch(hl.dsp.window.move({ window = win, x = target.x, y = target.y }))
end

-- The windows already fanned out in a zone, back to front. Read from where the
-- windows are, so it holds after a reload too.
local function members(zone, skip)
  local list = {}
  for _, w in ipairs(hl.get_windows()) do
    if w.address ~= skip and eligible(w) and w.workspace.id == zone.ws then
      local x, y = xy(w.at)
      local ww, wh = xy(w.size)
      local k = M.fan_slot(zone, { x = x, y = y - zone.bar, w = ww, h = wh + zone.bar }, zone.bar)
      if k then
        list[#list + 1] = { addr = w.address, k = k, recent = w.focus_history_id,
                            box = { x = x, y = y - zone.bar, w = ww, h = wh + zone.bar } }
      end
    end
  end
  table.sort(list, function(a, b)
    if a.k ~= b.k then return a.k < b.k end
    return a.recent > b.recent
  end)
  return list
end

-- Lay a zone's windows out as a fan. raise also restacks them back to front,
-- which a drop wants and a window leaving the zone does not.
local function arrange(zone, list, raise)
  for i, m in ipairs(list) do
    place(m.addr, M.fan(zone, #list, i - 1, zone.bar), zone)
    if raise then dispatch(hl.dsp.window.alter_zorder({ window = "address:" .. m.addr, mode = "top" })) end
  end
end

-- Peeking: hovering a covered window of a fan brings it up, see-through and
-- without focus. A click keeps it there; moving off puts everything back.
local peek, hover

local function set_opacity(addr, v)
  dispatch(hl.dsp.window.set_prop({ window = "address:" .. addr, prop = "opacity", value = tostring(v) }))
end

local function raise(addr)
  dispatch(hl.dsp.window.alter_zorder({ window = "address:" .. addr, mode = "top" }))
end

local function unpeek(keep)
  local p = peek
  peek = nil
  if not p then return end
  set_opacity(p.addr, 1)
  if not keep then
    for _, a in ipairs(p.above) do raise(a) end
  end
end

-- The fan under the cursor, and of its windows the one on top there:
-- the most recently focused of those that hold the cursor.
local function fan_at(x, y)
  for _, s in pairs(snapped) do
    if s.zone and inside(s.zone, x, y) then
      local list = members(s.zone)
      if #list < 2 then return end
      local top, front
      for _, m in ipairs(list) do
        if inside(m.box, x, y) and (not top or m.recent < top.recent) then top = m end
        if not front or m.recent < front.recent then front = m end
      end
      return list, top, front
    end
  end
end

local function start_peek(list, m)
  -- What covered it, least recent first: raising them in this order restores the stack.
  local above = {}
  for _, o in ipairs(list) do
    if o.recent < m.recent then above[#above + 1] = o end
  end
  table.sort(above, function(a, b) return a.recent > b.recent end)
  for i, o in ipairs(above) do above[i] = o.addr end
  peek = { addr = m.addr, box = m.box, above = above }
  raise(m.addr)
  set_opacity(m.addr, PEEK_OPACITY)
end

local function hover_tick(c)
  if not PEEK then return end
  if peek then
    local active = hl.get_active_window()
    if active and active.address == peek.addr then return unpeek(true) end
    if not window(peek.addr) or not inside(peek.box, c.x, c.y) then unpeek(false) end
    return
  end
  local list, top, front = fan_at(c.x, c.y)
  if not top or top == front then hover = nil return end
  if hover and hover.addr == top.addr then
    hover.ms = hover.ms + IDLE_MS
    if hover.ms >= PEEK_MS then
      hover = nil
      start_peek(list, top)
    end
  else
    hover = { addr = top.addr, ms = 0 }
  end
end

local function zone_of(d)
  local out, inn = opt("general:gaps_out", 10), opt("general:gaps_in", 5)
  local zone = M.cell(d.area, M.LAYOUTS[d.target.layout].cells[d.target.cell], out, inn)
  zone.ws, zone.bar = d.ws, d.bar
  return zone
end

local drag, last

local function finish(drop)
  local d = drag
  drag = nil
  M.drag_timer:set_enabled(false)
  M.idle_timer:set_enabled(true)
  overlay(nil)
  if not (drop and d and d.target) then return end
  local layout = M.LAYOUTS[d.target.layout]
  if layout.scratchpad then
    forget(d.addr)
    dispatch(hl.dsp.window.move({ window = "address:" .. d.addr, workspace = "special:scratchpad", follow = false }))
  else
    local zone = zone_of(d)
    local list = FAN and members(zone, d.addr) or {}
    list[#list + 1] = { addr = d.addr }
    arrange(zone, list, true)
  end
end

-- Pulled out of its zone: back to the size it had before Window Zones placed it,
-- under the cursor at the same relative spot of the titlebar.
local function unsnap(w, cx)
  local s = snapped[w.address]
  if not s then return end
  forget(w.address)
  if s.zone then arrange(s.zone, members(s.zone, w.address), false) end
  local wx, wy = xy(w.at)
  local ww, wh = xy(w.size)
  if not s.box or math.abs(ww - s.box.w) > TOL or math.abs(wh - s.box.h) > TOL then return end
  local win = "address:" .. w.address
  local nx = math.floor(cx - (cx - wx) / ww * s.w + 0.5)
  dispatch(hl.dsp.window.resize({ window = win, x = s.w, y = s.h, relative = false }))
  dispatch(hl.dsp.window.move({ window = win, x = nx, y = wy }))
end

-- Coupled resizing: once a placed window's new size holds for a tick, the
-- placed windows along the edges it moved follow, keeping the gap, as with
-- Windows snap groups. Only zones holding a single window take part: in a fan
-- it is unclear which card should follow.
local resizing

local function alone(zone, addr) return #members(zone, addr) == 0 end

local function zone_from(box, zone)
  return { x = box.x, y = box.y - zone.bar, w = box.w, h = box.h + zone.bar, ws = zone.ws, bar = zone.bar }
end

local function couple(w)
  local s = snapped[w.address]
  if not (s and s.box and s.zone) or not alone(s.zone, w.address) then return end
  local x, y = xy(w.at)
  local ww, wh = xy(w.size)
  local o, n = s.box, { x = x, y = y, w = ww, h = wh }
  -- Between two placed windows: twice gaps_in, plus a titlebar above the lower one.
  local reach = 2 * opt("general:gaps_in", 5) + s.zone.bar + TOL
  local function near(gap) return gap >= -TOL and gap <= reach end
  for addr, q in pairs(snapped) do
    local b = q.box
    if addr ~= w.address and b and q.zone and q.zone.ws == s.zone.ws and window(addr) and alone(q.zone, addr) then
      local nb = { x = b.x, y = b.y, w = b.w, h = b.h }
      local beside = b.y < o.y + o.h and o.y < b.y + b.h
      local above_below = b.x < o.x + o.w and o.x < b.x + b.w
      if beside and near(b.x - (o.x + o.w)) then
        local d = (n.x + n.w) - (o.x + o.w)
        nb.x, nb.w = b.x + d, b.w - d
      elseif beside and near(o.x - (b.x + b.w)) then
        nb.w = b.w + (n.x - o.x)
      end
      if above_below and near(b.y - (o.y + o.h)) then
        local d = (n.y + n.h) - (o.y + o.h)
        nb.y, nb.h = b.y + d, b.h - d
      elseif above_below and near(o.y - (b.y + b.h)) then
        nb.h = b.h + (n.y - o.y)
      end
      local changed = nb.x ~= b.x or nb.y ~= b.y or nb.w ~= b.w or nb.h ~= b.h
      if changed and nb.w >= 50 and nb.h >= 50 then
        local win = "address:" .. addr
        dispatch(hl.dsp.window.resize({ window = win, x = nb.w, y = nb.h, relative = false }))
        dispatch(hl.dsp.window.move({ window = win, x = nb.x, y = nb.y }))
        q.box, q.zone = nb, zone_from(nb, q.zone)
      end
    end
  end
  s.box, s.zone = n, zone_from(n, s.zone)
  save()
end

local function start(w, cx)
  unsnap(w, cx)
  drag = { addr = w.address, ws = w.workspace.id, still = 0, bar = opt("plugin:hyprbars:bar_height", 0) }
  M.idle_timer:set_enabled(false)
  M.drag_timer:set_enabled(true)
end

-- Seconds between ticks mean the machine slept (suspend, hibernate) or the
-- compositor stalled: nothing seen before that can be trusted.
local tick_at = os.time()
local function woke()
  local now = os.time()
  local slept = now - tick_at >= 2
  tick_at = now
  return slept
end

local function idle_tick()
  if woke() then
    last, hover = nil, nil
    return
  end
  local w = hl.get_active_window()
  local c = hl.get_cursor_pos()
  if c then hover_tick(c) end
  if not (w and c and eligible(w)) then last = nil return end
  local wx, wy = xy(w.at)
  local ww, wh = xy(w.size)
  local now = { addr = w.address, x = wx, y = wy, w = ww, h = wh, cx = c.x, cy = c.y }
  local p = last
  last = now
  if p and p.addr == now.addr then
    if p.w ~= now.w or p.h ~= now.h then
      -- Only a resize that starts from the placed box is the user's: placing
      -- and coupling resize windows too, from some other size.
      local s = snapped[now.addr]
      if s and s.box and (resizing == now.addr or (math.abs(p.w - s.box.w) <= TOL and math.abs(p.h - s.box.h) <= TOL)) then
        resizing = now.addr
      end
      return
    elseif resizing == now.addr then
      resizing = nil
      couple(w)
    end
  end
  if not p or p.addr ~= now.addr then return end
  local dx, dy, dcx, dcy = now.x - p.x, now.y - p.y, now.cx - p.cx, now.cy - p.cy
  if (dx ~= 0 or dy ~= 0) and math.abs(dx - dcx) <= TOL and math.abs(dy - dcy) <= TOL then
    start(w, c.x)
  end
end

local function target_at(d, x, y)
  local m = hl.get_monitor_at(x, y)
  if not m then return end
  local mx, my, mw, mh = monitor_box(m)
  d.monitor, d.mx, d.my = m.name, mx, my
  d.area = M.area(m, dock)
  if not m.active_workspace then return end
  d.ws = m.active_workspace.id
  -- Edges and corners first: on a narrow screen the panel reaches the corners.
  local edge = EDGES and M.edge_hit(mx, my, mw, mh, x, y)
  -- Corners stand; halves are worked out per side, so a side that borders another
  -- monitor can use a reach of its own. Such a side is where the cursor crosses
  -- over, so it snaps to no half by default, as on Windows; `sharedEdges` keeps
  -- the half, over `sharedEdgeWidth` px, so the shared edge is easy to catch.
  if EDGES and not (edge and edge.layout ~= 1) then
    local function shared(side_x)
      local o = hl.get_monitor_at(side_x, y)
      if not (o and o.name ~= m.name) then return false end
      local ox, oy, ow, oh = monitor_box(o)
      return side_x >= ox and side_x < ox + ow and y >= oy and y < oy + oh
    end
    local function reach(is_shared)
      if not is_shared then return EDGE end
      return SHARED_EDGES and SHARED_EDGE_WIDTH or 0
    end
    edge = M.side_half(mx, mw, x, reach(shared(mx - 1)), "left")
        or M.side_half(mx, mw, x, reach(shared(mx + mw)), "right")
  end
  if edge then
    d.panel = nil
    return edge
  end
  if d.panel and d.panel_monitor == m.name and inside(d.panel, x, y, 40) then
    return M.panel_hit(d.panel, x, y)
  end
  d.panel = nil
  if PANEL and M.in_hotspot(d.area, mx, my, mw, x, y) then
    d.panel, d.panel_monitor = M.panel(d.area, mx, mw), m.name
    return nil
  end
end

-- The overlay works in monitor-local coordinates.
local function local_rect(d, r)
  return { x = r.x - d.mx, y = r.y - d.my, w = r.w, h = r.h }
end

local function show(d)
  local state = { monitor = d.monitor }
  if d.panel then
    local tiles = {}
    for i, t in ipairs(d.panel.tiles) do
      local cells = {}
      for j, c in ipairs(t.cells) do cells[j] = local_rect(d, c) end
      tiles[i] = { rect = local_rect(d, t), cells = cells, scratchpad = M.LAYOUTS[i].scratchpad or false }
    end
    state.panel = { rect = local_rect(d, d.panel), tiles = tiles }
  end
  if d.target then
    state.hot = { layout = d.target.layout, cell = d.target.cell }
    if not M.LAYOUTS[d.target.layout].scratchpad then
      -- Where the window would land: in front of whatever the zone holds.
      local zone = zone_of(d)
      local n = FAN and #members(zone, d.addr) + 1 or 1
      state.preview = local_rect(d, M.fan(zone, n, n - 1, d.bar))
    end
  end
  overlay(state)
end

local function key(d)
  return (d.monitor or "") .. ":" .. (d.panel and "p" or "") .. ":" .. (d.target and (d.target.layout .. "." .. d.target.cell) or "")
end

local function drag_tick()
  local d = drag
  if not d then return end
  if woke() then return finish(false) end
  local w = window(d.addr)
  local c = hl.get_cursor_pos()
  if not (w and c and eligible(w)) then return finish(false) end
  local wx, wy = xy(w.at)

  if d.probe then
    local p = d.probe
    d.probe = nil
    if c.x ~= p.cx or c.y ~= p.cy then
      -- The user moved during the probe: judge the next tick normally.
    elseif wx - p.wx == p.dx then
      dispatch(hl.dsp.cursor.move({ x = p.cx - p.dx, y = p.cy }))
      d.still, d.wx, d.wy, d.cx, d.cy = 0, wx - p.dx, wy, c.x - p.dx, c.y
      return
    else
      dispatch(hl.dsp.cursor.move({ x = p.cx - p.dx, y = p.cy }))
      return finish(true)
    end
  end

  if d.wx then
    local dx, dy, dcx, dcy = wx - d.wx, wy - d.wy, c.x - d.cx, c.y - d.cy
    if (dcx ~= 0 or dcy ~= 0) and (math.abs(dx - dcx) > TOL or math.abs(dy - dcy) > TOL) then
      -- The cursor moved on without the window: it was let go before.
      return finish(true)
    end
    if dx == 0 and dy == 0 and dcx == 0 and dcy == 0 then
      d.still = d.still + DRAG_MS
      -- Without a target a drop changes nothing, so only then is the release worth a probe.
      if d.still >= STILL_MS and d.target then
        local m = hl.get_monitor_at(c.x, c.y)
        if not m then return finish(false) end
        local mx, _, mw = monitor_box(m)
        local step = (c.x >= mx + mw - 2) and -1 or 1
        d.probe = { cx = c.x + step, cy = c.y, wx = wx, dx = step }
        dispatch(hl.dsp.cursor.move({ x = c.x + step, y = c.y }))
        return
      end
    else
      d.still = 0
    end
  end
  d.wx, d.wy, d.cx, d.cy = wx, wy, c.x, c.y

  local before = key(d)
  d.target = target_at(d, c.x, c.y)
  if key(d) ~= before then d.dirty = true end
  -- Each overlay update spawns a process: at most one per three ticks (~50 ms).
  d.since = (d.since or 0) + 1
  if d.dirty and d.since >= 3 then
    d.dirty, d.since = false, 0
    show(d)
  end
end

-- Everything Hyprland calls back into goes through safe(): this code runs inside
-- the compositor, so an error must not repeat on every tick. The first one stops
-- Window Zones, is logged once and announced once; a config reload brings it back.
local failed = false
local function safe(fn)
  return function(...)
    if failed then return end
    local ok, err = pcall(fn, ...)
    if ok then return end
    failed = true
    pcall(M.stop)
    local f = io.open((os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/window-zones-error.log", "a")
    if f then
      f:write(os.date("%F %T "), tostring(err), "\n")
      f:close()
    end
    hl.exec_cmd("notify-send -a 'Window Zones' 'Window Zones stopped' 'An internal error turned it off; it comes back with the next config reload. Details: $XDG_RUNTIME_DIR/window-zones-error.log'")
  end
end

-- Timers can't be removed, so a Lua state gets two, whatever the number of loads
-- (every settings change is one); they call into the current load.
if not window_zones_timers then
  window_zones_timers = {
    idle = hl.timer(function() if window_zones and window_zones.idle_tick then window_zones.idle_tick() end end,
      { timeout = IDLE_MS, type = "repeat" }),
    drag = hl.timer(function() if window_zones and window_zones.drag_tick then window_zones.drag_tick() end end,
      { timeout = DRAG_MS, type = "repeat" }),
  }
end
M.idle_tick, M.drag_tick = safe(idle_tick), safe(drag_tick)
M.idle_timer, M.drag_timer = window_zones_timers.idle, window_zones_timers.drag
M.drag_timer:set_enabled(false)
M.idle_timer:set_enabled(ENABLED)

-- New windows on floating workspaces: Omarchy opens them at a fixed size and
-- tags them; this later rule on that tag scales the size and keeps them centred.
-- At 100 % no rule is added, so stock Omarchy applies.
local NEW_SIZE_RULE = "window-zones-new-size"
if ENABLED and NEW_SIZE ~= 100 then
  local w, h = M.new_size(NEW_SIZE)
  hl.window_rule({
    name = NEW_SIZE_RULE,
    enabled = true,
    match = { tag = "omarchy-mode-opened" },
    size = w .. " " .. h,
    move = "(monitor_w-(" .. w .. "))/2 (monitor_h-(" .. h .. "))/2",
  })
end

-- Focus follows mouse on floating workspaces too. Omarchy turns it off there on
-- every switch (workspace-modes.lua); these handlers run after Omarchy's and
-- turn it back on.
local HOVER_FOCUS = ENABLED and setting("hoverFocus", false)
local follow = safe(function() hl.config({ input = { follow_mouse = 1 } }) end)
M.follow = {}
if HOVER_FOCUS then
  M.follow = { hl.on("workspace.active", follow), hl.on("monitor.focused", follow) }
  follow()
end

-- Whether a workspace floats, decided the way Omarchy decides it: its own mode
-- from ~/.local/state/omarchy/workspace-layouts/<id>.lua, else the default there.
local function workspace_floats(id)
  local dir = (os.getenv("XDG_STATE_HOME") or (os.getenv("HOME") .. "/.local/state")) .. "/omarchy/workspace-layouts/"
  local function read(name, pattern)
    local f = io.open(dir .. name .. ".lua")
    if not f then return end
    local v = (f:read(4096) or ""):match(pattern)
    f:close()
    return v
  end
  return (read(tostring(id), 'mode = "(%a+)"') or read("default", 'default = "(%a+)"')) == "floating"
end

-- Back to Omarchy's click-to-focus if the workspace in front floats.
local function unfollow()
  local ws = hl.get_active_workspace()
  if ws and workspace_floats(ws.id) then hl.config({ input = { follow_mouse = 0 } }) end
end

-- A closed window leaves its zone: the rest close up. Moving windows from inside
-- a Hyprland event can hit it mid-teardown (Omarchy defers the same way), so the
-- re-arrange runs from a one-shot timer.
M.closed = hl.on("window.close", safe(function(w)
  local s = w and snapped[w.address]
  if not s then return end
  forget(w.address)
  local addr = w.address
  if s.zone then
    hl.timer(safe(function() arrange(s.zone, members(s.zone, addr), false) end), { timeout = 1, type = "oneshot" })
  end
end))

-- Timers first, then each step on its own, so one failing step can't keep the
-- rest from running.
function M.stop()
  M.idle_tick, M.drag_tick = nil, nil
  pcall(M.idle_timer.set_enabled, M.idle_timer, false)
  pcall(M.drag_timer.set_enabled, M.drag_timer, false)
  for _, step in ipairs({
    function() if NEW_SIZE ~= 100 then hl.window_rule({ name = NEW_SIZE_RULE, enabled = false }) end end,
    function() M.closed:remove() end,
    function() for _, subscription in ipairs(M.follow) do subscription:remove() end end,
    function() if HOVER_FOCUS then unfollow() end end,
    function() unpeek(false) end,
    function() if drag then overlay(nil) end end,
  }) do pcall(step) end
  drag = nil
end

return M
