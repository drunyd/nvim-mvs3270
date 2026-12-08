-- :MvsTasks - the live task log.
--
-- The CLI writes progress events to stderr, one per line, as "#<event> <text>"; everything
-- else on stderr stays a warning. This module collects those lines into a read-only buffer
-- in a split at the bottom, keeps a one-line status for the statusline/winbar, and owns the
-- cancel file that lets a running command stop between items.
local M = {}

local MAX_LINES = 2000

-- configured by the plugin: whether the split appears by itself, and how tall it is
local options = { autoopen = true, height = 8 }

function M.configure(t)
  if type(t) ~= "table" then return end
  if t.autoopen ~= nil then options.autoopen = t.autoopen and true or false end
  if t.height then options.height = t.height end
end

local state = {
  buf = nil,
  win = nil,
  lines = {},
  label = nil,       -- what ran / is running (kept after it finishes)
  running = false,
  stage = "",        -- last stage, for the status line
  started = nil,     -- os.time()
  cancel_file = nil, -- touched to ask the CLI to stop
  timer = nil,
  follow = true,
}

-- ------------------------------------------------------------------ window
local function ensure_buf()
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then return state.buf end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = "mvstasks"
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "hide"
  pcall(vim.api.nvim_buf_set_name, buf, "mvs://tasks")
  state.buf = buf
  return buf
end

local function header()
  local bits = {}
  if state.label then
    table.insert(bits, (" MVS tasks — %s"):format(state.label))
    if state.running and state.started then
      table.insert(bits, ("running · %ds"):format(os.time() - state.started))
    elseif state.done_ok ~= nil then
      table.insert(bits, state.done_ok and "done" or "finished with errors")
    end
  else
    table.insert(bits, " MVS tasks — idle")
  end
  if state.running and state.stage ~= "" then table.insert(bits, state.stage) end
  if state.running and state.cancel_file then table.insert(bits, "press x to cancel") end
  return table.concat(bits, "   ")
end

local HINT = " q close   c clear   f follow   x cancel the running command"

local function redraw()
  local buf = ensure_buf()
  local lines = { header(), HINT, "" }
  vim.list_extend(lines, state.lines)
  vim.bo[buf].modifiable = true
  local ok = pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, lines)
  if not ok then
    -- last resort: sanitise everything again and try once more
    local safe = {}
    for i, l in ipairs(lines) do safe[i] = (one_line(l) ~= "" and one_line(l)) or l:gsub("\n", " ") end
    pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, safe)
  end
  vim.bo[buf].modifiable = false
  if state.win and vim.api.nvim_win_is_valid(state.win) and state.follow then
    pcall(vim.api.nvim_win_set_cursor, state.win, { #lines, 0 })
  end
end

local function tick()
  if not state.running then return end
  redraw()
end

local function start_timer()
  if state.timer then return end
  state.timer = vim.uv.new_timer()
  state.timer:start(1000, 1000, vim.schedule_wrap(function() tick() end))
end

local function stop_timer()
  if not state.timer then return end
  state.timer:stop()
  state.timer:close()
  state.timer = nil
end

--- Open (or focus) the task window.  opts: { height = 8 }
function M.open(opts)
  opts = opts or {}
  local buf = ensure_buf()
  if state.win and vim.api.nvim_win_is_valid(state.win) then
    if opts.focus then vim.api.nvim_set_current_win(state.win) end
    return state.win
  end
  -- A split needs a normal window: when the command was started from a floating one (the
  -- picker, a prompt), split from the last normal window instead of failing.
  local target = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_config(target).relative ~= "" then
    target = nil
    local cur = vim.api.nvim_get_current_win()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(w).relative == "" then target = w; break end
    end
    vim.api.nvim_set_current_win(cur)
    if not target then return nil end   -- nothing to split: the log still records everything
  end
  -- enter = false: the split appears, but the cursor stays where it was
  local win = vim.api.nvim_open_win(buf, opts.focus and true or false, {
    split = "below",
    win = target,
  })
  vim.api.nvim_win_set_height(win, opts.height or 8)
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldenable = false
  vim.wo[win].wrap = false
  vim.wo[win].winfixheight = true
  state.win = win

  local function key(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
  end
  key("q", function() pcall(vim.api.nvim_win_close, win, true) end)
  key("c", function() state.lines = {}; redraw() end)
  key("f", function()
    state.follow = not state.follow
    state.stage = state.follow and "following" or "follow off"
    redraw()
  end)
  key("x", function() M.cancel() end)
  redraw()
  return win
end

function M.close()
  if state.win and vim.api.nvim_win_is_valid(state.win) then
    pcall(vim.api.nvim_win_close, state.win, true)
  end
  state.win = nil
end

--- One line for a statusline/winbar component; "" when nothing is running.
function M.status()
  if not state.running then return "" end
  local s = ("MVS: %s"):format(state.label)
  if state.stage ~= "" then s = s .. " — " .. state.stage end
  if state.started then s = s .. (" (%ds)"):format(os.time() - state.started) end
  return s
end

--- Text for a %{} statusline item (no-op when idle, so it costs nothing).
function M.status_line()
  local s = M.status()
  if s == "" then return "" end
  return "  " .. s .. " "
end

-- ------------------------------------------------------------------ events
local function stamp() return os.date("%H:%M:%S") end

--- Collapse anything to a single, printable line (messages from the CLI can carry newlines).
local function one_line(text, limit)
  if not text then return "" end
  local t = tostring(text):gsub("[\r\n]+", " "):gsub("[ \t]+", " ")
  t = t:gsub("^%s+", ""):gsub("%s+$", "")
  if limit and #t > limit then t = t:sub(1, limit) .. "…" end
  return t
end
M.one_line = one_line

--- Append one progress line ("#get 1/3 DS(MEM)") or a warning (anything else).
function M.append(line)
  if not line or line == "" then return end
  for _, l in ipairs(vim.split(line, "\n", { plain = true })) do
    l = l:gsub("\r$", "")
    if l ~= "" then
      if l:sub(1, 1) == "#" then
        local ev, rest = l:match("^#(%S+)%s*(.*)$")
        ev, rest = ev or "event", rest or ""
        -- the verb matters: "HERC01" alone tells nobody anything
        local shown = (rest ~= "" and (ev .. " " .. rest) or ev)
        state.stage = shown
        if ev == "fail" then
          table.insert(state.lines, ("%s  ✗ %-6s %s"):format(stamp(), "fail", one_line(rest, 160)))
        else
          table.insert(state.lines, ("%s  %-8s %s"):format(stamp(), ev, rest))
        end
      else
        table.insert(state.lines, ("%s  ! %s"):format(stamp(), l))
      end
    end
  end
  if #state.lines > MAX_LINES then
    for _ = 1, #state.lines - MAX_LINES do table.remove(state.lines, 1) end
  end
  if state.win and vim.api.nvim_win_is_valid(state.win) then redraw() end
end

--- A command is starting because of `cli.run` (not a grouped flow).
--- Returns the env to hand to the CLI, or nil when a task is already running.
function M.begin(label, opts)
  if state.running then return nil end
  return M.start(label, opts)
end

--- A command is starting.  opts: { label, focus, clear }
--- Returns an env table the CLI understands.
function M.start(label, opts)
  opts = opts or {}
  state.label = label or "working"
  state.running = true
  state.done_ok = nil
  state.stage = ""
  state.started = os.time()
  state.follow = true
  -- the log is a running commentary: a new command gets a separator, not a reset
  if opts.clear then state.lines = {} end
  table.insert(state.lines, ("%s  ── %s"):format(stamp(), one_line(label or "working", 120)))
  if opts.cancel ~= false then
    state.cancel_file = vim.fn.tempname()
    vim.fn.delete(state.cancel_file)
  else
    state.cancel_file = nil
  end
  start_timer()
  -- visible by default (as agreed), but never in the way: no focus change
  if options.autoopen or opts.open then
    M.open({ height = opts.height or options.height, focus = opts.focus or false })
  end
  redraw()
  return {
    MVS_PROGRESS = "1",
    MVS_CANCEL_FILE = state.cancel_file or "",
  }
end

--- The command finished.  Keeps the log (and the window) for reading afterwards.
function M.finish(summary, ok)
  state.running = false
  state.done_ok = (ok ~= false)
  state.cancel_file = nil
  stop_timer()
  if summary and summary ~= "" then
    table.insert(state.lines, ("%s  %s %s"):format(stamp(), ok == false and "✗" or "✓",
      one_line(summary, 200)))
  end
  state.stage = ""
  redraw()
end

--- Ask the running command to stop at its next safe point (between two items, so the
--- session is still logged off and nothing is half-written).
function M.cancel()
  if not state.cancel_file then
    return vim.notify("mvs3270: nothing is running", vim.log.levels.WARN, { title = "mvs3270" })
  end
  vim.fn.writefile({ "cancel" }, state.cancel_file)
  state.stage = "cancel requested"
  redraw()
  vim.notify("mvs3270: stopping after the current item", vim.log.levels.WARN, { title = "mvs3270" })
end

function M.is_running() return state.running end

return M
