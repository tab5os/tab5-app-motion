-- The M6 self-check convention (docs/m6-brief.md): one line per step, then DONE.
--   SELFCHECK <app id> <step> PASS|FAIL|SKIP <detail>
--   SELFCHECK <app id> DONE PASS|FAIL
-- A step is { name, fn }; fn returns status, detail. An error is a FAIL.
local sys = require "tb.sys"

local M = {}

function M.run(steps)
  local id = sys.app().id
  local failed, counts = false, { PASS = 0, FAIL = 0, SKIP = 0 }
  for _, s in ipairs(steps) do
    local ok, status, detail = pcall(s[2])
    if not ok then status, detail = "FAIL", tostring(status) end
    if status ~= "PASS" and status ~= "SKIP" then status = "FAIL" end
    if status == "FAIL" then failed = true end
    counts[status] = counts[status] + 1
    print(string.format("SELFCHECK %s %s %s %s", id, s[1], status, detail or ""))
  end
  print(string.format("SELFCHECK %s DONE %s", id, failed and "FAIL" or "PASS"))
  return not failed, counts
end

-- pcall that expects an error whose message contains `want`.
function M.refused(want, fn, ...)
  local ok, err = pcall(fn, ...)
  if ok then return false, "not refused" end
  return tostring(err):find(want, 1, true) ~= nil, tostring(err)
end

return M
