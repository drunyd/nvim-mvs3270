-- Headless test: buffer-level write guard, force, diff against the host copy.
local mvs = require("mvs3270")
local bufmod = require("mvs3270.buf")
mvs.setup({ user = os.getenv("MVS_USER") or "HERC01", pass = os.getenv("MVS_PASS") })

local function run(fn)
  local done, res, err, code = false, nil, nil, nil
  fn(function(r, e, c) res, err, code, done = r, e, c, true end)
  if not vim.wait(120000, function() return done end, 100) then return nil, "timeout", nil end
  return res, err, code
end

local spec = "HERC01.PRACTICE.JCL(SAFETY2)"
run(function(cb) mvs.write(spec, { "//SAFETY2  JOB (ACCT),'X',CLASS=A,MSGCLASS=A", "//S1 EXEC PGM=IEFBR14" },
  { force = true }, cb) end)

local b = run(function(cb) mvs.open_member(spec, cb) end)
print("buffer            : " .. tostring(b ~= nil) .. " sha=" .. tostring(bufmod.info(b).sha):sub(1, 12))

-- in-memory edit, then :write  (guarded + two-phase)
vim.api.nvim_buf_set_lines(b, 1, 1, false, { "//* EDITED IN BUFFER" })
vim.api.nvim_set_option_value("modified", true, { buf = b })
vim.cmd("write")
vim.wait(120000, function() return not vim.api.nvim_get_option_value("modified", { buf = b }) end, 100)
print("write ok, sha now : " .. tostring(bufmod.info(b).sha):sub(1, 12))

-- remote changes behind our back
local cur = run(function(cb) mvs.read(spec, cb) end)
table.insert(cur, 1, "//* REMOTE CHANGE")
run(function(cb) mvs.write(spec, cur, { force = true }, cb) end)

-- our buffer is now stale: guarded write must fail with a conflict
vim.api.nvim_buf_set_lines(b, 1, 1, false, { "//* STALE EDIT" })
vim.api.nvim_set_option_value("modified", true, { buf = b })
vim.cmd("write")
vim.wait(30000, function() return vim.g.mvs_conflict == true end, 100)
print("conflict notified : " .. tostring(vim.api.nvim_get_option_value("modified", { buf = b })))

-- force it
mvs.write_buffer(b, true)
vim.wait(120000, function() return not vim.api.nvim_get_option_value("modified", { buf = b }) end, 100)
print("forced write ok   : " .. tostring(not vim.api.nvim_get_option_value("modified", { buf = b })))

-- diff against the host copy (should equal)
mvs.diff_buffer(b)
vim.wait(60000, function() return vim.bo.filetype == "diff" end, 100)
local dl = vim.api.nvim_buf_get_lines(0, 0, 3, false)
print("diff header       : " .. table.concat(dl, " | "):sub(1, 80))

run(function(cb) mvs.delete(spec, cb) end)
vim.cmd("qa!")
