-- Remote-member buffers: one plain buffer per member, tagged with b:mvs.
local M = {}

-- filetype from the member suffix, else from the dataset's last qualifier
-- (HERC01.TEST.COBOL(MEM) -> cobol, HERC01.PRACTICE.JCL(HELLO) -> jcl).
local ft_by_suffix = {
  jcl = "jcl", cntl = "jcl", cbl = "cobol", cob = "cobol", cpy = "cobol",
  asm = "asm", pli = "pl1", pl1 = "pl1", csd = "jcl", rex = "rexx", rexx = "rexx",
  cobol = "cobol", fort = "fortran", pascal = "pascal", pas = "pascal",
}

function M.filetype_for(spec)
  local member = spec:match("%((.-)%)") or ""
  local ds = spec:match("^([^(]+)") or spec
  local suffix = member:match("%.(%a+)$") or ds:match("%.([%a]+)$")
  if suffix then
    local ft = ft_by_suffix[suffix:lower()]
    if ft then return ft end
  end
  return "jcl"
end

--- Open a member.  `handler(buf, force)` is installed for :write and :MvsWrite.
function M.open(spec, lines, sha, handler)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  pcall(vim.api.nvim_buf_set_name, buf, "mvs://" .. spec)
  local ft = M.filetype_for(spec)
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
