-- Headless test of the mirror wiring in the plugin, against a FAKE CLI.
-- No host, no credentials: the fake `mvs` answers the JSON the real one produces and
-- records the arguments it was called with, so we can assert what the plugin asked for.
local mvs = require("mvs3270")

local tmp = vim.fn.tempname() .. "-mirror"
vim.fn.mkdir(tmp .. "/mvs/HERC01.PRACTICE.JCL", "p")
vim.fn.mkdir(tmp .. "/bin", "p")
local calls = tmp .. "/calls.log"

-- NOTE: a newline right after [[ is swallowed by Lua, so the log line is built with
-- plain concatenation - otherwise the path would glue itself onto the next line.
local fake = "#!/usr/bin/env bash\n"
  .. 'echo "$*" >> ' .. calls .. "\n"
  .. [[
json=0; args=()
for a in "$@"; do
  case "$a" in --json) json=1 ;; *) args+=("$a") ;; esac
done
cmd="${args[0]}"
case "$cmd" in
  which)
    case "${args[1]}" in
      */HERC01.PRACTICE.JCL/HELLO) echo "{\"id\":\"HERC01.PRACTICE.JCL/HELLO\",\"ds\":\"HERC01.PRACTICE.JCL\",\"member\":\"HELLO\",\"kind\":\"MEM\",\"tracked\":true,\"route\":\"$MVS_LOGON_ROUTE\",\"pattern\":\"$MVS_READY_PATTERN\",\"limit\":\"$MVS_LOGON_ENTER_LIMIT\"}" ;;
      */HERC01.PRACTICE.JCL/NEW)   echo '{"id":"HERC01.PRACTICE.JCL/NEW","ds":"HERC01.PRACTICE.JCL","member":"NEW","kind":"MEM","tracked":false}' ;;
      *) echo '{"error":"outside"}' >&2; exit 3 ;;
    esac ;;
  status)
    echo '{"clean":1,"modified":1,"missing":0,"new":1,"files":[{"state":"modified","id":"HERC01.PRACTICE.JCL/HELLO"},{"state":"new","id":"HERC01.PRACTICE.JCL/NEW"}]}' ;;
  sync)
    echo '{"pushed":2,"failed":0,"conflicts":0}' ;;
  env)
    echo "{\"logon_route\":\"$MVS_LOGON_ROUTE\",\"ready\":\"$MVS_READY_PATTERN\",\"limit\":\"$MVS_LOGON_ENTER_LIMIT\"}" ;;
  put)
    echo '{"put":"HERC01.PRACTICE.JCL/HELLO","from":"x","bytes":8,"sha256":"abc","mode":"two-phase"}' ;;
  info)
    case "${args[1]}" in
      HERC01.PRACTICE.JCL.BACKUP) echo '{"name":"HERC01.PRACTICE.JCL.BACKUP","recfm":"FB","lrecl":"80","dsorg":"PO","volser":"TSO002"}' ;;
      *) echo '{"error":"not found"}' >&2; exit 1 ;;
    esac ;;
  alloc)
    echo '{"allocated":"'"${args[1]}"'"}' ;;
  export)
    if [ "${args[2]}" = "--list" ] || [ "${args[1]}" = "--list" ]; then
      echo '{"mask":"HERC01.*.JCL","datasets":[{"name":"HERC01.PRACTICE.JCL","kind":"PO","recfm":"FB","skipped":false,"members":["HELLO","NEW"]},{"name":"HERC01.PRACTICE.LOAD","kind":"PO","recfm":"U","skipped":true,"members":["LOAD1"]}]}'
    else
      echo '{"mask":"HERC01.*.JCL","root":"mvs","got":1,"same":0,"skipped":0,"failed":0,"manifest":"mvs/.mvs-mirror.json"}'
    fi ;;
  *) echo '{}' ;;
esac
]]
vim.fn.writefile(vim.split(fake, "\n"), tmp .. "/bin/mvs")
vim.fn.setfperm(tmp .. "/bin/mvs", "rwxr-xr-x")

-- project file so mirror_dir() resolves next to it
vim.fn.writefile({
  "host = 127.0.0.1", "user = HERC01", "pass = x",
  "mask = HERC01.*.JCL", "mirror_root = mvs",
}, tmp .. "/.mvs3270")
vim.fn.writefile({ "//HELLO JOB" }, tmp .. "/mvs/HERC01.PRACTICE.JCL/HELLO")
vim.cmd("cd " .. vim.fn.fnameescape(tmp))

mvs.setup({
  cli_kind = "bash",
  cli_path = tmp .. "/bin/mvs",
  cli_command = { tmp .. "/bin/mvs" },
  pass = "x",
  mirror_root = "mvs",
})

local function run(fn, ms)
  local done, r, e, c = false, nil, nil, nil
  fn(function(x, y, z) r, e, c, done = x, y, z, true end)
  if not vim.wait(ms or 10000, function() return done end, 50) then return nil, "timeout" end
  return r, e, c
end
local function last_calls()
  if vim.fn.filereadable(calls) ~= 1 then return "" end
  return table.concat(vim.fn.readfile(calls), " | ")
end
local function reset_calls() vim.fn.writefile({}, calls) end

print(("mirror dir        : %s"):format(mvs.mirror_dir()))
print(("dir is right      : %s"):format(tostring(mvs.mirror_dir() == vim.fs.normalize(tmp .. "/mvs"))))

reset_calls()
local w, werr = run(function(cb) mvs.which(tmp .. "/mvs/HERC01.PRACTICE.JCL/HELLO", cb) end)
print(("which tracked     : %s"):format(w and w.id or tostring(werr)))
local n = run(function(cb) mvs.which(tmp .. "/mvs/HERC01.PRACTICE.JCL/NEW", cb) end)
print(("which new member  : %s (tracked=%s)"):format(n and n.id or "-", n and tostring(n.tracked) or "-"))

reset_calls()
local st = run(function(cb) mvs.status({}, cb) end)
print(("status            : modified=%s new=%s"):format(st and st.modified, st and st.new))
print(("status via CLI    : %s"):format(last_calls()))

reset_calls()
local sy = run(function(cb) mvs.sync({ "HERC01.PRACTICE.JCL/HELLO", "HERC01.PRACTICE.JCL/NEW" }, {}, cb) end)
print(("sync pushed       : %s"):format(sy and sy.pushed))
print(("sync selection    : %s"):format(last_calls()))
print(("selection passed  : %s"):format(tostring(last_calls():find("--select HERC01.PRACTICE.JCL/HELLO,HERC01.PRACTICE.JCL/NEW", 1, true) ~= nil)))

reset_calls()
local ds = run(function(cb) mvs.export_list("HERC01.*.JCL", cb) end)
print(("export list       : %d datasets, %d members"):format(ds and #ds or -1,
  ds and (#(ds[1].members or {}) + #(ds[2].members or {})) or -1))
print(("list in one call  : %s"):format(last_calls()))
print(("binary flagged    : %s"):format(tostring(ds and ds[2] and ds[2].skipped == true)))

reset_calls()
local ex = run(function(cb)
  mvs.export_run("HERC01.*.JCL", { "HERC01.PRACTICE.JCL/HELLO" }, {}, cb)
end)
print(("export got        : %s"):format(ex and ex.got))
print(("export selection  : %s"):format(last_calls()))

reset_calls()
local pt = run(function(cb) mvs.put(tmp .. "/mvs/HERC01.PRACTICE.JCL/HELLO", {}, cb) end)
print(("put               : %s (%s)"):format(pt and pt.put, pt and pt.mode))

-- autosave hook: saving a file inside the mirror pushes it, saving outside does not
mvs.setup_autosave()
reset_calls()
vim.cmd("edit " .. vim.fn.fnameescape(tmp .. "/mvs/HERC01.PRACTICE.JCL/HELLO"))
vim.cmd("write")
local ok = vim.wait(8000, function() return last_calls():find("put", 1, true) ~= nil end, 50)
print(("autosave pushes   : %s"):format(tostring(ok)))

reset_calls()
vim.fn.writefile({ "x" }, tmp .. "/outside.txt")
vim.cmd("edit " .. vim.fn.fnameescape(tmp .. "/outside.txt"))
vim.cmd("write")
vim.wait(1500, function() return false end, 100)
print(("outside ignored   : %s"):format(tostring(#vim.fn.readfile(calls) == 0)))

-- :MvsClone: alloc (skipped when the target exists) -> register -> copy -> sync
reset_calls()
local cloned = nil
mvs.clone_flow("HERC01.PRACTICE.JCL", "HERC01.PRACTICE.JCL.BACKUP", function(res) cloned = res end)
vim.defer_fn(function()
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
end, 2500)
vim.wait(60000, function() return cloned ~= nil end, 200)
print("clone result    :", cloned and ("pushed=" .. tostring(cloned.pushed)) or "nil")
local callsMade = last_calls()
print(("alloc skipped   : %s"):format(tostring(callsMade:find("alloc", 1, true) == nil)))
print(("sync selection  : %s"):format(tostring(callsMade:find("--select HERC01.PRACTICE.JCL.BACKUP/HELLO", 1, true) ~= nil)))
print(("member copied   : %s"):format(tostring(vim.fn.filereadable(mvs.mirror_dir() .. "/HERC01.PRACTICE.JCL.BACKUP/HELLO") == 1)))

-- and a target that does not exist must be allocated first
reset_calls()
local cloned2 = nil
mvs.clone_flow("HERC01.PRACTICE.JCL", "HERC01.NEW.BACKUP", function(res) cloned2 = res end)
vim.defer_fn(function()
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
end, 2500)
vim.wait(60000, function() return cloned2 ~= nil end, 200)
print(("alloc called    : %s"):format(tostring(last_calls():find("alloc", 1, true) ~= nil)))

-- logon_route must reach the CLI as an environment variable (string or list)
reset_calls()
mvs.setup({ pass = "x", mirror_root = "mvs", cli_command = { tmp .. "/bin/mvs" },
            logon_route = { "enter", "enter", "pf3" }, ready_pattern = "READY|READY-", logon_enter_limit = 5 })
local envres = run(function(cb) mvs.which(tmp .. "/mvs/HERC01.PRACTICE.JCL/HELLO", cb) end)
print(("logon_route passed : %s"):format(tostring(envres and envres.route)))
print(("ready_pattern      : %s"):format(tostring(envres and envres.pattern)))
print(("enter limit        : %s"):format(tostring(envres and envres.limit)))

print("done")
