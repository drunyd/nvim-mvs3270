-- Regression: the panels are local-only, so they must open in a project with no .mvs3270 at all
-- and must NOT ask for a TSO password. `mvs stage`/`mvs backup --plan` used to run through
-- with_pass, which prompted ("TSO password for HERC01:") and, on an empty answer, failed with
-- "no password supplied" — the panel never opened.
local mvs = require("mvs3270")

local tmp = vim.fn.tempname() .. "-empty"
vim.fn.mkdir(tmp, "p")
vim.cmd("cd " .. vim.fn.fnameescape(tmp))

-- no .mvs3270 anywhere up the tree, and a host that cannot be reached
mvs.setup({ host = "127.0.0.1", port = 3270, http = 0 })

local pass, fail = 0, 0
local function check(label, ok)
  if ok then pass = pass + 1; print("  ok   " .. label)
  else fail = fail + 1; print("  FAIL " .. label) end
end

-- record every password prompt
local prompted = 0
vim.fn.inputsecret = function() prompted = prompted + 1; return "" end
vim.ui.input = function(_, cb) cb(nil) end

check("there is no project file", mvs.project.path == nil)

-- 1. :MvsStage opens without a prompt
local st = require("mvs3270.stage").open()
check("the stage panel opens", st ~= nil and vim.api.nvim_buf_is_valid(st.buf))
vim.wait(8000, function()
  local l = table.concat(vim.api.nvim_buf_get_lines(st.buf, 0, -1, false), "\n")
  return l:find("MVS stage", 1, true) ~= nil
end, 100)
local stage_body = table.concat(vim.api.nvim_buf_get_lines(st.buf, 0, -1, false), "\n")
check("it shows the (empty) plan", stage_body:find("nothing in", 1, true) ~= nil)
check("no password was asked for", prompted == 0)

-- 2. :MvsBackup opens without a prompt either
local bk = require("mvs3270.backup").open()
check("the backup panel opens", bk ~= nil and vim.api.nvim_buf_is_valid(bk.buf))
vim.wait(8000, function()
  local l = table.concat(vim.api.nvim_buf_get_lines(bk.buf, 0, -1, false), "\n")
  return l:find("MVS backup", 1, true) ~= nil
end, 100)
local bk_body = table.concat(vim.api.nvim_buf_get_lines(bk.buf, 0, -1, false), "\n")
check("it says there is nothing yet", bk_body:find("nothing yet", 1, true) ~= nil)
check("still no password", prompted == 0)

-- 3. asking the host does need one (it is the user's decision, not a side effect)
local answered = false
mvs.stage({ check = true }, function() answered = true end)
vim.wait(20000, function() return prompted > 0 or answered end, 100)
check("the host check asks for the password", prompted > 0)

print(("empty project: %d passed, %d failed"):format(pass, fail))
if fail > 0 then vim.cmd("cq") end
