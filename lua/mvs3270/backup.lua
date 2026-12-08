-- :MvsBackup - host-side copies of whole datasets, and the history of them.
--
-- The data never leaves MVS: the panel submits one job (IEBCOPY for PO, IEBGENER for PS) and
-- reports what happened. Nothing is downloaded, nothing is overwritten, nothing is deleted.
--
-- The target is only a default (<ds>.<suffix>): `n` edits it for one row, `s` changes the
-- suffix for the whole run. `l` shows the backups that exist for a dataset - the ones this tool
-- recorded in the manifest plus the ones found on the host by the suffix pattern.
local M = {}

local mvs

local function header_text(st, n_pick, n_blocked)
  local host
  if st.checked then host = ("checked %s"):format(os.date("%H:%M")) else host = "not checked (r)" end
  return (" MVS backup — %s     suffix %s     %d to back up · %d blocked · host %s")
    :format(st.root or "mvs", st.suffix or "", n_pick, n_blocked, host)
end

local function marks(st)
  local items = {}
  for _, r in ipairs(st.rows) do
    table.insert(items, r)
  end
  return items
end

local function row_state(st, row)
  if row.target == "" or row.target == row.id then return "blocked", "no target - press n" end
  if #row.target > 44 then
    return "blocked", ("target name is %d chars (max 44)"):format(#row.target)
  end
  if not row.target:match("^[A-Z@#$][A-Z0-9@#$]*%.[A-Z0-9@#$.]*$") then
    return "blocked", "target is not a valid dataset name"
  end
  if row.exists then return "blocked", ("%s already exists"):format(row.target) end
  if row.want then return "picked", "" end
  return "skipped", "not picked"
end

local function last_backup(st, id)
  local best, best_at
  for _, b in ipairs(st.backups or {}) do
    if b.id == id then
      if not best_at or b.at > best_at then best, best_at = b, b.at end
    end
  end
  if not best then return "never" end
  local stamp = best.at:gsub("^%d%d%d%d%-", ""):gsub("T", " "):gsub("Z$", ""):sub(1, 11)
  if best.ok then return ("last %s"):format(best.to) end
  return ("last FAILED %s (%s)"):format(best.to, stamp)
end

local function render(st)
  if not (st.buf and vim.api.nvim_buf_is_valid(st.buf)) then return end
  local lines = {}
  local n_pick, n_blocked = 0, 0

  if st.history_for then
    local rows = st.history or {}
    lines[1] = (" MVS backup — %s  —  %d backup(s) found"):format(st.history_for, #rows)
    lines[2] = " h back   r re-check host   q close"
    lines[3] = ""
    for _, h in ipairs(rows) do
      local mark = "✓"
      if h.gone then mark = "✗" end
      local src = h.source == "host" and "(host only)" or (h.job or "")
      local when = (h.at or ""):gsub("^%d%d%d%d%-", ""):gsub("T", " "):gsub("Z$", "")
      table.insert(lines, (" %s  %-32s %-14s %-10s %s"):format(mark, h.to, when, src, h.note or ""))
    end
    if #rows == 0 then
      table.insert(lines, ("  (no backups of %s found — nothing in the manifest, nothing matching %s on the host)")
        :format(st.history_for, st.suffix or ""))
    end
  else
    for _, row in ipairs(st.rows) do
      local kind, why = row_state(st, row)
      if kind == "picked" then n_pick = n_pick + 1 end
      if kind == "blocked" then n_blocked = n_blocked + 1 end
      local mark = " "
      if kind == "picked" then mark = "*" elseif kind == "blocked" then mark = "!" end
      local attrs = ("%-3s %s"):format(row.kind or "", row.dcb or "")
      table.insert(lines, (" %s  %-32s %-22s %-10s %s"):format(
        mark, row.id, attrs, row.note or "", last_backup(st, row.id)))
      table.insert(lines, ("      → %-40s %s"):format(row.target or "", kind == "blocked" and why or ""))
    end
    lines = { header_text(st, n_pick, n_blocked),
      " space pick   n name   s suffix   l history   r re-check   <CR> submit   q close", "" }
    local body = {}
    for _, row in ipairs(st.rows) do
      local kind, why = row_state(st, row)
      local mark = " "
      if kind == "picked" then mark = "*" elseif kind == "blocked" then mark = "!" end
      table.insert(body, (" %s  %-32s %-22s %-10s %s"):format(
        mark, row.id, ("%-3s %s"):format(row.kind or "", row.dcb or ""), row.note or "", last_backup(st, row.id)))
      table.insert(body, ("      → %-40s %s"):format(row.target or "", kind == "blocked" and why or ""))
    end
    vim.list_extend(lines, body)
    if #st.rows == 0 then
      table.insert(lines, "  (no datasets - press a to pick some from the host)")
    end
  end

  vim.bo[st.buf].modifiable = true
  pcall(vim.api.nvim_buf_set_lines, st.buf, 0, -1, false, lines)
  vim.bo[st.buf].modifiable = false
  if st.cursor and st.cursor > 0 then
    pcall(vim.api.nvim_win_set_cursor, st.win, { math.min(st.cursor + 3, #lines), 0 })
  end
end

local function current_row(st)
  if not (st.win and vim.api.nvim_win_is_valid(st.win)) then return nil end
  if st.history_for then return nil end
  local line = vim.api.nvim_win_get_cursor(st.win)[1]
  -- every dataset takes two lines: the row and its "→ target" line
  local idx = math.floor((line - 3 + 1) / 2)
  if idx < 1 then return nil end
  return st.rows[idx], idx
end

local function default_target(st, ds)
  return ds .. "." .. st.suffix
end

local function toggle(st)
  local row, idx = current_row(st)
  if not row then return end
  st.cursor = idx
  local kind = row_state(st, row)
  if kind == "blocked" and not row.exists then
    return mvs.notify("this row cannot be backed up yet", vim.log.levels.WARN)
  end
  row.want = not row.want
  render(st)
end

local function rename(st)
  local row, idx = current_row(st)
  if not row then return end
  st.cursor = idx
  vim.ui.input({ prompt = ("target for %s: "):format(row.id), default = row.target }, function(input)
    if not input or input == "" then return end
    row.target = vim.trim(input):upper()
    row.exists = nil
    M.check(st, row)
  end)
end

local function set_suffix(st)
  vim.ui.input({ prompt = "suffix (strftime, <=8 chars): ", default = st.suffix }, function(input)
    if not input or input == "" then return end
    input = vim.trim(input)
    if #input > 8 then
      return mvs.notify("the suffix must be 8 characters or fewer", vim.log.levels.ERROR)
    end
    st.suffix = input
    for _, r in ipairs(st.rows) do
      if not r.edited then
        r.target = default_target(st, r.id)
        r.exists = nil
      end
    end
    M.check(st)
    render(st)
  end)
end

-- exists? for one row (LISTDS through the CLI: `mvs which` is file based, so use backup --dry-run?)
-- cheap path: the CLI answers with `backup --list` for history, and existence comes from the
-- stage-style check. Here we simply ask the CLI for the target dataset attributes.
function M.check(st, only)
  local rows = only and { only } or st.rows
  local pending = 0
  for _, r in ipairs(rows) do
    pending = pending + 1
    mvs.info(r.target, function(res, err)
      r.exists = res and res.name and true or false
      if err and tostring(err):match("NOT FOUND") then r.exists = false end
      pending = pending - 1
      if pending == 0 then
        st.checked = true
        render(st)
      end
    end)
  end
  if pending == 0 then st.checked = true; render(st) end
end

local function add_datasets(st)
  local mask = mvs.config.mask or (mvs.config.user .. ".*")
  vim.ui.input({ prompt = "mask: ", default = mask }, function(input)
    if not input or input == "" then return end
    mvs.list(input, function(res, err)
      if not res then
        return mvs.notify(("listing failed: %s"):format(err or "?"), vim.log.levels.ERROR)
      end
      local list = res.datasets or res
      local known = {}
      for _, r in ipairs(st.rows) do known[r.id] = true end
      for _, d in ipairs(list) do
        if d.name and not known[d.name] then
          table.insert(st.rows, { id = d.name, kind = "PO", dcb = "", want = true,
                                  target = default_target(st, d.name) })
        end
      end
      render(st)
    end)
  end)
end

local function submit(st)
  local ids = {}
  for _, r in ipairs(st.rows) do
    if r.want and row_state(st, r) == "picked" then
      table.insert(ids, r.id .. "@" .. r.target)
    end
  end
  if #ids == 0 then return mvs.notify("nothing to back up - <Space> picks rows") end
  local msg = ("back up %d dataset(s) to %s?"):format(#ids, st.suffix)
  if vim.fn.confirm(msg, "&Yes\n&No", 1) ~= 1 then return end
  mvs.with_task(("backup %d dataset(s)"):format(#ids), function(done)
    mvs.backup(ids, { suffix = st.suffix }, function(res, err, code)
      if not res then
        done(("backup failed: %s"):format(err or code), false)
        return mvs.notify(("backup failed: %s"):format(err or code), vim.log.levels.ERROR)
      end
      local summary = ("%s ok, %s failed, %s skipped"):format(
        res.ok or 0, res.failed or 0, #(res.skipped or {}))
      done(summary, (res.failed or 0) == 0 and #(res.skipped or {}) == 0)
      mvs.notify(summary, ((res.failed or 0) + #(res.skipped or {})) > 0
        and vim.log.levels.WARN or vim.log.levels.INFO)
      M.refresh(st)
    end)
  end)
end

local function history(st)
  local row, idx = current_row(st)
  if not row then return end
  st.cursor = idx
  mvs.backup_list(row.id, function(hosts, err)
    if not hosts then
      return mvs.notify(("backup list failed: %s"):format(err or "?"), vim.log.levels.ERROR)
    end
    local on_host = {}
    for _, n in ipairs(hosts.names or {}) do on_host[n] = true end
    local seen = {}
    local rows = {}
    for _, b in ipairs(st.backups or {}) do
      if b.id == row.id then
        table.insert(rows, { to = b.to, at = b.at, job = b.job, source = "manifest",
                             gone = not on_host[b.to] })
        seen[b.to] = true
      end
    end
    for _, name in ipairs(hosts.names or {}) do
      if not seen[name] then
        table.insert(rows, { to = name, at = "", job = "", source = "host" })
      end
    end
    table.sort(rows, function(a, b)
      if a.to == b.to then return false end
      return a.to > b.to     -- the suffix sorts like a date
    end)
    st.history, st.history_for = rows, row.id
    render(st)
  end)
end

function M.refresh(st)
  mvs.backup_targets(function(res, err)
    if not res then
      mvs.notify(("cannot read the backup plan: %s"):format(err or "?"), vim.log.levels.ERROR)
      return
    end
    st.root = res.root
    st.backups = res.backups or {}
    local known = {}
    for _, r in ipairs(st.rows or {}) do known[r.id] = r end
    st.rows = {}
    for _, r in ipairs(res.rows or {}) do
      local old = known[r.id]
      table.insert(st.rows, {
        id = r.id, kind = r.kind or "PO", dcb = r.dcb or "",
        target = (old and old.target) or r.target or default_target(st, r.id),
        want = (old and old.want) ~= false, exists = r.exists, edited = old and old.edited,
      })
    end
    st.history_for = nil
    if st.preselect then
      local want = {}
      for _, n in ipairs(st.preselect) do want[n] = true end
      for _, r in ipairs(st.rows) do r.want = want[r.id] or false end
      st.preselect = nil
    end
    render(st)
  end)
end

--- Open the panel, optionally with datasets already picked (the picker's `B`).
function M.open(preselect)
  mvs = require("mvs3270")
  local st = { rows = {}, suffix = mvs.config.backup_suffix or "D%y%m%d", cursor = 0,
               preselect = preselect }

  local buf = vim.api.nvim_create_buf(false, true)
  st.buf = buf
  vim.bo[buf].filetype = "mvsbackup"
  vim.bo[buf].modifiable = false

  vim.cmd("split")
  st.win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(st.win, buf)
  vim.api.nvim_win_set_height(st.win, math.max(8, math.min(24, vim.o.lines - 6)))

  local function key(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
  end
  key("<Space>", function() toggle(st) end)
  key("n", function() rename(st) end)
  key("s", function() set_suffix(st) end)
  key("l", function() history(st) end)
  key("h", function()
    if st.history_for then st.history_for, st.history = nil, nil; render(st) end
  end)
  key("r", function() st.history_for = nil; M.refresh(st) end)
  key("a", function() add_datasets(st) end)
  key("<CR>", function() submit(st) end)
  key("q", function() pcall(vim.api.nvim_win_close, st.win, true) end)
  key("<Esc>", function() pcall(vim.api.nvim_win_close, st.win, true) end)

  M.refresh(st)
  return st
end

return M
