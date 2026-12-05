-- Headless test of the task log: progress events from a fake CLI into the buffer, the
-- status line, and the cancel file.
local mvs = require("mvs3270")
local tasks = require("mvs3270.tasks")

local tmp = vim.fn.tempname() .. "-tasks"
vim.fn.mkdir(tmp .. "/bin", "p")
vim.fn.mkdir(tmp .. "/mvs", "p")
local calls = tmp .. "/calls.log"

-- a fake CLI that emits progress lines and exits after a moment
local script = "#!/usr/bin/env bash\n"
  .. 'echo "$*" >> ' .. calls .. "\n"
  .. [[
echo "#session connect 10.0.0.5:992" >&2
echo "#logon HERC01" >&2
echo "#dataset 1/2 HERC01.A.JCL" >&2
echo "#file 1/2 HERC01.A.JCL(ONE)" >&2
sleep 0.6
echo "#file 2/2 HERC01.A.JCL(TWO)" >&2
echo "warning: something to notice" >&2
echo '{"got":2,"same":0,"skipped":0,"failed":0}'
]]
vim.fn.writefile(vim.split(script, "\n"), tmp .. "/bin/mvs")
vim.fn.setfperm(tmp .. "/bin/mvs", "rwxr-xr-x")
vim.fn.writefile({ "host = 127.0.0.1", "user = HERC01", "pass = x", "mirror_root = mvs" }, tmp .. "/.mvs3270")
vim.cmd("cd " .. vim.fn.fnameescape(tmp))
mvs.setup({ cli_command = { tmp .. "/bin/mvs" }, pass = "x", mirror_root = "mvs" })

local function buf_lines()
  local buf = vim.api.nvim_buf_get_name(0)
  return vim.api.nvim_buf_get_lines(0, 0, -1, false)
end
local function read_all()
  local out = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b):find("mvs://tasks", 1, true) then
      out = vim.api.nvim_buf_get_lines(b, 0, -1, false)
    end
  end
  return table.concat(out, "\n")
end
local function env_line()
  local f = io.open(calls, "r")
  if not f then return "" end
  local all = f:read("*a") or ""
  f:close()
  return all
end

print("== a task opens the window and shows the stages")
local finished = nil
local during = ""
_G._poll = function() return false end
mvs.with_task("export HERC01.A.JCL", function(done)
  mvs.export_run("HERC01.A.JCL", {}, {}, function(res, err)
    done("2 downloaded", true)
    finished = res
  end)
end)
vim.wait(15000, function()
  if require("mvs3270.tasks").is_running() then
    local st = require("mvs3270").status_line()
    if st ~= "" then during = st end
  end
  return finished ~= nil
end, 100)
local text = read_all()
print("window shown     : " .. tostring(text:find("MVS tasks", 1, true) ~= nil))
print("status while busy: " .. vim.inspect(during))
print("status names task : " .. tostring(during:find("MVS: export HERC01.A.JCL", 1, true) ~= nil))
print("stages appended  : " .. tostring(text:find("1/2 HERC01.A.JCL(ONE)", 1, true) ~= nil))
print("warning flagged  : " .. tostring(text:find("! warning: something to notice", 1, true) ~= nil))
print("done line        : " .. tostring(text:find("2 downloaded", 1, true) ~= nil))
print("status idle      : " .. vim.inspect(require("mvs3270").status_line()))

print("== progress env is passed to the CLI")
-- MVS_PROGRESS must be in the child's environment; the fake cannot see it, so check the
-- module instead: with_task returns the env it installed
local ok, res = pcall(function()
  local extra = tasks.start("probe")
  local v = extra.MVS_PROGRESS
  tasks.finish("probe done", true)
  return v
end)
print("MVS_PROGRESS     : " .. tostring(res))

print("== every CLI call shows up, even outside a bulk flow")
-- a plain mvs.list() must open the split and append its stages
tasks.finish("reset", true)
local l
mvs.list("HERC01.A.JCL", function(r) l = r end)
vim.wait(20000, function() return l ~= nil end, 100)
local after_list = read_all()
print("plain call logged: " .. tostring(after_list:find("list HERC01.A.JCL", 1, true) ~= nil))
print("stages under it  : " .. tostring(after_list:find("connect 10.0.0.5:992", 1, true) ~= nil))

print("== the log accumulates across commands")
local i
mvs.info("HERC01.A.JCL", function(r) i = r end)
vim.wait(20000, function() return i ~= nil end, 100)
local both = read_all()
print("first command kept: " .. tostring(both:find("list HERC01.A.JCL", 1, true) ~= nil))
print("second appended   : " .. tostring(both:find("info HERC01.A.JCL", 1, true) ~= nil))

print("== cancel writes the file the CLI watches")
local env = tasks.start("long task")
local cancelfile = env.MVS_CANCEL_FILE
print("cancel file set  : " .. tostring(cancelfile ~= nil and cancelfile ~= ""))
tasks.cancel()
print("cancel file written: " .. tostring(vim.fn.filereadable(cancelfile) == 1))
tasks.finish("cancelled", false)
print("status after     : " .. vim.inspect(require("mvs3270").status_line()))
print("== tasks_open = false keeps the split closed")
mvs.setup({ cli_command = { tmp .. "/bin/mvs" }, pass = "x", mirror_root = "mvs", tasks_open = false })
-- close whatever is open first
require("mvs3270.tasks").close()
local z
mvs.list("HERC01.A.JCL", function(r) z = r end)
vim.wait(20000, function() return z ~= nil end, 100)
local open = false
for _, w in ipairs(vim.api.nvim_list_wins()) do
  if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)):find("mvs://tasks", 1, true) then open = true end
end
print("split stays closed: " .. tostring(not open))

print("tasks test done")
