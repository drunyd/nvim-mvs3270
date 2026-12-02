-- Headless test: .mvs3270 project file + mask search + edit/upload round trip.
local mvs = require("mvs3270")

local function run(fn)
  local done, r, e, c = false, nil, nil, nil
  fn(function(x, y, z) r, e, c, done = x, y, z, true end)
  if not vim.wait(150000, function() return done end, 100) then return nil, "timeout", nil end
  return r, e, c
end

-- a project folder with its own account/mask, password from a command
local dir = vim.fn.tempname() .. "-proj"
vim.fn.mkdir(dir, "p")
vim.fn.writefile({
  "# test project",
  "backend  = scriptport",
  "host     = " .. (os.getenv("MVS_HOST") or "192.168.1.142"),
  "port     = " .. (os.getenv("MVS_PORT") or "3270"),
  "http     = " .. (os.getenv("MVS_HTTP") or "8038"),
  "model    = 4",
  "user     = HERC01",
  "pass_cmd = echo " .. (os.getenv("MVS_PASS") or ""),
  "mask     = HERC01.*.JCL",
  "two_phase = true",
}, dir .. "/.mvs3270")
vim.cmd("cd " .. vim.fn.fnameescape(dir))

mvs.setup({ user = "NOBODY", host = "192.168.0.9", pass = nil })  -- must be overridden
print(("project file      : %s"):format(tostring(mvs.project.path):gsub(".*/", "/")))
print(("user/host applied : %s @ %s"):format(mvs.config.user, mvs.config.host))
print(("password resolved : %s"):format(tostring(mvs.config.pass ~= nil)))

local l = run(function(cb) mvs.list(mvs.config.mask, cb) end)
print(("mask %s -> %d dataset(s): %s"):format(mvs.config.mask, l and #l or -1,
  l and l[1] and l[1].name or "-"))

local bad, berr, bcode = run(function(cb) mvs.list("*.JCL", cb) end)
print(("bad mask rejected : %s (%s)"):format(tostring(bcode ~= 0), tostring(berr):gsub("\n.*", "")))

-- open / edit / upload / verify
local spec = (l and l[1] and l[1].name or "HERC01.PRACTICE.JCL") .. "(PRJTEST)"
run(function(cb) mvs.write(spec, { "//PRJTEST JOB (ACCT),'X',CLASS=A,MSGCLASS=A", "//S1 EXEC PGM=IEFBR14" },
  { force = true }, cb) end)
local b = run(function(cb) mvs.open_member(spec, cb) end)
print(("member opened     : %s"):format(tostring(b ~= nil)))
vim.api.nvim_buf_set_lines(b, 1, 1, false, { "//* FROM PROJECT TEST" })
vim.api.nvim_set_option_value("modified", true, { buf = b })
vim.cmd("write")
vim.wait(150000, function() return not vim.api.nvim_get_option_value("modified", { buf = b }) end, 100)
local back = run(function(cb) mvs.read(spec, cb) end)
print(("upload round trip : %s"):format(tostring(back and table.concat(back, "\n"):find("FROM PROJECT TEST", 1, true) ~= nil)))

run(function(cb) mvs.delete(spec, cb) end)
vim.cmd("cd -")
vim.cmd("qa!")
