-- Headless test: hash guard, two-phase write, conflict detection, diff, messages.
local mvs = require("mvs3270")
mvs.setup({ user = os.getenv("MVS_USER") or "HERC01", pass = os.getenv("MVS_PASS") })

local function run(fn)
  local done, res, err, code = false, nil, nil, nil
  fn(function(r, e, c) res, err, code, done = r, e, c, true end)
  if not vim.wait(120000, function() return done end, 100) then return nil, "timeout", nil end
  return res, err, code
end

local spec = "HERC01.PRACTICE.JCL(SAFETY)"
local seed = { "//SAFETY   JOB (ACCT),'SAFETY TEST',CLASS=A,MSGCLASS=A,MSGLEVEL=(1,1)",
               "//STEP1    EXEC PGM=IEFBR14" }
local w = run(function(cb) mvs.write(spec, seed, { two_phase = true, force = true }, cb) end)
print("seed write        : " .. (w and w.mode or "FAILED"))

local lines = run(function(cb) mvs.read(spec, cb) end)
print("read              : " .. (lines and #lines or -1) .. " lines")

-- hash agreement with the shell
local h = mvs.hash(lines)
local sh = vim.fn.system({ "sha256sum", "-" }, table.concat(lines, "\n") .. "\n")
print("hash matches shell: " .. tostring(h == sh:match("^(%x+)")))

-- guarded write with the correct hash -> success
local edited = vim.deepcopy(lines)
table.insert(edited, 2, "//* GUARDED EDIT")
local w2 = run(function(cb) mvs.write(spec, edited, { expect = h, two_phase = true }, cb) end)
print("guarded write     : " .. (w2 and w2.mode or "FAILED"))

-- someone else changes the member, then we write with the stale hash -> conflict
local third = vim.deepcopy(edited); table.insert(third, 2, "//* SOMEONE ELSE")
run(function(cb) mvs.write(spec, third, { force = true }, cb) end)
local w3, err3, code3 = run(function(cb) mvs.write(spec, edited, { expect = h, two_phase = true }, cb) end)
print("conflict detected : " .. tostring(code3 == 6) .. " (" .. tostring(err3):gsub("\n.*", "") .. ")")

-- diff + messages render without error
local okd = pcall(function() mvs.diff_buffer(vim.api.nvim_get_current_buf()) end)
print("diff path         : " .. tostring(okd))
local mb = run(function(cb) mvs.messages(cb) end)
print("messages buffer   : " .. tostring(mb ~= nil))

run(function(cb) mvs.delete(spec, cb) end)
vim.cmd("qa!")
