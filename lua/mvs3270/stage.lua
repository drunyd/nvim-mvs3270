-- :MvsStage - the panel over `mvs stage`.
--
-- It opens from the folder alone (no session, instant): `mvs stage` reads the mirror and the
-- manifest and nothing else. `r` adds what only the host knows (does the dataset exist, which
-- DCB) by running `mvs stage --check`.
--
-- The panel is a *view* with a screen-only selection: <Space> changes what you want, nothing is
-- written until <CR>, which saves the intent to `.mvs-hold` and runs `mvs stage --go` for what is
-- marked.
local M = {}

local mvs = nil   -- require("mvs3270"), set in open()

local function mirror_root()
  return mvs.mirror_dir()
end

local function read_lines(path)
  if vim.fn.filereadable(path) ~= 1 then return {} end
  local out = {}
  for _, l in ipairs(vim.fn.readfile(path)) do
    l = vim.trim((l:gsub("#.*$", "")))
    if l ~= "" then table.insert(out, l) end
  end
  return out
end

local function write_lines(path, lines)
  if #lines == 0 then
    pcall(vim.fn.delete, path)
    return
  end
  vim.fn.writefile(lines, path)
end

local function hold_path() return mirror_root() .. "/.mvs-hold" end
local function map_path() return mirror_root() .. "/.mvs-map" end

-- the CLI's --select ids are "DS" or "DS/MEMBER"; rows carry the target as "DS(MEMBER)"
local function row_ds(row) return row.target:match("^([^(]+)") or "" end
local function row_member(row) return row.target:match("%((.-)%)") or "" end
local function row_select_id(row)
  local ds, mem = row_ds(row), row_member(row)
  if ds == "" then return "" end
  if mem == "" then return ds end
  return ds .. "/" .. mem
end

local BLOCKED = { unmapped = true, collision = true, binary = true }

local function is_blocked(row) return BLOCKED[row.state] == true end

-- what the row is, in words
local function row_reason(row)
  local st = row.state
  if st == "upload" then return "upload" end
  if st == "modified" then return "modified" end
  if st == "held" then return "held" end
  if st == "ignored" then return "forgotten" end
  if st == "synced" then return "synced" end
  if st == "unmapped" then
    local s = "no target - press m"
    if row.suggest and row.suggest ~= "" then s = s .. (" (suggested: %s)"):format(row.suggest) end
    return s
  end
  if st == "collision" then return ("two files want %s"):format(row.target) end
  if st == "binary" then return "binary content" end
  return st or "?"
end

-- "exists" / "create" / unknown (never checked)
local function host_text(row)
  local d = row.dataset
  if d == nil or d == "" or d == "-" then return "host?" end
  if d == "create" then return "create" end
  return "exists"
end

-- ------------------------------------------------------------------ groups
-- rows arrive already grouped by dataset (the CLI walks the folder); group them explicitly so
-- collapsing and header toggling are simple
local function build_groups(st)
  local groups, order = {}, {}
  for _, r in ipairs(st.rows) do
    local key = row_ds(r)
    if key == "" then key = "(no target)" end
    if not groups[key] then
      groups[key] = { name = key, rows = {}, kind = r.kind, dcb = r.dcb, dataset = r.dataset }
      table.insert(order, key)
    end
    table.insert(groups[key].rows, r)
    if r.kind == "PO" then groups[key].kind = "PO" end
    if (r.dataset or "") ~= "" and (r.dataset or "") ~= "-" then groups[key].dataset = r.dataset end
  end
  st.groups, st.group_order = groups, order
end

-- ------------------------------------------------------------------ display items
-- one entry per visible line: {kind="group"|"row", ...}
local function display_items(st)
  local items = {}
  local f = st.filter
  local function match(text)
    if f == "" then return true end
    return text:lower():find(f:lower(), 1, true) ~= nil
  end
  for _, key in ipairs(st.group_order) do
    local g = st.groups[key]
    local shown = {}
    for _, r in ipairs(g.rows) do
      if match(r.path) or match(r.target) or match(row_reason(r)) then table.insert(shown, r) end
    end
    if #shown > 0 or match(key) then
      table.insert(items, { kind = "group", name = key, group = g, shown = shown })
      if not st.collapsed[key] then
        for _, r in ipairs(shown) do table.insert(items, { kind = "row", row = r, group = g }) end
      end
    end
  end
  return items
end

local function group_mark(g)
  local n, on, blocked = 0, 0, 0
  for _, r in ipairs(g.rows) do
    if is_blocked(r) then blocked = blocked + 1 else
      n = n + 1
      if r.want then on = on + 1 end
    end
  end
  if n == 0 then return "!" end
  if on == 0 then return " " end
  if on == n then return "*" end
  return "-"
end

local function group_dcb_text(g)
  local dcb = g.dcb or ""
  if dcb == "" then return "" end
  -- the DCB string is "FB 80 3120 DIR 10 TRACKS(5,5)"; the panel only needs the first bit
  local head = dcb:match("^(%S+ %S+ %S+)") or dcb
  return head
end

-- ------------------------------------------------------------------ rendering
local function render(st)
  if not (st.buf and vim.api.nvim_buf_is_valid(st.buf)) then return end
  local items = display_items(st)
  st.items = items

  local n_up, n_held, n_synced, n_blocked, n_create = 0, 0, 0, 0, 0
  local created = {}
  for _, r in ipairs(st.rows) do
    if is_blocked(r) then
      n_blocked = n_blocked + 1
    elseif r.want then
      n_up = n_up + 1
      local ds = row_ds(r)
      if host_text(r) == "create" and ds ~= "" and not created[ds] then
        created[ds] = true
        n_create = n_create + 1
      end
    else
      if r.state == "synced" then n_synced = n_synced + 1 else n_held = n_held + 1 end
    end
  end

  local host_line
  if st.checked_host then
    host_line = ("host checked %s"):format(os.date("%H:%M"))
  else
    host_line = "host not checked (r)"
  end
  local header = (" MVS stage — %s     %d to upload%s · %d held · %d synced · %d needs you · %s")
    :format(st.root or mirror_root(), n_up,
      n_create > 0 and (" (%d create)"):format(n_create) or "",
      n_held, n_synced, n_blocked, host_line)
  local hint = " <Space> pick   <CR> upload the picked   r check host   m map   D dcb   u undo   a add   z fold   / filter   q close"

  local lines = { header, hint, "" }
  for _, it in ipairs(items) do
    if it.kind == "group" then
      local g = it.group
      local fold = st.collapsed[it.name] and "▸" or "▾"
      local nds = 0
      for _, r in ipairs(g.rows) do if not is_blocked(r) then nds = nds + 1 end end
      table.insert(lines, ("%s %s %-32s %-3s %-18s %s"):format(
        group_mark(g), fold, it.name, g.kind or "", group_dcb_text(g),
        ("%d file(s), %s"):format(#g.rows, host_text({ dataset = g.dataset }))))
    else
      local r = it.row
      local mark = is_blocked(r) and "!" or (r.want and "*" or " ")
      table.insert(lines, ("  %s   %-32s %-32s %s"):format(
        mark, r.path, r.target ~= "" and r.target or "-", row_reason(r)))
    end
  end
  if #items == 0 then
    table.insert(lines, ("  (nothing in %s -- create a folder named like the dataset and drop files in)")
      :format(mirror_root()))
  end

  vim.bo[st.buf].modifiable = true
  pcall(vim.api.nvim_buf_set_lines, st.buf, 0, -1, false, lines)
  vim.bo[st.buf].modifiable = false
  if st.cursor and st.cursor > 0 then
    pcall(vim.api.nvim_win_set_cursor, st.win, { math.min(st.cursor + 3, #lines), 0 })
  end
end

local function current_item(st)
  if not (st.win and vim.api.nvim_win_is_valid(st.win)) then return nil end
  local line = vim.api.nvim_win_get_cursor(st.win)[1]
  local idx = line - 3
  if idx < 1 then return nil, nil end
  return (st.items or {})[idx], idx
end

-- ------------------------------------------------------------------ actions
local function toggle(st)
  local it, idx = current_item(st)
  if not it then return end
  st.cursor = idx
  if it.kind == "group" then
    local g = it.group
    local any_off = false
    for _, r in ipairs(g.rows) do
      if not is_blocked(r) and not r.want then any_off = true end
    end
    for _, r in ipairs(g.rows) do
      if not is_blocked(r) then r.want = any_off end
    end
  else
    local r = it.row
    if is_blocked(r) then
      mvs.notify(row_reason(r), vim.log.levels.WARN)
    else
      r.want = not r.want
    end
  end
  render(st)
end

local function fold(st)
  local it, idx = current_item(st)
  if not it then return end
  st.cursor = idx
  local key = it.kind == "group" and it.name or row_ds(it.row)
  if key == "" then key = "(no target)" end
  st.collapsed[key] = not st.collapsed[key]
  render(st)
end

local function map_row(st)
  local it, idx = current_item(st)
  if not it then return end
  st.cursor = idx
  local row = it.kind == "row" and it.row or it.group.rows[1]
  local group_ds = it.kind == "group" and it.name or row_ds(row)
  local default = row.target
  if default == "" or default == row.path then
    default = row.suggest or ""
  end
  vim.ui.input({ prompt = "target (DS or DS(MEMBER)): ", default = default }, function(input)
    if not input or input == "" then return end
    input = vim.trim(input):upper()
    if not input:find("(", 1, true) then
      local member = row_member(row)
      if member == "" then
        member = (row.path:match("([^/]+)$") or ""):upper():gsub("%..*$", "")
      end
      input = ("%s(%s)"):format(input, member)
    end
    local lines = read_lines(map_path())
    table.insert(lines, ("%s = %s"):format(row.path, input))
    write_lines(map_path(), lines)
    M.refresh(st)
  end)
  if group_ds ~= "" then end
end

local function map_dcb(st)
  local it, idx = current_item(st)
  if not it then return end
  st.cursor = idx
  local g = it.kind == "group" and it.group or it.group
  local ds = g.name
  if ds == "(no target)" then return mvs.notify("this file has no target yet - press m first") end
  local default = g.dcb ~= "" and g.dcb or "FB 80 3120 DIR 10 TRACKS(5,5)"
  vim.ui.input({ prompt = ("DCB for %s: "):format(ds), default = default }, function(input)
    if not input or input == "" then return end
    local lines = read_lines(map_path())
    table.insert(lines, ("dcb %s = %s"):format(ds, vim.trim(input)))
    write_lines(map_path(), lines)
    M.refresh(st)
  end)
end

--- Drop the panel's own decision for this row/dataset: the last map line for it, or a hold.
local function undo(st)
  local it, idx = current_item(st)
  if not it then return end
  st.cursor = idx
  local row = it.kind == "row" and it.row or it.group.rows[1]
  local g = it.kind == "group" and it.group or it.group
  local ds = g.name
  local lines = read_lines(map_path())
  local removed = 0
  for i = #lines, 1, -1 do
    local target = lines[i]:match("^%s*%S+%s*=%s*(.+)$")
    local dcb = lines[i]:match("^%s*dcb%s+(%S+)%s*=")
    if (dcb and dcb == ds) then
      table.remove(lines, i); removed = removed + 1
    elseif target then
      local path = lines[i]:match("^%s*(.-)%s*=")
      if path == row.path or (it.kind == "group" and path and path:sub(1, #row.path - #(row.path:match("([^/]+)$") or "")) == (row.path:match("^(.*)/") or "")) then
        table.remove(lines, i); removed = removed + 1
      end
    end
    if removed >= 1 then break end
  end
  if removed > 0 then
    write_lines(map_path(), lines)
    mvs.notify("removed a mapping")
    return M.refresh(st)
  end
  -- nothing mapped: drop a hold instead
  local holds = read_lines(hold_path())
  local before = #holds
  local out = {}
  local prefix = row.path:match("^(.*)/") or ""
  for _, h in ipairs(holds) do
    local hit = (h == row.path) or (h == ds) or (it.kind == "group" and prefix ~= "" and h:sub(1, #prefix + 1) == prefix .. "/")
    if not hit then table.insert(out, h) end
  end
  if #out ~= before then
    write_lines(hold_path(), out)
    mvs.notify("removed a hold")
    return M.refresh(st)
  end
  mvs.notify("nothing to undo for this row")
end

local function add_from_mvs(st)
  local m = require("mvs3270")
  local mask = m.config.mask
  vim.ui.input({ prompt = "mask: ", default = mask or (m.config.user .. ".*") }, function(input)
    if not input or input == "" then return end
    m.pick_from_host(input, { title = "download " .. input }, function(sel)
      if not sel or #sel.ids == 0 then return end
      m.with_task(("export %s (%d)"):format(input, #sel.ids), function(done)
        m.export_run(input, sel.ids, { exclude = sel.exclude }, function(res, e2)
          if not res then
            done(("export failed: %s"):format(e2 or "?"), false)
            return m.notify(("export failed: %s"):format(e2 or "?"), vim.log.levels.ERROR)
          end
          local summary = ("downloaded %d, unchanged %d, skipped %d, failed %d"):format(
            res.got or 0, res.same or 0, res.skipped or 0, res.failed or 0)
          done(summary, (res.failed or 0) == 0)
          m.notify(summary)
          M.refresh(st)
        end)
      end)
    end)
  end)
end

--- Save the screen's intent into .mvs-hold (what is not picked is held).
local function save_holds(st)
  local holds = read_lines(hold_path())
  local keep = {}
  for _, h in ipairs(holds) do keep[h] = true end
  for _, r in ipairs(st.rows) do
    if is_blocked(r) then
      -- leave blocked rows alone: their state is not a decision of this panel
    elseif r.want then
      keep[r.path] = nil
      keep[row_ds(r)] = nil
    else
      if r.state ~= "synced" then keep[r.path] = true end
    end
  end
  local out = {}
  for _, h in ipairs(holds) do
    if keep[h] then table.insert(out, h) end
  end
  for path in pairs(keep) do
    local present = false
    for _, h in ipairs(out) do if h == path then present = true end end
    if not present then table.insert(out, path) end
  end
  table.sort(out)
  local before = read_lines(hold_path())
  if table.concat(before, "\n") ~= table.concat(out, "\n") then
    write_lines(hold_path(), out)
  end
end

--- The ids to hand to `mvs stage --go`: whole datasets where every row is picked.
local function selection(st)
  local ids = {}
  for _, key in ipairs(st.group_order) do
    local g = st.groups[key]
    local want_all, want_some, n_all = true, 0, 0
    for _, r in ipairs(g.rows) do
      if not is_blocked(r) then
        n_all = n_all + 1
        if r.want then want_some = want_some + 1 else want_all = false end
      end
    end
    if n_all == 0 then
      -- nothing uploadable in this group
    elseif want_all and key ~= "(no target)" then
      table.insert(ids, key)
    elseif want_some > 0 then
      for _, r in ipairs(g.rows) do
        if r.want and not is_blocked(r) then table.insert(ids, row_select_id(r)) end
      end
    end
  end
  return ids
end

local function do_upload(st)
  local ids = selection(st)
  if #ids == 0 then
    return mvs.notify("nothing to upload - <Space> picks rows")
  end
  local n_create = 0
  local seen = {}
  for _, r in ipairs(st.rows) do
    if r.want and not is_blocked(r) and host_text(r) == "create" then
      local ds = row_ds(r)
      if ds ~= "" and not seen[ds] then seen[ds] = true; n_create = n_create + 1 end
    end
  end
  local msg = ("upload %d item(s)"):format(#ids)
  if n_create > 0 then msg = msg .. (", create %d dataset(s)"):format(n_create) end
  msg = msg .. "?"
  if vim.fn.confirm(msg, "&Yes\n&No", 1) ~= 1 then return end

  local m = require("mvs3270")
  m.with_task(("stage --go %d item(s)"):format(#ids), function(done)
    save_holds(st)
    m.stage_go(ids, {}, function(res, err, code)
      if not res then
        if code == 130 then
          done("cancelled", false)
          return mvs.notify("upload cancelled", vim.log.levels.WARN)
        end
        done(("upload failed: %s"):format(err or code), false)
        return mvs.notify(("upload failed: %s"):format(err or code), vim.log.levels.ERROR)
      end
      local summary = ("uploaded %d, failed %d, datasets created %d")
        :format(res.uploaded or 0, res.failed or 0, res.created or 0)
      done(summary, (res.failed or 0) == 0)
      mvs.notify(summary, (res.failed or 0) > 0 and vim.log.levels.WARN or vim.log.levels.INFO)
      M.refresh(st)
    end)
  end)
end

-- ------------------------------------------------------------------ refresh
function M.refresh(st, opts)
  opts = opts or {}
  local m = require("mvs3270")
  m.stage({ check = opts.check }, function(res, err, code)
    if not res then
      mvs.notify(("cannot read the plan: %s"):format(err or code), vim.log.levels.ERROR)
      return
    end
    st.rows = {}
    for _, r in ipairs(res.rows or {}) do
      r.path = r["local"]          -- avoid the keyword
      r.want = (r.state == "upload" or r.state == "modified")
      table.insert(st.rows, r)
    end
    st.root = res.root
    if opts.check then st.checked_host = true end
    build_groups(st)
    render(st)
  end)
end

function M.open()
  mvs = require("mvs3270")
  local st = { rows = {}, root = nil, cursor = 0, collapsed = {}, filter = "", checked_host = false }

  local buf = vim.api.nvim_create_buf(false, true)
  st.buf = buf
  vim.bo[buf].filetype = "mvsstage"
  vim.bo[buf].modifiable = false

  vim.cmd("split")
  st.win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(st.win, buf)
  vim.api.nvim_win_set_height(st.win, math.max(8, math.min(24, vim.o.lines - 6)))

  local function key(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
  end
  key("<Space>", function() toggle(st) end)
  key("<CR>", function() do_upload(st) end)
  key("r", function() M.refresh(st, { check = true }) end)
  key("m", function() map_row(st) end)
  key("D", function() map_dcb(st) end)
  key("u", function() undo(st) end)
  key("a", function() add_from_mvs(st) end)
  key("z", function() fold(st) end)
  key("/", function()
    vim.ui.input({ prompt = "filter: ", default = st.filter }, function(input)
      if input == nil then return end
      st.filter = input
      render(st)
    end)
  end)
  key("q", function() pcall(vim.api.nvim_win_close, st.win, true) end)
  key("<Esc>", function() pcall(vim.api.nvim_win_close, st.win, true) end)

  vim.bo[buf].modifiable = false
  M.refresh(st)
  return st
end

return M
