-- Headless test of :MvsPush (save + push the current buffer) against a fake CLI.
-- Cases: the buffer is saved first, an unchanged copy is not transferred, a changed one is,
-- --force pushes despite a changed host copy, and the autosave hook is off by default.
local mvs = require("mvs3270")

local tmp = vim.fn.tempname() .. "-push"
vim.fn.mkdir(tmp .. "/bin", "p")
vim.fn.mkdir(tmp .. "/mvs/HERC01.PRACTICE.JCL", "p")
vim.fn.writefile({ "old text" }, tmp .. "/mvs/HERC01.PRACTICE.JCL/FIRST")
vim.fn.writefile({ "host = 127.0.0.1", "user = HERC01", "pass = x", "mirror_root = mvs" }, tmp .. "/.mvs3270")
local calls = tmp .. "/calls.log"
vim.fn.writefile({}, calls)

-- the fake CLI records every call; `which` reports the manifest hash we are given via HEX
local script = "#!/usr/bin/env bash\n"
  .. 'echo "$*" >> ' .. calls .. "\n"
  .. [[
case "$*" in
  *which*)
    sha=$(cat /tmp/mvs-push-sha 2>/dev/null)
    printf '{"id":"HERC01.PRACTICE.JCL/FIRST","ds":"HERC01.PRACTICE.JCL","member":"FIRST","kind":"MEM","tracked":true,"sha":"%s"}\n' "$sha"
    ;;
  *put*)
    echo '{"put":"HERC01.PRACTICE.JCL(FIRST)","mode":"two-phase"}'
    ;;
  *)
    echo '{}'
    ;;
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
local function calls_now()
  local f = io.open(calls, "r")
  if not f then return {} end
  local all = f:read("*a") or ""
  f:close()
  local out = {}
  for l in all:gmatch("[^\n]+") do table.insert(out, l) end
  return out
end
local function calls_with(needle)
  local out = {}
  for _, l in ipairs(calls_now()) do if l:find(needle, 1, true) then table.insert(out, l) end end
  return out
end
local function reset_log() vim.fn.writefile({}, calls) end
local function wait_for(fn, ms) return vim.wait(ms or 5000, fn, 50) end

check("autosave is off by default", mvs.config.mirror_autosave == false)

-- 1. write the buffer, host has the same content -> saved, but nothing transferred
local file = tmp .. "/mvs/HERC01.PRACTICE.JCL/FIRST"
vim.cmd("edit " .. vim.fn.fnameescape(file))
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "old text" })
local sha = vim.fn.sha256("old text\n")
vim.fn.writefile({ sha }, "/tmp/mvs-push-sha")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "old text" })   -- dirty for a moment
reset_log()
mvs.push_buffer(0, {})
wait_for(function() return #calls_with("which") > 0 end)
vim.wait(400, function() return false end, 50)
check("the buffer was saved", vim.bo.modified == false)
check("an identical copy is not pushed", #calls_with("put") == 0)

-- 2. different content -> pushed once
reset_log()
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "new text" })
mvs.push_buffer(0, {})
wait_for(function() return #calls_with("put") > 0 end)
check("a change is pushed", #calls_with("put") == 1)
check("it pushes the right file", (#calls_with("put") > 0) and calls_with("put")[1]:find("FIRST", 1, true) ~= nil)
check("the mirror root is passed", (#calls_with("put") > 0) and calls_with("put")[1]:find("--to", 1, true) ~= nil)
check("no force by default", (#calls_with("put") > 0) and calls_with("put")[1]:find("--force", 1, true) == nil)

-- 3. --force passes the flag
reset_log()
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "forced text" })
mvs.push_buffer(0, { force = true })
wait_for(function() return #calls_with("put") > 0 end)
check("force is passed on", (#calls_with("put") > 0) and calls_with("put")[1]:find("--force", 1, true) ~= nil)

-- 4. not a mirror file -> refused, nothing pushed
reset_log()
local outside = tmp .. "/outside.txt"
vim.fn.writefile({ "x" }, outside)
vim.cmd("edit " .. vim.fn.fnameescape(outside))
mvs.push_buffer(0, {})
vim.wait(300, function() return false end, 50)
check("a file outside the mirror is not pushed", #calls_with("put") == 0)

print(("push: %d passed, %d failed"):format(pass, fail))
if fail > 0 then vim.cmd("cq") end
