-- :MvsBackup - host-side copies of whole datasets, and the list of what to back up next.
--
-- The data never leaves MVS: the panel submits one job (IEBCOPY for PO, IEBGENER for PS).
-- Nothing is downloaded, nothing is deleted, nothing is overwritten.
--
-- The panel starts from **local information only** - the datasets that already have a recorded
-- backup plus the list saved by `r`. No session, no host call, so it opens instantly (and is
-- empty until there is something to show, or until you press `a`).
--
--   a   add datasets by mask (dataset level only, no members)          <- local until now
--   <Space> pick / un-pick a row                                        screen only
--   r   compare the list with the host and SAVE it: closing and reopening shows the same rows
--   <CR> back up the picked rows whose target does not exist yet
local M = {}

local mvs

local function row_kind(st, row)
  if row.target == "" then return "blocked", "no target - press n" end
  if #row.target > 44 then return "blocked", ("target name is %d chars (max 44)"):format(#row.target) end
  if not row.target:match("^[A-Z@#$][A-Z0-9@#$]*%.[A-Z0-9@#$.]*$") then
    return "blocked", "target is not a valid dataset name"
  end
  if st.done[row.target] then return "done", ("already backed up today (%s)"):format(st.done[row.target]) end
  if row.exists then return "blocked", "target exists on the host - press n to rename" end
  if not row.want then
    if row.looks_backup then
      local src = row.id:match("^(.*)%.[^.]+$")
      return "skipped", ("looks like a backup%s - space picks it if you mean it")
        :format(src and (" of " .. src) or "")
    end
    return "skipped", "not picked"
  end
  return "picked", ""
end

local function last_backup(st, id)
  local best, best_at
  for _, b in ipairs(st.backups or {}) do
    if b.id == id and (not best_at or b.at > best_at) then best, best_at = b, b.at end
  end
  if not best then return "" end
  return ("last %s%s"):format(best.to, best.ok and "" or " (FAILED)")
end

local function render(st)
  if not (st.buf and vim.api.nvim_buf_is_valid(st.buf)) then return end
  if st.history_for then
    local lines = { (" MVS backup — %s  —  %d backup(s) found"):format(st.history_for, #(st.history or {})),
                    " h back   r re-check host   q close", "" }
    for _, h in ipairs(st.history or {}) do
      local mark = h.gone and "✗" or "✓"
      local when = (h.at or ""):gsub("^%d%d%d%d%-", ""):gsub("T", " "):gsub("Z$", "")
      table.insert(lines, (" %s  %-34s %-14s %s"):format(mark, h.to, when,
        h.source == "host" and "(host only)" or (h.job or "")))
    end
    if #(st.history or {}) == 0 then
      table.insert(lines, ("  (no backups of %s found)"):format(st.history_for))
    end
    vim.bo[st.buf].modifiable = true
    pcall(vim.api.nvim_buf_set_lines, st.buf, 0, -1, false, lines)
    vim.bo[st.buf].modifiable = false
    return
  end

  local n_pick, n_blocked, n_done = 0, 0, 0
  local body = {}
  for _, row in ipairs(st.rows) do
    local kind, why = row_kind(st, row)
    if kind == "picked" then n_pick = n_pick + 1 end
    if kind == "blocked" then n_blocked = n_blocked + 1 end
    if kind == "done" then n_done = n_done + 1 end
    local mark = " "
    if kind == "picked" then mark = "*" elseif kind == "blocked" then mark = "!" elseif kind == "done" then mark = "=" end
    table.insert(body, (" %s  %-32s %-22s %s"):format(mark, row.id,
      ("%s -> %s"):format(row.kind or "", row.target or ""), last_backup(st, row.id)))
    if why ~= "" then table.insert(body, ("      %-40s %s"):format("", why)) end
  end

  local host = st.checked and ("checked %s"):format(os.date("%H:%M")) or "not checked (r)"
  local header = (" MVS backup — %s     suffix %s     %d to back up · %d done · %d blocked · host %s")
    :format(st.root or "mvs", st.suffix or "", n_pick, n_done, n_blocked, host)
  local hint = " a add by mask   space pick   n name   s suffix   l history   r check + save   <CR> back up   q close"
  local lines = { header, hint, "" }
  if #st.rows == 0 then
    table.insert(lines, "  (nothing yet — press a to add datasets by mask)")
  end
  vim.list_extend(lines, body)

  vim.bo[st.buf].modifiable = true
  pcall(vim.api.nvim_buf_set_lines, st.buf, 0, -1, false, lines)
  vim.bo[st.buf].modifiable = false
  if st.cursor and st.cursor > 0 then
    pcall(vim.api.nvim_win_set_cursor, st.win, { math.min(st.cursor + 3, #lines), 0 })
  end
end

-- row lines are " N  id …", the reason line under a blocked row starts with spaces only
local function current_row(st)
  if not (st.win and vim.api.nvim_win_is_valid(st.win)) then return nil end
  if st.history_for then return nil end
  local line = vim.api.nvim_win_get_cursor(st.win)[1]
  local i = line - 3
  if i < 1 then return nil end
  -- the buffer interleaves reason lines: find the row whose own line is this one
  local buf = vim.api.nvim_buf_get_lines(st.buf, 0, -1, false)
  local rowline = buf[line]
  if not rowline or rowline:match("^%s+$") then return nil end
  local id = rowline:match("^%s+[%*!= ]%s+(%S+)")
  if not id then return nil end
  for idx, r in ipairs(st.rows) do
    if r.id == id then return r, idx, i end
  end
  return nil
end

local function default_target(st, ds) return ds .. "." .. st.suffix end

local function toggle(st)
  local row, idx = current_row(st)
  if not row then return end
  st.cursor = idx + 1
  row.want = not row.want
  render(st)
end

local function rename(st)
  local row, idx = current_row(st)
  if not row then return end
  st.cursor = idx + 1
  vim.ui.input({ prompt = ("target for %s: "):format(row.id), default = row.target }, function(input)
    if not input or input == "" then return end
    row.target = vim.trim(input):upper()
    row.exists = false
    render(st)
  end)
end

local function set_suffix(st)
  vim.ui.input({ prompt = "suffix (strftime, up to 8 chars): ", default = st.suffix }, function(input)
    if not input or input == "" then return end
    input = vim.trim(input)
    if #input > 8 then return mvs.notify("the suffix must be 8 characters or fewer", vim.log.levels.ERROR) end
    st.suffix = input
    for _, r in ipairs(st.rows) do
      if not r.edited then r.target = default_target(st, r.id) end
      r.exists = false
    end
    render(st)
  end)
end

--- Names whose last qualifier looks like a backup suffix (`D261208`). They are still offered -
--- an old backup on the host may well be what you want to snapshot next - but they are added
--- un-picked and say why, so a doubled name is never a surprise.
local function looks_like_backup(st, ds)
  local last = ds:match("%.([^.]+)$")
  if not last then return false end
  local pat = (st.suffix or ""):gsub("%%y", "[0-9][0-9]"):gsub("%%Y", "[0-9][0-9][0-9][0-9]")
    :gsub("%%m", "[0-9][0-9]"):gsub("%%d", "[0-9][0-9]"):gsub("%%H", "[0-9][0-9]"):gsub("%%M", "[0-9][0-9]")
  pat = pat:gsub("(%W)", "%%%1")
  return last:match("^" .. pat .. "$") ~= nil or last:match("^D[0-9]+$") ~= nil
end

--- a: add datasets by mask (dataset level only - a backup is a whole dataset)
local function add_datasets(st)
  local mask = mvs.config.mask or (mvs.config.user .. ".*")
  vim.ui.input({ prompt = "mask: ", default = mask }, function(input)
    if not input or input == "" then return end
    mvs.list(input, function(res, err)
      if not res then return mvs.notify(("listing failed: %s"):format(err or "?"), vim.log.levels.ERROR) end
      local list = res.datasets or res
      local known = {}
      for _, r in ipairs(st.rows) do known[r.id] = true end
      local added, like_backup = 0, 0
      for _, d in ipairs(list) do
        if not d.name or known[d.name] then
          -- already in the list
        elseif looks_like_backup(st, d.name) then
          table.insert(st.rows, { id = d.name, kind = "PO", want = false,
                                  target = default_target(st, d.name), looks_backup = true })
          like_backup = like_backup + 1
        else
          table.insert(st.rows, { id = d.name, kind = "PO", want = true, target = default_target(st, d.name) })
          added = added + 1
        end
      end
      local msg = ("added %d dataset(s) - press r to check and save"):format(added)
      if like_backup > 0 then
        msg = msg .. (", %d look like backups (added un-picked - space picks one)"):format(like_backup)
      end
      vim.notify(msg)
      render(st)
    end)
  end)
end

--- r: compare with the host and save the list (so reopening shows the same rows)
local function recheck(st)
  local include = {}
  for _, r in ipairs(st.rows) do
    table.insert(include, ("%s@%s%s"):format(r.id, r.target, r.want and "=w" or "=n"))
  end
  mvs.backup_targets({ check = true, save = true, include = table.concat(include, ",") },
    function(res, err)
      if not res then return mvs.notify(("check failed: %s"):format(err or "?"), vim.log.levels.ERROR) end
      M.absorb(st, res)
    end)
end

--- Merge a plan answer into the panel state.
function M.absorb(st, res)
  local old = {}
  for _, r in ipairs(st.rows) do old[r.id] = r end
  st.rows = {}
  st.done = {}
  for _, r in ipairs(res.rows or {}) do
    table.insert(st.rows, {
      id = r.id, kind = (r.kind and r.kind ~= "" and r.kind) or (old[r.id] and old[r.id].kind) or "PO",
      target = r.target, want = r.want ~= false and r.want ~= "false",
      exists = r.exists == true or r.exists == "true",
      edited = old[r.id] and old[r.id].edited,
      looks_backup = (old[r.id] and old[r.id].looks_backup) or looks_like_backup(st, r.id) or nil,
    })
  end
  st.backups = res.backups or st.backups or {}
  for _, b in ipairs(st.backups) do
    if b.ok then st.done[b.to] = b.job or "today" end
  end
  st.root = res.root or st.root
  st.suffix = res.suffix or st.suffix
  if res.checked ~= nil then st.checked = res.checked end
  st.history_for, st.history = nil, nil
  render(st)
end

local function submit(st)
  local ids = {}
  for _, r in ipairs(st.rows) do
    if row_kind(st, r) == "picked" then table.insert(ids, r.id .. "@" .. r.target) end
  end
  if #ids == 0 then
    return mvs.notify("nothing to back up - space picks rows, or all of them are done/existing")
  end
  if vim.fn.confirm(("back up %d dataset(s) to %s?"):format(#ids, st.suffix), "&Yes\n&No", 1) ~= 1 then
    return
  end
  mvs.with_task(("backup %d dataset(s)"):format(#ids), function(done)
    mvs.backup(ids, { suffix = st.suffix }, function(res, err, code)
      if not res then
        done(("backup failed: %s"):format(err or code), false)
        return mvs.notify(("backup failed: %s"):format(err or code), vim.log.levels.ERROR)
      end
      local skipped = res.skipped or {}
      local summary = ("%s ok, %s failed, %s skipped"):format(res.ok or 0, res.failed or 0, #skipped)
      done(summary, (res.failed or 0) == 0 and #skipped == 0)
      mvs.notify(summary, ((res.failed or 0) + #skipped) > 0 and vim.log.levels.WARN or vim.log.levels.INFO)
      for _, s in ipairs(skipped) do
        mvs.notify(("%s: %s"):format(s.id, s.reason), vim.log.levels.WARN)
      end
      -- refresh what we know, and keep the list
      recheck(st)
    end)
  end)
end

--- The backup line under the cursor in the history view.
local function current_history(st)
  if not (st.win and vim.api.nvim_win_is_valid(st.win)) then return nil end
  if not st.history_for then return nil end
  local line = vim.api.nvim_win_get_cursor(st.win)[1]
  local idx = line - 3                      -- header, hint, blank
  if idx < 1 then return nil end
  return (st.history or {})[idx]
end

--- R: put that backup back over the dataset it belongs to (after a confirmation - the current
--- contents of the dataset are replaced).
local function restore_history(st)
  local h = current_history(st)
  if not h then return end
  local ds = st.history_for
  local msg = ("Restore %s over %s?\nThe current contents of %s are replaced."):format(h.to, ds, ds)
  if vim.fn.confirm(msg, "&Yes\n&No", 2) ~= 1 then return end
  mvs.with_task(("restore %s"):format(ds), function(done)
    mvs.restore(ds, { from = h.to, replace = true }, function(res, err, code)
      if not res then
        done(("restore failed: %s"):format(err or code), false)
        return mvs.notify(("restore failed: %s"):format(err or code), vim.log.levels.ERROR)
      end
      done(("restored %s from %s"):format(res.name or ds, res.from or h.to), res.ok ~= false)
      mvs.notify(("restored %s from %s%s"):format(res.name or ds, res.from or h.to,
        res.job and (" (job " .. res.job .. ")") or ""),
        res.ok == false and vim.log.levels.ERROR or vim.log.levels.INFO)
      M.refresh(st)
    end)
  end)
end

local function history(st)
  local row, idx = current_row(st)
  if not row then return end
  st.cursor = idx + 1
  mvs.backup_list(row.id, function(hosts, err)
    if not hosts then return mvs.notify(("backup list failed: %s"):format(err or "?"), vim.log.levels.ERROR) end
    local on_host = {}
    for _, n in ipairs(hosts.names or {}) do on_host[n] = true end
    local rows, seen = {}, {}
    for _, b in ipairs(st.backups or {}) do
      if b.id == row.id then
        table.insert(rows, { to = b.to, at = b.at, job = b.job, source = "manifest", gone = not on_host[b.to] })
        seen[b.to] = true
      end
    end
    for _, name in ipairs(hosts.names or {}) do
      if not seen[name] then table.insert(rows, { to = name, at = "", job = "", source = "host" }) end
    end
    table.sort(rows, function(a, b) return a.to > b.to end)
    st.history, st.history_for = rows, row.id
    render(st)
  end)
end

function M.refresh(st, opts)
  opts = opts or {}
  local include = {}
  for _, r in ipairs(st.rows or {}) do
    table.insert(include, ("%s@%s%s"):format(r.id, r.target, r.want and "=w" or "=n"))
  end
  mvs.backup_targets({ check = opts.check, save = opts.save,
                       include = #include > 0 and table.concat(include, ",") or nil },
    function(res, err)
      if not res then return mvs.notify(("cannot read the backup list: %s"):format(err or "?"), vim.log.levels.ERROR) end
      M.absorb(st, res)
    end)
end

function M.open()
  mvs = require("mvs3270")
  local st = { rows = {}, suffix = mvs.config.backup_suffix or "D%y%m%d", cursor = 0, done = {} }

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
  key("a", function() add_datasets(st) end)
  key("n", function() rename(st) end)
  key("s", function() set_suffix(st) end)
  key("l", function() history(st) end)
  key("h", function()
    if st.history_for then st.history_for, st.history = nil, nil; render(st) end
  end)
  key("R", function() restore_history(st) end)
  key("r", function() recheck(st) end)
  key("<CR>", function() submit(st) end)
  key("q", function() pcall(vim.api.nvim_win_close, st.win, true) end)
  key("<Esc>", function() pcall(vim.api.nvim_win_close, st.win, true) end)

  M.refresh(st)          -- local only: no session
  return st
end

return M
