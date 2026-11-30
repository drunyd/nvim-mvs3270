-- Per-folder project configuration: walk up from cwd looking for `.mvs3270`
-- (simple key = value text, # comments). See README for the keys.
local M = {}

M.FILENAMES = { ".mvs3270", ".mvs3270rc" }

local function parse(path)
  local out, order = {}, {}
  local fh = io.open(path, "r")
  if not fh then return nil end
  for line in fh:lines() do
    line = line:gsub("#.*$", "")
    local k, v = line:match("^%s*([%w_%-]+)%s*=%s*(.-)%s*$")
    if k then
      v = v:gsub('^"(.*)"$', "%1"):gsub("^'(.*)'$", "%1")
      k = k:lower()
      if out[k] == nil then table.insert(order, k) end
      out[k] = v
    end
  end
  fh:close()
  out._order = order
  return out
end

--- Find the nearest project file walking up from `start`.
function M.find(start)
  start = vim.fn.fnamemodify(start or vim.fn.getcwd(), ":p")
  if start == "" then return nil end
  local dir = start
  while true do
    for _, name in ipairs(M.FILENAMES) do
      local candidate = (dir:gsub("/$", "")) .. "/" .. name
      if vim.fn.filereadable(candidate) == 1 then
        return candidate
      end
    end
    local parent = vim.fn.fnamemodify(dir:gsub("/$", ""), ":h")
    if parent == dir or parent == "" or parent == "/" then break end
    dir = parent
  end
  return nil
end

--- Read a project file. Returns (values, path) or (nil, nil).
function M.load(start)
  local path = M.find(start)
  if not path then return nil, nil end
  local values = parse(path)
  if not values then return nil, path end
  return values, path
end

--- Resolve a password from the project file: pass -> pass_env -> pass_cmd.
function M.resolve_pass(values)
  if not values then return nil end
  if values.pass and values.pass ~= "" then return values.pass end
  if values.pass_env and values.pass_env ~= "" then
    local v = vim.env[values.pass_env]
    if v and v ~= "" then return v end
  end
  if values.pass_cmd and values.pass_cmd ~= "" then
    local out = vim.fn.systemlist(values.pass_cmd)
    if vim.v.shell_error == 0 and out and out[1] then
      return (out[1]:gsub("%s+$", ""))
    end
  end
  return nil
end

return M
