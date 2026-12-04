-- Level: a bubble level (lying flat) and an inclinometer (standing on an
-- edge), drawn on a ui.canvas from the IMU, one sample per display frame
-- while the reading moves. Once it has been still for a second the canvas
-- stops animating and a 250 ms check wakes it when the board moves again.
--
-- Keys (also in Ctrl+Space and the hold-Alt overlay): C set zero here,
-- X clear the zero, U units (° / % / mm/m), M mode (auto / surface / edge),
-- D damping, Space or a tap holds the reading, B beep when level, I raw IMU.
local ui    = require "tb.ui"
local imu   = require "tb.imu"
local rtc   = require "tb.rtc"
local timer = require "tb.timer"
local kv    = require "tb.kv"
local sys   = require "tb.sys"
local power = require "tb.power"
local audio = require "tb.audio"
local check = require "tb.selfcheck"

local sin, cos, atan, sqrt, abs, rad, deg, floor = math.sin, math.cos, math.atan, math.sqrt, math.abs, math.rad,
                                                    math.deg, math.floor
local function clamp(v, lo, hi) return v < lo and lo or (v > hi and hi or v) end

local LEVEL_DEG = 0.25            -- "level" (green, beep) within this
local FULL_DEG = 10               -- bullseye full scale
local TUBE_DEG = 8                -- tube vial full scale

local DAMP_MODES = { fast = 0.05, balanced = 0.134, steady = 0.35 }
local st = {
  mode = kv.get("mode", "auto"),          -- auto | surface | edge
  units = kv.get("units", "deg"),         -- deg | pct | mmm
  damp = kv.get("damp", "balanced"),      -- fast | balanced | steady
  raw_hud = false,
  beep = kv.get("beep", false),
  cal_x = kv.get("cal_x", 0), cal_y = kv.get("cal_y", 0), cal_e = kv.get("cal_e", 0),
  hold = false,
  shown = "surface",                      -- what auto picked
  err = nil,
}
frames, samples = 0, 0                    -- globals: read with `eval`

-- Filtered gravity in screen axes: x right, y down, z out of the glass.
local g = { x = 0, y = 0, z = 1, n = 0 }
local rot180 = ui.rotation() == 180
local info = { g = 1, temp = nil, orientation = "" }

-- Chip axes, checked on the glass (2026-11-28: lifting the right edge or the
-- top edge moves the bubble toward it): +y points at the screen's right edge,
-- +x at its top edge, +z into the glass (flat on its back the BMI270 reads
-- -1 g on z). The accelerometer reads "up", which leans toward a raised edge.
-- Low-pass with a 0.13 s time constant, whatever the frame rate (the IMU has
-- a new sample every 20 ms; frames come at up to 60 Hz).
local TAU = 0.134
local function sample(dt)
  local x, y, z = imu.accel()
  if not x then st.err = "IMU: " .. tostring(y); return false end
  st.err = nil
  local sx, sy, sz = y, -x, -z
  if rot180 then sx, sy = -sx, -sy end
  if g.n == 0 then g.x, g.y, g.z = sx, sy, sz
  else
    local tau = DAMP_MODES[st.damp] or TAU
    local a = 1 - math.exp(-(dt or 0.033) / tau)
    g.x, g.y, g.z = g.x + a * (sx - g.x), g.y + a * (sy - g.y), g.z + a * (sz - g.z)
  end
  g.n = g.n + 1
  samples = samples + 1
  return true
end

-- ---- readings -----------------------------------------------------------------------------

local reading = {}      -- what is drawn (frozen while held)

local function compute()
  local mag = sqrt(g.x * g.x + g.y * g.y + g.z * g.z)
  if mag < 0.05 then mag = 1 end
  local nz = g.z / mag
  -- auto: surface below ~40° of tilt, edge past ~50°
  if st.mode == "auto" then
    if abs(nz) > 0.77 then st.shown = "surface" elseif abs(nz) < 0.64 then st.shown = "edge" end
  else
    st.shown = st.mode
  end
  local r = { mode = st.shown }
  if st.shown == "surface" then
    -- The up vector leans toward the high side: so does the bubble.
    local z = abs(g.z) > 0.05 and abs(g.z) or 0.05
    r.x = deg(atan(g.x, z)) - st.cal_x
    r.y = deg(atan(g.y, z)) - st.cal_y
    local tx, ty = math.tan(rad(r.x)), math.tan(rad(r.y))
    r.tilt = deg(atan(sqrt(tx * tx + ty * ty)))
    r.level = r.tilt < LEVEL_DEG
  else
    -- Rotation in the screen plane, against the nearest multiple of 90°.
    local phi = deg(atan(g.x, -g.y))
    local ref = floor(phi / 90 + 0.5) * 90
    r.ref = ref % 360
    r.dev = phi - ref - st.cal_e
    r.ux, r.uy = g.x / mag, g.y / mag
    r.tilt = abs(r.dev)
    r.level = r.tilt < LEVEL_DEG
  end
  return r
end

-- deg -> text in the current units
local function fmt(a, signed)
  local u = st.units
  local v, s
  if u == "pct" then v = math.tan(rad(a)) * 100; s = "%"
  elseif u == "mmm" then v = math.tan(rad(a)) * 1000; s = ""
  else v = a; s = "°" end
  if abs(v) < 0.05 then v = 0 end
  local digits = (u == "mmm" and abs(v) >= 100) and "%.0f" or "%.1f"
  local t = string.format(digits, signed and v or abs(v))
  if signed and v > 0 then t = "+" .. t end
  return t .. s
end
local UNIT_NAME = { deg = "degrees", pct = "percent slope", mmm = "mm per metre" }

local function state_col(r)
  if r.level then return "ok" end
  if r.tilt < 2 then return "warn" end
  return "accent"
end

-- ---- drawing ----------------------------------------------------------------------------------

local static = { key = nil }            -- cached ticks and rings for the current layout

local function bubble(c, x, y, r, colour)
  c:alpha(0.9):fill_circle(x, y, r, colour)
  c:alpha(0.35):fill_circle(x - r * 0.3, y - r * 0.35, r * 0.35, "#ffffff")
  c:alpha(1):circle(x, y, r, colour, 2)
end

-- A horizontal tube vial: bubble at a (deg), full scale TUBE_DEG.
local function tube(c, x, y, w, h, a, colour)
  c:fill_rect(x, y, w, h, "surface2", h // 2)
  c:rect(x, y, w, h, "border", 2, h // 2)
  local cx = x + w / 2
  c:line(cx - h * 0.9, y + 4, cx - h * 0.9, y + h - 4, "dim", 2)
  c:line(cx + h * 0.9, y + 4, cx + h * 0.9, y + h - 4, "dim", 2)
  local travel = w / 2 - h * 0.75
  local bx = cx + clamp(a / TUBE_DEG, -1, 1) * travel
  c:alpha(0.9):fill_rect(bx - h * 0.7, y + 4, h * 1.4, h - 8, colour, (h - 8) // 2)
  c:alpha(0.35):fill_rect(bx - h * 0.5, y + 7, h * 0.7, (h - 8) * 0.3, "#ffffff", 4)
  c:alpha(1)
end

local function surface_static(c, cx, cy, R)
  c:fill_circle(cx, cy, R, "surface")
  for _, d in ipairs{ 2, 5 } do
    c:circle(cx, cy, R * d / FULL_DEG, "border", 2)
  end
  c:line(cx - R, cy, cx + R, cy, "border", 2)
  c:line(cx, cy - R, cx, cy + R, "border", 2)
  for i = 0, 71 do
    local a = rad(i * 5)
    local l = (i % 6 == 0) and R * 0.08 or R * 0.035
    c:line(cx + cos(a) * (R - l), cy + sin(a) * (R - l), cx + cos(a) * R, cy + sin(a) * R, "border", 2)
  end
  c:circle(cx, cy, R, "dim", 3)
  if R > 120 then
    c:text(cx + R * 2 / FULL_DEG + 4, cy - 4, "2°", "dim", "small", "lb")
    c:text(cx + R * 5 / FULL_DEG + 4, cy - 4, "5°", "dim", "small", "lb")
  end
end

local function draw_surface(c, w, h, r, compact)
  local wide = w >= h * 1.3 and not compact
  local m = compact and 8 or 24
  local R = wide and floor(math.min(h - 2 * m, w * 0.55) / 2) or floor((math.min(w, h) - 2 * m) / 2)
  local cx = wide and m + R or w // 2
  local cy = h // 2
  local key = string.format("s%d,%d,%d", cx, cy, R)
  if static.key ~= key then
    static.key, static.blob = key, c:record(function(c) surface_static(c, cx, cy, R) end)
  end
  c:clear("bg")
  c:replay(static.blob)
  local colour = state_col(r)
  -- target ring
  c:circle(cx, cy, math.max(R * 0.07, R * LEVEL_DEG * 2 / FULL_DEG) + R * 0.06, r.level and "ok" or "dim", 3)
  -- bubble (clamped inside the vial)
  local br = math.max(10, R * 0.12)
  local px, py = r.x / FULL_DEG * R, r.y / FULL_DEG * R
  local d = sqrt(px * px + py * py)
  if d > R - br then px, py = px * (R - br) / d, py * (R - br) / d end
  bubble(c, cx + px, cy + py, br, colour)

  if wide then
    local x0 = cx + R + m * 2
    local pw = w - x0 - m
    local big = pw >= 420 and h >= 420
    c:text(x0, m, "Surface" .. (st.mode == "auto" and " · auto" or ""), "dim", "small", "lt")
    local ty = m + 34
    c:text(x0, ty, fmt(r.tilt), colour, big and "huge" or "big", "lt")
    ty = ty + (big and 150 or 72)
    c:text(x0, ty, UNIT_NAME[st.units], "dim", "small", "lt")
    ty = ty + 44
    local tw = math.min(pw, 460)
    for _, ax in ipairs{ { "X", r.x }, { "Y", r.y } } do
      c:text(x0, ty + 22, ax[1], "dim", "title", "lm")
      c:text(x0 + 40, ty + 22, fmt(ax[2], true), "text", "big", "lm")
      ty = ty + 54
      tube(c, x0, ty, tw, 34, ax[2], abs(ax[2]) < LEVEL_DEG and "ok" or (abs(ax[2]) < 2 and "warn" or "accent"))
      ty = ty + 56
    end
    return x0
  end
  c:text(w - m, m, fmt(r.tilt), colour, compact and "title" or "big", "rt")
  if not compact then
    c:text(m, m, "Surface" .. (st.mode == "auto" and " · auto" or ""), "dim", "small", "lt")
    c:text(w - m, m + 76, "X " .. fmt(r.x, true) .. "   Y " .. fmt(r.y, true), "dim", "small", "rt")
  end
end

local function edge_static(c, cx, cy, R)
  c:fill_circle(cx, cy, R, "surface")
  for i = 0, 71 do
    local a = rad(i * 5)
    local long = i % 9 == 0
    local l = long and R * 0.12 or ((i % 3 == 0) and R * 0.07 or R * 0.035)
    c:line(cx + cos(a) * (R - l), cy + sin(a) * (R - l), cx + cos(a) * R, cy + sin(a) * R,
           long and "dim" or "border", long and 3 or 2)
  end
  c:circle(cx, cy, R, "dim", 3)
end

local function draw_edge(c, w, h, r, compact)
  local wide = w >= h * 1.3 and not compact
  local m = compact and 8 or 24
  local R = wide and floor(math.min(h - 2 * m, w * 0.55) / 2) or floor((math.min(w, h) - 2 * m) / 2)
  local cx, cy = wide and m + R or w // 2, h // 2
  local key = string.format("e%d,%d,%d", cx, cy, R)
  if static.key ~= key then
    static.key, static.blob = key, c:record(function(c) edge_static(c, cx, cy, R) end)
  end
  c:clear("bg")
  c:replay(static.blob)
  local colour = state_col(r)
  -- The board's own reference line (0 when it is level), then the horizon,
  -- which stays level with the world while the dial turns with the board.
  local ra = rad(r.ref)
  c:line(cx - cos(ra) * R * 0.6, cy + sin(ra) * R * 0.6, cx + cos(ra) * R * 0.6, cy - sin(ra) * R * 0.6, "border", 2)
  local hx, hy = -r.uy, r.ux                -- perpendicular to up
  c:line(cx - hx * R * 0.96, cy - hy * R * 0.96, cx + hx * R * 0.96, cy + hy * R * 0.96, colour, 5)
  -- plumb bob: a triangle pointing at the ground
  local dx, dy = -r.ux, -r.uy
  local px, py = cx + dx * R * 0.84, cy + dy * R * 0.84
  c:tri(px + dx * R * 0.1, py + dy * R * 0.1, px - hx * R * 0.05, py - hy * R * 0.05, px + hx * R * 0.05,
        py + hy * R * 0.05, colour)
  c:fill_circle(cx, cy, 7, colour)
  if wide then
    local x0 = cx + R + m * 2
    local pw = w - x0 - m
    local big = pw >= 420 and h >= 420
    c:text(x0, m, "Edge" .. (st.mode == "auto" and " · auto" or ""), "dim", "small", "lt")
    local ty = m + 34
    c:text(x0, ty, fmt(r.dev, true), colour, big and "huge" or "big", "lt")
    ty = ty + (big and 150 or 72)
    c:text(x0, ty, UNIT_NAME[st.units] .. string.format("  ·  against %d°", r.ref), "dim", "small", "lt")
    ty = ty + 60
    tube(c, x0, ty, math.min(pw, 460), 44, r.dev, colour)
    return x0
  end
  -- Narrow: the reading inside the dial, over the horizon.
  local ty = cy - R * 0.45
  -- "huge" digits are ~75 px each: only when "+12.3°" fits inside the dial.
  local font = R >= 420 and "huge" or (R > 90 and "big" or "title")
  local bh = R >= 420 and 150 or (R > 90 and 76 or 36)
  c:fill_rect(cx - R * 0.6, ty - bh / 2, R * 1.2, bh, "surface", 4)
  c:rect(cx - R * 0.6, ty - bh / 2, R * 1.2, bh, "border", 1, 4)
  c:text(cx, ty, fmt(r.dev, true), colour, font, "cm")
  if not compact then
    c:text(m, m, "Edge" .. (st.mode == "auto" and " · auto" or ""), "dim", "small", "lt")
    c:text(w - m, m, string.format("against %d°", r.ref), "dim", "small", "rt")
  end
end

local function draw(c, w, h)
  frames = frames + 1
  local compact = h < 300 or w < 360
  if st.err then
    c:clear("bg")
    c:text(w // 2, h // 2, st.err, "err", "body", "cm")
    return
  end
  if g.n == 0 then c:clear("bg"); return end
  if not st.hold then reading = compute() end
  local r = reading
  local fx
  if r.mode == "surface" then fx = draw_surface(c, w, h, r, compact) else fx = draw_edge(c, w, h, r, compact) end
  local m = compact and 8 or 24
  if st.hold then
    c:fill_rect(w - m - 96, h - m - 40, 96, 40, "warn", 4)
    c:text(w - m - 48, h - m - 20, "HOLD", "bg", "title", "cm")
  end
  if fx and h >= 420 then
    local line = string.format("|g| %.3f", info.g)
    if info.temp then line = line .. string.format("  ·  %.1f °C", info.temp) end
    if st.damp ~= "balanced" then line = line .. "  ·  " .. st.damp end
    if st.cal_x ~= 0 or st.cal_y ~= 0 or st.cal_e ~= 0 then line = line .. "  ·  zeroed" end
    if st.beep then line = line .. "  ·  beep on" end
    c:text(fx, h - m, line, "dim", "small", "lb")
    if st.raw_hud then
      c:text(fx, h - m - 36, string.format("X %+.3f  Y %+.3f  Z %+.3f g", g.x, g.y, g.z), "accent", "mono", "lb")
    end
  elseif st.raw_hud and not compact then
    c:text(m, h - m, string.format("X %+.3f  Y %+.3f  Z %+.3f g", g.x, g.y, g.z), "accent", "mono", "lb")
  end
end

-- ---- window --------------------------------------------------------------------------------------

local canvas, set_hold   -- forward
local win = ui.window{
  title = "Level",
  ui.canvas{ id = "level", grow = 1, on_draw = draw, on_press = function() set_hold(not st.hold) end },
}
canvas = win:find("level")

local function toast(t) ui.toast(t, 1500) end

local function set_zero()
  if st.err or g.n == 0 then return end
  local r = compute()
  if r.mode == "surface" then
    st.cal_x, st.cal_y = st.cal_x + r.x, st.cal_y + r.y
    kv.set("cal_x", st.cal_x); kv.set("cal_y", st.cal_y)
  else
    st.cal_e = st.cal_e + r.dev
    kv.set("cal_e", st.cal_e)
  end
  toast("Zero set for " .. r.mode .. " mode")
end

local function clear_zero()
  st.cal_x, st.cal_y, st.cal_e = 0, 0, 0
  kv.set("cal_x", nil); kv.set("cal_y", nil); kv.set("cal_e", nil)
  toast("Zero cleared")
end

local function cycle(list, cur)
  for i, v in ipairs(list) do if v == cur then return list[i % #list + 1] end end
  return list[1]
end

win:command{ id = "zero", title = "Set zero here", keys = "c", fn = set_zero }
win:command{ id = "clear", title = "Clear the zero", keys = "x", fn = clear_zero }
win:command{ id = "units", title = "Units: degrees / percent / mm per m", keys = "u", fn = function()
  st.units = cycle({ "deg", "pct", "mmm" }, st.units); kv.set("units", st.units); toast(UNIT_NAME[st.units])
  canvas:redraw()
end }
win:command{ id = "mode", title = "Mode: auto / surface / edge", keys = "m", fn = function()
  st.mode = cycle({ "auto", "surface", "edge" }, st.mode); kv.set("mode", st.mode); toast("Mode: " .. st.mode)
  canvas:redraw()
end }
win:command{ id = "hold", title = "Hold the reading", keys = "Space", fn = function() set_hold(not st.hold) end }
win:command{ id = "beep", title = "Beep when level", keys = "b", fn = function()
  st.beep = not st.beep; kv.set("beep", st.beep); toast(st.beep and "Beep when level: on" or "Beep: off")
end }
win:command{ id = "damp", title = "Damping: fast / balanced / steady", keys = "d", fn = function()
  st.damp = cycle({ "fast", "balanced", "steady" }, st.damp); kv.set("damp", st.damp); toast("Damping: " .. st.damp)
end }
win:command{ id = "raw", title = "Raw 3-axis IMU readout", keys = "i", fn = function()
  st.raw_hud = not st.raw_hud; canvas:redraw()
end }

-- ---- loop ------------------------------------------------------------------------------------------

local was_level, last_beep = false, 0
local function beep_check()
  local r = reading
  if not (st.beep and r and r.level ~= nil) or st.hold then was_level = false; return end
  local now = timer.now()
  if r.level and not was_level and now - last_beep > 1000 then
    last_beep = now
    pcall(audio.tone, 1320, 70, { category = "alert", volume = 60 })
  end
  was_level = r.level
end

local lock
local function keep_screen(on)
  if on and not lock then lock = power.lock("screen")
  elseif not on and lock then power.unlock(lock); lock = nil end
end

-- One sample per display frame while the reading moves (canvas:animate
-- redraws after it; nothing runs off screen). When what is drawn hasn't
-- changed for a second, the animation stops; the 250 ms check below starts it
-- again when the board moves. A held reading doesn't animate.
local STILL_MS = 1000
local still_since, shown_key = 0, nil
local keep_until = 0              -- the self-check keeps it animating

local function step(c, dt)
  sample(dt)
  beep_check()
  if st.hold or g.n == 0 then return end
  local r = compute()
  local key = r.mode == "surface" and string.format("s%.2f,%.2f", r.x, r.y) or string.format("e%.2f,%d", r.dev, r.ref)
  local now = timer.now()
  if key ~= shown_key then shown_key, still_since = key, now
  elseif now - still_since >= STILL_MS and now >= keep_until then
    return false
  end
end

local function wake()
  if st.hold or canvas:animating() then return end
  still_since, shown_key = timer.now(), nil
  canvas:animate(step)
end

set_hold = function(h)
  st.hold = h
  if h then canvas:animate(nil) else wake() end
  canvas:redraw()
end

local visible, tick = true, 0
timer.every(250, function()
  tick = tick + 1
  if tick % 4 == 0 then
    rot180 = ui.rotation() == 180
    local cls = sys.app().class
    visible = cls == "focused" or cls == "visible"
    keep_screen(visible)
    local r = imu.read()
    if r and (abs(r.g - info.g) >= 0.0005 or r.temp ~= info.temp) then
      info.g, info.temp = r.g, r.temp
      canvas:redraw()
    end
  end
  if not visible or st.hold or canvas:animating() then return end
  -- Moved? The raw reading against the filtered one (in screen axes), more
  -- than ~0.15°.
  local x, y, z = imu.accel()
  if not x then
    if not st.err then st.err = "IMU: " .. tostring(y); canvas:redraw() end
    return
  end
  local sx, sy, sz = y, -x, -z
  if rot180 then sx, sy = -sx, -sy end
  if abs(sx - g.x) + abs(sy - g.y) + abs(sz - g.z) > 0.0025 or st.err then wake() end
end)

function on_suspend() keep_screen(false); canvas:animate(nil) end
function on_resume() keep_screen(true); visible = true; wake() end

-- ---- self-check ------------------------------------------------------------------------------------

local function selfcheck()
  return check.run{
    { "imu_at_rest", function()
        local r, err = imu.read()
        if not r then return "FAIL", err end
        local ok = r.g > 0.9 and r.g < 1.1
        return ok and "PASS" or "FAIL", string.format("|g| = %.3f (x %+.3f y %+.3f z %+.3f)%s", r.g, r.x, r.y, r.z,
                                                     ok and "" or ": not at rest?")
      end },
    { "imu_temp", function()
        local t, err = imu.temp()
        if not t then return "FAIL", err end
        return (t > 0 and t < 85) and "PASS" or "FAIL", string.format("%.1f °C", t)
      end },
    { "imu_orientation", function()
        local o = imu.orientation()
        return o and "PASS" or "FAIL", tostring(o)
      end },
    { "imu_shared", function()
        -- Two quick reads inside 20 ms get the same sample (one bus read).
        -- (A pair can straddle the 20 ms boundary: try a few.)
        for _ = 1, 5 do
          local a = { imu.accel() }
          local b = { imu.accel() }
          if a[1] == b[1] and a[2] == b[2] and a[3] == b[3] then return "PASS", "one sample per 20 ms for every reader" end
          timer.sleep(3)
        end
        return "FAIL", "back-to-back reads differ"
      end },
    { "imu_no_interrupts", function()
        local ok, msg = check.refused("aren't offered", imu.on, "tap", function() end)
        return ok and "PASS" or "FAIL", ok and "imu.on refused (INT would cut power)" or msg
      end },
    { "level_canvas", function()
        -- Run as a launch command, this can come before the first layout.
        local t0 = timer.now()
        while canvas:size() == 0 and timer.now() - t0 < 2000 do timer.sleep(50) end
        local w, h = canvas:size()
        keep_until = timer.now() + 1500
        wake()
        local f0, s0, t1 = frames, samples, timer.now()
        timer.sleep(1000)
        local dt = (timer.now() - t1) / 1000
        local ok = w > 0 and h > 0 and samples - s0 >= 15 and frames - f0 >= 15
        return ok and "PASS" or "FAIL", string.format("%dx%d canvas (after %d ms), %d samples and %d frames in %.1f s, %s mode",
                                                     w, h, t1 - t0, samples - s0, frames - f0, dt, reading.mode or "?")
      end },
    { "rtc_sane", function()
        local t, err = rtc.time()
        if not t then return "FAIL", err end
        if t.year < 2025 or t.year > 2100 then return "FAIL", "year " .. t.year end
        local drift = rtc.now() - os.time()
        return "PASS", string.format("%04d-%02d-%02d %02d:%02d:%02d UTC, system clock %+d s", t.year, t.month, t.day,
                                     t.hour, t.min, t.sec, drift)
      end },
    { "rtc_advancing", function()
        local a = rtc.now()
        timer.sleep(2100)
        local b = rtc.now()
        local d = b - a
        return (d >= 1 and d <= 4) and "PASS" or "FAIL", string.format("+%d s over 2.1 s", d)
      end },
    { "rtc_wake_flags", function()
        local w = rtc.wake()
        return w.rtc_ok and "PASS" or "FAIL", string.format("flag 0x%02x alarm=%s timer=%s vlf=%s reset=%d boot=%d",
          w.flag, tostring(w.alarm), tostring(w.timer), tostring(w.voltage_low), w.reset_reason, w.boot_count)
      end },
    { "rtc_no_alarm", function()
        local ok, msg = check.refused("aren't offered", rtc.alarm, 60)
        return ok and "PASS" or "FAIL", ok and "rtc.alarm refused (/IRQ would cut power)" or msg
      end },
  }
end

function on_command(id)
  if id == "selfcheck" then selfcheck() end
end

-- First readings last: IMU reads wait for the port worker, and a launch
-- command (selfcheck) needs on_command defined before the main chunk first waits.
keep_screen(true)
sample()
wake()
