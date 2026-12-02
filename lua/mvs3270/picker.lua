-- Multi-select list for picking datasets/members/files before a bulk operation.
--
-- A floating window with checkboxes (everything selected by default). Rows can be
-- grouped: toggling a dataset toggles its members, and a dataset shows a partial mark
-- when only some members are selected.
local M = {}

local function set_buf_lines(buf, rows, cursor)
  local lines = {}
  for i, r in ipairs(rows) do
    local mark = r.checked and "[x]" or "[ ]"
    if r.partial then mark = "[-]" end
    local indent = string.rep("  ", r.depth or 0)
    lines[i] = string.format("%s%s %s%s", indent, mark, r.label or r.id,
      r.note and ("  " .. r.note) or "")
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  if cursor and cursor > 0 and cursor <= #lines then
    pcall(vim.api.nvim_win_set_cursor, 0, { cursor, 0 })
  end
end

--- Multi-select.  rows: { {id=, label=, note=, depth=, checked=, group=}, ... }
--- `group` is the id of the parent row (a dataset), so parents and children follow
--- each other.  on_done(ids) with ids = nil when cancelled.
function M.multi(rows, opts, on_done)
  opts = opts or {}
  if #rows == 0 then
    return on_done and on_done({})
  end

  local children = {}   -- parent id -> list of child rows
  for _, r in ipairs(rows) do
    r.checked = r.checked ~= false
    if r.group then
      children[r.group] = children[r.group] or {}
      table.insert(children[r.group], r)
    end
  end

  local function refresh_parents()
    for _, r in ipairs(rows) do
      local kids = children[r.id]
      if kids then
        local n_on, n = 0, 0
        for _, k in ipairs(kids) do
          n = n + 1
          if k.checked then n_on = n_on + 1 end
        end
        r.partial = (n_on > 0 and n_on < n)
        r.checked = (n == n_on and n > 0) or (n == 0 and r.checked)
      end
    end
  end
  refresh_parents()

  local buf = vim.api.nvim_create_buf(false, true)
  local width = 60
  local height = math.min(#rows + 2, 20)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = math.min(math.max(width, 40), vim.o.columns - 4),
    height = height,
    row = math.floor((vim.o.lines - height) / 2),
    col = math.floor((vim.o.columns - math.min(width, vim.o.columns - 4)) / 2),
    style = "minimal",
    border = "rounded",
    title = " " .. (opts.title or "select") .. "  (space toggle, a all, n none, i invert, <CR> ok, q cancel) ",
    footer = opts.footer,
  })
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "mvsselect"
  set_buf_lines(buf, rows, 1)

  local closed = false
  local function close(ids)
    if closed then return end        -- deleting the buffer re-enters here via BufWipeout
    closed = true
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    if on_done then on_done(ids) end
  end

  local function toggle(row)
    if not row then return end
    local new = not row.checked
    row.checked = new
    row.partial = false
    for _, k in ipairs(children[row.id] or {}) do k.checked = new; k.partial = false end
    refresh_parents()
  end

  local function set_all(value)
    for _, r in ipairs(rows) do r.checked = value; r.partial = false end
  end

  local keymap = function(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
  end
  keymap("<Space>", function()
    local i = vim.api.nvim_win_get_cursor(0)[1]
    toggle(rows[i]); set_buf_lines(buf, rows, i)
  end)
  keymap("<Tab>", function() vim.api.nvim_win_set_cursor(0, { math.min(#rows, vim.api.nvim_win_get_cursor(0)[1] + 1), 0 }) end)
  keymap("<S-Tab>", function() vim.api.nvim_win_set_cursor(0, { math.max(1, vim.api.nvim_win_get_cursor(0)[1] - 1), 0 }) end)
  keymap("a", function() set_all(true); set_buf_lines(buf, rows) end)
  keymap("n", function() set_all(false); set_buf_lines(buf, rows) end)
  keymap("i", function()
    for _, r in ipairs(rows) do r.checked = not r.checked; r.partial = false end
    set_buf_lines(buf, rows)
  end)
  keymap("<CR>", function()
    refresh_parents()
    local ids = {}
    for _, r in ipairs(rows) do
      if r.checked and not children[r.id] then table.insert(ids, r.id) end
      if r.checked and children[r.id] and #children[r.id] == 0 then table.insert(ids, r.id) end
    end
    close(ids)
  end)
  keymap("q", function() close(nil) end)
  keymap("<Esc>", function() close(nil) end)

  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function() close(nil) end,
  })
end

return M
