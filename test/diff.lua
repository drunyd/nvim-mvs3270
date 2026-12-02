-- Headless test: :MvsDiff must show real hunks (vim.diff's ctx option used to make
-- every diff report "no differences").
local mvs = dofile("test/helpers.lua").setup()
local function run(fn)
  local done, r, e, c = false, nil, nil, nil
  fn(function(x, y, z) r, e, c, done = x, y, z, true end)
  if not vim.wait(120000, function() return done end, 100) then return nil, "timeout", nil end
  return r, e, c
end

local spec = "HERC01.PRACTICE.JCL(DIFFTST)"
run(function(cb) mvs.write(spec, { "//DIFFTST JOB (ACCT),'X',CLASS=A,MSGCLASS=A", "//S1 EXEC PGM=IEFBR14" },
  { force = true, two_phase = false }, cb) end)
local b = run(function(cb) mvs.open_member(spec, cb) end)

local function diff_lines()
  local db
  mvs.diff_buffer(b, function(buf) db = buf end)
  vim.wait(60000, function() return db ~= nil end, 100)
  if not db then return {} end
  local lines = vim.api.nvim_buf_get_lines(db, 0, -1, false)
  pcall(vim.api.nvim_buf_delete, db, { force = true })   -- no :close: headless has one window
  return lines
end

local function any(lines, pat)
  for _, l in ipairs(lines) do
    if l:find(pat, 1, true) then return true end
  end
  return false
end

-- 1. identical -> explicit "no differences"
local same = diff_lines()
print("identical run: " .. tostring(any(same, "no differences")))

-- 2. host differs -> must contain a hunk
local host = run(function(cb) mvs.read(spec, cb) end)
table.insert(host, 1, "//* CHANGED ON THE HOST")
run(function(cb) mvs.write(spec, host, { force = true, two_phase = false }, cb) end)
vim.api.nvim_buf_set_lines(b, 1, 1, false, { "//* EDITED IN BUFFER" })

local differing = diff_lines()
local has_hunk = false
for _, l in ipairs(differing) do
  if l:match("^@@") then has_hunk = true end
end
print("differing run: hunk=" .. tostring(has_hunk) ..
  " added=" .. tostring(any(differing, "EDITED IN BUFFER")) ..
  " removed=" .. tostring(any(differing, "CHANGED ON THE HOST")))

run(function(cb) mvs.delete(spec, cb) end)
vim.cmd("qa!")
