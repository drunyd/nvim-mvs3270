-- mvs3270: edit MVS/TK4- datasets in Neovim.
--
-- The plugin never speaks 3270 itself: it drives a helper CLI ("bin/mvs" on Unix,
-- "bin/mvs.ps1" on Windows) that owns the emulator session and does the IND$FILE
-- transfers. See docs/CLI.md (interface) and docs/WINDOWS.md (PowerShell variant).
local cli = require("mvs3270.cli")
local buf = require("mvs3270.buf")
local project = require("mvs3270.project")
local config = require("mvs3270.config")

local sync_cli   -- forward declaration (defined after the project loader)

local M = {}

-- flat, effective configuration (see lua/mvs3270/config.lua for the defaults)
M.config = vim.deepcopy(config.defaults)
M.resolved = { cmd = nil, label = nil }   -- the CLI command actually used

local function root_dir()
  local src = debug.getinfo(1, "S").source:sub(2)
  return vim.fn.fnamemodify(src, ":h:h:h")   -- .../lua/mvs3270/init.lua -> plugin root
end

function M.setup(opts)
  M._setup_opts = vim.deepcopy(opts or {})
  M.config = vim.tbl_extend("force", vim.deepcopy(config.defaults), config.normalize(opts))
  if not M.config.pass then
    M.config.pass = config.resolve_pass(M.config) or vim.env.MVS_PASS
  end
  M.reload_project()      -- project file overrides setup() for the keys it sets
  sync_cli()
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
    ("cli        : %s"):format(M.resolved.label or (M.config.cli_path or "auto")),
    ("cli kind   : %s"):format(M.config.cli_kind or "auto"),
    ("emulator   : %s"):format(M.config.emulator or "s3270"),
    ("project    : %s"):format(M.project.path or "(none found)"),
    ("looked from: %s"):format(M.project.from or project_start()),
    ("host       : %s:%s (http %s, %s)"):format(M.config.host, M.config.port,
      M.config.http, M.config.http_check or "auto"),
    ("user       : %s"):format(M.config.user),
    ("mode       : %s%s"):format(M.config.mode or "worker",
      (M.config.mode == "attach") and (" (port " .. tostring(M.config.attach_port) .. ")") or ""),
    ("password   : %s"):format(
      (M.config.mode == "attach") and "n/a (borrowing a session)"
      or (M.config.pass and "set" or "will prompt")),
    ("model      : %s"):format(M.config.model),
    ("mask       : %s"):format(M.config.mask or ("%s.*"):format(M.config.user)),
    ("two_phase  : %s"):format(tostring(M.config.two_phase)),
    ("backup     : %s"):format(tostring(M.config.backup)),
  }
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
  cli.setup({
    cmd = resolved.cmd,
    label = resolved.label,
    env = {
      MVS_HOST = M.config.host,
      MVS_PORT = tostring(M.config.port),
      MVS_HTTP = tostring(M.config.http),
      MVS_HTTP_CHECK = M.config.http_check or "auto",
      MVS_USER = M.config.user,
      MVS_PASS = M.config.pass or "",
      MVS_MODEL = tostring(M.config.model),
      MVS_PAGE_DELAY = M.config.page_delay and tostring(M.config.page_delay) or nil,
      MVS_LOG_LINES = M.config.log_lines and tostring(M.config.log_lines) or nil,
      MVS_EMULATOR = M.config.emulator or nil,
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
  cli.run({ "members", ds }, {}, function(res, err, code)
    if not res then return cb(nil, err, code) end
    cb(res, nil, 0)
  end)
end)

M.info = with_pass(function(ds, cb)
  cli.run({ "info", ds }, {}, cb)
end)

--- sha256 of a buffer's content, identical to sha256sum of the downloaded file
--- (lines joined by LF, trailing LF).
function M.hash(lines)
  return vim.fn.sha256(table.concat(lines, "\n") .. "\n")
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
  vim.fn.writefile(lines, tmp)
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
  M.members(ds, function(res, err)
    if not res then return notify(("members failed: %s"):format(err), vim.log.levels.ERROR) end
    pick(res, ds, function(m) return m.name end, function(choice)
      cb(choice and (ds .. "(" .. choice.name .. ")") or nil)
    end)
  end)
end)

function M.pick_and_edit(prefix)
  prefix = prefix or M.config.mask
  M.pick_dataset(prefix, function(ds)
    if not ds then return end
    M.pick_member(ds.name, function(spec)
      if spec then M.open_member(spec) end
    end)
  end)
end

return M
