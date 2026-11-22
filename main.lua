-- Level: a bubble level from the IMU at 10 Hz, plus the RTC's time and the
-- boot wake flags.
local ui    = require "tb.ui"
local imu   = require "tb.imu"
local rtc   = require "tb.rtc"
local timer = require "tb.timer"
local check = require "selfcheck"

local s = ui.state{ tilt = "--", detail = "", clock = "", wake = "" }

local function bubble(x, y)
  -- 21 columns: the bubble moves away from the low side, 0.5 g = full scale.
  local col = math.max(0, math.min(20, math.floor(10 - x * 20 + 0.5)))
  return string.rep("-", col) .. "o" .. string.rep("-", 20 - col)
end

local function update()
  local r, err = imu.read()
  if not r then s.tilt = "IMU: " .. err return end
  local tilt = math.deg(math.acos(math.min(1, math.abs(r.z) / r.g)))
  s.tilt = string.format("%4.1f°  %s", tilt, bubble(r.x, r.y))
  s.detail = string.format("x %+.3f  y %+.3f  z %+.3f g   |g| %.3f   %s   %s", r.x, r.y, r.z, r.g, r.orientation,
                           r.temp and string.format("%.1f °C", r.temp) or "")
end

local function update_clock()
  local t, err = rtc.time()
  s.clock = t and string.format("RTC %04d-%02d-%02d %02d:%02d:%02d UTC", t.year, t.month, t.day, t.hour, t.min, t.sec)
            or ("RTC: " .. err)
end

local w = rtc.wake()
s.wake = string.format("Boot %d: reset reason %d%s%s%s", w.boot_count, w.reset_reason,
                       w.alarm and ", RTC alarm" or "", w.timer and ", RTC timer" or "",
                       w.voltage_low and ", RTC lost time" or "")

local win = ui.window{
  title = "Level",
  ui.column{
    ui.text{ s.bind.tilt, style = "display" },
    ui.text{ s.bind.detail, style = "mono" },
    ui.text{ s.bind.clock },
    ui.text{ s.bind.wake, style = "dim", wrap = true },
  },
}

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

-- First readings last: IMU and RTC reads wait for the port worker, and a
-- launch command (selfcheck) needs on_command defined before the main chunk
-- first waits.
timer.every(100, update)
timer.every(1000, update_clock)
update()
update_clock()
