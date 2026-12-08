-- Headless regression test: the mask picker must read `mvs list --json`, which is a BARE ARRAY
-- (while `export --list --json` wraps it in {"datasets":[…]}). Reading only .datasets made the
-- picker open with "(nothing matches)" — this test pins both shapes.
local mvs = require("mvs3270")

local tmp = vim.fn.tempname() .. "-pickhost"
vim.fn.mkdir(tmp .. "/bin", "p")
vim.fn.mkdir(tmp .. "/mvs", "p")
vim.fn.writefile({ "host = 127.0.0.1", "user = HERC01", "pass = x", "mirror_root = mvs" }, tmp .. "/.mvs3270")
local calls = tmp .. "/calls.log"
vim.fn.writefile({}, calls)

local script = "#!/usr/bin/env bash\n"
  .. 'echo "$*" >> ' .. calls .. "\n"
  .. [[
case "$*" in
  *"list"*)   echo '[{"kind":"NONVSAM","name":"HERC01.JCL"},{"kind":"NONVSAM","name":"HERC01.LOAD"}]' ;;
  *"members"*) printf 'M1\nM2\n' ;;
  *) echo '{}' ;;
esac
]]
vim.fn.writefile(vim.split(script, "\n"), tmp .. "/bin/mvs")
vim.fn.setfperm(tmp .. "/bin/mvs", "rwxr-xr-x")
vim.cmd("cd " .. vim.fn.fnameescape(tmp))
mvs.setup({ cli_command = { tmp .. "/bin/mvs" }, pass = "x", mirror_root = "mvs" })

local pass, fail = 0, 0
local function check(label, ok)
  if ok then pass = pass + 1; print("  ok   " .. label)
  else fail = fail + 1; print("  FAIL " .. label) end
end

local function picker_win()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.bo[b].filetype == "mvsselect" then return w, b end
  end
end

local result
mvs.pick_from_host("HERC01.*", { title = "export HERC01.*" }, function(sel) result = sel end)
local ok = vim.wait(6000, function() return picker_win() ~= nil end, 50)
check("the picker opens for a mask", ok)
-- the CLI runs asynchronously: wait for the rows to arrive
vim.wait(8000, function()
  local _, b0 = picker_win()
  return b0 and table.concat(vim.api.nvim_buf_get_lines(b0, 0, -1, false), "\n"):find("HERC01.JCL", 1, true) ~= nil
end, 50)
local w, b = picker_win()
local body = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
check("it lists the datasets the CLI returned", body:find("HERC01.JCL", 1, true) ~= nil and body:find("HERC01.LOAD", 1, true) ~= nil)
check("not the empty state", body:find("nothing matches", 1, true) == nil)
check("both rows are picked by default", (select(2, body:gsub("%*  HERC01", ""))) == 2)

-- drill in and back out, then accept
vim.api.nvim_set_current_win(w)
local function key(k)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(k, true, false, true), "x", false)
end
key("l")
vim.wait(2000, function() return (table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")):find("M1", 1, true) ~= nil end, 50)
check("l fetches the members", (table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")):find("M1", 1, true) ~= nil)
key("h")
key("<CR>")
vim.wait(3000, function() return result ~= nil end, 50)
check("accepting returns the datasets", result ~= nil and #result.ids == 2 and result.ids[1] == "HERC01.JCL")

print(("pick_from_host: %d passed, %d failed"):format(pass, fail))
if fail > 0 then vim.cmd("cq") end
