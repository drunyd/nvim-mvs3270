-- Part of test/attach.sh: the plugin borrows an already logged-on emulator session.
local mvs = require("mvs3270")
local port = tonumber(os.getenv("ATTACH_PORT") or "4501")

mvs.setup({ mode = "attach", attach_port = port, pass = nil })
print(("mode/port          : %s/%d"):format(mvs.config.mode, mvs.config.attach_port))

local function run(fn)
  local done, r, e, c = false, nil, nil, nil
  fn(function(x, y, z) r, e, z, done = x, y, z, true end)
  if not vim.wait(150000, function() return done end, 100) then return nil, "timeout", nil end
  return r, e, c
end

local l = run(function(cb) mvs.list("HERC01.*.JCL", cb) end)
print(("list by mask       : %d dataset(s) %s"):format(l and #l or -1, l and l[1] and l[1].name or "-"))

local spec = "HERC01.PRACTICE.JCL(ATTACH1)"
run(function(cb) mvs.write(spec, { "//ATTACH1  JOB (ACCT),'X',CLASS=A,MSGCLASS=A" }, { force = true }, cb) end)
local b = run(function(cb) mvs.open_member(spec, cb) end)
if b then
  vim.api.nvim_buf_set_lines(b, 1, 1, false, { "//* EDITED VIA ATTACH" })
  mvs.write_buffer(b, true)
  vim.wait(150000, function() return not vim.api.nvim_get_option_value("modified", { buf = b }) end, 100)
  local back = run(function(cb) mvs.read(spec, cb) end)
  print("edit+upload        : " .. tostring(back and table.concat(back, "\n"):find("EDITED VIA ATTACH", 1, true) ~= nil))
  run(function(cb) mvs.delete(spec, cb) end)
else
  print("edit+upload        : FAILED (no buffer)")
end
vim.cmd("qa!")
