-- Headless test of the :MvsStage panel against a fake CLI.
local mvs = require("mvs3270")
local stage = require("mvs3270.stage")

local tmp = vim.fn.tempname() .. "-stage"
vim.fn.mkdir(tmp .. "/bin", "p")
vim.fn.mkdir(tmp .. "/mvs/HERC01.NEW.JCL", "p")
vim.fn.mkdir(tmp .. "/mvs/HERC01.HELD.COBOL", "p")
vim.fn.writefile({ "//HELLO JOB" }, tmp .. "/mvs/HERC01.NEW.JCL/hello.jcl")
vim.fn.writefile({ "//SECOND JOB" }, tmp .. "/mvs/HERC01.NEW.JCL/second.jcl")
vim.fn.writefile({ "       IDENTIFICATION DIVISION." }, tmp .. "/mvs/HERC01.HELD.COBOL/main")
vim.fn.writefile({ "not for mvs" }, tmp .. "/mvs/notes.txt")
local calls = tmp .. "/calls.log"
vim.fn.writefile({}, calls)

-- the fake CLI answers `stage` (local and --check) and `stage --go`, and records every call
local script = "#!/usr/bin/env bash\n"
  .. 'echo "$*" >> ' .. calls .. "\n"
  .. [[
case "$*" in
  *"--go"*)
    echo '{"uploaded":2,"failed":0,"created":1}' ;;
  *"stage"*"--check"*)
    echo '{"root":"mvs","rows":['
    echo ' {"local":"HERC01.NEW.JCL/hello.jcl","target":"HERC01.NEW.JCL(HELLO)","kind":"MEM","state":"upload","dataset":"create","dcb":"FB 80 3120 DIR 10 TRACKS(5,5)","mapped":false,"suggest":""},'
    echo ' {"local":"HERC01.NEW.JCL/second.jcl","target":"HERC01.NEW.JCL(SECOND)","kind":"MEM","state":"upload","dataset":"create","dcb":"FB 80 3120 DIR 10 TRACKS(5,5)","mapped":false,"suggest":""},'
    echo ' {"local":"HERC01.HELD.COBOL/main","target":"HERC01.HELD.COBOL(MAIN)","kind":"MEM","state":"held","dataset":"exists","dcb":"FB 80 27920 DIR 10 TRACKS(5,5)","mapped":false,"suggest":""},'
    echo ' {"local":"notes.txt","target":"","kind":"PS","state":"unmapped","dataset":"-","dcb":"","mapped":false,"suggest":"NOTES"}]}' ;;
  *"stage"*)
    echo '{"root":"mvs","rows":['
    echo ' {"local":"HERC01.NEW.JCL/hello.jcl","target":"HERC01.NEW.JCL(HELLO)","kind":"MEM","state":"upload","dataset":"-","dcb":"FB 80 3120 DIR 10 TRACKS(5,5)","mapped":false,"suggest":""},'
    echo ' {"local":"HERC01.NEW.JCL/second.jcl","target":"HERC01.NEW.JCL(SECOND)","kind":"MEM","state":"upload","dataset":"-","dcb":"FB 80 3120 DIR 10 TRACKS(5,5)","mapped":false,"suggest":""},'
    echo ' {"local":"HERC01.HELD.COBOL/main","target":"HERC01.HELD.COBOL(MAIN)","kind":"MEM","state":"held","dataset":"-","dcb":"FB 80 27920 DIR 10 TRACKS(5,5)","mapped":false,"suggest":""},'
    echo ' {"local":"notes.txt","target":"","kind":"PS","state":"unmapped","dataset":"-","dcb":"","mapped":false,"suggest":"NOTES"}]}' ;;
  *) echo '{}' ;;
esac
]]
vim.fn.writefile(vim.split(script, "\n"), tmp .. "/bin/mvs")
vim.fn.setfperm(tmp .. "/bin/mvs", "rwxr-xr-x")
vim.fn.writefile({ "host = 127.0.0.1", "user = HERC01", "pass = x", "mirror_root = mvs" }, tmp .. "/.mvs3270")
vim.cmd("cd " .. vim.fn.fnameescape(tmp))

mvs.setup({ cli_command = { tmp .. "/bin/mvs" }, pass = "x", mirror_root = "mvs" })

local pass, fail = 0, 0
local function check(label, ok)
  if ok then pass = pass + 1; print("  ok   " .. label)
  else fail = fail + 1; print("  FAIL " .. label) end
end

local st = stage.open()
local function body() return table.concat(vim.api.nvim_buf_get_lines(st.buf, 0, -1, false), "\n") end
local function header() return vim.api.nvim_buf_get_lines(st.buf, 0, 1, false)[1] or "" end
local function wait(ms, pred) return vim.wait(ms, pred, 50) end
local function all_calls()
  local f = io.open(calls, "r"); if not f then return {} end
  local a = f:read("*a") or ""; f:close()
  local out = {}
  for l in a:gmatch("[^\n]+") do table.insert(out, l) end
  return out
end
local function calls_with(needle)
  local out = {}
  for _, l in ipairs(all_calls()) do if l:find(needle, 1, true) then table.insert(out, l) end end
  return out
end
local function key(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
end
-- find the buffer line of the first row whose text contains needle
local function line_of(needle)
  for i, l in ipairs(vim.api.nvim_buf_get_lines(st.buf, 0, -1, false)) do
    if l:find(needle, 1, true) then return i end
  end
  return nil
end

wait(5000, function() return body():find("hello.jcl", 1, true) ~= nil end)
check("the panel lists the plan", body():find("HERC01.NEW.JCL/hello.jcl", 1, true) ~= nil)
check("opens without asking the host", #calls_with("--check") == 0)
check("header says the host was not checked", header():find("host not checked", 1, true) ~= nil)
check("group header names the dataset", body():find("HERC01.NEW.JCL", 1, true) ~= nil)
check("unknown host facts read as host?", body():find("host?", 1, true) ~= nil)
check("the unmapped file is flagged", body():find("!", 1, true) ~= nil)
check("blocked rows say why", body():find("no target", 1, true) ~= nil)

-- <Space> on the second member takes it out of the plan (screen only)
local i = line_of("second.jcl")
vim.api.nvim_win_set_cursor(st.win, { i, 0 })
key("<Space>")
check("space un-picks a row", (vim.api.nvim_buf_get_lines(st.buf, i - 1, i, false)[1] or ""):find("^%s+%s") ~= nil)
check("nothing is written yet", vim.fn.filereadable(tmp .. "/mvs/.mvs-hold") == 0)

-- the group header is partial after un-picking one member, and toggling follows that
local g = line_of("HERC01.NEW.JCL ")
local function group_mark()
  return (vim.api.nvim_buf_get_lines(st.buf, g - 1, g, false)[1] or ""):sub(1, 1)
end
check("the group shows a partial mark", group_mark() == "-")
vim.api.nvim_win_set_cursor(st.win, { g, 0 })
key("<Space>")
check("space on a partial group picks it all", group_mark() == "*")
key("<Space>")
check("space on a full group clears it", group_mark() == " ")
key("<Space>")
check("and picks it all again", group_mark() == "*")

-- z folds the group
key("z")
check("z folds the group", body():find("▸", 1, true) ~= nil and body():find("hello.jcl", 1, true) == nil)
key("z")
check("z unfolds it", body():find("hello.jcl", 1, true) ~= nil)

-- r asks the host
local n_before = #calls_with("--check")
key("r")
wait(4000, function() return #calls_with("--check") > n_before end)
check("r runs stage --check", #calls_with("--check") > n_before)
wait(5000, function() return header():find("host checked", 1, true) ~= nil end)
check("the header then says the host was checked", header():find("host checked", 1, true) ~= nil)

-- <CR> saves the intent and uploads the picked ids
vim.fn.confirm = function() return 1 end
local go_before = #calls_with("--go")
key("<CR>")
wait(5000, function() return #calls_with("--go") > go_before end)
local go = calls_with("--go")
check("CR runs stage --go", #go > 0)
check("CR sends the whole dataset", #go > 0 and go[#go]:find("--select HERC01.NEW.JCL", 1, true) ~= nil)
check("CR passes the mirror root", #go > 0 and go[#go]:find("--to", 1, true) ~= nil)
check("the held member is not uploaded", #go > 0 and go[#go]:find("HELD.COBOL", 1, true) == nil)

-- m maps the unmapped row
vim.ui.input = function(_, cb) cb("HERC01.NOTES.PDS") end
local u = line_of("notes.txt")
vim.api.nvim_win_set_cursor(st.win, { u, 0 })
key("m")
wait(3000, function() return vim.fn.filereadable(tmp .. "/mvs/.mvs-map") == 1 end)
check("m writes a mapping", vim.fn.filereadable(tmp .. "/mvs/.mvs-map") == 1)

-- u removes it again
key("u")
wait(3000, function() return vim.fn.filereadable(tmp .. "/mvs/.mvs-map") == 0 end)
check("u removes the mapping", vim.fn.filereadable(tmp .. "/mvs/.mvs-map") == 0)

print(("stage panel: %d passed, %d failed"):format(pass, fail))
if fail > 0 then vim.cmd("cq") end
