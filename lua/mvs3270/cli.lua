-- Runs the helper CLI (bin/mvs on Unix, bin/mvs.ps1 on Windows) and decodes its JSON.
local M = {}

local cfg = {}

--- @param c table { cmd = {argv...}, label = string, env = table, attach = number|nil }
function M.setup(c)
  cfg = c or {}
end

--- Read/set one environment entry passed to the CLI (used by the task wrapper).
function M.env(key)
  return (cfg.env or {})[key]
end

function M.set_env(key, value)
  cfg.env = cfg.env or {}
  cfg.env[key] = value
end

function M.label()
  return cfg.label or (cfg.cmd and table.concat(cfg.cmd, " ")) or "mvs"
end

--- Run a CLI command.
--- @param args string[]   e.g. {"list", "HERC01"}
--- @param opts table|nil  { json = boolean }
--- @param cb fun(obj|string|nil, err|nil, code|nil)
function M.run(args, opts, cb)
  opts = opts or {}
  local want_json = opts.json ~= false
  local cmd = {}
  if cfg.cmd then vim.list_extend(cmd, cfg.cmd) end
  if want_json then table.insert(cmd, "--json") end
  if cfg.config_file then
    table.insert(cmd, "--config"); table.insert(cmd, cfg.config_file)
  end
  if cfg.attach then
    table.insert(cmd, "--attach"); table.insert(cmd, tostring(cfg.attach))
  end
  vim.list_extend(cmd, args)

  local env = {}
  for k, v in pairs(cfg.env or {}) do
    if v ~= nil then env[k] = v end
  end

  -- stream stderr while the command runs: lines starting with '#' are progress events,
  -- everything else is a warning the task log shows as such
  local stderr_seen = {}
  local function on_stderr(_, data)
    if not data or data == "" then return end
    table.insert(stderr_seen, data)
    vim.schedule(function()
      local ok_tasks, tasks = pcall(require, "mvs3270.tasks")
      if ok_tasks and tasks.is_running() then tasks.append(data) end
    end)
  end

  local ok, proc = pcall(vim.system, cmd, { text = true, env = env, stderr = on_stderr }, function(res)
    vim.schedule(function()
      local out = res.stdout or ""
      -- the streaming callback consumes stderr; keep what it saw so errors still say something
      local err = res.stderr or table.concat(stderr_seen)
      if res.code ~= 0 then
        return cb(nil, err ~= "" and err or ("mvs exited " .. tostring(res.code)), res.code)
      end
      if not want_json then return cb(out, nil, 0) end
      local trimmed = out:gsub("^%s+", ""):gsub("%s+$", "")
      if trimmed == "" then return cb(nil, "empty response", 1) end
      local dec_ok, decoded = pcall(vim.json.decode, trimmed)
      if not dec_ok then
        return cb(nil, "cannot parse JSON: " .. trimmed:sub(1, 200), 1)
      end
      cb(decoded, nil, 0)
    end)
  end)
  if not ok then
    return cb(nil, "cannot run " .. M.label() .. ": " .. tostring(proc), 1)
  end
end

return M
