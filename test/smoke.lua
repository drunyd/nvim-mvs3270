-- Headless smoke test: requires MVS_PASS in the environment.
--   MVS_PASS=... nvim --headless --clean --cmd "set rtp+=$PWD" -l test/smoke.lua
local mvs = require("mvs3270")
mvs.setup({
  user = os.getenv("MVS_USER") or "HERC01",
  pass = os.getenv("MVS_PASS"),
  host = os.getenv("MVS_HOST") or "192.168.1.142",
})

local function run(name, fn)
  local done, res, err = false, nil, nil
  fn(function(r, e) res, err, done = r, e, true end)
  vim.wait(90000, function() return done end, 100)
  if not done then print(("%-9s TIMEOUT"):format(name)); return nil end
  if err then print(("%-9s ERROR %s"):format(name, tostring(err))); return nil end
  return res
end

local h = run("health", function(cb) mvs.health(cb) end)
print(("health    %s"):format(h and h.status or "FAILED"))

local l = run("list", function(cb) mvs.list("HERC01", cb) end)
print(("list      %d datasets"):format(l and #l or -1))

local lines = run("read", function(cb) mvs.read("HERC01.PRACTICE.JCL(HELLO)", cb) end)
print(("read      %d lines, first: %s"):format(lines and #lines or -1,
  lines and lines[1]:sub(1, 40) or "-"))

local tmp = {}
for _, v in ipairs(lines or {}) do tmp[#tmp + 1] = v end
table.insert(tmp, 2, "//* NVIM SMOKE TEST")

local w = run("write", function(cb) mvs.write("HERC01.PRACTICE.JCL(NVTMP)", tmp, cb) end)
print(("write     %s"):format(w and w.written or "FAILED"))

local back = run("read-back", function(cb) mvs.read("HERC01.PRACTICE.JCL(NVTMP)", cb) end)
local same = back and (table.concat(back, "\n") == table.concat(tmp, "\n"))
print(("roundtrip %s"):format(tostring(same)))

local d = run("delete", function(cb) mvs.delete("HERC01.PRACTICE.JCL(NVTMP)", cb) end)
print(("delete    %s"):format(d and d.deleted or "FAILED"))

vim.cmd("qa!")
