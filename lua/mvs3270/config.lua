-- Configuration: defaults, nested-group flattening, project-file overlay and
-- resolution of "which CLI implementation do we run" (bash on Unix, PowerShell on
-- Windows). See docs/CLI.md and docs/WINDOWS.md.
local M = {}

M.defaults = {
  -- connection
  host = "192.168.1.142",   -- "ip=name" is accepted; tls_name is the explicit form
  tls_name = nil,           -- TLS certificate name when it differs from host (port 992)

  port = 3270,
  http = 8038,
  http_check = "auto",    -- auto | on | off - the HTTP console is optional
  user = "HERC01",
  pass = nil,
  pass_env = nil,
  pass_cmd = nil,
  model = 4,
  logon_route = nil,        -- "enter,enter,pf3": extra steps between password and READY
  login_script = nil,       -- path to a login script (one action per line, docs/LOGIN.md)
  login_profile = nil,      -- tk4 | tk5 | vtam_applid, used when there is no script
  applid = nil,             -- ${APPLID} in a script / the vtam_applid profile
  login_timeout = nil,      -- ms a wait: step may take (default 10000)
  logoff_command = nil,     -- default LOGOFF
  logged_off_pattern = nil, -- what the terminal shows after LOGOFF (default: TK/VTAM panels)
  statusline = true,        -- append the task status to the statusline
  tasks_open = true,        -- show the :MvsTasks split automatically
  tasks_height = 8,         -- how many lines the split gets
  ready_pattern = nil,      -- what counts as a command prompt (default: READY)
  logon_enter_limit = nil,  -- Enters without a screen change before giving up (default 3)
  -- session
  mode = "worker",        -- "worker" = own short-lived session, "attach" = borrow an emulator
  attach_port = nil,
  -- transfer
  two_phase = true,
  backup = true,
  -- listing
  mask = nil,
  -- project mirror (PDS -> folder, members -> files, SEQ -> file)
  mirror_root = "mvs",       -- relative to the project directory
  mirror_autosave = false,   -- opt in: :w on a mirrored file pushes it back to MVS
  backup_suffix = "D%y%m%d", -- strftime for the target qualifier, <= 8 chars
  backup_job_card = nil,     -- whole "//job JOB ..." card for backup jobs (nil = generated)
  mirror_check_remote = false,
  filetype_detect = true,    -- set the filetype of mirrored files from the dataset name
  filetypes = nil,           -- extra map: { JCL = "jcl", MYPROC = "jcl" }
  -- helper CLI that talks to the emulator
  cli_kind = nil,         -- nil/"auto" -> pick by platform; "bash" | "powershell"
  cli_path = nil,         -- explicit script (bin/mvs or bin/mvs.ps1)
  cli_command = nil,      -- explicit argv table, overrides everything
  page_delay = nil,
  log_lines = nil,
  -- emulator
  emulator = nil,         -- "s3270" (default) | "wc3270" | full path (PS implementation)
  -- ui
  notifier = nil,
}

-- nested groups accepted by setup(); keys map onto the flat names above
M.groups = {
  connection = { host = "host", port = "port", http = "http", user = "user", tls_name = "tls_name",
                 pass = "pass", pass_env = "pass_env", pass_cmd = "pass_cmd",
                 model = "model" },
  session = { mode = "mode", attach_port = "attach_port" },
  transfer = { two_phase = "two_phase", backup = "backup" },
  list = { mask = "mask" },
  backup_suffix = "backup_suffix", backup_job_card = "backup_job_card",
  mirror = { root = "mirror_root", autosave = "mirror_autosave",
             check_remote = "mirror_check_remote", filetype_detect = "filetype_detect",
             filetypes = "filetypes" },
  cli = { kind = "cli_kind", path = "cli_path", command = "cli_command",
          page_delay = "page_delay", log_lines = "log_lines" },
  emulator = { binary = "emulator" },
  ui = { notifier = "notifier", statusline = "statusline",
         tasks_open = "tasks_open", tasks_height = "tasks_height" },
}

local BOOL_KEYS = { two_phase = true, backup = true, mirror_autosave = true,
                    mirror_check_remote = true, filetype_detect = true }
local NUM_KEYS = { port = true, http = true, model = true, attach_port = true, log_lines = true }

local function as_bool(v)
  if type(v) == "boolean" then return v end
  if v == nil then return nil end
  return not (v == "false" or v == "0" or v == "no" or v == "off")
end

--- Flatten `{ connection = {...}, ... }` and legacy flat keys into one table.
function M.normalize(opts)
  local out = {}
  if type(opts) ~= "table" then return out end
  -- pass 1: groups
  for group, mapping in pairs(M.groups) do
    local sub = opts[group]
    if type(sub) == "table" then
      for k, v in pairs(sub) do
        local flat = mapping[k] or k
        out[flat] = v
      end
    end
  end
  -- pass 2: flat keys win (they are the documented .mvs3270 names)
  for k, v in pairs(opts) do
    if M.groups[k] == nil then out[k] = v end
  end
  return out
end

--- Coerce types for values that came from a text file.
function M.coerce(key, value)
  if value == nil then return nil end
  if BOOL_KEYS[key] then return as_bool(value) end
  if NUM_KEYS[key] then return tonumber(value) or value end
  return value
end

function M.is_windows()
  return vim.fn.has("win32") == 1 or vim.fn.has("win64") == 1 or vim.fn.has("win32unix") == 1
end

--- Which CLI implementation to run. Returns { cmd = {argv...}, label = "..." }.
function M.resolve_cli(cfg, root)
  if type(cfg.cli_command) == "table" and #cfg.cli_command > 0 then
    return { cmd = cfg.cli_command, label = table.concat(cfg.cli_command, " ") }
  end

  local kind = cfg.cli_kind
  if kind == nil or kind == "" or kind == "auto" then
    kind = M.is_windows() and "powershell" or "bash"
  end

  if kind == "powershell" then
    local script = cfg.cli_path or (root .. "/bin/mvs.ps1")
    local shell = vim.fn.executable("pwsh") == 1 and "pwsh" or "powershell"
    local cmd = { shell, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                  "-File", script }
    return { cmd = cmd, label = kind .. " " .. script }
  end

  local script = cfg.cli_path or (root .. "/bin/mvs")
  if vim.fn.executable(script) == 1 and cfg.cli_kind == nil then
    return { cmd = { script }, label = "bash " .. script }
  end
  return { cmd = { "bash", script }, label = "bash " .. script }
end

--- Resolve the password source: pass -> pass_env -> pass_cmd.
function M.resolve_pass(cfg)
  if cfg.pass and cfg.pass ~= "" then return cfg.pass end
  if cfg.pass_env and cfg.pass_env ~= "" then
    local v = vim.env[cfg.pass_env]
    if v and v ~= "" then return v end
  end
  if cfg.pass_cmd and cfg.pass_cmd ~= "" then
    local out = vim.fn.systemlist(cfg.pass_cmd)
    if vim.v.shell_error == 0 and out and out[1] then
      return (out[1]:gsub("%s+$", ""))
    end
  end
  return nil
end

return M
