-- Headless test of the :MvsUpload panel against a fake CLI.
local mvs = require("mvs3270")
local upload = require("mvs3270.upload")

local tmp = vim.fn.tempname() .. "-panel"
vim.fn.mkdir(tmp .. "/bin", "p")
vim.fn.mkdir(tmp .. "/mvs/HERC01.NEW.JCL", "p")
vim.fn.mkdir(tmp .. "/mvs/HERC01.HELD.COBOL", "p")
vim.fn.writefile({ "//HELLO JOB" }, tmp .. "/mvs/HERC01.NEW.JCL/hello.jcl")
vim.fn.writefile({ "       IDENTIFICATION DIVISION." }, tmp .. "/mvs/HERC01.HELD.COBOL/main")
vim.fn.writefile({ "not for mvs" }, tmp .. "/mvs/notes.txt")
local calls = tmp .. "/calls.log"
vim.fn.writefile({}, calls)

-- the fake CLI answers `stage` with a fixed plan and records every call
local script = "#!/usr/bin/env bash\n"
  .. 'echo "$*" >> ' .. calls .. "\n"
  .. [[
case "$*" in
  *"stage"*)
    echo '{"root":"mvs","rows":['
    echo ' {"local":"HERC01.NEW.JCL/hello.jcl","target":"HERC01.NEW.JCL(HELLO)","kind":"MEM","state":"upload","dataset":"create","dcb":"FB 80 3120 DIR 10 TRACKS(5,5)","mapped":false,"suggest":""},'
    echo ' {"local":"HERC01.HELD.COBOL/main","target":"HERC01.HELD.COBOL(MAIN)","kind":"MEM","state":"upload","dataset":"create","dcb":"FB 80 27920 DIR 10 TRACKS(5,5)","mapped":false,"suggest":""},'
    echo ' {"local":"notes.txt","target":"","kind":"PS","state":"unmapped","dataset":"-","dcb":"","mapped":false,"suggest":"NOTES"}]}' ;;
  *"upload"*)
    echo '{"uploaded":1,"failed":0,"created":1}' ;;
  *) echo '{}' ;;
esac
]]
vim.fn.writefile(vim.split(script, "\n"), tmp .. "/bin/mvs")
vim.fn.setfperm(tmp .. "/bin/mvs", "rwxr-xr-x")
vim.fn.writefile({ "host = 127.0.0.1", "user = HERC01", "pass = x", "mirror_root = mvs" }, tmp .. "/.mvs3270")
vim.cmd("cd " .. vim.fn.fnameescape(tmp))

mvs.setup({ cli_command = { tmp .. "/bin/mvs" }, pass = "x", mirror_root = "mvs" })

local st = upload.open()
local function wait(ms, pred)
  return vim.wait(ms, pred, 50)
end
local function buf_lines()
  return vim.api.nvim_buf_get_lines(st.buf, 0, -1, false)
end
local function body()
  return table.concat(buf_lines(), "\n")
end
local function calls_with(needle)
  local f = io.open(calls, "r")
  if not f then return {} end
  local all = f:read("*a") or ""
  f:close()
  local out = {}
  for line in all:gmatch("[^\n]+") do
    if line:find(needle, 1, true) then table.insert(out, line) end
  end
  return out
end

local function last_call()
  local f = io.open(calls, "r")
  if not f then return "" end
  local all = f:read("*a") or ""
  f:close()
  local last = ""
  for line in all:gmatch("[^\n]+") do last = line end
  return last
end

wait(5000, function() return body():find("HERC01.NEW.JCL/hello.jcl", 1, true) ~= nil end)
print("header           :", (buf_lines()[1] or ""):gsub("^%s+", ""))
print(("row upload       : %s"):format(tostring(body():find("%[x%] HERC01.NEW.JCL/hello.jcl") ~= nil)))
print(("row unmapped     : %s"):format(tostring(body():find("unmapped") ~= nil)))
print(("rename hint      : %s"):format(tostring(body():find("renamed from hello.jcl") ~= nil)))
print(("stage calls      : %s"):format(table.concat(calls_with("stage"), " | ")))

-- <Space> on the first data row writes .mvs-hold
vim.api.nvim_win_set_cursor(st.win, { 4, 0 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Space>", true, false, true), "x", false)
wait(3000, function() return vim.fn.filereadable(tmp .. "/mvs/.mvs-hold") == 1 end)
local hold = vim.fn.readfile(tmp .. "/mvs/.mvs-hold")
print(("hold written     : %s (%s)"):format(tostring(#hold > 0), table.concat(hold, ",")))

-- r rescans
local before = last_call()
vim.api.nvim_feedkeys("r", "x", false)
wait(3000, function() return last_call() ~= before end)
print(("rescan calls CLI : %s"):format(tostring(last_call():find("stage", 1, true) ~= nil)))

-- <CR> asks, then uploads with the ids and --to
local confirm_answer = 1
vim.fn.confirm = function() return confirm_answer end
local before_upload = last_call()
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
wait(5000, function() return last_call():find("upload", 1, true) ~= nil and last_call() ~= before_upload end)
local ups = calls_with("upload")
print(("upload called    : %s"):format(tostring(#ups > 0)))
print(("upload selection : %s"):format(tostring(#ups > 0 and ups[#ups]:find("HERC01.NEW.JCL(HELLO)", 1, true) ~= nil)))
print(("upload pinned    : %s"):format(tostring(#ups > 0 and ups[#ups]:find("--to", 1, true) ~= nil)))

-- m maps the unmapped row (vim.ui.input stubbed)
vim.ui.input = function(opts, cb) cb("HERC01.NOTES.PDS") end
st.rows = st.rows or {}
vim.api.nvim_win_set_cursor(st.win, { 6, 0 })
vim.api.nvim_feedkeys("m", "x", false)
wait(3000, function() return vim.fn.filereadable(tmp .. "/mvs/.mvs-map") == 1 end)
if vim.fn.filereadable(tmp .. "/mvs/.mvs-map") == 1 then
  print(("map written      : %s"):format(table.concat(vim.fn.readfile(tmp .. "/mvs/.mvs-map"), " | ")))
else
  print("map written      : false")
end
print("panel test done")
