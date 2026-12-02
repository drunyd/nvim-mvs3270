-- Remote-member buffers: one plain buffer per member, tagged with b:mvs.
local M = {}

-- Filetype guessing. Dataset qualifiers and member names rarely carry a real
-- extension, so the rules are: explicit map (config `filetypes`), then the dataset's last
-- qualifier, then a cheap content sniff. `filetype` from your own plugin (a JCL syntax
-- file triggered by ft=jcl, say) then just works.
local ft_by_suffix = {
  jcl = "jcl", cntl = "jcl", csd = "jcl", job = "jcl",
  cbl = "cobol", cob = "cobol", cpy = "cobol", cobol = "cobol",
  asm = "asm", assemb = "asm", hlasm = "asm",
  pli = "pl1", pl1 = "pl1",
  rex = "rexx", rexx = "rexx", exec = "rexx",
  fort = "fortran", fortran = "fortran", pas = "pascal", pascal = "pascal",
}

M.ft_by_suffix = ft_by_suffix

-- the user's `filetypes` map, installed by sync_cli() so mvs:// buffers obey it too
local user_map = nil
function M.set_extra(extra)
  user_map = extra
end

--- Cheap content sniff for the cases the name cannot answer.
--- Returns "jcl", "rexx", "asm" or nil (leave whatever Neovim detected).
function M.sniff(lines)
  for i = 1, math.min(#(lines or {}), 30) do
    local l = lines[i]
    -- JCL: "//NAME JOB ...", "//STEP EXEC PGM=...", "//DDNAME DD ...", "//*" comments
    if l:match("^//%*") then return "jcl" end
    if l:match("^//[%w$#@]+%s+JOB[%s,]") or l:match("^//[%w$#@]*%s+JOB%s*$") then return "jcl" end
    if l:match("^//[%w$#@]+%s+EXEC%s") or l:match("^//[%w$#@]+%s+DD%s") then return "jcl" end
    if l:match("^//[%w$#@]+%s+PROC%s") or l:match("^//[%w$#@]+%s+PEND%s*$") then return "jcl" end
    if l:match("^/%*%s*REXX") or l:match("^/%*%s*rexx") then return "rexx" end
    if l:match("^%s*[%w_]+%s+CSECT") or l:match("^%s*USING%s+%w+,%w+") then return "asm" end
    if not l:match("^%s*$") then break end   -- first non-blank line decides
  end
  return nil
end

--- @param ds_or_spec string  "HERC01.PRACTICE.JCL" or "...JCL(MEMBER)"
--- @param extra table|nil    user map: { JCL = "jcl", MYPROC = "jcl" }
function M.filetype_for(ds_or_spec, extra)
  local member = ds_or_spec:match("%((.-)%)") or ""
  local ds = ds_or_spec:match("^([^(]+)") or ds_or_spec
  local suffix = (member ~= "" and member:match("%.(%a+)$")) or ds:match("%.([%w]+)$")
  local key = suffix and suffix:lower() or nil
  if not key then return nil end
  if extra and extra[key] then return extra[key] end            -- user map wins
  return ft_by_suffix[key]
end

--- @param path string   a real file inside the mirror
function M.filetype_for_path(path, lines, extra)
  local root = vim.fs.normalize(vim.fn.fnamemodify(path, ":p"))
  local base = vim.fs.basename(root)
  local dir = vim.fs.dirname(root)
  local parent = vim.fs.basename(dir)
  -- a PDS member lives in <mirror>/<DATASET>/<MEMBER>; a sequential dataset is a file
  local ds = (parent:match("%.") and parent:match("^[%w$#@%.]+$")) and parent or base
  local ft = M.filetype_for(ds, extra)
  if ft then
    -- a member may still carry its own hint (MEMBER.CBL)
    local own = base:match("%.(%a+)$")
    if own and extra and extra[own:lower()] then return extra[own:lower()] end
    if own and ft_by_suffix[own:lower()] then return ft_by_suffix[own:lower()] end
    return ft
  end
  return M.sniff(lines or vim.api.nvim_buf_get_lines(0, 0, 30, false))
end

--- Open a member.  `handler(buf, force)` is installed for :write and :MvsWrite.
function M.open(spec, lines, sha, handler)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  pcall(vim.api.nvim_buf_set_name, buf, "mvs://" .. spec)
  local ft = M.filetype_for(spec, user_map) or M.sniff(lines) or "jcl"
  vim.api.nvim_buf_set_option(buf, "filetype", ft)
  vim.api.nvim_buf_set_option(buf, "modified", false)
  vim.api.nvim_buf_set_option(buf, "buftype", "acwrite")

  vim.b[buf].mvs = {
    spec = spec,
    ds = spec:match("^([^(]+)"),
    member = spec:match("%((.-)%)"),
    sha = sha,
    downloaded_at = os.time(),
    error = nil,
  }

  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function() handler(buf, false) end,
  })

  if ft == "jcl" then
    vim.api.nvim_buf_call(buf, function()
      vim.opt_local.colorcolumn = { 72 }
      vim.opt_local.textwidth = 72
      vim.opt_local.tabstop = 2
      vim.opt_local.shiftwidth = 2
    end)
  end

  vim.api.nvim_set_current_buf(buf)
  return buf
end

function M.info(buf)
  return vim.b[buf or 0].mvs
end

--- vim.b[...] hands back a copy, so mutations to the table have to be written back.
function M.update(buf, info)
  vim.b[buf or 0].mvs = info
  return info
end

function M.spec_of(buf)
  local info = M.info(buf)
  return info and info.spec or nil
end

return M
