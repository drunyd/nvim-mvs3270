-- Thin wrapper around bin/mvs: one process per operation, JSON on stdout.
local M = {}

local cfg = {}

function M.setup(c)
  cfg = c
end

--- Run a CLI command.
--- @param args string[]  e.g. {"list", "HERC01"}
--- @param opts table|nil { json = boolean, on_exit = fun(obj,err,code) }
function M.run(args, opts, cb)
  opts = opts or {}
  local want_json = opts.json ~= false
  local cmd = { cfg.cli }
  if want_json then table.insert(cmd, "--json") end
  if cfg.attach then table.insert(cmd, "--attach"); table.insert(cmd, tostring(cfg.attach)) end
  vim.list_extend(cmd, args)

  local env = {
    MVS_HOST = cfg.host,
    MVS_USER = cfg.user,
    MVS_PASS = cfg.pass or "",
    MVS_MODEL = tostring(cfg.model or 4),
    MVS_QUIET = "1",
  }
  if cfg.http then env.MVS_HTTP = tostring(cfg.http) end
  if cfg.page_delay then env.MVS_PAGE_DELAY = tostring(cfg.page_delay) end

  local ok, proc = pcall(vim.system, cmd, { text = true, env = env }, function(res)
    vim.schedule(function()
      local out = res.stdout or ""
      local err = res.stderr or ""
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
    return cb(nil, "cannot run " .. cfg.cli .. ": " .. tostring(proc), 1)
  end
end

return M
