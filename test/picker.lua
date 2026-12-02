-- Headless test of the multi-select picker: defaults, group toggling, invert, cancel.
local picker = require("mvs3270.picker")

local results = {}
local function rows()
  return {
    { id = "DS.A", label = "DS.A", note = "PO FB" },
    { id = "DS.A/M1", label = "M1", depth = 1, group = "DS.A" },
    { id = "DS.A/M2", label = "M2", depth = 1, group = "DS.A" },
    { id = "DS.B", label = "DS.B", note = "PS FB" },
    { id = "DS.C", label = "DS.C", note = "U (skipped)", checked = false },
  }
end

local step
local function drive(keys, cb)
  local got = false
  picker.multi(rows(), { title = "test" }, function(ids)
    got = table.concat(ids or { "nil" }, ",")
    vim.schedule(cb)
  end)
  local seq = vim.api.nvim_replace_termcodes(keys, true, false, true)
  vim.api.nvim_feedkeys(seq, "x", false)
  return got
end

local cases = {
  { "<CR>",             "DS.A/M1,DS.A/M2,DS.B" },          -- all selected by default
  { "j <CR>",           "DS.A/M2,DS.B" },                  -- toggle one member off
  { "<Space><CR>",      "DS.B" },                           -- dataset row toggles its members off
  { "n<CR>",            "" },                               -- clear all
  { "ni<CR>",           "DS.A/M1,DS.A/M2,DS.B,DS.C" },      -- clear, invert
  { "a<CR>",            "DS.A/M1,DS.A/M2,DS.B,DS.C" },      -- select all
  { "q",                "nil" },                            -- cancel
  { "<Esc>",            "nil" },
}

local idx = 0
local function run_next()
  idx = idx + 1
  local case = cases[idx]
  if not case then return end
  local want = case[2]
  local done = false
  picker.multi(rows(), { title = "test" }, function(ids)
    local got = table.concat(ids or { "nil" }, ",")
    done = true
    print(("step %d %-12s got %-28s %s"):format(idx, vim.inspect(case[1]), got,
      got == want and "ok" or ("FAIL (want " .. want .. ")")))
    run_next()
  end)
  local seq = vim.api.nvim_replace_termcodes(case[1], true, false, true)
  vim.api.nvim_feedkeys(seq, "x", false)
end

run_next()
vim.wait(20000, function() return idx > #cases end, 100)
print("picker tests done")
