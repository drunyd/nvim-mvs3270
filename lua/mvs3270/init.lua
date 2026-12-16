-- mvs3270: edit MVS/TK4- datasets in Neovim.
--
-- The plugin never speaks 3270 itself: it drives a helper CLI ("bin/mvs" on Unix,
-- "bin/mvs.ps1" on Windows) that owns the emulator session and does the IND$FILE
-- transfers. See docs/CLI.md (interface) and docs/WINDOWS.md (PowerShell variant).
local cli = require("mvs3270.cli")
local buf = require("mvs3270.buf")
local project = require("mvs3270.project")
local config = require("mvs3270.config")
local picker = require("mvs3270.picker")
local tasks = require("mvs3270.tasks")

local sync_cli   -- forward declaration (defined after the project loader)

local M = {}

-- Bumped with every release tag; shown by :MvsConfig and :MvsHealth. There was no way to
-- tell an old checkout apart from a broken install ("E492: not an editor command").
M.version = "0.19.2"

-- flat, effective configuration (see lua/mvs3270/config.lua for the defaults)
M.config = vim.deepcopy(config.defaults)
M.resolved = { cmd = nil, label = nil }   -- the CLI command actually used

local function root_dir()
  local src = debug.getinfo(1, "S").source:sub(2)
  -- ":p" matters: with a relative 'runtimepath' entry this would otherwise yield
  -- "./bin/mvs", which breaks the moment a command changes the working directory.
  return vim.fn.fnamemodify(src, ":p:h:h:h")   -- .../lua/mvs3270/init.lua -> plugin root
end

function M.setup(opts)
  M._set_up = true
  M._setup_opts = vim.deepcopy(opts or {})
  M.config = vim.tbl_extend("force", vim.deepcopy(config.defaults), config.normalize(opts))
  if not M.config.pass then
    M.config.pass = config.resolve_pass(M.config) or vim.env.MVS_PASS
  end
  M.reload_project()      -- project file overrides setup() for the keys it sets
  sync_cli()
  M.setup_statusline()
  M.setup_autosave()
  M.setup_filetypes()
  -- follow the buffer/cwd, so :MvsConfig is right in any project (and after :cd)
  local grp = vim.api.nvim_create_augroup("mvs3270_project", { clear = true })
  vim.api.nvim_create_autocmd({ "BufEnter", "DirChanged", "BufWinEnter" }, {
    group = grp,
    callback = function()
      M.maybe_reload()
      sync_cli()
    end,
  })
  -- saving a .mvs3270 applies it immediately
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = grp,
    pattern = { ".mvs3270", ".mvs3270rc", "*/.mvs3270", "*/.mvs3270rc" },
    callback = function()
      M.reload_project()
      sync_cli()
      M.notify(("configuration reloaded from %s"):format(M.project.path or "defaults"))
    end,
  })
  return M
end

--- Show the effective configuration and where it came from.
function M.show_config()
  local rows = {
    ("plugin     : %s"):format(M.version),
    ("cli        : %s"):format(M.resolved.label or (M.config.cli_path or "auto")),
    ("cli kind   : %s"):format(M.config.cli_kind or "auto"),
    ("emulator   : %s"):format(M.config.emulator or "s3270"),
    ("project    : %s"):format(M.project.path or "(none found)"),
    ("looked from: %s"):format(M.project.from or project_start()),
    ("host       : %s%s:%s (http %s, %s)"):format(M.config.host,
      M.config.tls_name and ("=" .. M.config.tls_name) or "", M.config.port,
      M.config.http, M.config.http_check or "auto"),
    ("user       : %s"):format(M.config.user),
    ("mode       : %s%s"):format(M.config.mode or "worker",
      (M.config.mode == "attach") and (" (port " .. tostring(M.config.attach_port) .. ")") or ""),
    ("password   : %s"):format(
      (M.config.mode == "attach") and "n/a (borrowing a session)"
      or (M.config.pass and "set" or "will prompt")),
    ("model      : %s"):format(M.config.model),
    ("login      : %s"):format(
      (M.config.login_script and M.login_script_path())
      or (M.config.login_profile and ("profile " .. M.config.login_profile))
      or "(built-in flow)"),
    ("logon route: %s"):format(
      (type(M.config.logon_route) == "table") and table.concat(M.config.logon_route, ",")
      or (M.config.logon_route or "(automatic)")),
    ("mask       : %s"):format(M.config.mask or ("%s.*"):format(M.config.user)),
    ("mirror     : %s (autosave %s)"):format(M.mirror_dir(), tostring(M.config.mirror_autosave)),
    ("two_phase  : %s"):format(tostring(M.config.two_phase)),
    ("backup     : %s"):format(tostring(M.config.backup)),
  }
  -- the commands this build actually registers: never a stale list to maintain by hand
  local cmds = {}
  for name in pairs(vim.api.nvim_get_commands({})) do
    if name:match("^Mvs%a") then table.insert(cmds, name) end
  end
  table.sort(cmds)
  table.insert(rows, "")
  table.insert(rows, ("commands   : %d - %s"):format(#cmds, table.concat(cmds, " ")))
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, rows)
  vim.bo[b].filetype = "mvslog"
  vim.api.nvim_open_win(b, true, { split = "below", height = #rows })
end

M.project = { path = nil, values = nil }

local PROJECT_KEYS = {
  "host", "port", "http", "model", "user", "pass", "pass_env", "pass_cmd",
  "two_phase", "backup", "mask", "page_delay", "log_lines", "mode", "attach_port",
  "cli_kind", "cli_path", "emulator", "http_check",
  "logon_route", "ready_pattern", "logon_enter_limit",
  "login_script", "login_profile", "applid", "login_timeout", "tls_name",
  "logoff_command", "logged_off_pattern", "backup_suffix", "backup_job_card",
  "mirror_root", "mirror_autosave", "mirror_check_remote",
  "filetype_detect", "filetypes",
}

--- Where to start looking for `.mvs3270`: the directory of the current buffer if it
--- is a real file, otherwise the working directory. This is what makes `:MvsConfig`
--- work when you are editing a file in a project from a different cwd.
local function project_start()
  local name = vim.api.nvim_buf_get_name(0)
  if name ~= "" and name:sub(1, 7) ~= "mvs://" and vim.fn.filereadable(name) == 1 then
    local dir = vim.fn.fnamemodify(name, ":p:h")
    if vim.fn.isdirectory(dir) == 1 then return dir end
  end
  return vim.fn.getcwd()
end
M.project_start = project_start

--- (Re)load `.mvs3270` from the current directory upwards. Values in the project
--- file override setup() options for the keys it defines.
function M.reload_project()
  local start = project_start()
  local values, path = project.load(start)
  M.project = { path = path, values = values, from = start }
  M._loaded_cwd = start
  if not values then return false end
  for _, k in ipairs(PROJECT_KEYS) do
    local v = values[k]
    if v ~= nil then M.config[k] = config.coerce(k, v) end
  end
  local pass = config.resolve_pass(M.config) or project.resolve_pass(values)
  if pass and pass ~= "" then M.config.pass = pass end
  return true
end

--- Apply config to the CLI wrapper (call after any config change).
sync_cli = function()
  local root = root_dir()
  local resolved = config.resolve_cli(M.config, root)
  M.resolved = resolved
  buf.set_extra(M.config.filetypes)
  tasks.configure({ autoopen = M.config.tasks_open, height = M.config.tasks_height })
  cli.setup({
    cmd = resolved.cmd,
    label = resolved.label,
    config_file = M.project.path,
    env = {
      MVS_HOST = M.config.host,
      MVS_TLS_NAME = M.config.tls_name,
      MVS_PORT = tostring(M.config.port),
      MVS_HTTP = tostring(M.config.http),
      MVS_HTTP_CHECK = M.config.http_check or "auto",
      MVS_USER = M.config.user,
      MVS_PASS = M.config.pass or "",
      MVS_MODEL = tostring(M.config.model),
      MVS_PAGE_DELAY = M.config.page_delay and tostring(M.config.page_delay) or nil,
      MVS_LOG_LINES = M.config.log_lines and tostring(M.config.log_lines) or nil,
      MVS_EMULATOR = M.config.emulator or nil,
      MVS_MIRROR = M.config.mirror_root or "mvs",
      MVS_LOGIN_SCRIPT = M.login_script_path(),
      MVS_LOGIN_PROFILE = M.config.login_profile,
      MVS_APPLID = M.config.applid,
      MVS_LOGIN_TIMEOUT = M.config.login_timeout and tostring(M.config.login_timeout) or nil,
      MVS_LOGOFF_COMMAND = M.config.logoff_command,
      MVS_LOGGED_OFF_PATTERN = M.config.logged_off_pattern,
      MVS_BACKUP_SUFFIX = M.config.backup_suffix,
      MVS_BACKUP_JOB_CARD = M.config.backup_job_card,
      MVS_LOGON_ROUTE = (type(M.config.logon_route) == "table")
        and table.concat(M.config.logon_route, ",") or M.config.logon_route,
      MVS_READY_PATTERN = M.config.ready_pattern,
      MVS_LOGON_ENTER_LIMIT = M.config.logon_enter_limit
        and tostring(M.config.logon_enter_limit) or nil,
      MVS_QUIET = "1",
    },
    attach = (M.config.mode == "attach") and M.config.attach_port or nil,
  })
end
M.sync_cli = sync_cli

--- Reload the project file if the cwd changed since the last load.
function M.maybe_reload()
  if M._loaded_cwd ~= project_start() then
    M.reload_project()
    sync_cli()
  end
end

local function notify(msg, level)
  if M.config.notifier then return M.config.notifier(msg, level) end
  vim.notify(msg, level or vim.log.levels.INFO, { title = "mvs3270" })
end
M.notify = notify

--- Ask for the TSO password once, then remember it for the Neovim session.
local function ensure_pass()
  M.maybe_reload()
  if M.config.mode == "attach" then return true end   -- no credentials needed
  if not M.config.pass or M.config.pass == "" then
    M.config.pass = config.resolve_pass(M.config)
  end
  if M.config.pass and M.config.pass ~= "" then return true end
  local ok, val = pcall(vim.fn.inputsecret, ("TSO password for %s: "):format(M.config.user))
  if not ok or val == nil or val == "" then
    notify("no password supplied", vim.log.levels.ERROR)
    return false
  end
  M.config.pass = val
  cli.setup({ cli = M.config.cli, host = M.config.host, user = M.config.user,
              pass = val, model = M.config.model, http = M.config.http,
              page_delay = M.config.page_delay })
  return true
end

-- ---------------------------------------------------------------- API (async, callback style)
local function with_pass(fn)
  return function(...)
    M.maybe_reload()
    if not ensure_pass() then return end
    return fn(...)
  end
end

--- Like with_pass, but only asks for the password when this call really needs a session.
--- `mvs stage` and `mvs backup --plan` are local: they must work in a project with no
--- .mvs3270 at all, without a prompt (that used to fail with "no password supplied").
local function with_pass_when(needs, fn)
  return function(...)
    M.maybe_reload()
    if needs(...) and not ensure_pass() then
      -- tell the caller rather than returning silently, so a panel can say what happened
      local args = { ... }
      local cb = args[#args]
      if type(cb) == "function" then
        cb(nil, "no password supplied (this step needs the host)", 3)
      end
      return
    end
    return fn(...)
  end
end

M.health = with_pass(function(cb)
  cli.run({ "health" }, {}, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
end)

M.list = with_pass(function(prefix, cb)
  if type(prefix) == "function" then cb, prefix = cb, nil end
  local args = { "list" }
  if prefix and prefix ~= "" then table.insert(args, prefix) end
  cli.run(args, { json = true }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
end)

M.members = with_pass(function(ds, cb)
  cli.run({ "members", ds }, { json = false }, function(out, err, code)
    if not out then return cb(nil, err, code) end
    local names = {}
    for line in tostring(out):gmatch("[^\r\n]+") do
      line = vim.trim(line)
      if line ~= "" and line:sub(1, 1) ~= "(" then table.insert(names, line) end
    end
    cb(names, nil, 0)
  end)
end)

M.info = with_pass(function(ds, cb)
  cli.run({ "info", ds }, {}, cb)
end)

--- sha256 of a buffer's canonical content, identical to the CLI's hash of the file
--- (lines joined by LF, trailing spaces dropped, trailing LF).
function M.hash(lines)
  local norm = {}
  for i, line in ipairs(lines) do
    norm[i] = (line:gsub(" +$", ""))
  end
  return vim.fn.sha256(table.concat(norm, "\n") .. "\n")
end

M.read = with_pass(function(spec, cb)
  cli.run({ "read", spec, "-" }, { json = false }, function(out, err, code)
    if err then return cb(nil, err, code) end
    local lines = vim.split(out, "\n", { plain = true })
    if lines[#lines] == "" then table.remove(lines) end
    cb(lines, nil, 0)
  end)
end)

--- Upload a member.  opts: { expect = <sha>, two_phase = bool, force = bool }
M.write = with_pass(function(spec, lines, opts, cb)
  if type(opts) == "function" then opts, cb = {}, opts end
  opts = opts or {}
  local tmp = vim.fn.tempname()
  vim.fn.writefile(lines or {}, tmp)
  local args = { "write", spec, tmp }
  if opts.force then
    table.insert(args, "--force")
  elseif opts.expect then
    table.insert(args, "--expect-hash"); table.insert(args, opts.expect)
  end
  if opts.two_phase ~= false then table.insert(args, "--two-phase") end
  cli.run(args, {}, function(res, err, code)
    vim.fn.delete(tmp)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
end)

M.delete = with_pass(function(spec, cb)
  cli.run({ "delete", spec }, {}, cb)
end)

M.tso = with_pass(function(cmd, cb)
  cli.run({ "tso", cmd }, { json = false }, cb)
end)

M.submit = function(file, cb)
  cli.run({ "submit", file }, { json = false }, cb)
end

M.console = function(cmd, cb)
  cli.run({ "console", cmd }, { json = false }, cb)
end

-- ---------------------------------------------------------------- buffers
local err_hint = function(msg, code)
  if code == 6 then
    return notify(msg .. "  (host copy changed - :MvsDiff to compare, :MvsWrite! to force)",
      vim.log.levels.ERROR)
  end
  notify(msg .. "  (:MvsMessages for details)", vim.log.levels.ERROR)
end

M.open_member = with_pass(function(spec, cb)
  cb = cb or function() end
  M.read(spec, function(lines, err, code)
    if not lines then
      return err_hint(("cannot read %s: %s"):format(spec, err or code), code)
    end
    local b = buf.open(spec, lines, M.hash(lines), function(bb, force)
      M.write_buffer(bb, force)
    end)
    cb(b)
  end)
end)

--- Write the buffer back, guarded by the hash captured when it was opened.
function M.write_buffer(b, force)
  b = b or vim.api.nvim_get_current_buf()
  local info = buf.info(b)
  if not info then
    return notify("current buffer is not an MVS member", vim.log.levels.WARN)
  end
  local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  local mine = M.hash(lines)

  -- A conflict (exit 6) is not always a real disagreement: an earlier write may have
  -- landed the same content while the recorded hash stayed stale. In that case the
  -- host already holds exactly this buffer, so finish the write as a no-op instead of
  -- nagging the user with :MvsDiff on identical files.
  local function resolve_conflict(err)
    M.read(info.spec, function(remote, rerr)
      if remote and M.hash(remote) == mine then
        info.sha = mine
        info.error = nil
        buf.update(b, info)                      -- vim.b copies: persist the hash
        vim.api.nvim_buf_set_option(b, "modified", false)
        notify(("%s already matches the buffer (host was updated elsewhere)"):format(info.spec))
        return
      end
      info.error = err or rerr
      err_hint(("write refused: %s"):format(err or rerr or "conflict"), 6)
    end)
  end

  M.write(info.spec, lines, {
    expect = force and nil or info.sha,
    force = force,
    two_phase = M.config.two_phase,
  }, function(res, err, code)
    if not res then
      if code == 6 and not force then return resolve_conflict(err) end
      info.error = err
      return err_hint(("write failed: %s"):format(err or code), code)
    end
    info.sha = res.sha256
    info.error = nil
    buf.update(b, info)                          -- persists across the next :w
    vim.api.nvim_buf_set_option(b, "modified", false)
    notify(("wrote %s (%d bytes, %s)"):format(info.spec, res.bytes or -1, res.mode or "direct"))
  end)
end

--- Unified diff of two texts via `diff -u` (vim.diff rejects the ctx option, and a
--- rejected pcall used to be reported as "no differences"). Returns text, or nil+err.
local function unified_diff(a_text, b_text, label_a, label_b)
  local function to_lines(t)
    local l = vim.split(t, "\n", { plain = true })
    if l[#l] == "" then table.remove(l) end
    return l
  end
  local fa, fb = vim.fn.tempname(), vim.fn.tempname()
  vim.fn.writefile(to_lines(a_text), fa)
  vim.fn.writefile(to_lines(b_text), fb)
  local res = vim.system({ "diff", "-u", "--label", label_a, "--label", label_b, fa, fb },
    { text = true }):wait()
  vim.fn.delete(fa); vim.fn.delete(fb)
  if res.code == 0 then return "" end
  if res.code == 1 then return res.stdout or "" end
  return nil, (res.stderr or "diff failed"):gsub("%s+$", "")
end

--- Show a unified diff between the buffer and the host copy.
--- cb(buf) is called with the scratch buffer once it exists (the read is async).
function M.diff_buffer(b, cb)
  b = b or vim.api.nvim_get_current_buf()
  local info = buf.info(b)
  if not info then return notify("not an MVS member", vim.log.levels.WARN) end
  local mine = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  local mine_sha = M.hash(mine)
  M.read(info.spec, function(remote, err, code)
    if not remote then return err_hint(("cannot read %s: %s"):format(info.spec, err or code), code) end
    local host_sha = M.hash(remote)
    local out = {
      ("--- host   %s"):format(info.spec),
      ("+++ buffer %s"):format(info.spec),
      ("# sha256 host=%s buffer=%s"):format(host_sha:sub(1, 12), mine_sha:sub(1, 12)),
    }
    if host_sha == mine_sha then
      table.insert(out, "")
      table.insert(out, "(no differences - the host copy is byte-identical to the buffer)")
    else
      local d, derr = unified_diff(table.concat(remote, "\n"), table.concat(mine, "\n"),
        "host " .. host_sha:sub(1, 12), "buffer " .. mine_sha:sub(1, 12))
      if d == nil then
        table.insert(out, "")
        table.insert(out, ("(diff failed: %s)"):format(derr))
        table.insert(out, "  host and buffer differ (see the sha256 lines above)")
      else
        table.insert(out, "")
        vim.list_extend(out, vim.split(d:gsub("%s+$", ""), "\n", { plain = true }))
      end
    end
    local db = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(db, 0, -1, false, out)
    vim.bo[db].filetype = "diff"
    vim.api.nvim_open_win(db, true, { split = "below", height = math.min(#out + 1, 20) })
    if cb then cb(db) end
  end)
end

-- ---------------------------------------------------------------- project mirror
-- The mirror root is relative to the project file (or the cwd), matching what the CLI
-- does when it is run from the same directory.
function M.mirror_dir()
  -- the project file decides; without one, the working directory. Deliberately NOT the
  -- current buffer's directory: a member lives one level down (mvs/<PDS>/<MEMBER>), so a
  -- buffer-relative answer would move the mirror root with every edit.
  local base = M.project.path and vim.fn.fnamemodify(M.project.path, ":p:h") or vim.fn.getcwd()
  return vim.fs.normalize(vim.fs.joinpath(base, M.config.mirror_root or "mvs"))
end

--- The login script as an absolute path: a relative value is relative to the project file
--- (or the working directory when there is none), like the CLI resolves it.
function M.login_script_path()
  local p = M.config.login_script
  if not p or p == "" then return nil end
  if vim.startswith(p, "/") or p:match("^%a:[/\\]") then return p end
  local base = M.project.path and vim.fn.fnamemodify(M.project.path, ":p:h") or vim.fn.getcwd()
  return vim.fs.normalize(vim.fs.joinpath(base, p))
end

--- Is this path inside a mirror? The manifest is the marker: walk up from the file
--- looking for `.mvs-mirror.json`. Returns the mirror root or nil.
function M.mirror_root_of(path)
  local abs = vim.fs.normalize(vim.fn.fnamemodify(path, ":p"))
  local dir = vim.fs.dirname(abs)
  for _ = 1, 4 do
    if vim.fn.filereadable(dir .. "/.mvs-mirror.json") == 1 then return dir end
    local parent = vim.fs.dirname(dir)
    if parent == dir then break end
    dir = parent
  end
  -- no manifest anywhere above: fall back to the configured root (a mirror whose
  -- manifest was deleted, or a `--to` directory opened from another project)
  local root = M.mirror_dir()
  if abs:sub(1, #root + 1) == root .. "/" then return root end
  return nil
end

--- Which MVS name does a local path belong to? (nil when it is not in the mirror)
function M.which(path, cb)
  cli.run({ "which", path, "--to", M.mirror_dir() }, { json = true }, function(res, err)
    if not res then return cb(nil, err) end
    cb(res, nil)
  end)
end

--- List what a mask matches, with members - one session, no transfers.
M.export_list = with_pass(function(mask, cb)
  local args = { "export", mask or "", "--list", "--to", M.mirror_dir() }
  cli.run(args, { json = true }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res.datasets or {}, nil, 0)
  end)
end)

--- export the given ids (dataset names and/or DS/MEMBER) - one session.
--- A bulk command that stopped because the user cancelled (exit 130).
function M.cancelled(code) return code == 130 end

M.export_run = with_pass(function(mask, ids, opts, cb)
  if type(opts) == "function" then opts, cb = {}, opts end
  opts = opts or {}
  local args = { "export", mask or "", "--to", M.mirror_dir() }
  if opts.select and opts.select ~= "" then
    table.insert(args, "--select"); table.insert(args, opts.select)
  elseif ids and #ids > 0 then
    table.insert(args, "--select"); table.insert(args, table.concat(ids, ","))
  end
  if opts.exclude and opts.exclude ~= "" then
    table.insert(args, "--exclude"); table.insert(args, opts.exclude)
  end
  if opts.force then table.insert(args, "--force") end
  cli.run(args, { json = true }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
end)

M.status = with_pass_when(function(opts) return type(opts) == "table" and opts.remote == true end,
  function(opts, cb)
  if type(opts) == "function" then opts, cb = {}, opts end
  opts = opts or {}
  local args = { "status", "--to", M.mirror_dir() }
  if opts.remote then table.insert(args, "--remote") end
  cli.run(args, { json = true }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
end)

M.sync = with_pass(function(ids, opts, cb)
  if type(opts) == "function" then opts, cb = {}, opts end
  opts = opts or {}
  local args = { "sync", "--to", M.mirror_dir() }
  if ids and #ids > 0 then
    table.insert(args, "--select"); table.insert(args, table.concat(ids, ","))
  end
  if opts.force then table.insert(args, "--force") end
  cli.run(args, { json = true }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
end)

--- Run `fn(env)` as a visible task: the task window shows the CLI's progress events.
function M.with_task(label, fn, opts)
  local extra = tasks.start(label, opts)
  local saved = {}
  for k, v in pairs(extra) do
    saved[k] = cli.env(k)
    cli.set_env(k, v)
  end
  local function done(summary, ok)
    for k, _ in pairs(extra) do cli.set_env(k, saved[k]) end
    tasks.finish(summary, ok)
  end
  local ok, err = pcall(fn, done)
  if not ok then
    done(tostring(err), false)
    return nil, err
  end
  return true
end

--- The upload plan for the mirror folder (same as `mvs stage`).
--- The plan for the mirror folder. Local by default (no session); opts.check asks the host.
M.stage = with_pass_when(function(opts) return type(opts) == "table" and opts.check == true end,
  function(opts, cb)
  if type(opts) == "function" then opts, cb = {}, opts end
  opts = opts or {}
  local args = { "stage", "--to", M.mirror_dir() }
  if opts.check then table.insert(args, "--check") end
  if opts.select and opts.select ~= "" then vim.list_extend(args, { "--select", opts.select }) end
  cli.run(args, { json = true }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
  end)

--- Apply the plan: `mvs stage --go` for the given ids (datasets and DS/MEMBER), creating
--- what is missing.
M.stage_go = with_pass(function(ids, opts, cb)
  if type(opts) == "function" then opts, cb = {}, opts end
  opts = opts or {}
  local args = { "stage", "--go", "--to", M.mirror_dir() }
  if ids and #ids > 0 then vim.list_extend(args, { "--select", table.concat(ids, ",") }) end
  if opts.exclude and opts.exclude ~= "" then vim.list_extend(args, { "--exclude", opts.exclude }) end
  if opts.force then table.insert(args, "--force") end
  cli.run(args, { json = true }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
end)

--- Push one local file back to MVS using the manifest's hash as the guard.
M.put = with_pass(function(path, opts, cb)
  if type(opts) == "function" then opts, cb = {}, opts end
  opts = opts or {}
  local args = { "put", path, "--to", M.mirror_dir() }
  if opts.force then table.insert(args, "--force") end
  cli.run(args, { json = true }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
end)

local function bulk_notify(res)
  notify(("mirror: %d downloaded, %d unchanged, %d skipped, %d failed")
    :format(res.got or 0, res.same or 0, res.skipped or 0, res.failed or 0),
    (res.failed or 0) > 0 and vim.log.levels.WARN or vim.log.levels.INFO)
end

--- Two-level picker over a mask. on_done({ids = {...}, exclude = "A/B,C/D"}) or nil.
--- Level 1 is one LISTC (no per-dataset LISTDS); members are fetched only when drilled into.
function M.pick_from_host(mask, opts, on_done)
  opts = opts or {}
  picker.pick({
    title = opts.title or ("select from " .. (mask or "host")),
    datasets = function(cb)
      M.list(mask, function(res, err, code)
        if not res then return cb(nil, err or code) end
        -- `mvs list --json` is a bare array; `export --list --json` is {"datasets":[…]}
        local list = res
        if type(res) == "table" and res.datasets then list = res.datasets end
        local rows = {}
        for _, d in ipairs(list or {}) do
          if type(d) == "table" and d.name then
            table.insert(rows, { name = d.name, kind = d.kind, recfm = d.recfm, skipped = d.skipped })
          end
        end
        cb(rows, nil)
      end)
    end,
    members = function(ds, cb)
      M.members(ds, function(names, err) cb(names, err) end)
    end,
    member_note = opts.member_note,
    on_backup = opts.on_backup,
  }, on_done)
end

--- :MvsExport - list the mask, pick datasets/members, download the selection.
function M.export_flow(mask)
  mask = (mask and mask ~= "") and mask or M.config.mask
  local function backup_picked(names)
    require("mvs3270.backup").open(names)
  end
  M.pick_from_host(mask, { title = "export " .. (mask or "all"), on_backup = backup_picked }, function(sel)
    if not sel then return end
    if #sel.ids == 0 then return notify("nothing selected", vim.log.levels.WARN) end
    M.with_task(("export %s (%d)"):format(mask or "all", #sel.ids), function(done)
      M.export_run(mask, sel.ids, { exclude = sel.exclude }, function(res, e2, c2)
        if not res then
          if M.cancelled(c2) then
            done("cancelled", false)
            return notify("export cancelled", vim.log.levels.WARN)
          end
          done(("export failed: %s"):format(e2 or c2), false)
          return notify(("export failed: %s"):format(e2 or c2), vim.log.levels.ERROR)
        end
        local summary = ("%d downloaded, %d unchanged, %d skipped, %d failed")
          :format(res.got or 0, res.same or 0, res.skipped or 0, res.failed or 0)
        done(summary, (res.failed or 0) == 0)
        bulk_notify(res)
      end)
    end)
  end)
end

--- :MvsStatus - what changed locally, in a scratch buffer.
function M.status_flow(opts, cb)
  cb = cb or function() end
  M.status(opts or {}, function(res, err, code)
    if not res then
      return notify(("status failed: %s"):format(err or code), vim.log.levels.ERROR)
    end
    local out = {
      ("mirror: %s"):format(M.mirror_dir()),
      "",
      ("%d modified, %d new, %d missing, %d clean"):format(
        res.modified or 0, res.new or 0, res.missing or 0, res.clean or 0),
    }
    for _, f in ipairs(res.files or {}) do
      table.insert(out, ("  %-9s %s"):format(f.state, f.id))
    end
    if #(res.files or {}) == 0 then table.insert(out, "  (nothing to push)") end
    local b = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, out)
    vim.bo[b].filetype = "mvsstatus"
    vim.bo[b].modifiable = false
    vim.api.nvim_open_win(b, true, { split = "below", height = math.min(#out, 15) })
    cb(res)
  end)
end

--- :MvsSync - pick the changed files, then push the selection in one session.
function M.sync_flow(opts, cb)
  opts = opts or {}
  cb = cb or function() end
  M.status(opts, function(res, err, code)
    if not res then
      return notify(("status failed: %s"):format(err or code), vim.log.levels.ERROR)
    end
    local files = res.files or {}
    if #files == 0 then
      notify("nothing to push - the mirror matches the manifest")
      return cb(res)
    end
    local rows = {}
    for _, f in ipairs(files) do
      table.insert(rows, { id = f.id, label = f.id, note = f.state, checked = true })
    end
    picker.multi(rows, { title = "push to MVS" }, function(ids)
      if not ids then return cb(nil) end
      if #ids == 0 then return notify("nothing selected", vim.log.levels.WARN) end
      M.with_task(("push %d file(s)"):format(#ids), function(done)
        M.sync(ids, opts, function(sres, e2, c2)
          if not sres then
            if M.cancelled(c2) then
              done("cancelled", false)
              return notify("sync cancelled", vim.log.levels.WARN)
            end
            done(("sync failed: %s"):format(e2 or c2), false)
            return notify(("sync failed: %s"):format(e2 or c2), vim.log.levels.ERROR)
          end
          local summary = ("pushed %d, failed %d, conflicts %d")
            :format(sres.pushed or 0, sres.failed or 0, sres.conflicts or 0)
          done(summary, (sres.failed or 0) + (sres.conflicts or 0) == 0)
          notify(summary, (sres.failed or 0) + (sres.conflicts or 0) > 0
            and vim.log.levels.WARN or vim.log.levels.INFO)
          cb(sres)
        end)
      end)
    end)
  end)
end

--- Catalog a dataset on MVS (TSO ALLOCATE). opts: { like = "DS" } copies the DCB.
--- Kept as API (no command of its own): importing local files into new datasets needs it -
--- see docs/TODO.md item 1.
M.alloc = function(ds, opts, cb)
  if type(opts) == "function" then opts, cb = {}, opts end
  opts = opts or {}
  local args = { "alloc", ds }
  if opts.like then vim.list_extend(args, { "--like", opts.like }) end
  cli.run(args, { json = true }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
end

--- Drop something from the mirror (nothing is deleted on the host).
--- opts: { keep_local = bool, ignore = bool (default true), items = {ids/paths} }
M.forget = function(items, opts, cb)
  if type(opts) == "function" then opts, cb = {}, opts end
  opts = opts or {}
  local args = { "forget", "--to", M.mirror_dir() }
  vim.list_extend(args, items)
  if opts.keep_local then table.insert(args, "--keep-local") end
  if opts.ignore == false then table.insert(args, "--no-ignore") end
  cli.run(args, { json = true }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
end

--- :MvsForget - remove the current file, or pick what to drop from the mirror.
function M.forget_flow(target)
  local function run(items, opts)
    M.forget(items, opts, function(res, err, code)
      if not res then
        return notify(("forget failed: %s"):format(err or code), vim.log.levels.ERROR)
      end
      notify(("forgot %d item(s), removed %d local file(s)%s"):format(
        res.forgotten or 0, res.removed or 0,
        res.ignored and " - further exports will skip them" or ""))
    end)
  end

  if target and target ~= "" then
    return run({ target }, {})
  end
  local name = vim.api.nvim_buf_get_name(0)
  if name ~= "" and vim.fn.filereadable(name) == 1 then
    local root = M.mirror_dir()
    if vim.fs.normalize(name):sub(1, #root) == root then
      local choice = vim.fn.confirm(("Forget %s?\n(local file deleted, not touched on MVS)")
        :format(vim.fn.fnamemodify(name, ":t")), "&Yes\n&No", 2)
      if choice == 1 then return run({ name }, {}) end
      return
    end
  end
  -- no file in the buffer: pick from the manifest
  M.status({}, function(res, err)
    if not res then return notify(("status failed: %s"):format(err), vim.log.levels.ERROR) end
    local ids = {}
    for _, f in ipairs(res.files or {}) do table.insert(ids, f.id) end
    if #ids == 0 then return notify("the mirror is empty") end
    vim.ui.select(ids, { prompt = "Forget which file?" }, function(choice)
      if not choice then return end
      run({ choice }, {})
    end)
  end)
end

--- Buffer -> file -> host, in one step (:MvsPush, <leader>mp).
--- Writes the buffer first, then pushes it.  When the manifest says the host copy already has
--- exactly this content there is nothing to transfer, so it just says so.  opts.force skips the
--- conflict guard (the host may have changed since the last export).
function M.push_buffer(buf, opts)
  opts = opts or {}
  if buf == nil or buf == 0 then buf = vim.api.nvim_get_current_buf() end
  local path = vim.api.nvim_buf_get_name(buf)
  if path == "" then
    return notify("no file in this buffer - save it inside the mirror first", vim.log.levels.ERROR)
  end
  path = vim.fs.normalize(vim.fn.fnamemodify(path, ":p"))
  if vim.fn.filereadable(path) ~= 1 then
    return notify(("%s is not a file on disk yet"):format(path), vim.log.levels.ERROR)
  end
  if not M.mirror_root_of(path) then
    return notify(("%s is not inside a mirror (mirror_root = %s)")
      :format(path, M.mirror_dir()), vim.log.levels.ERROR)
  end

  -- save first, and keep the autosave hook from pushing the same thing twice
  local wrote = false
  if vim.bo[buf].modified then
    M._suppress_autosave = true
    local ok, err = pcall(function() vim.api.nvim_buf_call(buf, function() vim.cmd("write") end) end)
    M._suppress_autosave = false
    if not ok then
      return notify(("write failed: %s"):format(tostring(err):match("^[^\n]*")), vim.log.levels.ERROR)
    end
    wrote = true
  end

  M.which(path, function(res, err)
    if not res then
      return notify(("which failed: %s"):format(err or "?"), vim.log.levels.ERROR)
    end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, true)
    local mine = M.hash(lines)
    if not opts.force and res.sha and res.sha ~= "" and res.sha == mine then
      notify(("%s is already in sync with the host%s - nothing pushed")
        :format(res.id, wrote and " (saved)" or ""))
      M.with_task(("push %s"):format(res.id), function(done) done("already in sync", true) end)
      return
    end
    M.put_file(path, { force = opts.force })
  end)
end

--- :MvsPut - push the current file (used by hand, and by the save hook).
function M.put_file(path, opts)
  opts = opts or {}
  M.with_task(("put %s"):format(vim.fs.basename(path)), function(done)
  M.put(path, opts, function(res, err, code)
    if not res then
      if code == 6 then
        return notify(("%s changed on the host - :MvsSync to review, or force with :MvsPut!")
          :format(path), vim.log.levels.ERROR)
      end
      return notify(("put failed: %s"):format(err or code), vim.log.levels.ERROR)
    end
    done(("uploaded %s (%s)"):format(res.put, res.mode), true)
    notify(("put %s (%s)"):format(res.put, res.mode))
  end)
  end)
end

-- ---------------------------------------------------------------- backups (host -> host)
--- The backup plan: the manifest's datasets with the target this run would use, and the
--- backups already recorded. One LISTC on the host, so it is quick.
--- opts: { check = bool, save = bool, include = "ID@TARGET=w,…" }
M.backup_targets = with_pass_when(function(opts) return type(opts) == "table" and opts.check == true end,
  function(opts, cb)
  if type(opts) == "function" then opts, cb = {}, opts end
  opts = opts or {}
  local args = { "backup", "--plan", "--to", M.mirror_dir() }
  if opts.check then table.insert(args, "--check") end
  if opts.save then table.insert(args, "--save") end
  if opts.include and opts.include ~= "" then vim.list_extend(args, { "--include", opts.include }) end
  cli.run(args, { json = true }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    local rows = {}
    for _, d in ipairs(res.rows or res.datasets or {}) do
      table.insert(rows, { id = d.id, kind = d.kind, target = d.target,
                           exists = d.exists, want = d.want, at = d.at, found = d.found })
    end
    cb({ root = res.root, suffix = res.suffix, rows = rows, backups = res.backups or {},
         checked = res.checked }, nil, 0)
  end)
  end)

--- Backups of one dataset found on the host (below it, matching the suffix pattern).
M.backup_list = with_pass(function(ds, cb)
  cli.run({ "backup", "--list", ds, "--to", M.mirror_dir() }, { json = true },
    function(res, err, code)
      if not res then return cb(nil, err, code) end
      cb({ names = res.host or {} }, nil, 0)
    end)
end)

-- ---------------------------------------------------------------- health check
--- Prove the setup: `mvs healthcheck [--full] [--keep]`. Exits 7 when a check failed, but the
--- report comes back anyway (ok_codes), so the caller can show it.
M.healthcheck = with_pass(function(opts, cb)
  if type(opts) == "function" then opts, cb = {}, opts end
  opts = opts or {}
  local args = { "healthcheck" }
  if opts.full then table.insert(args, "--full") end
  if opts.keep then table.insert(args, "--keep") end
  cli.run(args, { json = true, ok_codes = { [7] = true } }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, code)
  end)
end)

--- :MvsHealthCheck (quick) / :MvsHealthCheckVerbose (full): run it and show the report.
function M.healthcheck_flow(full)
  M.healthcheck({ full = full }, function(res, err, code)
    if not res then
      return notify(("health check could not run: %s"):format(err or code), vim.log.levels.ERROR)
    end
    local lines = {}
    table.insert(lines, ("MVS health check (%s) - scratch prefix %s.MVSCHK.*"):format(
      full and "full" or "quick", (M.config.user or "user")))
    table.insert(lines, "")
    for _, c in ipairs(res.checks or {}) do
      local mark = c.state == "ok" and "ok  " or (c.state == "fail" and "FAIL" or "skip")
      table.insert(lines, ("  %-4s %-24s %s"):format(mark, c.id or "", c.detail or ""))
    end
    table.insert(lines, "")
    table.insert(lines, ("  %d ok, %d skipped, %d failed in %ss - %s"):format(
      res.ok or 0, res.skipped or 0, res.failed or 0, res.seconds or 0, res.verdict or ""))
    local b = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
    vim.bo[b].filetype = "mvslog"
    vim.bo[b].modifiable = false
    vim.api.nvim_open_win(b, true, { split = "below", height = math.min(#lines, 26) })
    local summary = ("health check: %d ok, %d skipped, %d failed - %s"):format(
      res.ok or 0, res.skipped or 0, res.failed or 0, res.verdict or "")
    notify(summary, (res.failed or 0) > 0 and vim.log.levels.ERROR or vim.log.levels.INFO)
  end)
end

--- Put a backup back. opts: { from = <backup>, name = <target>, replace = bool }
M.restore = with_pass(function(ds, opts, cb)
  if type(opts) == "function" then opts, cb = {}, opts end
  opts = opts or {}
  local args = { "restore", ds, "--to", M.mirror_dir() }
  if opts.from and opts.from ~= "" then vim.list_extend(args, { "--from", opts.from }) end
  if opts.name and opts.name ~= "" then vim.list_extend(args, { "--name", opts.name }) end
  if opts.replace then table.insert(args, "--replace") end
  cli.run(args, { json = true }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
end)

--- Back up whole datasets on the host: ids are "DS" or "DS@TARGET".
M.backup = with_pass(function(ids, opts, cb)
  if type(opts) == "function" then opts, cb = {}, opts end
  opts = opts or {}
  local args = { "backup", "--to", M.mirror_dir() }
  if opts.suffix then vim.list_extend(args, { "--suffix", opts.suffix }) end
  vim.list_extend(args, ids or {})
  cli.run(args, { json = true }, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
end)

--- Give mirrored files a filetype, so syntax plugins (JCL, COBOL, REXX ...) apply to
--- them. The name carries the hint: <mirror>/HERC01.PRACTICE.JCL/FIRST -> jcl. When the
--- dataset name says nothing, the first lines of the file decide ("//NAME JOB" -> jcl).
M.setup_filetypes = function()
  -- clear first: setup() can be called again (tests, :MvsReload), and a disabled
  -- detection must not leave the previous hooks behind
  local grp = vim.api.nvim_create_augroup("mvs3270_filetype", { clear = true })
  if M.config.filetype_detect == false then return end
  local function apply(buf)
    buf = buf == 0 and vim.api.nvim_get_current_buf() or buf
    local name = vim.api.nvim_buf_get_name(buf)
    if name == "" or vim.fn.filereadable(name) ~= 1 then return end
    if not M.mirror_root_of(name) then return end
    local current = vim.bo[buf].filetype
    -- never fight a real extension Neovim already recognised (*.cbl, *.jcl on disk)
    if current ~= "" and current ~= "text" then return end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, 30, false)
    local ft = require("mvs3270.buf").filetype_for_path(name, lines, M.config.filetypes)
    if ft and ft ~= current then vim.bo[buf].filetype = ft end
  end
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile", "BufWritePost" }, {
    group = grp, callback = function(args) apply(args.buf) end,
  })
end

--- Add the task status to the statusline, unless the user has one of their own (lualine,
--- heirline, ...) and prefers a component.  `statusline = false` disables it.
function M.setup_statusline()
  if M.config.statusline == false then return end
  local item = "%{v:lua.require'mvs3270'.status_line()}"
  if vim.o.statusline:find(item, 1, true) then return end
  vim.o.statusline = vim.o.statusline .. item
end

--- The one-line task status for a statusline / winbar ("" when idle).
function M.status_line() return tasks.status_line() end

--- Install the "saving a mirrored file pushes it back" hook.
function M.setup_autosave()
  if not M.config.mirror_autosave then return end
  local grp = vim.api.nvim_create_augroup("mvs3270_autosave", { clear = true })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = grp,
    callback = function(args)
      if M._suppress_autosave then return end
      local name = vim.api.nvim_buf_get_name(args.buf)
      if name == "" or vim.fn.filereadable(name) ~= 1 then return end
      if not M.mirror_root_of(name) then return end
      M.put_file(name)
    end,
  })
end

--- Diagnostics of the last run: what was attempted, the final screen, host messages.
function M.messages(cb)
  cb = cb or function() end
  cli.run({ "log", "40" }, { json = false }, function(out, err)
    local lines = vim.split(out or err or "", "\n", { plain = true })
    local mb = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(mb, 0, -1, false, lines)
    vim.bo[mb].filetype = "mvslog"
    vim.bo[mb].modifiable = false
    vim.api.nvim_open_win(mb, true, { split = "below", height = 20 })
    cb(mb)
  end)
end

-- ---------------------------------------------------------------- interactive flows
local function pick(items, label, fmt, cb)
  if #items == 0 then return cb(nil) end
  vim.ui.select(items, {
    prompt = label,
    format_item = function(item) return fmt(item) end,
  }, function(choice) cb(choice) end)
end

M.pick_dataset = with_pass(function(prefix, cb)
  M.list(prefix or M.config.user, function(res, err)
    if not res then return notify(("list failed: %s"):format(err), vim.log.levels.ERROR) end
    pick(res, "Dataset", function(d) return d.name end, cb)
  end)
end)

M.pick_member = with_pass(function(ds, cb)
  M.members(ds, function(names, err)
    if not names then return notify(("members failed: %s"):format(err), vim.log.levels.ERROR) end
    pick(names, ds, function(m) return m end, function(choice)
      cb(choice and (ds .. "(" .. choice .. ")") or nil)
    end)
  end)
end)

--- "DS/MEMBER" (what the picker returns) -> "DS(MEMBER)"
local function as_spec(id)
  local ds, mem = id:match("^([^/]+)/(.+)$")
  if ds then return ("%s(%s)"):format(ds, mem) end
  return id
end
M.as_spec = as_spec

--- :MvsList - two levels: datasets, `l` into a PDS, <CR> opens the chosen member(s).
function M.pick_and_edit(prefix)
  prefix = prefix or M.config.mask
  local function backup_picked(names)
    require("mvs3270.backup").open(names)
  end
  M.pick_from_host(prefix, { title = "open " .. (prefix or ""), on_backup = backup_picked }, function(sel)
    if not sel then return end
    for _, id in ipairs(sel.ids) do
      if id:find("/", 1, true) then
        M.open_member(as_spec(id))
      else
        -- the whole dataset was chosen without drilling in: ask which member
        M.pick_member(id, function(spec)
          if spec then M.open_member(spec) end
        end)
      end
    end
  end)
end

return M
