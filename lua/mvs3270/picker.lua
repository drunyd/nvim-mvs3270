-- Pickers for choosing what to act on.
--
-- `M.pick` is the two-level one used by export/forget/delete and by "add from MVS": the first
-- level is the dataset list alone - one LISTC, no per-dataset LISTDS - so it opens fast even
-- on a big library. `l` drills into a PDS (members are fetched only then), `h` goes back with
-- the selection intact, and everything can be selected without ever drilling in.
--
-- `M.multi` is the flat checkbox list (files, sync targets).
local M = {}

-- ------------------------------------------------------------------ flat list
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

  local children = {}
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
    if closed then return end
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

-- ------------------------------------------------------------------ two levels
-- State per dataset while the picker is open:
--   want[ds] = true        the whole dataset (resolved on the host at run time)
--   want[ds] = "some"      drilled in, a subset is picked (rejected[ds][member] = true)
--   want[ds] = false/nil   not selected
local function new_state()
  return { level = 1, ds = nil, filter = "", want = {}, rejected = {}, members = {}, sel = 1,
           jump = false }
end

--- ids/exclude for the CLI, from the picker state.
local function result_of(st, order)
  local ids, exclude = {}, {}
  for _, name in ipairs(order) do
    local want = st.want[name]
    if want == true then
      table.insert(ids, name)
    elseif want == "some" then
      table.insert(ids, name)
      local rej = st.rejected[name] or {}
      for _, m in ipairs(st.members[name] or {}) do
        if rej[m] then table.insert(exclude, name .. "/" .. m) end
      end
    end
  end
  return { ids = ids, exclude = table.concat(exclude, ",") }
end

--- Two-level picker.
--- opts.title         window title
--- opts.datasets(cb)  cb(rows, err) with rows = { {name=, kind=, recfm=, note=, skipped=} }
--- opts.members(ds, cb) cb(names, err) - called only when the user presses `l`
--- opts.member_note(ds, m) -> string or nil, shown next to a member
--- on_done(result) with result = { ids = {...}, exclude = "A/B,C/D" }, or nil when cancelled.
function M.pick(opts, on_done)
  opts = opts or {}
  local st = new_state()
  local order = {}          -- dataset names, in listing order
  local info = {}           -- name -> row
  local buf, win
  local rebind              -- set below: re-applies the keys after every redraw

  local function filtered(list)
    local f = st.filter
    if f == "" then return list end
    local out = {}
    local pat = f:lower()
    for _, v in ipairs(list) do
      if v:lower():find(pat, 1, true) then table.insert(out, v) end
    end
    return out
  end

  local function visible()
    if st.level == 1 then return filtered(order) end
    return filtered(st.members[st.ds] or {})
  end

  local function mark_of(name, kids)
    local want = st.want[name]
    if want == true then return "*" end
    if want == "some" then return "-" end
    return " "
  end

  local function render()
    if not (buf and vim.api.nvim_buf_is_valid(buf)) then return end
    local lines = {}
    if st.level == 1 then
      for _, name in ipairs(visible()) do
        local r = info[name] or {}
        local note = r.note or ""
        if note == "" and r.recfm then note = ("%s %s"):format(r.kind or "", r.recfm) end
        if note == "" and r.kind and r.kind ~= "NONVSAM" then note = r.kind end
        if st.want[name] == "some" then
          local rej, n = st.rejected[name] or {}, #(st.members[name] or {})
          local kept = n
          for _ in pairs(rej) do kept = kept - 1 end
          note = note .. ("   %d of %d"):format(kept, n)
        end
        table.insert(lines, (" %s  %-32s %s"):format(mark_of(name), name, note))
      end
      if #lines == 0 then table.insert(lines, "  (nothing matches)") end
    else
      local rej = st.rejected[st.ds] or {}
      lines[1] = (" %s — %d member(s)"):format(st.ds, #(st.members[st.ds] or {}))
      for _, m in ipairs(visible()) do
        table.insert(lines, (" %s  %-32s %s"):format(rej[m] and " " or "*", m,
          (opts.member_note and opts.member_note(st.ds, m)) or ""))
      end
      if #lines == 1 then table.insert(lines, "  (no members)") end
    end
    local title
    if st.level == 1 then
      local n = 0
      for _, v in pairs(st.want) do if v == true then n = n + 1 elseif v == "some" then n = n + 1 end end
      local keys = "space, l members, a all, x none, / filter, <CR> ok, q cancel"
      if opts.on_backup then keys = "space, l members, a all, x none, B backup, / filter, <CR> ok, q cancel" end
      title = (" %s — %d dataset(s), %d selected%s  (%s) ")
        :format(opts.title or "select", #order, n, st.filter ~= "" and (" filter=" .. st.filter) or "", keys)
    else
      title = (" %s — %s  (space, a all, x none, h back, / filter, <CR> ok, q cancel) ")
        :format(opts.title or "select", st.ds)
    end
    -- Resizing a float goes through set_config, which recreates the window. Done inline it
    -- swallows any keys still in the typeahead ("<Space><Space>" lost the second one), so it is
    -- deferred: the keys are handled first, the window resizes right after.
    local width = math.min(math.max(#lines[1] or 40, 60), vim.o.columns - 4)
    local height = math.min(#lines, 20)
    vim.schedule(function()
      if not (win and vim.api.nvim_win_is_valid(win)) then return end
      pcall(vim.api.nvim_win_set_config, win, { relative = "editor",
        width = width, height = height, row = 3,
        col = math.floor((vim.o.columns - width) / 2),
        style = "minimal", border = "rounded", title = title })
    end)
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    -- Stay on the row the user is on: re-rendering used to put the cursor back on line 1, so
    -- toggling a row looked like "nothing happened, the list jumped to the top".
    local base = 0
    if st.jump then
      st.jump = false
      base = (st.level == 2) and 2 or 1          -- level 2 line 1 is the "N members" header
    else
      local cur = (win and vim.api.nvim_win_is_valid(win))
        and vim.api.nvim_win_get_cursor(win)[1] or 1
      base = cur
    end
    local idx = math.max(1, math.min(base, #lines))
    pcall(vim.api.nvim_win_set_cursor, win, { idx, 0 })
  end

  local function current()
    local i = vim.api.nvim_win_get_cursor(win)[1]
    if st.level == 2 then i = i - 1 end
    return visible()[i], i
  end

  local closed = false
  local function close(result)
    if closed then return end
    closed = true
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if buf and vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    if on_done then on_done(result) end
  end

  local function toggle()
    local name = current()
    if not name then return end
    if st.level == 1 then
      -- not `(x == true) and false or true`: in Lua `false or true` is true, so un-picking
      -- would never happen (the mark stayed `*` forever)
      if st.want[name] == true then st.want[name] = false else st.want[name] = true end
      if st.want[name] == true then st.rejected[name] = nil end
    else
      local m = name
      st.rejected[st.ds] = st.rejected[st.ds] or {}
      if st.rejected[st.ds][m] then st.rejected[st.ds][m] = nil else st.rejected[st.ds][m] = true end
      -- the dataset becomes "some" as soon as it has been drilled into
      local n, kept = #(st.members[st.ds] or {}), 0
      for _, x in ipairs(st.members[st.ds] or {}) do
        if not st.rejected[st.ds][x] then kept = kept + 1 end
      end
      if kept == n then st.want[st.ds] = true
      elseif kept == 0 then st.want[st.ds] = false
      else st.want[st.ds] = "some" end
    end
    render()
  end

  local function drill()
    local name = current()
    if not name then return end
    if st.members[name] then
      st.level, st.ds, st.sel, st.jump = 2, name, 1, true
      st.filter = ""
      return render()
    end
    opts.members(name, function(names, err)
      if not names then
        vim.notify(("members of %s: %s"):format(name, err or "?"), vim.log.levels.ERROR)
        return
      end
      if #names == 0 then
        -- a sequential dataset: nothing to drill into
        vim.notify(("%s has no members"):format(name), vim.log.levels.INFO)
        st.members[name] = names
        return render()
      end
      st.members[name] = names
      st.rejected[name] = {}
      if st.want[name] == false or st.want[name] == nil then st.want[name] = false end
      st.level, st.ds, st.sel, st.jump = 2, name, 1, true
      st.filter = ""
      render()
    end)
  end

  local function set_all(value)
    if st.level == 1 then
      for _, name in ipairs(visible()) do
        st.want[name] = value and true or false
        st.rejected[name] = nil
      end
    else
      st.rejected[st.ds] = {}
      if not value then
        for _, m in ipairs(st.members[st.ds] or {}) do st.rejected[st.ds][m] = true end
      end
      st.want[st.ds] = value and true or false
    end
    render()
  end

  local function back()
    if st.level ~= 2 then return end
    st.level, st.ds, st.sel, st.jump = 1, nil, 1, true
    st.filter = ""
    render()
  end

  local function ask_filter()
    vim.ui.input({ prompt = "filter: ", default = st.filter }, function(input)
      if input == nil then return end
      st.filter = input
      st.sel, st.jump = 1, true
      render()
    end)
  end

  buf = vim.api.nvim_create_buf(false, true)
  local width, height = 80, 20
  win = vim.api.nvim_open_win(buf, true, {
    relative = "editor", width = math.min(width, vim.o.columns - 4), height = height,
    row = 3, col = math.floor((vim.o.columns - math.min(width, vim.o.columns - 4)) / 2),
    style = "minimal", border = "rounded", title = " " .. (opts.title or "select") .. " ",
    footer = " * picked (whole dataset)   - some members   space: not picked   t: toggle ",
  })
  vim.bo[buf].filetype = "mvsselect"
  vim.bo[buf].modifiable = false

  --- (Re)apply the keys.  Called from render() as well: a plugin that maps <Space> (a leader
  --- key, which-key, ...) after us would otherwise silently take the toggle away.
  local function bind()
    local keymap = function(lhs, fn)
      vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
    end
    keymap("<Space>", toggle)
    keymap("t", toggle)                  -- works even when <Space> is somebody's leader
    keymap("a", function() set_all(true) end)
    keymap("x", function() set_all(false) end)
    keymap("l", drill)
    keymap("h", back)
    keymap("/", ask_filter)
  if opts.on_backup then
    keymap("B", function()
      local picked = {}
      for _, name in ipairs(order) do
        if st.want[name] == true or st.want[name] == "some" then table.insert(picked, name) end
      end
      if #picked == 0 then
        return vim.notify("nothing picked - <Space> picks datasets", vim.log.levels.WARN)
      end
      close(nil)                       -- the backup panel takes over from here
      opts.on_backup(picked)
    end)
  end
    keymap("<CR>", function() close(result_of(st, order)) end)
    keymap("q", function() close(nil) end)
    keymap("<Esc>", function() close(nil) end)
  end
  bind()
  rebind = bind
  vim.api.nvim_create_autocmd("BufWipeout", { buffer = buf, once = true, callback = function() close(nil) end })

  opts.datasets(function(rows, err)
    if not rows then
      close(nil)
      return vim.notify(("listing failed: %s"):format(err or "?"), vim.log.levels.ERROR)
    end
    for _, r in ipairs(rows) do
      table.insert(order, r.name)
      info[r.name] = r
      st.want[r.name] = not r.skipped
    end
    render()
  end)
end

return M
