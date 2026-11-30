-- Headless test of the buffer round trip: MvsEdit -> modify -> :write -> read back.
local mvs = require("mvs3270")
mvs.setup({ user = os.getenv("MVS_USER") or "HERC01", pass = os.getenv("MVS_PASS"),
            host = os.getenv("MVS_HOST") or "192.168.1.142" })

local function wait(ms, pred)
  return vim.wait(ms, pred, 100)
end

local function run(fn)
  local done, res, err = false, nil, nil
  fn(function(r, e) res, err, done = r, e, true end)
  if not wait(90000, function() return done end) then return nil, "timeout" end
  if err then return nil, tostring(err) end
  return res
end

local spec = "HERC01.PRACTICE.JCL(BUFTMP)"
local seed = { "//BUFTMP   JOB (ACCT),'BUFFER TEST',CLASS=A,MSGCLASS=A,MSGLEVEL=(1,1)",
               "//STEP1    EXEC PGM=IEFBR14" }
local ok, err = run(function(cb) mvs.write(spec, seed, cb) end)
print("seed write: " .. (ok and "ok" or tostring(err)))

vim.cmd("MvsEdit " .. spec)
local found = false
wait(90000, function()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b):find("mvs://.*BUFTMP", 1) then found = true; return true end
  end
  return false
end)
print("buffer opened: " .. tostring(found))
local b = vim.api.nvim_get_current_buf()
print("filetype: " .. vim.bo[b].filetype .. "  lines: " .. vim.api.nvim_buf_line_count(b))
print("spec in buffer: " .. tostring(require("mvs3270.buf").spec_of(b)))

vim.api.nvim_buf_set_lines(b, 2, 2, false, { "//* LINE ADDED IN NVIM" })
vim.api.nvim_set_option_value("modified", true, { buf = b })
vim.cmd("write")
wait(90000, function() return not vim.api.nvim_get_option_value("modified", { buf = b }) end)
print("modified after :write: " .. tostring(vim.api.nvim_get_option_value("modified", { buf = b })))

-- regression: a second edit + :w must not conflict (the recorded hash has to persist)
vim.api.nvim_buf_set_lines(b, 2, 2, false, { "//* SECOND EDIT" })
vim.api.nvim_set_option_value("modified", true, { buf = b })
vim.cmd("write")
vim.wait(90000, function() return not vim.api.nvim_get_option_value("modified", { buf = b }) end, 100)
print("second :write ok : " .. tostring(not vim.api.nvim_get_option_value("modified", { buf = b })))

local back = run(function(cb) mvs.read(spec, cb) end)
print("read back: " .. tostring(back and #back) .. " lines; has markers: " ..
      tostring(back and (table.concat(back, "\n"):find("LINE ADDED IN NVIM", 1, true) ~= nil
        and table.concat(back, "\n"):find("SECOND EDIT", 1, true) ~= nil)))

run(function(cb) mvs.delete(spec, cb) end)
vim.cmd("qa!")
