-- :MvsUpload - the panel over `mvs stage`.
--
-- It is a *view*: the rows come from the CLI's plan, toggling a row writes a line in
-- `.mvs-hold`, mapping writes `.mvs-map`, and <CR> runs one `mvs upload --select …`. Nothing
-- is kept in memory between openings, so what you see is what the next run will do.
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

-- ------------------------------------------------------------------ rows
local function row_id(row)
  if row.member ~= "" and row.member ~= nil then return row.target end
  return row.target
end

-- the CLI's --select ids are "DS" or "DS/MEMBER"; the plan shows targets as "DS(MEMBER)"
local function row_select_id(row)
  local ds, mem = row.target:match("^([^(]+)%((.-)%)$")
  if ds then return ds .. "/" .. mem end
  return row.target
end

local function row_key(row)
  -- what goes into .mvs-hold: the local path, always
  return row.path
end

-- the plan's rows carry the target as "DS(MEMBER)"; member name is what we compare with the
-- file name (a lower-case file is renamed to it during the upload)
local function row_member(row)
  if row.member and row.member ~= "" then return row.member end
  return row.target:match("%((.-)%)") or ""
end

local function label(row)
  local mark = "[?]"
  local st = row.state
  if st == "upload" or st == "modified" then mark = "[x]"
  elseif st == "held" or st == "ignored" then mark = "[ ]"
  elseif st == "synced" then mark = "[=]" end

  local target = row.target ~= "" and row.target or row.path
  local note = ""
  if st == "upload" then note = ("-> %s %s"):format(row.dataset or "?", row.dcb or "")
  elseif st == "modified" then note = ("-> modified, %s %s"):format(row.dataset or "?", row.dcb or "")
  elseif st == "held" then note = "held"
  elseif st == "ignored" then note = "forgotten - " .. (row.note or "")
  elseif st == "synced" then note = "synced"
  elseif st == "unmapped" then
    note = "unmapped"
    if row.suggest and row.suggest ~= "" then note = note .. (" (suggested: %s)"):format(row.suggest) end
  elseif st == "collision" then note = "collision"
  elseif st == "binary" then note = "binary content, not uploaded" end

  local base = row.path:match("([^/]+)$") or row.path
  local member = row_member(row)
  if member ~= "" and member ~= base then
    note = note .. (" (renamed from %s)"):format(base)
  end
  return ("%s %-40s %-32s %s"):format(mark, row.path, target, note)
end

-- ------------------------------------------------------------------ rendering
local function render(st)
  if not (st.buf and vim.api.nvim_buf_is_valid(st.buf)) then return end
  local n_upload, n_held, n_synced, n_blocked, n_create = 0, 0, 0, 0, 0
  local seen_ds = {}
  local lines = {}
  for _, r in ipairs(st.rows) do
    if r.state == "upload" or r.state == "modified" then
      n_upload = n_upload + 1
      if r.dataset == "create" and not seen_ds[r.target_dataset or r.target] then
        if r.dataset == "create" then
          local key = (r.target:match("^([^(]+)") or r.target)
          if not seen_ds[key] then seen_ds[key] = true; n_create = n_create + 1 end
        end
      end
    elseif r.state == "held" or r.state == "ignored" then n_held = n_held + 1
    elseif r.state == "synced" then n_synced = n_synced + 1
    else n_blocked = n_blocked + 1 end
    table.insert(lines, label(r))
  end
  if #lines == 0 then
    table.insert(lines, "  (nothing in " .. mirror_root() .. " -- create a folder named like the dataset and drop files in)")
  end

  local header = (" MVS upload — %s      %d to upload (%d dataset(s) to create) · %d held · %d synced · %d blocked")
    :format(st.root or mirror_root(), n_upload, n_create, n_held, n_synced, n_blocked)
  local hint = " <Space> hold/upload   m map   D dcb   a add from MVS   r rescan   <CR> upload   q close"

  vim.bo[st.buf].modifiable = true
  vim.api.nvim_buf_set_lines(st.buf, 0, -1, false, { header, hint, "" })
  vim.api.nvim_buf_set_lines(st.buf, -1, -1, false, lines)
  vim.bo[st.buf].modifiable = false
  if st.cursor and st.cursor > 0 then
    pcall(vim.api.nvim_win_set_cursor, st.win, { math.min(st.cursor + 3, #lines + 3), 0 })
  end
end

local function current_row(st)
  if not (st.win and vim.api.nvim_win_is_valid(st.win)) then return nil end
  local line = vim.api.nvim_win_get_cursor(st.win)[1]
  local idx = line - 3
  if idx < 1 then return nil end
  return st.rows[idx], idx
end

-- ------------------------------------------------------------------ actions
local function toggle(st)
  local row, idx = current_row(st)
  if not row then return end
  st.cursor = idx
  local holds = read_lines(hold_path())
  local key = row_key(row)
  local ds = row.target:match("^([^(]+)") or row.target

  local function has(v) for _, l in ipairs(holds) do if l == v then return true end end return false end
  local function drop(v)
    for i = #holds, 1, -1 do if holds[i] == v then table.remove(holds, i) end end
  end

  if row.state == "held" then
    -- un-hold: if the whole dataset is parked, replace that line with this file only
    if has(ds) then
      drop(ds)
      for _, r in ipairs(st.rows) do
        if r ~= row and (r.target:match("^([^(]+)") or "") == ds and r.state ~= "synced" then
          if not has(row_key(r)) then table.insert(holds, row_key(r)) end
        end
      end
    else
      drop(key)
    end
  else
    if not has(key) then table.insert(holds, key) end
  end
  write_lines(hold_path(), holds)
  M.refresh(st)
end

local function map_row(st)
  local row, idx = current_row(st)
  if not row then return end
  st.cursor = idx
  local default = row.target
  if default == "" or default == row.path then
    local sug = row.suggest or ""
    if sug ~= "" then default = sug end
  end
  vim.ui.input({ prompt = "target (DS or DS(MEMBER)): ", default = default }, function(input)
    if not input or input == "" then return end
    input = vim.trim(input):upper()
    if not input:find("(", 1, true) then
      -- a bare dataset for a file means "this file becomes a member of it"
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
end

local function map_dcb(st)
  local row, idx = current_row(st)
  if not row or row.target == "" then return end
  st.cursor = idx
  local ds = row.target:match("^([^(]+)") or row.target
  local default = row.dcb ~= "" and row.dcb or "FB 80 3120 DIR 10 TRACKS(5,5)"
  vim.ui.input({ prompt = ("DCB for %s: "):format(ds), default = default }, function(input)
    if not input or input == "" then return end
    local lines = read_lines(map_path())
    table.insert(lines, ("dcb %s = %s"):format(ds, vim.trim(input)))
    write_lines(map_path(), lines)
    M.refresh(st)
  end)
end

local function add_from_mvs(st)
  local m = require("mvs3270")   -- re-read the config, the panel may have been opened long ago
  local mask = m.config.mask
  vim.ui.input({ prompt = "mask: ", default = mask or (m.config.user .. ".*") }, function(input)
    if not input or input == "" then return end
    m.export_list(input, function(datasets, err)
      if not datasets then
        m.notify(("listing failed: %s"):format(err or "?"), vim.log.levels.ERROR)
        return
      end
      local rows = {}
      for _, d in ipairs(datasets) do
        table.insert(rows, { id = d.name, label = d.name, note = ("%s %s"):format(d.kind or "", d.recfm or ""),
                             checked = not d.skipped })
        for _, mem in ipairs(d.members or {}) do
          table.insert(rows, { id = d.name .. "/" .. mem, label = mem, depth = 1, group = d.name, checked = true })
        end
      end
      require("mvs3270.picker").multi(rows, { title = "download " .. input }, function(ids)
        if not ids or #ids == 0 then return end
        m.export_run(input, ids, {}, function(res, e2)
          if not res then
            m.notify(("export failed: %s"):format(e2 or "?"), vim.log.levels.ERROR)
            return
          end
          m.notify(("downloaded %d, unchanged %d, skipped %d"):format(
            res.got or 0, res.same or 0, res.skipped or 0))
          M.refresh(st)
        end)
      end)
    end)
  end)
end

local function do_upload(st)
  local ids = {}
  for _, r in ipairs(st.rows) do
    if r.state == "upload" or r.state == "modified" then
      if r.target ~= "" then table.insert(ids, row_select_id(r)) end
    end
  end
  if #ids == 0 then
    return mvs.notify("nothing to upload")
  end
  local n_create = 0
  local seen = {}
  for _, r in ipairs(st.rows) do
    if (r.state == "upload" or r.state == "modified") and r.dataset == "create" then
      local ds = r.target:match("^([^(]+)") or r.target
      if not seen[ds] then seen[ds] = true; n_create = n_create + 1 end
    end
  end
  local msg = ("upload %d item(s)"):format(#ids)
  if n_create > 0 then msg = msg .. (", create %d dataset(s)"):format(n_create) end
  msg = msg .. "?"
  if vim.fn.confirm(msg, "&Yes\n&No", 1) ~= 1 then return end

  local m = require("mvs3270")
  m.with_task(("upload %d item(s)"):format(#ids), function(done)
    m.upload(ids, {}, function(res, err, code)
      if not res then
        if code == 130 then
          done("cancelled", false)
          return m.notify("upload cancelled", vim.log.levels.WARN)
        end
        done(("upload failed: %s"):format(err or code), false)
        return m.notify(("upload failed: %s"):format(err or code), vim.log.levels.ERROR)
      end
      local summary = ("uploaded %d, failed %d, datasets created %d")
        :format(res.uploaded or 0, res.failed or 0, res.created or 0)
      done(summary, (res.failed or 0) == 0)
      m.notify(summary, (res.failed or 0) > 0 and vim.log.levels.WARN or vim.log.levels.INFO)
      M.refresh(st)
    end)
  end)
end

-- ------------------------------------------------------------------ open
function M.refresh(st)
  local m = require("mvs3270")
  m.stage({}, function(res, err, code)
    if not res then
      vim.notify(("cannot read the upload plan: %s"):format(err or code), vim.log.levels.ERROR)
      return
    end
    st.rows = {}
    for _, r in ipairs(res.rows or {}) do
      r.path = r["local"]          -- avoid the keyword
      table.insert(st.rows, r)
    end
    st.root = res.root
    if st.buf and vim.api.nvim_buf_is_valid(st.buf) then render(st) end
  end)
end

function M.open(opts)
  opts = opts or {}
  mvs = require("mvs3270")
  local st = { rows = {}, root = nil, cursor = 0 }

  local buf = vim.api.nvim_create_buf(false, true)
  st.buf = buf
  vim.bo[buf].filetype = "mvsupload"
  vim.bo[buf].modifiable = false

  vim.cmd("split")
  st.win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(st.win, buf)
  vim.api.nvim_win_set_height(st.win, math.max(8, math.min(24, vim.o.lines - 6)))

  local function key(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
  end
  key("<Space>", function() toggle(st) end)
  key("m", function() map_row(st) end)
  key("D", function() map_dcb(st) end)
  key("a", function() add_from_mvs(st) end)
  key("r", function() M.refresh(st) end)
  key("<CR>", function() do_upload(st) end)
  key("q", function() pcall(vim.api.nvim_win_close, st.win, true) end)
  key("<Esc>", function() pcall(vim.api.nvim_win_close, st.win, true) end)

  render(st)
  M.refresh(st)
  return st
end

return M
