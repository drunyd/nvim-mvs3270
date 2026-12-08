-- Headless test of the two-level picker: dataset list only, `l` into a PDS, `h` back,
-- selecting a whole dataset without drilling in.
local picker = require("mvs3270.picker")

local DATASETS = {
  { name = "HERC01.JCL", kind = "PO", recfm = "FB" },
  { name = "HERC01.LOAD", kind = "PO", recfm = "U", skipped = true },
  { name = "HERC01.PROCLIB", kind = "PS", recfm = "FB" },
}
local MEMBERS = { ["HERC01.JCL"] = { "M1", "M2", "M3" } }

local pass, fail = 0, 0
local function check(label, ok)
  if ok then pass = pass + 1; print("  ok   " .. label)
  else fail = fail + 1; print("  FAIL " .. label) end
end

-- drive the picker: open it, wait for its window, then send keys there
local function picker_win()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.bo[b].filetype == "mvsselect" then return w, b end
  end
  return nil
end

local function drive(keys)
  local got, closed = nil, false
  picker.pick({
    title = "test",
    datasets = function(cb) cb(DATASETS, nil) end,
    members = function(ds, cb) cb(MEMBERS[ds] or {}, nil) end,
  }, function(sel) got = sel; closed = true end)
  local w = vim.wait(2000, function() return picker_win() ~= nil end, 20)
  if w == false then return nil end
  local win = picker_win()
  if win then pcall(vim.api.nvim_set_current_win, win) end
  vim.wait(200, function() return closed end, 10)
  if keys and keys ~= "" then
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
  end
  vim.wait(3000, function() return closed end, 20)
  return got
end

-- nothing selected by default except what is not skipped...
local r = drive("<CR>")
check("a non-skipped dataset is picked without drilling in",
  r ~= nil and #r.ids == 2 and r.ids[1] == "HERC01.JCL" and r.ids[2] == "HERC01.PROCLIB")
check("and nothing is excluded", r ~= nil and r.exclude == "")

-- `x` clears, then pick one dataset by hand
r = drive("x<CR>")
check("x clears the selection", r ~= nil and #r.ids == 0)

r = drive("x<Space><CR>")
check("space picks the dataset under the cursor", r ~= nil and #r.ids == 1 and r.ids[1] == "HERC01.JCL")
check("a picked dataset is 'the dataset', not a member list", r ~= nil and r.exclude == "")

-- drill in, un-pick a member, back out: the dataset stays selected, the member is excluded
r = drive("x<Space>lj<Space>h<CR>")
check("drilling in and un-picking keeps the dataset", r ~= nil and #r.ids == 1 and r.ids[1] == "HERC01.JCL")
check("and names the un-picked member as an exclusion", r ~= nil and r.exclude == "HERC01.JCL/M2")

-- un-picking everything in it drops the dataset
r = drive("ljx<CR>")
check("clearing inside the dataset un-selects only that dataset",
  r ~= nil and #r.ids == 1 and r.ids[1] == "HERC01.PROCLIB")

-- `l` on a dataset with no members says so and keeps the list as it is
r = drive("xjj<Space>l<CR>")
check("l on a sequential dataset stays on the list", r ~= nil and #r.ids == 1 and r.ids[1] == "HERC01.PROCLIB")

-- `t` is a second toggle, for a config where <Space> is somebody's leader key
r = drive("xt<CR>")
check("t picks the row under the cursor", r ~= nil and #r.ids == 1 and r.ids[1] == "HERC01.JCL")
r = drive("x<Space><Space><CR>")
check("<Space> twice un-picks it again", r ~= nil and #r.ids == 0)
r = drive("xtt<CR>")
check("t twice un-picks it again", r ~= nil and #r.ids == 0)
r = drive("xt<CR>")
check("t picks after x", r ~= nil and #r.ids == 1 and r.ids[1] == "HERC01.JCL")

-- the cursor stays where it is: toggling row 3 must not jump back to the top
local function drive_cursor(keys, want_line)
  local got, closed
  picker.pick({ title = "cursor", datasets = function(cb) cb(DATASETS, nil) end,
    members = function(ds, cb) cb(MEMBERS[ds] or {}, nil) end }, function(sel) got = sel; closed = true end)
  vim.wait(2000, function() return picker_win() ~= nil end, 20)
  local w = picker_win()
  if w then vim.api.nvim_set_current_win(w) end
  vim.wait(300, function() return false end, 50)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
  local line = w and vim.api.nvim_win_get_cursor(w)[1]
  return got, closed, line
end

local _, closed3, line3 = drive_cursor("jj<Space>")
check("toggling keeps the cursor on the row", line3 == 3)
check("and the picker is still open", not closed3)
local pw = picker_win()
if pw then
  pcall(vim.api.nvim_set_current_win, pw)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("q", true, false, true), "x", false)
  vim.wait(2000, function() return picker_win() == nil end, 20)
end

-- the legend explains the marks
local found = nil
picker.pick({ title = "legend", datasets = function(cb) cb(DATASETS, nil) end,
  members = function(ds, cb) cb({}, nil) end }, function() end)
vim.wait(2000, function() return picker_win() ~= nil end, 20)
local w = picker_win()
if w then
  local cfg = vim.api.nvim_win_get_config(w)
  local function flatten(t, out)
    out = out or {}
    if type(t) == "string" then table.insert(out, t)
    elseif type(t) == "table" then for _, v in pairs(t) do flatten(v, out) end end
    return out
  end
  found = table.concat(flatten(cfg.footer), " ")
  vim.api.nvim_set_current_win(w)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("q", true, false, true), "x", false)
  vim.wait(2000, function() return picker_win() == nil end, 20)
end
check("the footer explains * / - / space", found ~= nil and found:find("picked", 1, true) ~= nil)

-- cancel
r = drive("q")
check("q cancels", r == nil)

print(("picker: %d passed, %d failed"):format(pass, fail))
if fail > 0 then vim.cmd("cq") end
